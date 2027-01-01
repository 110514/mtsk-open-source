import SwiftUI
import Combine
#if canImport(UIKit)
import UIKit
#endif

/// 「推荐」独立页面：全源搜索推荐 + 主题背景 + 轮播。
/// 所有计算都在本机完成；未授权个性化时自动降级为全源热门推荐。
struct RecommendedBooksPage: View {
    @ObservedObject var viewModel: RecommendationFeedViewModel
    let onSelectBook: (SearchBookItem) -> Void
    var onSearchAuthor: ((String) -> Void)? = nil
    /// 由抽屉/独立入口进入时提供返回动作，顶栏显示原生液态玻璃返回键；
    /// 作为底部 Dock 标签进入时为 nil，与其余标签行为一致不显示返回键。
    var onExit: (() -> Void)? = nil
    var bottomSafeAreaInset: CGFloat = 0
    var topContentInset: CGFloat = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var isPageVisible = false
    @State private var isVoiceOverRunning = AppAccessibility.isVoiceOverRunning
    /// 首批内容入场：只有第一批 feed 上屏时淡入上浮，后续流式插入/分页
    /// 放行无动画，避免整表抖动；Reduce Motion 时直接显示。
    @State private var firstContentEntered = false
    @State private var hasEnteredFirstContent = false
    @State private var isTasteSheetPresented = false
    @State private var inspectedReasonBook: RecommendedBook?
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?

    /// 轮播条目数：候选充足时展示 8 本，不足时有多少显示多少，不凑数不重复。
    static let heroItemCount = 8
    private var accent: Color { DiscoverAppearanceKind.active.accent }
    private var heroCardHeight: CGFloat { dynamicTypeSize.isAccessibilitySize ? 316 : 230 }
    private var heroItems: [RecommendedBook] { Array(viewModel.feed.prefix(Self.heroItemCount)) }
    private var listItems: [RecommendedBook] {
        Self.listItems(from: viewModel.visibleFeed, heroCount: heroItems.count)
    }

    /// 列表区承接 Hero 之后的条目，彻底避免前 8 本主推在下方重复铺陈。
    static func listItems(from visibleFeed: [RecommendedBook], heroCount: Int) -> [RecommendedBook] {
        let skip = min(max(0, heroCount), visibleFeed.count)
        guard skip < visibleFeed.count else { return [] }
        return Array(visibleFeed.dropFirst(skip))
    }

    private func showsMediaBadge(for entry: RecommendedBook) -> Bool {
        viewModel.mediaFilter == .all && entry.mediaKind != .text
    }

