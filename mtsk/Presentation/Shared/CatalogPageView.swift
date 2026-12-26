import SwiftUI

enum CatalogPresentationContext: Equatable, Sendable {
    case standard
    case readerFullscreen
}

enum CatalogAnnotationOrder {
    /// Reader fullscreen display copy: earliest `createdAt` first, stable `id` tie-breaker.
    /// Does not mutate SQL, global annotations arrays, or full-book export ordering.
    static func readerDisplayEntries(_ entries: [BookAnnotationEntry]) -> [BookAnnotationEntry] {
        entries.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id < rhs.id
        }
    }
}

struct CatalogPageView: View {
    let chapters: [ChapterItem]
    let currentChapterID: String?
    let cachedChapterIDs: Set<String>
    let bookmarks: [BookmarkEntry]
    let showsBookmarks: Bool
    let isLoading: Bool
    let errorMessage: String?
    @Binding var isReversed: Bool
    @Binding var selectedSegment: Int
    @Binding var searchText: String
    let onClose: () -> Void
    let onSelectChapter: (ChapterItem) -> Void
    let onSelectBookmark: (BookmarkEntry) -> Void
    var bookmarkPageIndex: (BookmarkEntry) -> Int? = { $0.pageIndex }
    let onRefresh: (() -> Void)?
    let onSwitchSource: (() -> Void)?
    var catalogSnapshot: ChapterCatalogSnapshot? = nil
    /// 强调色：主界面入口用 `XiangseStyle.accent`，阅读器内的目录沿用阅读器红。
    var accent: Color = ReadingChromeStyle.accent
    var conversionMode: Int = 0
    var annotations: [BookAnnotationEntry] = []
    var showsAnnotations: Bool = false
    var onSelectAnnotation: ((BookAnnotationEntry) -> Void)? = nil
    var onDeleteAnnotation: ((BookAnnotationEntry) -> Void)? = nil
    var onDeleteBookmark: ((BookmarkEntry) -> Void)? = nil
    /// 划线导出 PR3：非空时在「笔记」分段顶部显示导出按钮；为 nil 时不显示（两种阅读器都已接入，
    /// 不存在"没有导出能力"的场景，这里仍留 nil 默认值方便未来别处复用这个组件时按需开启）。
    var onExportAnnotations: (() -> Void)? = nil
    /// Explicit reader fullscreen presentation context. Defaults to `.standard` so all non-reader
    /// callers remain unchanged without guessing from theme name, book title, or `presentationMode`.
    var presentationContext: CatalogPresentationContext = .standard
    /// True while the outer reader transition container is interactively dragging to dismiss,
    /// pausing Row 2 scroll-collapse without losing its state on cancel.
    var isInteractiveDismissing: Bool = false
    /// Optional close button SF Symbol matching the resolved reader exit direction; defaults to `"xmark"`.
    var closeButtonSystemImage: String? = nil
    /// TXT-only "重新识别目录" callback surfaced directly on reader Row 2.
    var onEditChapters: (() -> Void)? = nil
    /// Per-entry annotation edit callback (reader fullscreen B2.5).
    var onEditAnnotation: ((BookAnnotationEntry) -> Void)? = nil
    /// Per-entry annotation single export callback (reader fullscreen B2.6).
    var onExportAnnotation: ((BookAnnotationEntry) -> Void)? = nil

    private static let quickBarHeight = AppControlMetrics.minimumTouchTarget

    private var isReaderFullscreen: Bool {
        presentationContext == .readerFullscreen
    }

    private var showsCatalogList: Bool {
        selectedSegment == 0 || (selectedSegment == 1 && !showsBookmarks) || (selectedSegment == 2 && !showsAnnotations)
    }

