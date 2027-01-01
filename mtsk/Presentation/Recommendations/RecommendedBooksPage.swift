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
    @Environment(\.scenePhase) private var scenePhase
    /// 用书籍 id 记住当前轮播项：结果重排后不会因为下标错位而跳动。
    @State private var heroID: String?
    // 自动轮播暂停状态机：任一条件成立即暂停，手动交互后延迟恢复。
    /// GestureState 在手势结束或被系统取消时自动复位，按压暂停不会卡死。
    @GestureState private var isHeroPressed = false
    @State private var isHeroDragging = false
    @State private var isPageVisible = false
    @State private var isVoiceOverRunning = AppAccessibility.isVoiceOverRunning
    @State private var heroInteractionGeneration = 0
    @State private var heroAutoAdvanceDelay: TimeInterval = RecommendedBooksPage.heroAutoAdvanceInterval
    /// 程序滚动（自动轮播 / 点指示点 / 重排定位）期间忽略偏移回调，避免与用户拖动互相打架。
    @State private var programmaticHeroTargetID: String?
    /// 首批内容入场：只有第一批 feed 上屏时淡入上浮，后续流式插入/分页
    /// 放行无动画，避免整表抖动；Reduce Motion 时直接显示。
    @State private var firstContentEntered = false
    @State private var hasEnteredFirstContent = false
    @State private var heroOffsetChangeGeneration = 0
    @State private var isTasteSheetPresented = false
    @State private var inspectedReasonBook: RecommendedBook?
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?

    /// 轮播条目数：候选充足时展示 8 本，不足时有多少显示多少，不凑数不重复。
    static let heroItemCount = 8
    private static let heroAutoAdvanceInterval: TimeInterval = 6.5
    private static let heroResumeDelayAfterInteraction: TimeInterval = 10
    private var accent: Color { DiscoverAppearanceKind.active.accent }
    private var heroItems: [RecommendedBook] { Array(viewModel.feed.prefix(Self.heroItemCount)) }
    private var currentHero: RecommendedBook? {
        if let heroID, let matched = heroItems.first(where: { $0.id == heroID }) { return matched }
        return heroItems.first
    }
    private var currentHeroIndex: Int {
        guard let currentHero else { return 0 }
        return heroItems.firstIndex(where: { $0.id == currentHero.id }) ?? 0
    }

    /// 暂停条件集：拖动中 ∨ 按压中 ∨ 页面不可见 ∨ Reduce Motion ∨ VoiceOver。
    private var isHeroAutoAdvancePaused: Bool {
        reduceMotion
            || isVoiceOverRunning
            || scenePhase != .active
            || !isPageVisible
            || isHeroPressed
            || isHeroDragging
            || heroItems.count < 2
    }

    /// 任一暂停条件、当前页、候选集或交互代次变化都重启计时任务，天然实现重置计时。
    private var heroAutoAdvanceTaskID: String {
        [
            heroID ?? "",
            heroItems.map(\.id).joined(separator: ","),
            isHeroAutoAdvancePaused ? "paused" : "running",
            String(heroInteractionGeneration),
            String(heroAutoAdvanceDelay)
        ].joined(separator: "|")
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
            VStack(alignment: .leading, spacing: 0) {
                heroSection
                    .reservesHomeSwipe()
                if !viewModel.activeKeywords.isEmpty {
                    keywordRow.padding(.horizontal, 16).padding(.top, 10)
                }
                if let error = viewModel.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                }
                // 分页：首屏一页（20 本），滚到底哨兵放行下一页；hero 8 本
                // 取自完整 feed、不受分页影响。行 Equatable + 稳定 id，
                // 流式重排只重绘真正变化的行。
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(viewModel.visibleFeed) { entry in
                        RecommendationRowView(
                            entry: entry,
                            accent: accent,
                            isInBookshelf: viewModel.isInBookshelf(entry.item),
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
                .padding(.top, 6)
            }
            .opacity(firstContentEntered ? 1 : 0)
            .offset(y: firstContentEntered || reduceMotion ? 0 : 8)
        }
    }

    private var keywordRow: some View {
        HStack(spacing: 6) {
            ForEach(Array(viewModel.activeKeywords.prefix(3).enumerated()), id: \.offset) { _, keyword in
                Text("「\(keyword)」")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    /// 分页哨兵：滚入视口自动放行下一页，按钮同时给 VoiceOver/手动触发；
    /// id 随可见条数变化，大屏一页填不满时仍在视口内会继续放行至填满或到底。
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
        .id(viewModel.visibleFeed.count)
        .onAppear { viewModel.loadMoreFeed() }
    }

    // MARK: - 轮播（原生横向分页滚动 + 按 id 定位，重排不会错位）

    private var heroSection: some View {
        ScrollViewReader { scrollProxy in
            VStack(spacing: 0) {
                GeometryReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 0) {
                            ForEach(Array(heroItems.enumerated()), id: \.element.id) { index, entry in
                                RecommendationHeroCardView(
                                    entry: entry,
                                    accent: accent,
                                    isInBookshelf: viewModel.isInBookshelf(entry.item),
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
                                .padding(.horizontal, 16)
                                .frame(width: max(1, proxy.size.width), height: 244, alignment: .top)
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
                    .task(id: heroAutoAdvanceTaskID) {
                        await runHeroAutoAdvance(scrollProxy)
                    }
                    .task(id: isPageVisible && scenePhase == .active && !heroItems.isEmpty
                        ? "hero-\(currentHeroIndex)-\(heroItems[min(currentHeroIndex, heroItems.count - 1)].id)"
                        : "") {
                        guard isPageVisible, scenePhase == .active, !heroItems.isEmpty else { return }
                        let current = heroItems[min(currentHeroIndex, heroItems.count - 1)]
                        try? await Task.sleep(nanoseconds: 800_000_000)
                        guard !Task.isCancelled, isPageVisible, scenePhase == .active else { return }
                        viewModel.recordExposure(current)
                    }
                    .onChangeCompat(of: heroItems.map(\.id)) { _ in
                        syncHeroScrollPosition(scrollProxy)
                    }
                    .onChangeCompat(of: proxy.size.width) { _ in
                        syncHeroScrollPosition(scrollProxy)
                    }
                }
                .frame(height: 244)
                .padding(.top, 12)
                heroDots(scrollProxy)
            }
        }
    }

    /// 按压检测：手指按住 hero（看简介）期间暂停自动轮播；与滚动、按钮同时识别，不拦截滑动。
    private var heroPressGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isHeroPressed) { _, state, _ in
                state = true
            }
            .onEnded { value in
                // 纵向滚动页面不算 hero 交互；横向滑动、点按、按住阅读都重置计时。
                let translation = value.translation
                if abs(translation.width) >= abs(translation.height)
                    || hypot(translation.width, translation.height) < 10 {
                    markHeroInteraction()
                }
            }
    }

    private func heroDots(_ scrollProxy: ScrollViewProxy) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(heroItems.enumerated()), id: \.element.id) { index, entry in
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
                .accessibilityLabel(Text(String(localized: "第 \(index + 1) 本，共 \(heroItems.count) 本")))
                .accessibilityAddTraits(index == currentHeroIndex ? [.isButton, .isSelected] : [.isButton])
            }
        }
        .frame(maxWidth: .infinity)
        .animation(AppMotion.standard, value: currentHeroIndex)
    }

    /// 偏移回调：同步当前页指示点，并近似检测用户拖动。
    private func handleHeroOffsets(_ offsets: [Int: CGFloat]) {
        guard let nearest = offsets.min(by: { abs($0.value) < abs($1.value) }),
              heroItems.indices.contains(nearest.key) else { return }
        if let targetID = programmaticHeroTargetID {
            // 程序滚动中不回写当前页；到达目标页后解除标记。
            if heroItems[nearest.key].id == targetID, abs(nearest.value) < 1 {
                programmaticHeroTargetID = nil
            }
            return
        }
        // 只有页间错位（用户滚动中）才回写当前页；静止对齐时的偏移变化多为
        // 候选重排，交给 syncHeroScrollPosition 按 id 对齐，避免当前页被抢改。
        guard abs(nearest.value) > 2 else {
            if isHeroDragging { isHeroDragging = false }
            return
        }
        let nearestID = heroItems[nearest.key].id
        if heroID != nearestID { heroID = nearestID }
        if !isHeroDragging {
            isHeroDragging = true
            markHeroInteraction()
        }
        // 低版本自由滑动可能停在页间：偏移静止 0.4 秒即视为拖动结束，避免永久暂停。
        heroOffsetChangeGeneration += 1
        let generation = heroOffsetChangeGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            if heroOffsetChangeGeneration == generation { isHeroDragging = false }
        }
    }

    private func markHeroInteraction() {
        heroAutoAdvanceDelay = Self.heroResumeDelayAfterInteraction
        heroInteractionGeneration += 1
    }

    /// 程序滚动到指定页；滚动期间偏移回调只认到达，不与用户手势互相打架。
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
        // 兜底解除标记：目标页已对齐时偏移回调会先解除，这里防动画被打断后标记残留。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if programmaticHeroTargetID == id { programmaticHeroTargetID = nil }
        }
    }

    /// 候选重排 / 换一批 / 宽度变化后，按 id 把滚动位置对齐回当前页，不跳乱。
    private func syncHeroScrollPosition(_ scrollProxy: ScrollViewProxy) {
        guard !isHeroDragging, !isHeroPressed, let first = heroItems.first else { return }
        // 程序滚动中且当前页仍在候选内时不打断动画；当前页已被换掉则立即对齐新第一本。
        if programmaticHeroTargetID != nil, heroItems.contains(where: { $0.id == heroID }) { return }
        let targetID = heroItems.contains(where: { $0.id == heroID }) ? heroID : first.id
        guard let targetID else { return }
        if heroID != targetID { heroID = targetID }
        programmaticHeroTargetID = targetID
        scrollProxy.scrollTo(targetID, anchor: .leading)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if programmaticHeroTargetID == targetID { programmaticHeroTargetID = nil }
        }
    }

    /// 自动轮播计时：暂停时直接返回；否则睡满间隔后切下一页。
    /// 任务 id 随暂停条件 / 当前页 / 交互代次变化而重启，旧任务自动取消。
    private func runHeroAutoAdvance(_ scrollProxy: ScrollViewProxy) async {
        guard !isHeroAutoAdvancePaused else { return }
        do {
            try await Task.sleep(nanoseconds: UInt64(heroAutoAdvanceDelay * 1_000_000_000))
        } catch {
            return
        }
        guard !Task.isCancelled, !isHeroAutoAdvancePaused, heroItems.count > 1 else { return }
        let next = heroItems[(currentHeroIndex + 1) % heroItems.count]
        heroAutoAdvanceDelay = Self.heroAutoAdvanceInterval
        scrollHero(to: next.id, with: scrollProxy, animated: true)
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

    /// Hero 与列表行复用的快捷入架按钮（Hero 底栏用等高胶囊按钮，列表行用紧凑胶囊）。
    private struct RecommendationBookshelfButton: View {
        let isInBookshelf: Bool
        let accent: Color
        let iconOnly: Bool
        var prominent: Bool = false
        let onAdd: () -> Void

        var body: some View {
            Button(action: onAdd) {
                if iconOnly {
                    Image(systemName: isInBookshelf ? "checkmark" : "plus")
                        .font(.footnote.weight(.semibold))
                        .frame(width: prominent ? 40 : 34, height: prominent ? 40 : 34)
                        .background(
                            Circle().fill(isInBookshelf ? Color.secondary.opacity(0.14) : accent.opacity(0.16))
                        )
                        .foregroundStyle(isInBookshelf ? Color.secondary : accent)
                        .frame(minWidth: prominent ? 44 : 34, minHeight: prominent ? 44 : 34)
                        .contentShape(Rectangle())
                } else {
                    Label(
                        isInBookshelf ? String(localized: "已在书架") : String(localized: "加入书架"),
                        systemImage: isInBookshelf ? "checkmark" : "plus"
                    )
                    .font(prominent ? .footnote.weight(.semibold) : .caption.weight(.medium))
                    .lineLimit(1)
                    .padding(.horizontal, prominent ? 14 : 10)
                    .padding(.vertical, prominent ? 10 : 5)
                    .frame(minHeight: prominent ? 40 : nil)
                    .background(
                        Capsule().fill(isInBookshelf ? Color.secondary.opacity(0.14) : accent.opacity(0.16))
                    )
                    .foregroundStyle(isInBookshelf ? Color.secondary : accent)
                    .fixedSize(horizontal: prominent, vertical: false)
                    .frame(minHeight: prominent ? 44 : nil)
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .disabled(isInBookshelf)
            .accessibilityLabel(isInBookshelf ? String(localized: "已在书架") : String(localized: "加入书架"))
            .accessibilityIdentifier("recommendations.addBookshelf")
        }
    }

    /// Hero 与列表行复用的 4 项精细负反馈菜单（避免「已读过」误伤喜欢的作者与题材）。
    private struct RecommendationDismissMenu: View {
        let entry: RecommendedBook
        let compactLabel: Bool
        var pillStyle: Bool = false
        let onDismiss: (RecommendedBook, RecommendationDismissReason) -> Void

        private var genreOrSubtagLabel: String? {
            entry.scoreBreakdown?.matchedSubtag ?? entry.scoreBreakdown?.subtags.first ?? entry.genre
        }

        private var trimmedAuthor: String? {
            let value = entry.item.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : value
        }

        var body: some View {
            Menu {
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
                if let author = trimmedAuthor {
                    Button {
                        onDismiss(entry, .lessLikeAuthor)
                    } label: {
                        Label(String(localized: "少推作者「\(author)」"), systemImage: "person.slash")
                    }
                }
            } label: {
                if compactLabel {
                    Image(systemName: pillStyle ? "xmark" : "xmark.circle")
                        .font(pillStyle ? .footnote.weight(.semibold) : .subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: pillStyle ? 40 : 32, height: pillStyle ? 40 : 32)
                        .background {
                            if pillStyle {
                                Circle().fill(Color.secondary.opacity(0.12))
                            }
                        }
                        .frame(minWidth: pillStyle ? 44 : 32, minHeight: pillStyle ? 44 : 32)
                        .contentShape(Rectangle())
                } else {
                    Label(String(localized: "不感兴趣"), systemImage: "xmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                }
            }
            .accessibilityLabel(String(localized: "不感兴趣"))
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
                if let onSearchAuthor,
                   let author = entry.item.author?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !author.isEmpty {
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
        let onSelect: (RecommendedBook) -> Void
        let onAddToBookshelf: (RecommendedBook) -> Void
        let onDismiss: (RecommendedBook, RecommendationDismissReason) -> Void
        let onSearchAuthor: ((String) -> Void)?
        let onInspectReason: (RecommendedBook) -> Void

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.entry.isDisplayEqual(to: rhs.entry)
                && lhs.accent == rhs.accent
                && lhs.isInBookshelf == rhs.isInBookshelf
        }

        private var trimmedAuthor: String? {
            let value = entry.item.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : value
        }

        private var heroCategoryLabel: String? {
            let raw = entry.item.category?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !raw.isEmpty { return raw }
            let fallback = entry.genre?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return fallback.isEmpty ? nil : fallback
        }

        private var trimmedDesc: String? {
            let value = entry.item.desc?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : value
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
                            width: 120,
                            height: 172,
                            cornerRadius: 14,
                            accent: accent
                        )
                        .shadow(color: .black.opacity(0.28), radius: 12, x: 0, y: 6)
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
                                RecommendationMediaBadge(kind: entry.mediaKind, accent: accent)
                                    .fixedSize()
                            }

                            if trimmedAuthor != nil || heroCategoryLabel != nil {
                                HStack(spacing: 6) {
                                    if let author = trimmedAuthor {
                                        Text(author)
                                            .font(.subheadline)
                                            .foregroundStyle(InkPaper.secondaryText)
                                            .lineLimit(1)
                                    }
                                    if let category = heroCategoryLabel {
                                        Text(category)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(InkPaper.secondaryText)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                                            .lineLimit(1)
                                            .fixedSize()
                                    }
                                }
                            }

                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Image(systemName: "sparkles")
                                    .font(.caption2)
                                Text(entry.reason)
                                    .font(.caption)
                                    .lineLimit(2)
                            }
                            .foregroundStyle(accent)

                            if let desc = trimmedDesc {
                                Text(desc)
                                    .font(.caption)
                                    .foregroundStyle(InkPaper.secondaryText)
                                    .lineLimit(3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 172, alignment: .topLeading)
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
                    .frame(minHeight: 44)

                    RecommendationBookshelfButton(
                        isInBookshelf: isInBookshelf,
                        accent: accent,
                        iconOnly: false,
                        prominent: true,
                        onAdd: { onAddToBookshelf(entry) }
                    )

                    RecommendationDismissMenu(
                        entry: entry,
                        compactLabel: true,
                        pillStyle: true,
                        onDismiss: onDismiss
                    )
                }
            }
            .padding(.top, 4)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .frame(height: 238, alignment: .top)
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

    /// 列表行：无逐行阴影/材质（封面走共享管线且不带投影，角标为扁平色块），
    /// Equatable 按展示相等跳过未变行；闭包不参与比较（同 hero 说明）。
    private struct RecommendationRowView: View, Equatable {
        let entry: RecommendedBook
        let accent: Color
        let isInBookshelf: Bool
        let onSelect: (RecommendedBook) -> Void
        let onAddToBookshelf: (RecommendedBook) -> Void
        let onDismiss: (RecommendedBook, RecommendationDismissReason) -> Void
        let onSearchAuthor: ((String) -> Void)?
        let onInspectReason: (RecommendedBook) -> Void

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.entry.isDisplayEqual(to: rhs.entry)
                && lhs.accent == rhs.accent
                && lhs.isInBookshelf == rhs.isInBookshelf
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    AppHaptics.selection()
                    onSelect(entry)
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        RecommendationCoverView(
                            sourceID: entry.item.sourceID,
                            urlString: entry.item.cover,
                            width: 56,
                            height: 78,
                            cornerRadius: 8,
                            accent: accent
                        )
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(entry.item.bookName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                RecommendationMediaBadge(kind: entry.mediaKind, accent: accent)
                            }
                            if let author = entry.item.author, !author.isEmpty {
                                Text(author)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Label(entry.reason, systemImage: "sparkles")
                                .font(.caption)
                                .foregroundStyle(accent)
                                .lineLimit(1)
                            if let desc = entry.item.desc, !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(desc)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            Text(entry.item.sourceName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .multilineTextAlignment(.leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                HStack(spacing: 12) {
                    Spacer(minLength: 0)
                    RecommendationBookshelfButton(
                        isInBookshelf: isInBookshelf,
                        accent: accent,
                        iconOnly: false,
                        onAdd: { onAddToBookshelf(entry) }
                    )
                    RecommendationDismissMenu(
                        entry: entry,
                        compactLabel: false,
                        onDismiss: onDismiss
                    )
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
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
                    skeletonBlock(cornerRadius: 14)
                        .frame(width: 120, height: 172)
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
                HStack(alignment: .top, spacing: 12) {
                    skeletonBlock(cornerRadius: 8).frame(width: 56, height: 78)
                    VStack(alignment: .leading, spacing: 8) {
                        skeletonBlock(cornerRadius: 6).frame(height: 16)
                        skeletonBlock(cornerRadius: 6).frame(width: 100, height: 12)
                        skeletonBlock(cornerRadius: 6).frame(width: 160, height: 12)
                    }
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
        if viewModel.mediaFilter != .all {
            return String(localized: "可以点上方其他类别切换，或查看全部推荐。")
        }
        return String(localized: "请先导入并启用书源，推荐会在全部书源中搜索候选。")
    }
}

/// 封面适配层：只提供推荐页的主题渐变占位与尺寸，加载/解码/缓存全部复用
/// 共享封面管线 `DecodedCoverImageView`（与搜索/发现/详情同路）：
/// 按显示尺寸降采样解码（hero 132×188 与列表 56×78 分档）、内存缓存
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
            .filter { muted[$0.key] == nil }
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
                            if let symbol {
                                Image(systemName: symbol)
                                    .font(.caption2)
                            }
                        }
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