    var body: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let resolvedTopPadding = max(0, topContentInset - proxy.safeAreaInsets.top)
            // 背景与书架/发现/统计共用 RootView 的 homeBackdrop 一层
            // （灯下山水/其余主题画布），本页不再叠自有画布与强调色色雾，
            // 避免双层底色与其它页不一致。主题入场淡入由首批内容动画承担。
            ZStack(alignment: .top) {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        header
                        if !viewModel.hasSeenConsent {
                            consentCard
                                .padding(.horizontal, 16)
                                .padding(.top, 12)
                        }
                        filterBar
                            .reservesHomeSwipe()
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                        content
                    }
                    .frame(width: width, alignment: .leading)
                    // 仅补足宿主尚未避让的顶部安全区差值：既避免状态栏压住「推荐」顶栏，又不在已避让容器上产生双倍留白。
                    .padding(.top, resolvedTopPadding)
                    .padding(.bottom, bottomSafeAreaInset + 104)
                }
                .frame(width: width, height: max(1, proxy.size.height))
                .hideTopScrollEdgeWhenImmersive(topContentInset > 0)

                if let toastMessage {
                    VStack {
                        Spacer()
                        AppToastBanner(message: toastMessage)
                            .padding(.bottom, bottomSafeAreaInset + 96)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .frame(width: width, height: max(1, proxy.size.height))
            .onAppear { viewModel.logViewport(width: width, height: proxy.size.height, topInset: topContentInset) }
            .onChangeCompat(of: width) { newWidth in
                viewModel.logViewport(width: newWidth, height: proxy.size.height, topInset: topContentInset)
            }
        }
        .accessibilityIdentifier("recommendations.page")
        .sheet(isPresented: $isTasteSheetPresented) {
            RecommendationTasteSheet(
                viewModel: viewModel,
                accent: accent,
                onToast: showToast
            )
            .discoverSheetDetents(showsDragIndicator: true)
        }
        .alert(
            inspectedReasonBook?.item.bookName ?? String(localized: "推荐依据"),
            isPresented: Binding(
                get: { inspectedReasonBook != nil },
                set: { if !$0 { inspectedReasonBook = nil } }
            ),
            presenting: inspectedReasonBook
        ) { _ in
            Button(String(localized: "知道了"), role: .cancel) {}
        } message: { entry in
            Text(Self.reasonDetailText(for: entry))
        }
        .task { viewModel.onAppear() }
        .onAppear {
            isPageVisible = true
            isVoiceOverRunning = AppAccessibility.isVoiceOverRunning
            enterFirstContentIfNeeded()
        }
        .onDisappear {
            isPageVisible = false
            toastTask?.cancel()
            toastTask = nil
            // 离页取消页面发起的管线，不在后台继续搜索（预取管线除外）。
            viewModel.pageDidDisappear()
        }
        .onChangeCompat(of: scenePhase) { phase in
            if phase != .active {
                viewModel.pageDidDisappear()
            }
        }
        .onChangeCompat(of: viewModel.feed.isEmpty) { _ in
            enterFirstContentIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.voiceOverStatusDidChangeNotification)) { _ in
            isVoiceOverRunning = AppAccessibility.isVoiceOverRunning
        }
    }

    /// 首批 feed 上屏时入场一次；之后 feed 再变化（流式补量、换一批、
    /// 筛选、分页）不再动画。快照先显时 onAppear 同样触发。
    private func enterFirstContentIfNeeded() {
        guard !hasEnteredFirstContent, !viewModel.feed.isEmpty else { return }
        hasEnteredFirstContent = true
        if reduceMotion {
            firstContentEntered = true
        } else {
            withAnimation(AppMotion.content) { firstContentEntered = true }
        }
    }

    // MARK: - 顶栏

    private var header: some View {
        HomeDockHeader(
            title: String(localized: "home.mode.recommend", defaultValue: "推荐"),
            subtitle: subtitleText,
            prioritizesSingleLineTitle: true,
            backAction: onExit,
            backAccessibilityIdentifier: "recommendations.back"
        ) {
            recommendationHeaderTrailing
        }
    }

    private var recommendationHeaderTrailing: some View {
        AppGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    AppHaptics.selection()
                    isTasteSheetPresented = true
                } label: {
                    Label(String(localized: "口味偏好"), systemImage: "slider.horizontal.3")
                        .appChromeFont(size: 12.5, weight: .medium)
                        .foregroundStyle(InkPaper.primaryText)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .frame(height: homeDockHeaderRowHeight)
                        .homeHeaderGlassCapsule(interactive: true)
                        .appControlTarget()
                }
                .buttonStyle(AppPressableButtonStyle())
                .accessibilityIdentifier("recommendations.tastePreferences")

                Button {
                    AppHaptics.selection()
                    viewModel.nextBatch()
                } label: {
                    HomeDockHeaderCircleIcon(
                        systemImage: "arrow.clockwise",
                        fontSize: 15,
                        weight: .semibold
                    )
                }
                .buttonStyle(AppPressableButtonStyle())
                .accessibilityLabel(Text(String(localized: "换一批")))
                .accessibilityIdentifier("recommendations.shuffle")
            }
        }
        .reservesHomeSwipe()
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
            toastMessage = message
        }
        toastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
                toastMessage = nil
            }
        }
    }

    private func handleQuickAddToBookshelf(_ entry: RecommendedBook) {
        AppHaptics.selection()
        Task {
            let added = await viewModel.addToBookshelf(entry)
            showToast(added ? String(localized: "已加入书架") : String(localized: "加入书架失败，请稍后重试"))
        }
    }

    private func handleDismiss(_ entry: RecommendedBook, reason: RecommendationDismissReason) {
        AppHaptics.selection()
        viewModel.dismiss(entry, reason: reason)
        switch reason {
        case .alreadyRead:
            showToast(String(localized: "已标记读过，后续不再推荐"))
        case .notThisBook:
            showToast(String(localized: "已隐藏该书"))
        case .lessLikeGenre:
            showToast(String(localized: "已减少此类题材推荐"))
        case .lessLikeAuthor:
            showToast(String(localized: "已减少该作者推荐"))
        }
    }

    private static func reasonDetailText(for entry: RecommendedBook) -> String {
        var lines: [String] = [
            "推荐理由：\(entry.reason)",
            "代表书源：\(entry.item.sourceName)"
        ]
        if let breakdown = entry.scoreBreakdown {
            if let subtag = breakdown.matchedSubtag {
                lines.append("命中流派：\(subtag)")
            } else if !breakdown.subtags.isEmpty {
                lines.append("识别标签：\(breakdown.subtags.prefix(3).joined(separator: "、"))")
            }
            if let rank = breakdown.listRank {
                lines.append("榜单名次：Top \(rank)")
            }
            lines.append("独立站点：\(breakdown.uniqueOriginCount) 个")
            let parts = [
                String(format: "口味 %.2f", breakdown.taste),
                String(format: "热度 %.2f", breakdown.trueHeat),
                String(format: "源体验 %.2f", breakdown.sourceExperience),
                String(format: "新鲜度 %.2f", breakdown.metadataFreshness)
            ]
            lines.append("分项参考：\(parts.joined(separator: " · "))")
        }
        return lines.joined(separator: "\n")
    }

    private var subtitleText: String {
        if viewModel.enabled, viewModel.profile != nil {
            return String(localized: "全源搜索 · 基于本机阅读画像 · 不上传记录")
        }
        return String(localized: "全源搜索 · 热门推荐 · 不上传记录")
    }

    // MARK: - 首次明示授权

    private var consentCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(String(localized: "个性化推荐 · 隐私说明"), systemImage: "hand.raised.fill")
                .font(.headline)
            Text("开启后，仅在本机根据阅读、听书与漫画时长生成题材偏好，作为关键词在你的全部书源中搜索推荐，不上传书名、阅读记录或任何正文。可随时关闭并一键清除画像；关闭后展示全源热门推荐。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button(String(localized: "开启个性化推荐")) {
                    AppHaptics.selection()
                    viewModel.enablePersonalization()
                }
                .buttonStyle(.borderedProminent)

                Button(String(localized: "暂不开启")) {
                    viewModel.declinePersonalization()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - 类别与频道筛选（本地秒切，零额外请求）

    private var filterBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(RecommendationMediaFilter.allCases) { filter in
                        Button {
                            AppHaptics.selection()
                            viewModel.mediaFilter = filter
                        } label: {
                            Text(filter.rawValue)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 13)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule().fill(viewModel.mediaFilter == filter
                                        ? accent.opacity(0.20)
                                        : Color(.secondarySystemBackground))
                                )
                                .foregroundStyle(viewModel.mediaFilter == filter ? accent : Color.primary)
                                .frame(minWidth: AppControlMetrics.minimumTouchTarget, minHeight: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("recommendations.filter.\(filter.rawValue)")
                    }
                }
            }

            if viewModel.mediaFilter == .all || viewModel.mediaFilter == .text {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(RecommendationChannelFilter.allCases) { channel in
                            let selected = viewModel.channelFilter == channel
                            Button {
                                AppHaptics.selection()
                                viewModel.channelFilter = channel
                            } label: {
                                Text(channel.rawValue)
                                    .font(.caption2.weight(selected ? .semibold : .regular))
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5)
                                    .background(
                                        Capsule().fill(selected ? accent.opacity(0.16) : Color.clear)
                                    )
                                    .overlay(
                                        Capsule().stroke(
                                            selected ? accent.opacity(0.45) : Color.secondary.opacity(0.25),
                                            lineWidth: 0.7
                                        )
                                    )
                                    .foregroundStyle(selected ? accent : Color.secondary)
                                    .frame(minHeight: 34)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("recommendations.channel.\(channel.rawValue)")
                        }
                    }
                }
            }
        }
    }

    // MARK: - 主体内容

    @ViewBuilder
    private var content: some View {
        if viewModel.feed.isEmpty {
            if viewModel.isWorking {
                loadingSkeleton.padding(.top, 14)
            } else {
                emptyState.padding(.top, 40)
            }
        } else {
            let currentHeroItems = heroItems
            let remainingList = listItems
            let lastListID = remainingList.last?.id
            let prefetchTriggerID = remainingList.count >= 4 ? remainingList[remainingList.count - 3].id : lastListID
            let isAccessibilitySize = dynamicTypeSize.isAccessibilitySize
            VStack(alignment: .leading, spacing: 0) {
                RecommendationHeroCarousel(
                    items: currentHeroItems,
                    accent: accent,
                    cardHeight: heroCardHeight,
                    isPageVisible: isPageVisible,
                    isVoiceOverRunning: isVoiceOverRunning,
                    isInBookshelf: { viewModel.isInBookshelf($0) },
                    showsMediaBadge: showsMediaBadge(for:),
                    onSelect: { selected in
                        viewModel.recordClick(selected)
                        onSelectBook(selected.item)
                    },
                    onAddToBookshelf: handleQuickAddToBookshelf,
                    onDismiss: handleDismiss,
                    onSearchAuthor: onSearchAuthor,
                    onInspectReason: { inspectedReasonBook = $0 },
                    onRecordExposure: { viewModel.recordExposure($0) }
                )
                .reservesHomeSwipe()

                if let error = viewModel.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                }

                if !remainingList.isEmpty || viewModel.hasMoreFeed {
                    if !remainingList.isEmpty {
                        Text(String(localized: "更多推荐"))
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                            .padding(.top, currentHeroItems.count > 1 ? 2 : 14)
                            .padding(.bottom, 4)
                    }

                    // 分页哨兵必须位于 LazyVStack 内部：滚入视口才挂载触发，
                    // 并经 .task 异步调度调用 loadMoreFeed，避免在视图更新期同步改状态被丢弃。
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(remainingList) { entry in
                            RecommendationRowView(
                                entry: entry,
                                accent: accent,
                                isInBookshelf: viewModel.isInBookshelf(entry.item),
                                showsMediaBadge: showsMediaBadge(for: entry),
                                showsDivider: entry.id != lastListID,
                                isAccessibilitySize: isAccessibilitySize,
                                onSelect: { selected in
                                    viewModel.recordClick(selected)
                                    onSelectBook(selected.item)
                                },
                                onAddToBookshelf: handleQuickAddToBookshelf,
                                onDismiss: handleDismiss,
                                onSearchAuthor: onSearchAuthor,
                                onInspectReason: { inspectedReasonBook = $0 }
                            )
                            .equatable()
                            .onAppear {
                                // 提前 3 行异步放行下一页，避免滑到底部再撞上加载指示器停顿。
                                if viewModel.hasMoreFeed, entry.id == prefetchTriggerID {
                                    Task { @MainActor in
                                        viewModel.loadMoreFeed()
                                    }
                                }
                            }
                            .task(id: isPageVisible && scenePhase == .active ? entry.id : "") {
                                guard isPageVisible, scenePhase == .active else { return }
                                try? await Task.sleep(nanoseconds: 800_000_000)
                                guard !Task.isCancelled, isPageVisible, scenePhase == .active else { return }
                                viewModel.recordExposure(entry)
                            }
                        }

                        if viewModel.hasMoreFeed {
                            loadMoreSentinel
                        }
                    }
                }
            }
            .opacity(firstContentEntered ? 1 : 0)
            .offset(y: firstContentEntered || reduceMotion ? 0 : 8)
        }
    }

    /// 分页哨兵：挂载于 LazyVStack 尾部，滚入视口经 .task 异步让出当前渲染帧后放行下一页；
    /// 按钮同时供手动点击与 VoiceOver 触发；id 随已放行条数变化，大屏填不满时自动续放行。
    private var loadMoreSentinel: some View {
        Button {
            viewModel.loadMoreFeed()
        } label: {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(String(localized: "加载更多"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("recommendations.loadMore")
        .task(id: viewModel.visibleFeed.count) {
            await Task.yield()
            guard !Task.isCancelled else { return }
            viewModel.loadMoreFeed()
        }
    }

    // MARK: - 独立轮播子视图（隔离轮播手势、偏移与自动翻页状态，避免牵连下方列表重算）

    private struct RecommendationHeroCarousel: View {
        let items: [RecommendedBook]
        let accent: Color
        let cardHeight: CGFloat
        let isPageVisible: Bool
        let isVoiceOverRunning: Bool
        let isInBookshelf: (SearchBookItem) -> Bool
        let showsMediaBadge: (RecommendedBook) -> Bool
        let onSelect: (RecommendedBook) -> Void
        let onAddToBookshelf: (RecommendedBook) -> Void
        let onDismiss: (RecommendedBook, RecommendationDismissReason) -> Void
        let onSearchAuthor: ((String) -> Void)?
        let onInspectReason: (RecommendedBook) -> Void
        let onRecordExposure: (RecommendedBook) -> Void

        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.scenePhase) private var scenePhase

        private static let autoAdvanceInterval: TimeInterval = 6.5
        private static let resumeDelayAfterInteraction: TimeInterval = 10

        @State private var heroID: String?
        @GestureState private var isHeroPressed = false
        @State private var isHeroDragging = false
        @State private var heroInteractionGeneration = 0
        @State private var heroAutoAdvanceDelay: TimeInterval = RecommendationHeroCarousel.autoAdvanceInterval
        @State private var programmaticHeroTargetID: String?
        @State private var heroOffsetChangeGeneration = 0

        private var currentHero: RecommendedBook? {
            if let heroID, let matched = items.first(where: { $0.id == heroID }) { return matched }
            return items.first
        }

        private var currentHeroIndex: Int {
            guard let currentHero else { return 0 }
            return items.firstIndex(where: { $0.id == currentHero.id }) ?? 0
        }

        private var isAutoAdvancePaused: Bool {
            reduceMotion
                || isVoiceOverRunning
                || scenePhase != .active
                || !isPageVisible
                || isHeroPressed
                || isHeroDragging
                || items.count < 2
        }

        private var autoAdvanceTaskID: String {
            [
                heroID ?? "",
                items.map(\.id).joined(separator: ","),
                isAutoAdvancePaused ? "paused" : "running",
                String(heroInteractionGeneration),
                String(heroAutoAdvanceDelay)
            ].joined(separator: "|")
        }

        var body: some View {
            ScrollViewReader { scrollProxy in
                VStack(spacing: 0) {
                    GeometryReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 0) {
                                ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                                    RecommendationHeroCardView(
                                        entry: entry,
                                        accent: accent,
                                        isInBookshelf: isInBookshelf(entry.item),
                                        showsMediaBadge: showsMediaBadge(entry),
                                        cardHeight: cardHeight,
                                        onSelect: onSelect,
                                        onAddToBookshelf: onAddToBookshelf,
                                        onDismiss: onDismiss,
                                        onSearchAuthor: onSearchAuthor,
                                        onInspectReason: onInspectReason
                                    )
                                    .equatable()
                                    .padding(.horizontal, 16)
                                    .frame(width: max(1, proxy.size.width), height: cardHeight, alignment: .top)
                                    .id(entry.id)
                                    .background(GeometryReader { pageProxy in
                                        Color.clear.preference(
                                            key: HorizontalPageOffsetKey.self,
                                            value: [index: pageProxy.frame(in: .named("recommendation.hero")).minX]
                                        )
                                    })
                                }
                            }
                        }
                        .coordinateSpace(name: "recommendation.hero")
                        .modifier(HorizontalPagingIfAvailable())
                        .onPreferenceChange(HorizontalPageOffsetKey.self) { offsets in
                            handleHeroOffsets(offsets)
                        }
                        .simultaneousGesture(heroPressGesture)
                        .task(id: autoAdvanceTaskID) {
                            await runHeroAutoAdvance(scrollProxy)
                        }
                        .task(id: isPageVisible && scenePhase == .active && !items.isEmpty
                            ? "hero-\(currentHeroIndex)-\(items[min(currentHeroIndex, items.count - 1)].id)"
                            : "") {
                            guard isPageVisible, scenePhase == .active, !items.isEmpty else { return }
                            let current = items[min(currentHeroIndex, items.count - 1)]
                            try? await Task.sleep(nanoseconds: 800_000_000)
                            guard !Task.isCancelled, isPageVisible, scenePhase == .active else { return }
                            onRecordExposure(current)
                        }
                        .onChangeCompat(of: items.map(\.id)) { _ in
                            syncHeroScrollPosition(scrollProxy)
                        }
                        .onChangeCompat(of: proxy.size.width) { _ in
                            syncHeroScrollPosition(scrollProxy)
                        }
                    }
                    .frame(height: cardHeight)
                    .padding(.top, 12)
                    if items.count > 1 {
                        heroDots(scrollProxy)
                    }
                }
            }
        }

        private var heroPressGesture: some Gesture {
            DragGesture(minimumDistance: 0)
                .updating($isHeroPressed) { _, state, _ in
                    state = true
                }
                .onEnded { value in
                    let translation = value.translation
                    if abs(translation.width) >= abs(translation.height)
                        || hypot(translation.width, translation.height) < 10 {
                        markHeroInteraction()
                    }
                }
        }

        private func heroDots(_ scrollProxy: ScrollViewProxy) -> some View {
            HStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                    Button {
                        markHeroInteraction()
                        scrollHero(to: entry.id, with: scrollProxy, animated: !reduceMotion)
                    } label: {
                        Capsule()
                            .fill(index == currentHeroIndex ? accent : Color.secondary.opacity(0.35))
                            .frame(width: index == currentHeroIndex ? 18 : 6, height: 6)
                            .frame(width: 38, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(String(localized: "第 \(index + 1) 本，共 \(items.count) 本")))
                    .accessibilityAddTraits(index == currentHeroIndex ? [.isButton, .isSelected] : [.isButton])
                }
            }
            .frame(maxWidth: .infinity)
            .animation(AppMotion.standard, value: currentHeroIndex)
        }

        private func handleHeroOffsets(_ offsets: [Int: CGFloat]) {
            guard let nearest = offsets.min(by: { abs($0.value) < abs($1.value) }),
                  items.indices.contains(nearest.key) else { return }
            if let targetID = programmaticHeroTargetID {
                if items[nearest.key].id == targetID, abs(nearest.value) < 1 {
                    programmaticHeroTargetID = nil
                }
                return
            }
            guard abs(nearest.value) > 2 else {
                if isHeroDragging { isHeroDragging = false }
                return
            }
            let nearestID = items[nearest.key].id
            if heroID != nearestID { heroID = nearestID }
            if !isHeroDragging {
                isHeroDragging = true
                markHeroInteraction()
            }
            heroOffsetChangeGeneration += 1
            let generation = heroOffsetChangeGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                if heroOffsetChangeGeneration == generation { isHeroDragging = false }
            }
        }

        private func markHeroInteraction() {
            heroAutoAdvanceDelay = Self.resumeDelayAfterInteraction
            heroInteractionGeneration += 1
        }

        private func scrollHero(to id: String, with scrollProxy: ScrollViewProxy, animated: Bool) {
            programmaticHeroTargetID = id
            heroID = id
            if animated {
                withAnimation(AppMotion.content) {
                    scrollProxy.scrollTo(id, anchor: .leading)
                }
            } else {
                scrollProxy.scrollTo(id, anchor: .leading)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                if programmaticHeroTargetID == id { programmaticHeroTargetID = nil }
            }
        }

        private func syncHeroScrollPosition(_ scrollProxy: ScrollViewProxy) {
            guard !isHeroDragging, !isHeroPressed, let first = items.first else { return }
            if programmaticHeroTargetID != nil, items.contains(where: { $0.id == heroID }) { return }
            let targetID = items.contains(where: { $0.id == heroID }) ? heroID : first.id
            guard let targetID else { return }
            if heroID != targetID { heroID = targetID }
            programmaticHeroTargetID = targetID
            scrollProxy.scrollTo(targetID, anchor: .leading)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                if programmaticHeroTargetID == targetID { programmaticHeroTargetID = nil }
            }
        }

        private func runHeroAutoAdvance(_ scrollProxy: ScrollViewProxy) async {
            guard !isAutoAdvancePaused else { return }
            do {
                try await Task.sleep(nanoseconds: UInt64(heroAutoAdvanceDelay * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled, !isAutoAdvancePaused, items.count > 1 else { return }
            let next = items[(currentHeroIndex + 1) % items.count]
            heroAutoAdvanceDelay = Self.autoAdvanceInterval
            scrollHero(to: next.id, with: scrollProxy, animated: true)
        }
    }

    // MARK: - Hero 卡片与列表行（Equatable：展示未变的行跳过重绘）

    /// 媒介角标：hero 与行共用，扁平色块、无材质无阴影。
    private struct RecommendationMediaBadge: View, Equatable {
        let kind: RecommendationMediaKind
        let accent: Color

        var body: some View {
            Label(RecommendationMediaResolver.label(kind), systemImage: RecommendationMediaResolver.symbol(kind))
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(accent.opacity(0.16)))
                .foregroundStyle(accent)
        }
    }

    /// Hero 与列表行复用的快捷入架按钮：两种明确形态（Hero 底栏胶囊文字 / 列表行右侧独立圆图标），均保证 >= 44pt 触控热区。
    private struct RecommendationBookshelfButton: View {
        enum Style {
            case prominentLabel
            case compactIcon
        }

        let isInBookshelf: Bool
        let accent: Color
        let style: Style
        let onAdd: () -> Void

        var body: some View {
            Button(action: onAdd) {
                switch style {
                case .compactIcon:
                    Image(systemName: isInBookshelf ? "checkmark" : "plus")
                        .font(.footnote.weight(.semibold))
                        .frame(width: 30, height: 30)
                        .background(
                            Circle().fill(isInBookshelf ? Color.secondary.opacity(0.12) : accent.opacity(0.14))
                        )
                        .foregroundStyle(isInBookshelf ? Color.secondary : accent)
                        .frame(minWidth: AppControlMetrics.minimumTouchTarget, minHeight: AppControlMetrics.minimumTouchTarget)
                        .contentShape(Rectangle())
                case .prominentLabel:
                    Label(
                        isInBookshelf ? String(localized: "已在书架") : String(localized: "加入书架"),
                        systemImage: isInBookshelf ? "checkmark" : "plus"
                    )
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: 40)
                    .background(
                        Capsule().fill(isInBookshelf ? Color.secondary.opacity(0.14) : accent.opacity(0.16))
                    )
                    .foregroundStyle(isInBookshelf ? Color.secondary : accent)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minHeight: AppControlMetrics.minimumTouchTarget)
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .disabled(isInBookshelf)
            .accessibilityLabel(isInBookshelf ? String(localized: "已在书架") : String(localized: "加入书架"))
            .accessibilityIdentifier("recommendations.addBookshelf")
        }
    }

    /// Hero 与列表行复用的 4 项精细负反馈菜单项（避免「已读过」误伤喜欢的作者与题材）。
    private struct RecommendationDismissMenuItems: View {
        let entry: RecommendedBook
        let onDismiss: (RecommendedBook, RecommendationDismissReason) -> Void

        private var genreOrSubtagLabel: String? {
            entry.scoreBreakdown?.matchedSubtag ?? entry.scoreBreakdown?.subtags.first ?? entry.genre
        }

        var body: some View {
            Button {
                onDismiss(entry, .alreadyRead)
            } label: {
                Label(String(localized: "已经读过了"), systemImage: "checkmark.circle")
            }
            Button {
                onDismiss(entry, .notThisBook)
            } label: {
                Label(String(localized: "不看这本书"), systemImage: "eye.slash")
            }
            if let label = genreOrSubtagLabel {
                Button {
                    onDismiss(entry, .lessLikeGenre)
                } label: {
                    Label(String(localized: "少推「\(label)」"), systemImage: "hand.thumbsdown")
                }
            }
            if let author = entry.displayAuthor {
                Button {
                    onDismiss(entry, .lessLikeAuthor)
                } label: {
                    Label(String(localized: "少推作者「\(author)」"), systemImage: "person.slash")
                }
            }
        }
    }

    /// Hero（圆形 `×` 负反馈）与列表行（右侧 `···` 更多与负反馈）复用的原生 `Menu`，均满足 >= 44pt 触控热区。
    private struct RecommendationActionMenu: View {
        enum Style {
            case heroDismissPill
            case rowMoreEllipsis
        }

        let entry: RecommendedBook
        let style: Style
        let onDismiss: (RecommendedBook, RecommendationDismissReason) -> Void
        var onSearchAuthor: ((String) -> Void)? = nil
        var onInspectReason: ((RecommendedBook) -> Void)? = nil

        var body: some View {
            Menu {
                RecommendationDismissMenuItems(entry: entry, onDismiss: onDismiss)
                if style == .rowMoreEllipsis {
                    Divider()
                    if let onSearchAuthor, let author = entry.displayAuthor {
                        Button {
                            onSearchAuthor(author)
                        } label: {
                            Label(String(localized: "查看作者「\(author)」的作品"), systemImage: "person.text.rectangle")
                        }
                    }
                    if let onInspectReason {
                        Button {
                            onInspectReason(entry)
                        } label: {
                            Label(String(localized: "查看推荐依据"), systemImage: "sparkles.rectangle.stack")
                        }
                    }
                }
            } label: {
                switch style {
                case .heroDismissPill:
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color.secondary.opacity(0.12)))
                        .frame(minWidth: AppControlMetrics.minimumTouchTarget, minHeight: AppControlMetrics.minimumTouchTarget)
                        .contentShape(Rectangle())
                case .rowMoreEllipsis:
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary.opacity(0.75))
                        .frame(minWidth: AppControlMetrics.minimumTouchTarget, minHeight: AppControlMetrics.minimumTouchTarget)
                        .contentShape(Rectangle())
                }
            }
            .accessibilityLabel(style == .heroDismissPill ? String(localized: "不感兴趣") : String(localized: "更多操作与不感兴趣"))
            .accessibilityIdentifier("recommendations.dismiss")
        }
    }

    /// Hero 与列表行复用的长按菜单（加入书架 / 看该作者 / 查看推荐依据）。
    private struct RecommendationBookContextMenu: ViewModifier {
        let entry: RecommendedBook
        let isInBookshelf: Bool
        let onAddToBookshelf: (RecommendedBook) -> Void
        let onSearchAuthor: ((String) -> Void)?
        let onInspectReason: (RecommendedBook) -> Void

        func body(content: Content) -> some View {
            content.contextMenu {
                if !isInBookshelf {
                    Button {
                        onAddToBookshelf(entry)
                    } label: {
                        Label(String(localized: "加入书架"), systemImage: "plus.circle")
                    }
                }
                if let onSearchAuthor, let author = entry.displayAuthor {
                    Button {
                        onSearchAuthor(author)
                    } label: {
                        Label(String(localized: "查看作者「\(author)」的作品"), systemImage: "person.text.rectangle")
                    }
                }
                Button {
                    onInspectReason(entry)
                } label: {
                    Label(String(localized: "查看推荐依据"), systemImage: "sparkles.rectangle.stack")
                }
            }
        }
    }

    /// Hero 大卡：保留封面投影（全页仅 8 张）；Equatable 按展示相等跳过未变卡，
    /// 闭包不参与比较（捕获的 viewModel/回调在页面生命周期内不变）。
    private struct RecommendationHeroCardView: View, Equatable {
        let entry: RecommendedBook
        let accent: Color
        let isInBookshelf: Bool
        let showsMediaBadge: Bool
        let cardHeight: CGFloat
        let onSelect: (RecommendedBook) -> Void
        let onAddToBookshelf: (RecommendedBook) -> Void
        let onDismiss: (RecommendedBook, RecommendationDismissReason) -> Void
        let onSearchAuthor: ((String) -> Void)?
        let onInspectReason: (RecommendedBook) -> Void

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.entry.isDisplayEqual(to: rhs.entry)
                && lhs.accent == rhs.accent
                && lhs.isInBookshelf == rhs.isInBookshelf
                && lhs.showsMediaBadge == rhs.showsMediaBadge
                && lhs.cardHeight == rhs.cardHeight
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 14) {
                    Button {
                        AppHaptics.selection()
                        onSelect(entry)
                    } label: {
                        RecommendationCoverView(
                            sourceID: entry.item.sourceID,
                            urlString: entry.item.cover,
                            width: 116,
                            height: 164,
                            cornerRadius: 13,
                            accent: accent
                        )
                        .shadow(color: .black.opacity(0.24), radius: 10, x: 0, y: 5)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(entry.item.bookName)

                    Button {
                        AppHaptics.selection()
                        onSelect(entry)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .top, spacing: 8) {
                                Text(entry.item.bookName)
                                    .font(.title3.bold())
                                    .lineLimit(2)
                                    .minimumScaleFactor(0.85)
                                    .foregroundStyle(InkPaper.primaryText)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if showsMediaBadge {
                                    RecommendationMediaBadge(kind: entry.mediaKind, accent: accent)
                                        .fixedSize()
                                }
                            }

                            if let meta = entry.authorCategoryMetaLine {
                                Text(meta)
                                    .font(.subheadline)
                                    .foregroundStyle(InkPaper.secondaryText)
                                    .lineLimit(1)
                            }

                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Image(systemName: "sparkles")
                                    .font(.caption2)
                                Text(entry.reason)
                                    .font(.caption)
                                    .lineLimit(2)
                            }
                            .foregroundStyle(accent)

                            if let desc = entry.displayDesc {
                                Text(desc)
                                    .font(.caption)
                                    .foregroundStyle(InkPaper.secondaryText)
                                    .lineLimit(3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 164, alignment: .topLeading)
                        .multilineTextAlignment(.leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 10) {
                    Button {
                        AppHaptics.selection()
                        onSelect(entry)
                    } label: {
                        Label(String(localized: "查看详情"), systemImage: "book")
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 40)
                            .background(Capsule().fill(accent))
                            .foregroundStyle(Color.white)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: AppControlMetrics.minimumTouchTarget)

                    RecommendationBookshelfButton(
                        isInBookshelf: isInBookshelf,
                        accent: accent,
                        style: .prominentLabel,
                        onAdd: { onAddToBookshelf(entry) }
                    )

                    RecommendationActionMenu(
                        entry: entry,
                        style: .heroDismissPill,
                        onDismiss: onDismiss
                    )
                }
            }
            .padding(.top, 4)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .frame(height: cardHeight, alignment: .top)
            .modifier(
                RecommendationBookContextMenu(
                    entry: entry,
                    isInBookshelf: isInBookshelf,
                    onAddToBookshelf: onAddToBookshelf,
                    onSearchAuthor: onSearchAuthor,
                    onInspectReason: onInspectReason
                )
            )
        }
    }

    /// 极简三行列表行：左主点击区（64×90 封面 + 书名 / 作者·题材 / 2 行简介）与右侧独立双图标（`+` / `···`）
    /// 同级并列、绝不嵌套也不叠封面；无障碍大字号下双图标自动落到底部横排。
    private struct RecommendationRowView: View, Equatable {
        let entry: RecommendedBook
        let accent: Color
        let isInBookshelf: Bool
        let showsMediaBadge: Bool
        let showsDivider: Bool
        let isAccessibilitySize: Bool
        let onSelect: (RecommendedBook) -> Void
        let onAddToBookshelf: (RecommendedBook) -> Void
        let onDismiss: (RecommendedBook, RecommendationDismissReason) -> Void
        let onSearchAuthor: ((String) -> Void)?
        let onInspectReason: (RecommendedBook) -> Void

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.entry.isDisplayEqual(to: rhs.entry)
                && lhs.accent == rhs.accent
                && lhs.isInBookshelf == rhs.isInBookshelf
                && lhs.showsMediaBadge == rhs.showsMediaBadge
                && lhs.showsDivider == rhs.showsDivider
                && lhs.isAccessibilitySize == rhs.isAccessibilitySize
        }

        private var mainBookButton: some View {
            Button {
                AppHaptics.selection()
                onSelect(entry)
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    RecommendationCoverView(
                        sourceID: entry.item.sourceID,
                        urlString: entry.item.cover,
                        width: 64,
                        height: 90,
                        cornerRadius: 8,
                        accent: accent
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(entry.item.bookName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(InkPaper.primaryText)
                                .lineLimit(isAccessibilitySize ? 2 : 1)
                            if showsMediaBadge {
                                RecommendationMediaBadge(kind: entry.mediaKind, accent: accent)
                                    .fixedSize()
                            }
                        }

                        if let subtitle = entry.compactRowMetaLine {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(InkPaper.secondaryText)
                                .lineLimit(1)
                        }

                        if let desc = entry.displayDesc {
                            Text(desc)
                                .font(.caption)
                                .foregroundStyle(InkPaper.secondaryText.opacity(0.85))
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Text(String(localized: "暂无简介"))
                                .font(.caption)
                                .foregroundStyle(InkPaper.secondaryText.opacity(0.5))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 90, alignment: .topLeading)
                }
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }

        private var addBookshelfControl: some View {
            RecommendationBookshelfButton(
                isInBookshelf: isInBookshelf,
                accent: accent,
                style: .compactIcon,
                onAdd: { onAddToBookshelf(entry) }
            )
        }

        private var moreActionsControl: some View {
            RecommendationActionMenu(
                entry: entry,
                style: .rowMoreEllipsis,
                onDismiss: onDismiss,
                onSearchAuthor: onSearchAuthor,
                onInspectReason: onInspectReason
            )
        }

        var body: some View {
            VStack(spacing: 0) {
                Group {
                    if isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 6) {
                            mainBookButton
                            HStack(spacing: 8) {
                                Spacer(minLength: 0)
                                addBookshelfControl
                                moreActionsControl
                            }
                        }
                        .padding(.horizontal, 16)
                    } else {
                        HStack(alignment: .center, spacing: 6) {
                            mainBookButton
                            VStack(spacing: 2) {
                                addBookshelfControl
                                moreActionsControl
                            }
                        }
                        .padding(.leading, 16)
                        .padding(.trailing, 8)
                    }
                }
                .padding(.vertical, 10)

                if showsDivider {
                    Divider()
                        .opacity(0.45)
                        .padding(.leading, 92)
                        .padding(.trailing, 16)
                }
            }
            .modifier(
                RecommendationBookContextMenu(
                    entry: entry,
                    isInBookshelf: isInBookshelf,
                    onAddToBookshelf: onAddToBookshelf,
                    onSearchAuthor: onSearchAuthor,
                    onInspectReason: onInspectReason
                )
            )
        }
    }

    // MARK: - 加载骨架 / 空态

    /// 无快照且加载中的骨架占位：与真实 hero/行同尺寸，主题色块
    /// （`Color.skin(.tertiaryFill)`）+ 书架占位共用的 `PlaceholderShimmer`
    /// 一道柔光（单动画，非逐块呼吸）；Reduce Motion 时静止。
    private var loadingSkeleton: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 14) {
                    skeletonBlock(cornerRadius: 13)
                        .frame(width: 116, height: 164)
                    VStack(alignment: .leading, spacing: 10) {
                        skeletonBlock(cornerRadius: 6).frame(height: 22)
                        skeletonBlock(cornerRadius: 6).frame(width: 130, height: 14)
                        skeletonBlock(cornerRadius: 6).frame(height: 14)
                        skeletonBlock(cornerRadius: 6).frame(height: 40)
                    }
                }
                HStack(spacing: 10) {
                    skeletonBlock(cornerRadius: 20).frame(height: 40)
                    skeletonBlock(cornerRadius: 20).frame(width: 96, height: 40)
                    skeletonBlock(cornerRadius: 20).frame(width: 40, height: 40)
                }
            }
            .padding(.top, 4)
            .padding(.horizontal, 16)
            if !viewModel.statusText.isEmpty {
                Text(viewModel.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            ForEach(0..<4, id: \.self) { _ in
                HStack(alignment: .center, spacing: 12) {
                    skeletonBlock(cornerRadius: 8).frame(width: 64, height: 90)
                    VStack(alignment: .leading, spacing: 8) {
                        skeletonBlock(cornerRadius: 6).frame(height: 16)
                        skeletonBlock(cornerRadius: 6).frame(width: 110, height: 12)
                        skeletonBlock(cornerRadius: 6).frame(height: 28)
                    }
                    skeletonBlock(cornerRadius: 15).frame(width: 30, height: 30)
                }
                .padding(.horizontal, 16)
            }
        }
        .modifier(PlaceholderShimmer(isAnimated: !reduceMotion))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(String(localized: "正在加载推荐")))
        .accessibilityIdentifier("recommendations.loadingSkeleton")
        .allowsHitTesting(false)
    }

    private func skeletonBlock(cornerRadius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.skin(.tertiaryFill))
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: viewModel.mediaFilter == .all ? "sparkles" : "line.3.horizontal.decrease.circle")
                .font(.system(size: 34))
                .foregroundStyle(accent)
            Text(emptyTitle)
                .font(.headline)
            Text(emptySubtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            HStack(spacing: 10) {
                if viewModel.channelFilter != .all {
                    Button(String(localized: "查看全部频道")) {
                        viewModel.channelFilter = .all
                    }
                    .buttonStyle(.borderedProminent)
                } else if viewModel.mediaFilter != .all {
                    Button(String(localized: "查看全部推荐")) {
                        viewModel.mediaFilter = .all
                    }
                    .buttonStyle(.borderedProminent)
                }
                if viewModel.mediaFilter == .all && viewModel.channelFilter == .all {
                    Button(String(localized: "重新搜索")) {
                        viewModel.refresh()
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button(String(localized: "重新搜索")) {
                        viewModel.refresh()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var emptyTitle: String {
        if viewModel.channelFilter != .all {
            return String(localized: "「\(viewModel.channelFilter.rawValue)」暂时没有推荐")
        }
        if viewModel.mediaFilter != .all {
            return String(localized: "「\(viewModel.mediaFilter.rawValue)」暂时没有推荐")
        }
        return String(localized: "还没有可推荐的书籍")
    }

    private var emptySubtitle: String {
        if viewModel.channelFilter != .all {
            return String(localized: "可以切换上方其他频道，或查看全部频道推荐。")
        }
        if viewModel.mediaFilter != .all {
            return String(localized: "可以点上方其他类别切换，或查看全部推荐。")
        }
        return String(localized: "请先导入并启用书源，推荐会在全部书源中搜索候选。")
    }
}

/// 封面适配层：只提供推荐页的主题渐变占位与尺寸，加载/解码/缓存全部复用
/// 共享封面管线 `DecodedCoverImageView`（与搜索/发现/详情同路）：
/// 按显示尺寸降采样解码（hero 116×164 与列表 64×90 分档）、内存缓存
/// （DisplayImageDecoder + RecentCoverImages）、磁盘缓存（CoverStore），
/// 并支持书源请求头/图片解码与占位图剔除。封面地址已在候选合并时
/// 经 `RecommendationCoverURL.upscale` 升级，这里不再直加载原图。
private struct RecommendationCoverView: View {
    let sourceID: String
    let urlString: String?
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat
    let accent: Color

    var body: some View {
        DecodedCoverImageView(
            sourceID: sourceID,
            coverURL: urlString,
            width: width,
            height: height,
            cornerRadius: cornerRadius
        ) {
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [accent.opacity(0.38), accent.opacity(0.12)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: "book.closed.fill")
                    .font(.system(size: min(width, height) * 0.28))
                    .foregroundStyle(.white.opacity(0.5))
            }
            .frame(width: width, height: height)
        }
    }
}

/// 推荐页「口味偏好」半屏面板：透明展示本机推导的频道/题材/细分流派/常读作者、
/// 支持一键调节探索比例、点按屏蔽或恢复标签，并安全收纳带二次确认的「清除画像」。
private struct RecommendationTasteSheet: View {
    @ObservedObject var viewModel: RecommendationFeedViewModel
    let accent: Color
    let onToast: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var isClearConfirmPresented = false

    private var topChannels: [String] {
        (viewModel.profile?.channelWeights ?? [:])
            .sorted { $0.value > $1.value }
            .prefix(6)
            .map(\.key)
    }

    private var topGenres: [String] {
        let muted = viewModel.feedbackSnapshot.negativeGenres
        return Array((viewModel.profile?.topGenres ?? []).filter { muted[$0] == nil }.prefix(8))
    }

    private var topSubtags: [String] {
        let muted = viewModel.feedbackSnapshot.negativeSubtags
        return (viewModel.profile?.subtagWeights ?? [:])
            .filter { muted[$0.key] == nil }
            .sorted { $0.value > $1.value }
            .prefix(10)
            .map(\.key)
    }

    private var topAuthors: [String] {
        let muted = viewModel.feedbackSnapshot.negativeAuthors
        return (viewModel.profile?.authorWeights ?? [:])
            .filter { muted[$0.key] == nil && RecommendationKeywordPlanner.isMeaningfulAuthor($0.key) }
            .sorted { $0.value > $1.value }
            .prefix(8)
            .map(\.key)
    }

    private var hasMutedItems: Bool {
        !viewModel.feedbackSnapshot.negativeGenres.isEmpty
            || !viewModel.feedbackSnapshot.negativeSubtags.isEmpty
            || !viewModel.feedbackSnapshot.negativeAuthors.isEmpty
    }

    var body: some View {
        CompatibleNavigationRoot {
            List {
                Section {
                    Toggle(
                        String(localized: "个性化推荐"),
                        isOn: Binding(
                            get: { viewModel.enabled },
                            set: { enabled in
                                AppHaptics.selection()
                                if enabled {
                                    viewModel.enablePersonalization()
                                    onToast(String(localized: "已开启本机个性化推荐"))
                                } else {
                                    viewModel.declinePersonalization()
                                    onToast(String(localized: "已切换为全源热门推荐"))
                                }
                            }
                        )
                    )
                    .accessibilityIdentifier("recommendations.personalizationToggle")
                } footer: {
                    Text("仅在本机根据阅读、听书与漫画记录生成偏好，不上传任何书目或正文。")
                }

                Section {
                    Picker(String(localized: "探索比例"), selection: $viewModel.explorationPreset) {
                        ForEach(RecommendationExplorationPreset.allCases) { preset in
                            Text(preset.rawValue).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("recommendations.explorationPreset")

                    Text(viewModel.explorationPreset.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("推荐风格")
                }

                if viewModel.enabled {
                    Section {
                        if topChannels.isEmpty && topGenres.isEmpty && topSubtags.isEmpty && topAuthors.isEmpty {
                            Text("阅读几本书后，这里会展示你的频道、题材与流派偏好。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            if !topChannels.isEmpty {
                                tasteChipGroup(title: String(localized: "偏好频道"), items: topChannels, symbol: nil, tint: accent, onTap: nil)
                            }
                            if !topGenres.isEmpty {
                                tasteChipGroup(title: String(localized: "常读题材（点按减少推荐）"), items: topGenres, symbol: "minus.circle", tint: accent) { genre in
                                    AppHaptics.selection()
                                    viewModel.muteTaste(genre: genre)
                                    onToast(String(localized: "已减少「\(genre)」推荐"))
                                }
                            }
                            if !topSubtags.isEmpty {
                                tasteChipGroup(title: String(localized: "细分流派（点按减少推荐）"), items: topSubtags, symbol: "minus.circle", tint: accent) { tag in
                                    AppHaptics.selection()
                                    viewModel.muteTaste(subtag: tag)
                                    onToast(String(localized: "已减少「\(tag)」推荐"))
                                }
                            }
                            if !topAuthors.isEmpty {
                                tasteChipGroup(title: String(localized: "常读作者（点按减少推荐）"), items: topAuthors, symbol: "minus.circle", tint: accent) { author in
                                    AppHaptics.selection()
                                    viewModel.muteTaste(author: author)
                                    onToast(String(localized: "已减少作者「\(author)」推荐"))
                                }
                            }
                        }
                    } header: {
                        Text("本机口味画像")
                    }

                    if hasMutedItems {
                        Section {
                            let mutedGenres = viewModel.feedbackSnapshot.negativeGenres.keys.sorted()
                            let mutedSubtags = viewModel.feedbackSnapshot.negativeSubtags.keys.sorted()
                            let mutedAuthors = viewModel.feedbackSnapshot.negativeAuthors.keys.sorted()
                            if !mutedGenres.isEmpty {
                                tasteChipGroup(title: String(localized: "已降权题材（点按恢复）"), items: mutedGenres, symbol: "arrow.uturn.backward.circle", tint: .secondary) { genre in
                                    AppHaptics.selection()
                                    viewModel.unmuteTaste(genre: genre)
                                }
                            }
                            if !mutedSubtags.isEmpty {
                                tasteChipGroup(title: String(localized: "已降权流派（点按恢复）"), items: mutedSubtags, symbol: "arrow.uturn.backward.circle", tint: .secondary) { tag in
                                    AppHaptics.selection()
                                    viewModel.unmuteTaste(subtag: tag)
                                }
                            }
                            if !mutedAuthors.isEmpty {
                                tasteChipGroup(title: String(localized: "已降权作者（点按恢复）"), items: mutedAuthors, symbol: "arrow.uturn.backward.circle", tint: .secondary) { author in
                                    AppHaptics.selection()
                                    viewModel.unmuteTaste(author: author)
                                }
                            }
                        } header: {
                            Text("已减少推荐")
                        }
                    }

                    Section {
                        Button(role: .destructive) {
                            isClearConfirmPresented = true
                        } label: {
                            Label(String(localized: "清除画像与推荐反馈"), systemImage: "trash.slash")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .accessibilityIdentifier("recommendations.clearProfile")
                    } footer: {
                        Text("将关闭个性化并清空本机口味画像、不感兴趣与冷却记录，同时保留书源本身的客观质量评分。")
                    }
                }
            }
            .navigationTitle(String(localized: "口味偏好"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(String(localized: "完成")) {
                        dismiss()
                    }
                }
            }
            .confirmationDialog(
                String(localized: "清除本机推荐画像？"),
                isPresented: $isClearConfirmPresented,
                titleVisibility: .visible
            ) {
                Button(String(localized: "确认清除"), role: .destructive) {
                    viewModel.clearProfile()
                    onToast(String(localized: "已清除本机画像，切换为全源热门推荐"))
                    dismiss()
                }
                Button(String(localized: "取消"), role: .cancel) {}
            } message: {
                Text("清除后会回退到全源热门推荐，不会影响你的书架、阅读记录和书源评分。")
            }
        }
    }

    @ViewBuilder
    private func tasteChipGroup(
        title: String,
        items: [String],
        symbol: String?,
        tint: Color,
        onTap: ((String) -> Void)?
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(items, id: \.self) { label in
                        let chip = HStack(spacing: 4) {
                            Text(label)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if let symbol {
                                Image(systemName: symbol)
                                    .font(.caption2)
                                    .fixedSize()
                            }
                        }
                        .frame(maxWidth: 220, alignment: .leading)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(tint.opacity(0.14)))
                        .foregroundStyle(tint)

                        if let onTap {
                            Button { onTap(label) } label: { chip }
                                .buttonStyle(.plain)
                        } else {
                            chip
                        }
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// 推荐页 Hero 与列表行共用的轻量展示文本格式化（单一来源，避免卡片内重复清洗字符串）。
private extension RecommendedBook {
    var displayAuthor: String? {
        let value = item.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }

    var displayDesc: String? {
        guard let raw = item.desc else { return nil }
        let collapsed = raw
            .replacingOccurrences(of: "\u{3000}", with: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }

    var preferredCategoryLabel: String? {
        let raw = item.category?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !raw.isEmpty { return raw }
        let fallback = genre?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return fallback.isEmpty ? nil : fallback
    }

    private var metaBaseParts: [String] {
        var parts: [String] = []
        if let author = displayAuthor { parts.append(author) }
        if let category = preferredCategoryLabel, !parts.contains(category) {
            parts.append(category)
        }
        return parts
    }

    var authorCategoryMetaLine: String? {
        let parts = metaBaseParts
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 列表行极简副标题：`作者 · 题材`，仅基于 `isDisplayEqual` 覆盖字段附加 2–4 字短标签（确保流式刷新不漏绘）。
    var compactRowMetaLine: String? {
        var parts = metaBaseParts
        if reason.hasPrefix("换个口味") {
            parts.append(String(localized: "换个口味"))
        } else if reason.hasPrefix("书源") {
            parts.append(String(localized: "热榜"))
        } else if reason.contains("作者的作品") {
            parts.append(String(localized: "同作者"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