    private var isSearchKeywordActive: Bool {
        !debouncedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @State private var debouncedSearchText = ""
    @State private var searchDebounceTask: Task<Void, Never>?
    @State private var edgeTargetIsTop = false
    /// 新版：「搜本书」展开搜索框。
    @State private var searchExpanded = false
    /// 阅读器全屏双行布局：第二行是否处于滚动收起态。
    @State private var isQuickBarCollapsed = false
    /// 阅读器全屏目录：列表是否超过一屏（不足一屏时禁用首尾跳转）。
    @State private var canScrollChapters = true
    /// 阅读器全屏书签：独立展示顺序（默认维持传入顺序，不持久化）。
    @State private var isBookmarksReversed = false
    /// 用户手动切换过的展开卷集合（仅在当前目录代次生效；未手动切换时默认仅展开在读卷或第一卷）。
    @State private var hasCustomExpandedState = false
    @State private var customExpandedVolumeIDs: Set<String> = []
    @State private var expandedStateGeneration: UUID?
    /// 定位在读时，当前搜索结果隐藏了在读章节的确认弹窗。
    @State private var showingLocateClearSearchAlert = false
    /// 笔记「查看」只读弹窗的目标条目。
    @State private var viewingAnnotation: BookAnnotationEntry?
    /// 用户在只读弹窗明确点击「定位原文」后，待 sheet 收起再派发一次原定位。
    @State private var pendingLocateAnnotationID: String?
    /// 第一行手势区及排除按钮的全局坐标（供 C3 手势仲裁使用）。
    @State private var readerHeaderFrames: [ReaderHeaderFrameKind: CGRect] = [:]
    /// 目录页出现的时刻，等到章节真正出现时记 `catalog.ready` 后清空（只记一次）。
    @State private var perfAppearedAt: TimeInterval?
    #if DEBUG
    @State private var debugCurrentRowFrame: CGRect?
    #endif
    @StateObject private var displayProjection = CatalogDisplayProjection()
    @StateObject private var scrollController = CatalogScrollController()
    @StateObject private var transitionGuard = CatalogTransitionGuard()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var readingColor: Color { accent }

    var body: some View {
        let volumeStructure = displayProjection.volumeStructure(snapshot: catalogSnapshot, chapters: chapters)
        let numbering = displayProjection.continuousNumbering(snapshot: catalogSnapshot, chapters: chapters)
        let structureGeneration = displayProjection.structureGeneration(snapshot: catalogSnapshot, chapters: chapters)
        let resolvedCurrentID = CatalogChapterIdentity.resolveCurrentChapterID(
            currentChapterID: currentChapterID,
            snapshot: catalogSnapshot,
            chapters: chapters
        )
        let effectiveExpandedVolumeIDs = resolvedExpandedVolumeIDs(
            structure: volumeStructure,
            generation: structureGeneration,
            resolvedCurrentID: resolvedCurrentID
        )
        let sections = displayProjection.sections(
            snapshot: catalogSnapshot,
            chapters: chapters,
            keyword: debouncedSearchText,
            reversed: isReversed,
            conversionMode: conversionMode,
            expandedVolumeIDs: effectiveExpandedVolumeIDs,
            currentChapterID: resolvedCurrentID
        )
        let currentIndex = resolvedCurrentChapterIndex(for: resolvedCurrentID)
        let unifiedContent = unifiedPageContent(
            sections: sections,
            volumeStructure: volumeStructure,
            structureGeneration: structureGeneration,
            effectiveExpandedVolumeIDs: effectiveExpandedVolumeIDs,
            currentIndex: currentIndex,
            resolvedCurrentID: resolvedCurrentID,
            numbering: numbering
        )
        .appReadableWidth()
        .allowsHitTesting(!transitionGuard.isExiting)
        Group {
            if isReaderFullscreen {
                unifiedContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(pageBackground.ignoresSafeArea())
                    .onPreferenceChange(ReaderHeaderFramePreferenceKey.self) { frames in
                        if readerHeaderFrames != frames {
                            readerHeaderFrames = frames
                        }
                    }
                    .preference(key: ReaderCatalogHeaderGestureZoneKey.self, value: readerHeaderGestureZone)
            } else {
                unifiedContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(pageBackground.ignoresSafeArea())
            }
        }
        .alert("在读章节不在当前搜索结果中", isPresented: $showingLocateClearSearchAlert) {
            Button("清除搜索并定位") {
                clearSearchAndLocateCurrent(
                    structure: volumeStructure,
                    generation: structureGeneration,
                    resolvedCurrentID: resolvedCurrentID,
                    currentExpanded: effectiveExpandedVolumeIDs
                )
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清除当前搜索词即可定位到正在阅读的章节。")
        }
        .sheet(item: $viewingAnnotation, onDismiss: handleAnnotationSheetDismissed) { entry in
            CatalogAnnotationDetailSheet(
                entry: resolvedAnnotation(id: entry.id) ?? entry,
                accent: readingColor,
                onLocateOriginal: onSelectAnnotation == nil ? nil : {
                    pendingLocateAnnotationID = entry.id
                    viewingAnnotation = nil
                },
                onClose: {
                    viewingAnnotation = nil
                }
            )
        }
        #if DEBUG
        .preference(key: CatalogCurrentRowFrameKey.self, value: debugCurrentRowFrame)
        #endif
        .onAppear {
            let perfAppear = ProcessInfo.processInfo.systemUptime
            let perfCount = chapters.count
            perfAppearedAt = perfAppear
            PerfTrace.mark("catalog.open", "chapters=\(perfCount)")
            // 下一轮主线程循环时首帧大致已提交：大目录在这之间做的是整表布局。
            // 目录还在加载时这一帧是「加载中」，真正可用以 catalog.ready 为准。
            DispatchQueue.main.async {
                PerfTrace.mark("catalog.firstFrame", "ms=\(PerfTrace.elapsedMs(since: perfAppear)) chapters=\(perfCount)")
                if perfCount > 0 { markCatalogReadyIfNeeded(chapters: perfCount) }
            }
            if (!showsBookmarks && !showsAnnotations) || !showsCatalogList && selectedSegment != 1 && selectedSegment != 2 {
                selectedSegment = 0
            } else if selectedSegment == 1 && !showsBookmarks {
                selectedSegment = 0
            } else if selectedSegment == 2 && !showsAnnotations {
                selectedSegment = 0
            }
            debouncedSearchText = searchText
            searchExpanded = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            isQuickBarCollapsed = false
        }
        .background {
            if !isReaderFullscreen {
                CatalogTransitionObserver(guardState: transitionGuard)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onDisappear {
            searchDebounceTask?.cancel()
            searchDebounceTask = nil
            perfAppearedAt = nil
        }
        .onChangeCompat(of: chapters.count) { count in
            // 目录异步加载完成：从目录页出现到章节真正显示出来。
            guard count > 0 else { return }
            DispatchQueue.main.async { markCatalogReadyIfNeeded(chapters: count) }
        }
        .onChangeCompat(of: searchText) { value in
            searchDebounceTask?.cancel()
            searchDebounceTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled else { return }
                debouncedSearchText = value
            }
        }
    }

    // MARK: - Unified Two-Row Layout

    @ViewBuilder
    private func unifiedPageContent(
        sections: [CatalogDisplaySection],
        volumeStructure: CatalogVolumeStructure,
        structureGeneration: UUID,
        effectiveExpandedVolumeIDs: Set<String>,
        currentIndex: Int?,
        resolvedCurrentID: String?,
        numbering: CatalogContinuousNumbering
    ) -> some View {
        let appearance = CatalogAppearanceKind.active
        let hasChapters = !sections.isEmpty
        VStack(spacing: 0) {
            header(appearance: appearance)
            if showsCatalogList && searchExpanded {
                searchField
            }
            Group {
                if selectedSegment == 1, showsBookmarks {
                    bookmarkContent
                } else if selectedSegment == 2, showsAnnotations {
                    annotationContent
                } else {
                    chapterViewport(
                        sections: sections,
                        volumeStructure: volumeStructure,
                        structureGeneration: structureGeneration,
                        effectiveExpandedVolumeIDs: effectiveExpandedVolumeIDs,
                        hasChapters: hasChapters,
                        currentIndex: currentIndex,
                        resolvedCurrentID: resolvedCurrentID,
                        numbering: numbering,
                        appearance: appearance
                    )
                }
            }
            .ignoresSafeArea(edges: .bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func header(appearance: CatalogAppearanceKind) -> some View {
        let iconTint: Color = appearance == .classic ? Color.primary : InkPaper.ink
        let dividerColor: Color = appearance == .classic ? Color(uiColor: .separator).opacity(0.45) : InkPaper.hairline
        return HStack(spacing: AppSpacing.xSmall) {
            Button(action: onClose) {
                Image(systemName: closeButtonSystemImage ?? "chevron.left")
                    .font(.system(size: 17, weight: appearance == .dengxia ? .regular : .semibold))
                    .foregroundStyle(iconTint)
                    .appControlTarget()
            }
            .buttonStyle(AppPressableButtonStyle())
            .accessibilityLabel(isReaderFullscreen ? "关闭目录，返回正文" : "返回")
            .accessibilityIdentifier("chapter.list.back.button")
            .readerHeaderFrame(.backButton, enabled: isReaderFullscreen)

            Spacer(minLength: 4)

            if segments.count > 1 {
                Picker("目录分类", selection: segmentSelection) {
                    ForEach(segments, id: \.value) { segment in
                        Text(segment.title)
                            .tag(segment.value)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: segments.count >= 3 ? 236 : 168)
                .layoutPriority(1)
                .accessibilityIdentifier("catalog.segment.picker")
                .readerHeaderFrame(.segmentedControl, enabled: isReaderFullscreen)
            } else {
                Text("目录")
                    .appChromeFont(size: 16, weight: .semibold)
                    .foregroundStyle(iconTint)
                    .accessibilityAddTraits(.isHeader)
                    .layoutPriority(1)
            }

            Spacer(minLength: 4)

            Button {
                AppHaptics.selection()
                toggleSearch()
            } label: {
                Image(systemName: searchExpanded ? "xmark" : "magnifyingglass")
                    .font(.system(size: 16, weight: appearance == .dengxia ? .light : .medium))
                    .foregroundStyle(iconTint)
                    .appControlTarget()
            }
            .buttonStyle(AppPressableButtonStyle())
            .accessibilityLabel(searchExpanded ? "关闭搜索" : "搜索章节")
            .accessibilityIdentifier("catalog.search.button")
            .readerHeaderFrame(.searchButton, enabled: isReaderFullscreen)
        }
        .padding(.horizontal, AppSpacing.small)
        .padding(.vertical, 2)
        .frame(minHeight: AppControlMetrics.topBarMinimumHeight)
        .background(headerBackground.ignoresSafeArea(edges: isReaderFullscreen ? .top : []))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(dividerColor)
                .frame(height: 0.5)
        }
        .readerHeaderFrame(.bar, enabled: isReaderFullscreen)
    }

    private var segmentSelection: Binding<Int> {
        Binding(
            get: { selectedSegment },
            set: { newValue in
                guard selectedSegment != newValue else { return }
                selectSegment(newValue)
                if newValue == 0 {
                    expandQuickActionsIfNeeded()
                }
            }
        )
    }

    private var searchField: some View {
        AppSearchBar(
            text: $searchText,
            placeholder: "搜索章节或输入章号",
            style: .compact,
            clearAccessibilityLabel: "清除搜索"
        )
        .padding(.horizontal, AppSpacing.standard)
        .padding(.vertical, AppSpacing.small)
        .background(headerBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(InkPaper.hairline).frame(height: 0.5)
        }
    }

    @ViewBuilder
    private func chapterViewport(
        sections: [CatalogDisplaySection],
        volumeStructure: CatalogVolumeStructure,
        structureGeneration: UUID,
        effectiveExpandedVolumeIDs: Set<String>,
        hasChapters: Bool,
        currentIndex: Int?,
        resolvedCurrentID: String?,
        numbering: CatalogContinuousNumbering,
        appearance: CatalogAppearanceKind
    ) -> some View {
        let shouldShowQuickBar = !chapters.isEmpty || isSearchKeywordActive || onEditChapters != nil || onSwitchSource != nil
        let effectiveCollapsed = isQuickBarCollapsed && !searchExpanded && hasChapters && canScrollChapters
        ZStack(alignment: .top) {
            chapterBody(
                sections: sections,
                volumeStructure: volumeStructure,
                structureGeneration: structureGeneration,
                effectiveExpandedVolumeIDs: effectiveExpandedVolumeIDs,
                currentIndex: currentIndex,
                resolvedCurrentID: resolvedCurrentID,
                numbering: numbering,
                topOverlayInset: shouldShowQuickBar ? Self.quickBarHeight : 0,
                isQuickBarEffectivelyCollapsed: effectiveCollapsed
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if shouldShowQuickBar {
                quickActionBar(
                    sections: sections,
                    volumeStructure: volumeStructure,
                    structureGeneration: structureGeneration,
                    effectiveExpandedVolumeIDs: effectiveExpandedVolumeIDs,
                    hasChapters: hasChapters,
                    resolvedCurrentID: resolvedCurrentID,
                    numbering: numbering,
                    appearance: appearance
                )
                .offset(y: (effectiveCollapsed && !reduceMotion) ? -Self.quickBarHeight : 0)
                .opacity(effectiveCollapsed ? 0 : 1)
                .allowsHitTesting(!effectiveCollapsed)
                .accessibilityHidden(effectiveCollapsed)
                .animation(AppMotion.overlay(reduceMotion: reduceMotion), value: effectiveCollapsed)
            }
        }
        .clipped()
    }

    @ViewBuilder
    private func chapterBody(
        sections: [CatalogDisplaySection],
        volumeStructure: CatalogVolumeStructure,
        structureGeneration: UUID,
        effectiveExpandedVolumeIDs: Set<String>,
        currentIndex: Int?,
        resolvedCurrentID: String?,
        numbering: CatalogContinuousNumbering,
        topOverlayInset: CGFloat,
        isQuickBarEffectivelyCollapsed: Bool
    ) -> some View {
        if isLoading, chapters.isEmpty {
            loadingContent
                .padding(.top, topOverlayInset)
        } else if let errorMessage, !errorMessage.isEmpty, chapters.isEmpty {
            errorContent(errorMessage)
                .padding(.top, topOverlayInset)
        } else if sections.isEmpty {
            emptyContent
                .padding(.top, topOverlayInset)
        } else {
            chapterContent(
                sections: sections,
                hasVolumes: volumeStructure.hasCollapsibleVolumes,
                currentIndex: currentIndex,
                resolvedCurrentID: resolvedCurrentID,
                displayNumbersByOffset: displayProjection.displayNumbersByOffset(
                    snapshot: catalogSnapshot,
                    chapters: chapters,
                    numbering: numbering,
                    structure: volumeStructure
                ),
                topOverlayInset: topOverlayInset,
                isQuickBarEffectivelyCollapsed: isQuickBarEffectivelyCollapsed,
                onToggleVolume: { volumeID in
                    toggleVolume(
                        volumeID,
                        generation: structureGeneration,
                        currentExpanded: effectiveExpandedVolumeIDs
                    )
                }
            )
            .modifier(ReaderCatalogAccessibilityRefreshModifier(onRefresh: (onRefresh != nil && !isLoading) ? onRefresh : nil))
        }
    }

    private func quickActionBar(
        sections: [CatalogDisplaySection],
        volumeStructure: CatalogVolumeStructure,
        structureGeneration: UUID,
        effectiveExpandedVolumeIDs: Set<String>,
        hasChapters: Bool,
        resolvedCurrentID: String?,
        numbering: CatalogContinuousNumbering,
        appearance: CatalogAppearanceKind
    ) -> some View {
        let totalReadableCount = numbering.readableChapterCount
        let matchedReadableCount: Int = {
            guard isSearchKeywordActive else { return totalReadableCount }
            return sections.reduce(0) { $0 + $1.items.count }
        }()
        let statusText: String = {
            if isLoading, chapters.isEmpty {
                return String(localized: "正在加载…")
            }
            if !isLoading, chapters.isEmpty, let errorMessage, !errorMessage.isEmpty {
                return String(localized: "加载失败")
            }
            if isSearchKeywordActive {
                return "匹配 \(matchedReadableCount) / 共 \(totalReadableCount) 章"
            }
            return "共 \(totalReadableCount) 章"
        }()
        let actionForeground: Color = appearance == .classic ? Color.primary : InkPaper.inkSecondary
        let countForeground: Color = appearance == .classic ? secondaryText : InkPaper.inkSecondary
        let dividerColor: Color = appearance == .classic ? Color(uiColor: .separator).opacity(0.45) : InkPaper.hairline
        let reverseDisabled = sections.count < 2 && (sections.first?.items.count ?? 0) < 2
        let locateDisabled = resolvedCurrentID == nil
        let edgeDisabled = !hasChapters || !canScrollChapters

        return HStack(spacing: 2) {
            Text(statusText)
                .appChromeFont(size: 13)
                .monospacedDigit()
                .foregroundStyle(countForeground)
                .lineLimit(2)
                .minimumScaleFactor(0.82)

            Spacer(minLength: 8)

            if let onEditChapters {
                Button {
                    AppHaptics.light()
                    onEditChapters()
                } label: {
                    CatalogReaderQuickActionLabel(
                        systemImage: "doc.text.magnifyingglass",
                        foreground: actionForeground
                    )
                }
                .buttonStyle(AppPressableButtonStyle())
                .accessibilityLabel("重新识别目录")
                .accessibilityIdentifier("local.catalog.edit.panel")
            }

            catalogSwitchSourceButton {
                CatalogReaderQuickActionLabel(
                    systemImage: "arrow.triangle.2.circlepath",
                    title: String(localized: "换源"),
                    foreground: actionForeground
                )
            }

            catalogReverseButton(isDisabled: reverseDisabled) { reversed in
                CatalogReaderQuickActionLabel(
                    systemImage: "arrow.up.arrow.down",
                    title: reversed ? String(localized: "倒序") : String(localized: "正序"),
                    foreground: actionForeground,
                    isDisabled: reverseDisabled
                )
            }

            if isReaderFullscreen || resolvedCurrentID != nil {
                Button {
                    AppHaptics.light()
                    handleLocateCurrentChapter(
                        sections: sections,
                        structure: volumeStructure,
                        generation: structureGeneration,
                        resolvedCurrentID: resolvedCurrentID,
                        currentExpanded: effectiveExpandedVolumeIDs
                    )
                } label: {
                    CatalogReaderQuickActionLabel(
                        systemImage: "scope",
                        foreground: actionForeground,
                        isDisabled: locateDisabled
                    )
                }
                .buttonStyle(AppPressableButtonStyle())
                .disabled(locateDisabled)
                .accessibilityLabel("定位在读章节")
                .accessibilityIdentifier("catalog.locate.current.button")
            }

            catalogScrollEdgeButton(
                isDisabled: edgeDisabled,
                onBeforeAction: { expandQuickActionsIfNeeded() }
            ) { goesToTop in
                CatalogReaderQuickActionLabel(
                    systemImage: goesToTop ? "arrow.up.to.line" : "arrow.down.to.line",
                    foreground: actionForeground,
                    isDisabled: edgeDisabled
                )
            }
        }
        .padding(.leading, AppSpacing.standard)
        .padding(.trailing, AppSpacing.small)
        .frame(height: Self.quickBarHeight)
        .background(headerBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(dividerColor)
                .frame(height: 0.5)
        }
    }

    private func errorContent(_ message: String) -> some View {
        VStack(spacing: AppSpacing.compact) {
            AppPageStateView(
                kind: .error,
                title: message,
                systemImage: "exclamationmark.triangle"
            )
            if let onRefresh {
                Button("重试") {
                    AppHaptics.light()
                    onRefresh()
                }
                .buttonStyle(AppPressableButtonStyle())
                .appFont(size: 15, weight: .medium)
                .foregroundStyle(readingColor)
                .padding(.horizontal, 20)
                .frame(minHeight: AppControlMetrics.minimumTouchTarget)
                .accessibilityIdentifier("catalog.error.retry.button")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(rowBackground)
    }

    private var emptyContent: some View {
        VStack(spacing: AppSpacing.compact) {
            AppPageStateView(
                kind: .empty,
                title: isSearchKeywordActive ? "没有匹配的章节" : "暂无章节",
                systemImage: isSearchKeywordActive ? "magnifyingglass" : "list.bullet"
            )
            if isSearchKeywordActive {
                Button("清除搜索") {
                    AppHaptics.light()
                    closeSearch()
                }
                .buttonStyle(AppPressableButtonStyle())
                .appFont(size: 15, weight: .medium)
                .foregroundStyle(readingColor)
                .padding(.horizontal, 20)
                .frame(minHeight: AppControlMetrics.minimumTouchTarget)
            } else if let onRefresh {
                Button("刷新目录") {
                    AppHaptics.light()
                    onRefresh()
                }
                .buttonStyle(AppPressableButtonStyle())
                .appFont(size: 15, weight: .medium)
                .foregroundStyle(readingColor)
                .padding(.horizontal, 20)
                .frame(minHeight: AppControlMetrics.minimumTouchTarget)
                .disabled(isLoading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(rowBackground)
    }

    private func expandQuickActionsIfNeeded() {
        if isQuickBarCollapsed {
            isQuickBarCollapsed = false
        }
        scrollController.resetQuickBarScrollTracking(forceExpand: true)
    }

    private func resolvedExpandedVolumeIDs(
        structure: CatalogVolumeStructure,
        generation: UUID,
        resolvedCurrentID: String?
    ) -> Set<String> {
        guard structure.hasCollapsibleVolumes else { return [] }
        if hasCustomExpandedState, expandedStateGeneration == generation {
            return customExpandedVolumeIDs
        }
        return structure.defaultExpandedVolumeIDs(currentChapterID: resolvedCurrentID)
    }

    private func toggleVolume(
        _ volumeID: String,
        generation: UUID,
        currentExpanded: Set<String>
    ) {
        var next = currentExpanded
        if next.contains(volumeID) {
            next.remove(volumeID)
        } else {
            next.insert(volumeID)
        }
        customExpandedVolumeIDs = next
        expandedStateGeneration = generation
        hasCustomExpandedState = true
    }

    private func handleLocateCurrentChapter(
        sections: [CatalogDisplaySection],
        structure: CatalogVolumeStructure,
        generation: UUID,
        resolvedCurrentID: String?,
        currentExpanded: Set<String>
    ) {
        guard let resolvedCurrentID else { return }
        expandQuickActionsIfNeeded()
        let containsTarget = sections.contains { section in
            section.items.contains { $0.row.id == resolvedCurrentID }
        }
        if containsTarget {
            if !isSearchKeywordActive,
               let targetVolumeID = structure.volumeID(containingChapterID: resolvedCurrentID),
               !currentExpanded.contains(targetVolumeID) {
                var next = currentExpanded
                next.insert(targetVolumeID)
                customExpandedVolumeIDs = next
                expandedStateGeneration = generation
                hasCustomExpandedState = true
                scrollController.requestCenterCurrentChapterOnNextSync(animated: !reduceMotion)
            } else {
                scrollController.scrollToCurrentChapter(animated: !reduceMotion)
            }
        } else if isSearchKeywordActive {
            showingLocateClearSearchAlert = true
        }
    }

    private func clearSearchAndLocateCurrent(
        structure: CatalogVolumeStructure,
        generation: UUID,
        resolvedCurrentID: String?,
        currentExpanded: Set<String>
    ) {
        closeSearch()
        expandQuickActionsIfNeeded()
        if let targetVolumeID = structure.volumeID(containingChapterID: resolvedCurrentID),
           !currentExpanded.contains(targetVolumeID) {
            var next = currentExpanded
            next.insert(targetVolumeID)
            customExpandedVolumeIDs = next
            expandedStateGeneration = generation
            hasCustomExpandedState = true
        }
        scrollController.requestCenterCurrentChapterOnNextSync(animated: !reduceMotion)
    }

    private var readerHeaderGestureZone: ReaderCatalogHeaderGestureZone {
        let rawBar = readerHeaderFrames[.bar] ?? .zero
        let barFrame: CGRect = rawBar.isEmpty
            ? .zero
            : CGRect(
                x: rawBar.minX,
                y: min(0, rawBar.minY),
                width: rawBar.width,
                height: rawBar.maxY - min(0, rawBar.minY)
            )
        var excluded: [CGRect] = []
        if let back = readerHeaderFrames[.backButton], !back.isEmpty {
            excluded.append(back)
        }
        if let search = readerHeaderFrames[.searchButton], !search.isEmpty {
            excluded.append(search)
        }
        if let control = readerHeaderFrames[.segmentedControl], !control.isEmpty {
            excluded.append(control)
        }
        return ReaderCatalogHeaderGestureZone(
            frame: barFrame,
            excludedFrames: excluded,
            allowsBodySwipeDismiss: showsCatalogList,
            hasPresentedModal: viewingAnnotation != nil || showingLocateClearSearchAlert
        )
    }

    // MARK: - Header

    private var segments: [(value: Int, title: String)] {
        [(0, String(localized: "目录"))]
            + (showsBookmarks ? [(1, String(localized: "书签"))] : [])
            + (showsAnnotations ? [(2, String(localized: "笔记"))] : [])
    }

    private func selectSegment(_ index: Int) {
        closeSearch()
        selectedSegment = index
    }

    private func toggleSearch() {
        withAnimation(AppMotion.panel(reduceMotion: reduceMotion)) {
            if searchExpanded { closeSearch() }
            else {
                selectedSegment = 0
                searchExpanded = true
            }
        }
        expandQuickActionsIfNeeded()
    }

    // MARK: - Shared Action Triggers

    private func catalogScrollEdgeButton<Label: View>(
        isDisabled: Bool = false,
        onBeforeAction: (() -> Void)? = nil,
        @ViewBuilder label: (_ goesToTop: Bool) -> Label
    ) -> some View {
        Button {
            AppHaptics.light()
            onBeforeAction?()
            if edgeTargetIsTop {
                scrollController.scrollToTop(animated: !reduceMotion)
            } else {
                scrollController.scrollToBottom(animated: !reduceMotion)
            }
        } label: {
            label(edgeTargetIsTop)
        }
        .buttonStyle(AppPressableButtonStyle())
        .disabled(isDisabled)
        .accessibilityLabel(edgeTargetIsTop ? "到顶部" : "到底部")
        .accessibilityIdentifier("catalog.scroll.toggle.button")
    }

    private func catalogReverseButton<Label: View>(
        isDisabled: Bool = false,
        @ViewBuilder label: (_ isReversed: Bool) -> Label
    ) -> some View {
        Button {
            AppHaptics.light()
            isReversed.toggle()
        } label: {
            label(isReversed)
        }
        .buttonStyle(AppPressableButtonStyle())
        .disabled(isDisabled)
        .accessibilityLabel(isReversed ? "正序" : "倒序")
        .accessibilityIdentifier("catalog.reverse.button")
    }

    @ViewBuilder
    private func catalogSwitchSourceButton<Label: View>(
        @ViewBuilder label: () -> Label
    ) -> some View {
        if let onSwitchSource {
            Button {
                AppHaptics.light()
                onSwitchSource()
            } label: {
                label()
            }
            .buttonStyle(AppPressableButtonStyle())
            .accessibilityLabel("换源")
            .accessibilityIdentifier("catalog.sourceSwitch.button")
        }
    }

    // MARK: - Chapter Content (UIKit 列表精确居中定位与惯性打断置顶/置底)
    private func chapterContent(
        sections: [CatalogDisplaySection],
        hasVolumes: Bool,
        currentIndex: Int?,
        resolvedCurrentID: String?,
        displayNumbersByOffset: [Int?],
        topOverlayInset: CGFloat,
        isQuickBarEffectivelyCollapsed: Bool,
        onToggleVolume: @escaping (String) -> Void
    ) -> some View {
        let isInk = CatalogAppearanceKind.active.usesInkLayout
        let usesPaperRows = CatalogAppearanceKind.active.usesFlatPaper
        let isSearchActive = isSearchKeywordActive
        let generationToken = displayProjection.generationToken(
            snapshot: catalogSnapshot,
            chapters: chapters,
            keyword: debouncedSearchText,
            conversionMode: conversionMode
        )

        var table = CatalogChapterTableView(
            sections: sections,
            chapters: chapters,
            snapshot: catalogSnapshot,
            generationKey: generationToken,
            resolvedCurrentChapterID: resolvedCurrentID,
            cachedChapterIDs: cachedChapterIDs,
            currentIndex: currentIndex,
            hasVolumes: hasVolumes,
            isInk: isInk,
            usesPaperRows: usesPaperRows,
            isReversed: isReversed,
            isSearchActive: isSearchActive,
            isVisible: showsCatalogList,
            isLoading: isLoading,
            conversionMode: conversionMode,
            accentColor: readingColor,
            controller: scrollController,
            onSelectChapter: onSelectChapter,
            onToggleVolume: onToggleVolume,
            onRefresh: onRefresh,
            onEdgeTargetChange: { goesToTop in
                edgeTargetIsTop = goesToTop
            },
            displayNumbersByOffset: displayNumbersByOffset,
            topOverlayInset: topOverlayInset,
            isQuickBarCollapsed: isQuickBarEffectivelyCollapsed,
            isInteractiveDismissing: isInteractiveDismissing,
            transitionGuard: isReaderFullscreen ? nil : transitionGuard,
            onQuickBarCollapsedChange: { collapsed in
                if isQuickBarCollapsed != collapsed {
                    isQuickBarCollapsed = collapsed
                }
            },
            onCanScrollChange: { canScroll in
                if canScrollChapters != canScroll {
                    canScrollChapters = canScroll
                }
            }
        )
        #if DEBUG
        table.onCurrentRowFrameChange = { frame in
            if debugCurrentRowFrame != frame { debugCurrentRowFrame = frame }
        }
        #endif
        return table
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(rowBackground)
    }

    // MARK: - Bookmarks Content

    @ViewBuilder
    private var bookmarkContent: some View {
        if bookmarks.isEmpty {
            AppPageStateView(
                kind: .empty,
                title: "暂无书签",
                systemImage: "bookmark"
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(rowBackground)
        } else {
            let displayedBookmarks = isBookmarksReversed ? Array(bookmarks.reversed()) : bookmarks
            let appearance = CatalogAppearanceKind.active
            let dividerColor: Color = appearance == .classic ? Color(uiColor: .separator).opacity(0.45) : InkPaper.hairline
            let actionForeground: Color = appearance == .classic ? Color.primary : InkPaper.inkSecondary

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("共 \(bookmarks.count) 个书签")
                        .appChromeFont(size: 13)
                        .monospacedDigit()
                        .foregroundStyle(secondaryText)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button {
                        AppHaptics.light()
                        isBookmarksReversed.toggle()
                    } label: {
                        CatalogReaderQuickActionLabel(
                            systemImage: "arrow.up.arrow.down",
                            title: isBookmarksReversed ? String(localized: "倒序") : String(localized: "正序"),
                            foreground: actionForeground,
                            isDisabled: bookmarks.count < 2
                        )
                    }
                    .buttonStyle(AppPressableButtonStyle())
                    .disabled(bookmarks.count < 2)
                    .accessibilityLabel(isBookmarksReversed ? "切换到默认书签顺序" : "切换到书签倒序")
                    .accessibilityIdentifier("catalog.bookmark.order.toggle")
                }
                .padding(.leading, AppSpacing.standard)
                .padding(.trailing, AppSpacing.small)
                .frame(minHeight: Self.quickBarHeight)
                .background(rowBackground)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(dividerColor).frame(height: 0.5)
                }

                List {
                    ForEach(displayedBookmarks) { bookmark in
                        bookmarkRow(bookmark: bookmark)
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .listRowBackground(rowBackground)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if let onDeleteBookmark {
                                    Button(role: .destructive) {
                                        onDeleteBookmark(bookmark)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                    .accessibilityIdentifier("catalog.bookmark.delete")
                                }
                            }
                            .modifier(ReaderBookmarkAccessibilityDeleteModifier(
                                onDelete: onDeleteBookmark.map { delete in { delete(bookmark) } }
                            ))
                    }
                    Color.clear
                        .frame(height: 34)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .accessibilityHidden(true)
                }
                .listStyle(.plain)
                .catalogListBackgroundHiddenCompat()
                .ignoresSafeArea(edges: .bottom)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(rowBackground.ignoresSafeArea(edges: .bottom))
        }
    }

    private func bookmarkRow(bookmark: BookmarkEntry) -> some View {
        VStack(spacing: 0) {
            Button {
                onSelectBookmark(bookmark)
            } label: {
                HStack(spacing: AppSpacing.compact) {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(readingColor)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(bookmark.chapterTitle.isEmpty ? "未命名章节" : bookmark.chapterTitle)
                            .appFont(size: 15, weight: .regular)
                            .foregroundStyle(primaryText)
                            .lineLimit(1)
                        Group {
                            if let page = bookmarkPageIndex(bookmark) {
                                Text("第 \(page + 1) 页")
                            } else {
                                Text(bookmark.anchor.quote.isEmpty ? "打开定位" : bookmark.anchor.quote)
                            }
                        }
                        .lineLimit(1)
                        .appFont(size: 12)
                        .foregroundStyle(secondaryText)
                    }
                    Spacer()
                }
                .padding(.horizontal, AppSpacing.standard)
                .frame(minHeight: 48)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(AppRowHighlightButtonStyle())
            Divider().padding(.leading, 43)
        }
    }

    // MARK: - Annotations Content

    @ViewBuilder
    private var annotationContent: some View {
        if annotations.isEmpty {
            AppPageStateView(
                kind: .empty,
                title: "暂无划线或笔记",
                systemImage: "highlighter"
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(rowBackground)
        } else {
            let orderedAnnotations = CatalogAnnotationOrder.readerDisplayEntries(annotations)
            List {
                ForEach(orderedAnnotations) { entry in
                    let entryID = entry.id
                    annotationRow(entry: entry) {
                        if let current = resolvedAnnotation(id: entryID) {
                            onSelectAnnotation?(current)
                        }
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(rowBackground)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        // In SwiftUI trailing swipeActions, index 0 sits at the trailing edge,
                        // so declaring Export, Edit, View renders left-to-right as: 查看 | 编辑 | 导出.
                        if onExportAnnotation != nil {
                            Button {
                                exportSingleAnnotation(id: entryID)
                            } label: {
                                Label("导出", systemImage: "square.and.arrow.up")
                            }
                            .tint(Color(uiColor: AppRowActionColor.share))
                            .accessibilityIdentifier("catalog.annotation.export")
                        }
                        if onEditAnnotation != nil {
                            Button {
                                editAnnotation(id: entryID)
                            } label: {
                                Label("编辑", systemImage: "pencil")
                            }
                            .tint(readingColor)
                            .accessibilityIdentifier("catalog.annotation.edit")
                        }
                        Button {
                            openAnnotationViewer(id: entryID)
                        } label: {
                            Label("查看", systemImage: "doc.text.magnifyingglass")
                        }
                        .tint(Color(uiColor: AppRowActionColor.pin))
                        .accessibilityIdentifier("catalog.annotation.view")
                    }
                    .contextMenu {
                        Button {
                            openAnnotationViewer(id: entryID)
                        } label: {
                            Label("查看", systemImage: "doc.text.magnifyingglass")
                        }
                        .accessibilityIdentifier("catalog.annotation.view")

                        if onEditAnnotation != nil {
                            Button {
                                editAnnotation(id: entryID)
                            } label: {
                                Label("编辑", systemImage: "pencil")
                            }
                            .accessibilityIdentifier("catalog.annotation.edit")
                        }

                        if onExportAnnotation != nil {
                            Button {
                                exportSingleAnnotation(id: entryID)
                            } label: {
                                Label("导出", systemImage: "square.and.arrow.up")
                            }
                            .accessibilityIdentifier("catalog.annotation.export")
                        }

                        Divider()

                        if let onExportAnnotations {
                            Button {
                                onExportAnnotations()
                            } label: {
                                Label("导出全部笔记", systemImage: "square.and.arrow.up.on.square")
                            }
                            .accessibilityIdentifier("catalog.annotations.export.button")
                        }

                        if onDeleteAnnotation != nil {
                            Button(role: .destructive) {
                                deleteAnnotation(id: entryID)
                            } label: {
                                Label("删除此条", systemImage: "trash")
                            }
                            .accessibilityIdentifier("catalog.annotation.delete")
                        }
                    }
                    .modifier(ReaderAnnotationAccessibilityActionsModifier(
                        onView: { openAnnotationViewer(id: entryID) },
                        onEdit: onEditAnnotation == nil ? nil : { editAnnotation(id: entryID) },
                        onExport: onExportAnnotation == nil ? nil : { exportSingleAnnotation(id: entryID) },
                        onExportAll: onExportAnnotations,
                        onDelete: onDeleteAnnotation == nil ? nil : { deleteAnnotation(id: entryID) }
                    ))
                }
                Color.clear
                    .frame(height: 34)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .accessibilityHidden(true)
            }
            .listStyle(.plain)
            .catalogListBackgroundHiddenCompat()
            .ignoresSafeArea(edges: .bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(rowBackground.ignoresSafeArea(edges: .bottom))
        }
    }

    private func annotationRow(entry: BookAnnotationEntry, onTap: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            Button(action: onTap) {
                HStack(alignment: .top, spacing: 10) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(entry.color.swiftUIColor)
                        .frame(width: 3, height: 34)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(entry.quoteText)
                            .appFont(size: 14.5, weight: .regular)
                            .foregroundStyle(primaryText)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                        if let note = entry.trimmedNote {
                            Text(note)
                                .appFont(size: 13)
                                .foregroundStyle(readingColor)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(entry.color.swiftUIColor.opacity(0.1))
                                )
                                .lineLimit(3)
                                .multilineTextAlignment(.leading)
                        }
                        HStack(spacing: 6) {
                            Text(entry.chapterTitle.isEmpty ? "第 \(entry.chapterIndex + 1) 章" : entry.chapterTitle)
                                .lineLimit(1)
                            Text("·")
                            Text(entry.style.title)
                        }
                        .appFont(size: 11.5)
                        .foregroundStyle(secondaryText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, AppSpacing.standard)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(AppRowHighlightButtonStyle())
            Divider().padding(.leading, AppSpacing.standard + 13)
        }
    }

    private func resolvedAnnotation(id: String) -> BookAnnotationEntry? {
        annotations.first(where: { $0.id == id })
    }

    private func openAnnotationViewer(id: String) {
        guard let current = resolvedAnnotation(id: id) else { return }
        pendingLocateAnnotationID = nil
        viewingAnnotation = current
    }

    private func editAnnotation(id: String) {
        guard let current = resolvedAnnotation(id: id) else { return }
        onEditAnnotation?(current)
    }

    private func exportSingleAnnotation(id: String) {
        guard let current = resolvedAnnotation(id: id) else { return }
        onExportAnnotation?(current)
    }

    private func deleteAnnotation(id: String) {
        guard let current = resolvedAnnotation(id: id) else { return }
        onDeleteAnnotation?(current)
    }

    private func handleAnnotationSheetDismissed() {
        guard let pendingID = pendingLocateAnnotationID else { return }
        pendingLocateAnnotationID = nil
        guard let target = resolvedAnnotation(id: pendingID) else { return }
        onSelectAnnotation?(target)
    }

    // MARK: - Auxiliary States
    private var loadingContent: some View {
        AppPageStateView(
            kind: .loading,
            title: "正在加载目录…"
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(rowBackground)
    }

    // MARK: - Helpers & Auto-scroll (香色闺阁机制: readingCpIndex >= 11 自动居中定位)
    private func markCatalogReadyIfNeeded(chapters count: Int) {
        guard let start = perfAppearedAt else { return }
        perfAppearedAt = nil
        PerfTrace.mark("catalog.ready", "ms=\(PerfTrace.elapsedMs(since: start)) chapters=\(count)")
    }

    /// 当前章在目录里的序号（用来区分“读过的”和“还没读的”）。
    private func resolvedCurrentChapterIndex(for resolvedCurrentID: String?) -> Int? {
        guard let resolvedCurrentID else { return nil }
        if let catalogSnapshot {
            return catalogSnapshot.firstOffsetByID[resolvedCurrentID].map { catalogSnapshot.chapters[$0].index }
        }
        return displayProjection.legacyCurrentChapterIndex(id: resolvedCurrentID)
    }

    // MARK: - Styling
    private var primaryText: Color { Color.skin(.labelText) }
    private var secondaryText: Color { Color.skin(.secondaryLabelText) }
    private var headerBackground: Color { InkPaper.pageCanvas }
    private var rowBackground: Color { InkPaper.pageCanvas }
    private var pageBackground: Color { InkPaper.pageCanvas }

    private func closeSearch() {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        searchText = ""
        debouncedSearchText = ""
        searchExpanded = false
    }
}

private extension View {
    @ViewBuilder
    func catalogListBackgroundHiddenCompat() -> some View {
        if #available(iOS 16.0, *) {
            scrollContentBackground(.hidden)
        } else {
            self
        }
    }
}

/// The key is constant-size; progress, cache badges and theme updates reuse the
/// same rows rather than comparing/filtering/reversing thousands of chapters.
final class CatalogDisplayProjection: ObservableObject {
    private struct Key: Equatable, Hashable {
        let generation: UUID
        let keyword: String
        let reversed: Bool
        let conversionMode: Int
    }
    /// 排除排序字段，供表格层判断“是否仅切换正序/倒序”以保留当前浏览位置。
    private struct OrderInvariantKey: Equatable, Hashable {
        let generation: UUID
        let keyword: String
        let conversionMode: Int
    }
    private var key: Key?
    private var projectedRows: [ChapterCatalogSnapshot.Row] = []
    private var snapshotNumberingGeneration: UUID?
    private var snapshotNumbering: CatalogContinuousNumbering?
    private var snapshotVolumeGeneration: UUID?
    private var snapshotVolumeStructure: CatalogVolumeStructure?
    private var legacyChapters: [ChapterItem]?
    private var legacyGeneration = UUID()
    private var unfilteredLegacyRows: [ChapterCatalogSnapshot.Row] = []
    private var legacyNumbering: CatalogContinuousNumbering?
    private var legacyVolumeStructure: CatalogVolumeStructure?
    private var legacyFirstOffsetByID: [String: Int] = [:]

    func structureGeneration(
        snapshot: ChapterCatalogSnapshot?,
        chapters: [ChapterItem]
    ) -> UUID {
        if let snapshot { return snapshot.generation }
        ensureLegacyCache(for: chapters)
        return legacyGeneration
    }

    func volumeStructure(
        snapshot: ChapterCatalogSnapshot?,
        chapters: [ChapterItem]
    ) -> CatalogVolumeStructure {
        if let snapshot {
            if snapshotVolumeGeneration != snapshot.generation || snapshotVolumeStructure == nil {
                snapshotVolumeGeneration = snapshot.generation
                snapshotVolumeStructure = CatalogVolumeStructure(
                    chapters: snapshot.chapters,
                    rows: snapshot.rows,
                    usesSnapshotDisplayTitles: true
                )
            }
            return snapshotVolumeStructure!
        }
        ensureLegacyCache(for: chapters)
        if let legacyVolumeStructure {
            return legacyVolumeStructure
        }
        let built = CatalogVolumeStructure(
            chapters: chapters,
            rows: unfilteredLegacyRows,
            usesSnapshotDisplayTitles: false
        )
        legacyVolumeStructure = built
        return built
    }

    /// Returns continuous 1-based numbers by offset from the shared `CatalogContinuousNumbering`.
    func displayNumbersByOffset(
        snapshot: ChapterCatalogSnapshot?,
        chapters: [ChapterItem],
        numbering: CatalogContinuousNumbering,
        structure: CatalogVolumeStructure
    ) -> [Int?] {
        numbering.numbersByOffset
    }

    func sections(
        snapshot: ChapterCatalogSnapshot?,
        chapters: [ChapterItem],
        keyword: String,
        reversed: Bool,
        conversionMode: Int = 0,
        expandedVolumeIDs: Set<String>,
        currentChapterID: String?
    ) -> [CatalogDisplaySection] {
        let structure = volumeStructure(snapshot: snapshot, chapters: chapters)
        let numbering = continuousNumbering(snapshot: snapshot, chapters: chapters)
        return structure.sections(
            chapters: snapshot?.chapters ?? chapters,
            numbering: numbering,
            keyword: keyword,
            reversed: reversed,
            conversionMode: conversionMode,
            expandedVolumeIDs: expandedVolumeIDs,
            currentChapterID: currentChapterID,
            hasFilteredTitles: snapshot?.hasFilteredTitles ?? false
        )
    }

    func generationToken(
        snapshot: ChapterCatalogSnapshot?,
        chapters: [ChapterItem],
        keyword: String,
        conversionMode: Int
    ) -> AnyHashable {
        if snapshot == nil {
            ensureLegacyCache(for: chapters)
        }
        return OrderInvariantKey(
            generation: snapshot?.generation ?? legacyGeneration,
            keyword: keyword.trimmingCharacters(in: .whitespacesAndNewlines),
            conversionMode: conversionMode
        )
    }

    /// Returns the cached continuous 1-based numbering table for the active catalog generation,
    /// rebuilding at most once per catalog replacement (online snapshot or local legacy).
    func continuousNumbering(
        snapshot: ChapterCatalogSnapshot?,
        chapters: [ChapterItem]
    ) -> CatalogContinuousNumbering {
        if let snapshot {
            if snapshotNumberingGeneration != snapshot.generation || snapshotNumbering == nil {
                let structure = volumeStructure(snapshot: snapshot, chapters: snapshot.chapters)
                snapshotNumberingGeneration = snapshot.generation
                snapshotNumbering = CatalogContinuousNumbering(chapters: snapshot.chapters, structure: structure)
            }
            return snapshotNumbering!
        }
        ensureLegacyCache(for: chapters)
        if let legacyNumbering {
            return legacyNumbering
        }
        let structure = volumeStructure(snapshot: nil, chapters: chapters)
        let built = CatalogContinuousNumbering(chapters: chapters, structure: structure)
        legacyNumbering = built
        return built
    }

    func rows(
        in snapshot: ChapterCatalogSnapshot,
        keyword: String,
        reversed: Bool,
        conversionMode: Int = 0
    ) -> [ChapterCatalogSnapshot.Row] {
        let nextKey = Key(
            generation: snapshot.generation,
            keyword: keyword,
            reversed: reversed,
            conversionMode: conversionMode
        )
        guard nextKey != key else { return projectedRows }
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty, !reversed {
            projectedRows = snapshot.rows
        } else {
            let numbering = continuousNumbering(snapshot: snapshot, chapters: snapshot.chapters)
            if trimmed.isEmpty {
                projectedRows = snapshot.reverseOffsets.map { snapshot.rows[$0] }
            } else if conversionMode != 0 {
                let filtered = snapshot.rows.filter { row in
                    let numberText = numbering.numberSearchText(atOffset: row.offset)
                    return Self.matches(snapshot.chapters[row.offset].title, number: numberText, keyword: trimmed, conversionMode: conversionMode)
                        || (snapshot.hasFilteredTitles && Self.matches(row.displayTitle, number: "", keyword: trimmed, conversionMode: conversionMode))
                }
                projectedRows = reversed ? Array(filtered.reversed()) : filtered
            } else {
                projectedRows = snapshot.displayOffsets(keyword: keyword, reversed: reversed, numbering: numbering).map { snapshot.rows[$0] }
            }
        }
        key = nextKey
        return projectedRows
    }

    func legacyRows(
        in chapters: [ChapterItem],
        keyword: String,
        reversed: Bool,
        conversionMode: Int = 0
    ) -> [ChapterCatalogSnapshot.Row] {
        ensureLegacyCache(for: chapters)
        let nextKey = Key(
            generation: legacyGeneration,
            keyword: keyword,
            reversed: reversed,
            conversionMode: conversionMode
        )
        guard nextKey != key else { return projectedRows }
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let numbering = continuousNumbering(snapshot: nil, chapters: chapters)
        let filtered = trimmed.isEmpty ? unfilteredLegacyRows : unfilteredLegacyRows.filter { row in
            let numberText = numbering.numberSearchText(atOffset: row.offset)
            return Self.matches(chapters[row.offset].title, number: numberText, keyword: trimmed, conversionMode: conversionMode)
        }
        projectedRows = reversed ? Array(filtered.reversed()) : filtered
        key = nextKey
        return projectedRows
    }

    private func ensureLegacyCache(for chapters: [ChapterItem]) {
        let sameStorage = legacyChapters.map { retained in
            retained.count == chapters.count && retained.withUnsafeBufferPointer { a in
                chapters.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress }
            }
        } ?? false
        guard !sameStorage else { return }
        legacyChapters = chapters
        legacyGeneration = UUID()
        legacyNumbering = nil
        legacyVolumeStructure = nil
        legacyFirstOffsetByID.removeAll(keepingCapacity: true)
        unfilteredLegacyRows = chapters.enumerated().map { offset, chapter in
            let id = chapter.id
            if legacyFirstOffsetByID[id] == nil { legacyFirstOffsetByID[id] = offset }
            // Strip display prefixes only for visible rows, as the original
            // lazy list did. Large local/comic catalogs do no eager regex work.
            return .init(offset: offset, id: id, displayTitle: chapter.title)
        }
    }

    private static func matches(_ title: String, number: String, keyword: String, conversionMode: Int) -> Bool {
        title.localizedCaseInsensitiveContains(keyword)
            || (!number.isEmpty && number.contains(keyword))
            || (conversionMode != 0 && ChineseConverter.convert(title, mode: conversionMode).localizedCaseInsensitiveContains(keyword))
    }

    func legacyCurrentChapterIndex(id: String) -> Int? {
        guard let offset = legacyFirstOffsetByID[id], let legacyChapters else { return nil }
        return legacyChapters[offset].index
    }
}

/// Use the speech chapter while following, even before the page engine reports it.
/// Manual browsing and playback from another book/source retain the visible chapter.
enum CatalogReadingPosition {
    static func chapterID(visibleChapterID: String?, bookID: String, sourceID: String,
                          speech: ReadAloudChapterPosition?, followsSpeech: Bool,
                          chapters: [ChapterItem], snapshot: ChapterCatalogSnapshot? = nil) -> String? {
        guard followsSpeech, let speech, speech.bookID == bookID,
              speech.sourceID == sourceID else { return visibleChapterID }
        if let snapshot {
            if let offset = snapshot.firstOffsetByID[speech.chapterID],
               !snapshot.chapters[offset].isVolume {
                return snapshot.chapters[offset].id
            }
            // Online sources must match chapter identity; indexes can change on refresh.
            return visibleChapterID
        }
        // Local publications use speech resource IDs and separate catalog IDs.
        return chapters.first(where: { !$0.isVolume && $0.id == speech.chapterID })?.id
            ?? chapters.first(where: { !$0.isVolume && $0.index == speech.chapterIndex })?.id
            ?? visibleChapterID
    }
}

#if DEBUG
struct CatalogCurrentRowFrameKey: PreferenceKey {
    static var defaultValue: CGRect? { nil }
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        value = nextValue() ?? value
    }
}
#endif

// MARK: - Reader Header Geometry & Accessibility Helpers

private enum ReaderHeaderFrameKind: Hashable {
    case bar
    case backButton
    case searchButton
    case segmentedControl
}

private struct ReaderHeaderFramePreferenceKey: PreferenceKey {
    static var defaultValue: [ReaderHeaderFrameKind: CGRect] = [:]
    static func reduce(
        value: inout [ReaderHeaderFrameKind: CGRect],
        nextValue: () -> [ReaderHeaderFrameKind: CGRect]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private extension View {
    @ViewBuilder
    func readerHeaderFrame(_ kind: ReaderHeaderFrameKind, enabled: Bool) -> some View {
        if enabled {
            background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: ReaderHeaderFramePreferenceKey.self,
                        value: [kind: proxy.frame(in: .global)]
                    )
                }
            )
        } else {
            self
        }
    }
}

private struct ReaderCatalogAccessibilityRefreshModifier: ViewModifier {
    let onRefresh: (() -> Void)?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let onRefresh {
            content.accessibilityAction(named: Text("刷新目录")) {
                onRefresh()
            }
        } else {
            content
        }
    }
}

private struct ReaderBookmarkAccessibilityDeleteModifier: ViewModifier {
    let onDelete: (() -> Void)?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let onDelete {
            content.accessibilityAction(named: Text("删除")) {
                onDelete()
            }
        } else {
            content
        }
    }
}

private struct ReaderAnnotationAccessibilityActionsModifier: ViewModifier {
    let onView: () -> Void
    let onEdit: (() -> Void)?
    let onExport: (() -> Void)?
    let onExportAll: (() -> Void)?
    let onDelete: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .accessibilityAction(named: Text("查看"), onView)
            .modifier(OptionalAccessibilityActionModifier(title: "编辑", action: onEdit))
            .modifier(OptionalAccessibilityActionModifier(title: "导出", action: onExport))
            .modifier(OptionalAccessibilityActionModifier(title: "导出全部笔记", action: onExportAll))
            .modifier(OptionalAccessibilityActionModifier(title: "删除此条", action: onDelete))
    }
}

private struct OptionalAccessibilityActionModifier: ViewModifier {
    let title: String
    let action: (() -> Void)?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let action {
            content.accessibilityAction(named: Text(title), action)
        } else {
            content
        }
    }
}

// MARK: - Readonly Annotation Detail Sheet (Stage B2.4)

private struct CatalogAnnotationDetailSheet: View {
    let entry: BookAnnotationEntry
    let accent: Color
    let onLocateOriginal: (() -> Void)?
    let onClose: () -> Void

    private var chapterDisplayTitle: String {
        entry.chapterTitle.isEmpty ? "第 \(entry.chapterIndex + 1) 章" : entry.chapterTitle
    }

    private var formattedTimestamp: String {
        Self.timestampFormatter.string(from: entry.createdAt)
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.standard) {
                    HStack(spacing: AppSpacing.small) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(entry.color.swiftUIColor)
                            .frame(width: 4, height: 18)
                        Text(chapterDisplayTitle)
                            .appFont(size: 14, weight: .semibold)
                            .foregroundStyle(Color.skin(.labelText))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Text(entry.style.title)
                            .appFont(size: 12, weight: .medium)
                            .foregroundStyle(Color.skin(.secondaryLabelText))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("摘录原文")
                            .appFont(size: 12, weight: .medium)
                            .foregroundStyle(Color.skin(.secondaryLabelText))
                        Text(entry.quoteText)
                            .appFont(size: 15.5)
                            .foregroundStyle(Color.skin(.labelText))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .padding(AppSpacing.compact)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                                    .fill(entry.color.swiftUIColor.opacity(0.08))
                            )
                    }

                    if let note = entry.trimmedNote {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("笔记内容")
                                .appFont(size: 12, weight: .medium)
                                .foregroundStyle(Color.skin(.secondaryLabelText))
                            Text(note)
                                .appFont(size: 15)
                                .foregroundStyle(Color.skin(.labelText))
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                                .padding(AppSpacing.compact)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                                        .fill(InkPaper.fill)
                                )
                        }
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "clock")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.skin(.secondaryLabelText))
                            .accessibilityHidden(true)
                        Text("记录于 \(formattedTimestamp)")
                            .appFont(size: 12)
                            .foregroundStyle(Color.skin(.secondaryLabelText))
                    }
                    .padding(.top, 4)

                    if let onLocateOriginal {
                        Button(action: onLocateOriginal) {
                            HStack(spacing: 6) {
                                Image(systemName: "text.magnifyingglass")
                                Text("定位原文")
                            }
                            .appFont(size: 15, weight: .semibold)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: AppControlMetrics.minimumTouchTarget)
                            .background(
                                RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                                    .fill(accent)
                            )
                        }
                        .buttonStyle(AppPressableButtonStyle())
                        .padding(.top, AppSpacing.small)
                        .accessibilityIdentifier("catalog.annotation.detail.locate")
                    }
                }
                .padding(AppSpacing.standard)
            }
            .background(InkPaper.pageCanvas.ignoresSafeArea())
            .navigationTitle(entry.hasNote ? "笔记详情" : "划线详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: onClose)
                        .accessibilityIdentifier("catalog.annotation.detail.close")
                }
                ToolbarItem(placement: .confirmationAction) {
                    if let onLocateOriginal {
                        Button("定位原文", action: onLocateOriginal)
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
