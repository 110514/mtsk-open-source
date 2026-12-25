//
//  SourceDetailView.swift
//  mtsk
//
//  Created by Codex on 2026/3/20.
//

import SwiftUI

struct SourceDetailView: View {
    @EnvironmentObject private var container: DependencyContainer
    @EnvironmentObject private var authCoordinator: SourceAuthenticationCoordinator
    @StateObject var viewModel: SourceDetailViewModel
    /// 列表状态所有者：分组编辑的写库走它，详情页自己只做展示。
    @ObservedObject var library: SourceLibraryViewModel
    @State private var sharingSource: XBSSource?
    @State private var sharesScriptCache = false
    @State private var sharesReadingPreferences = false
    @State private var sharesCopyCache = false
    @State private var selectedBook: SearchBookItem?
    @State private var isGroupEditorPresented = false
    /// 每次打开分组弹层换一个标识，保证弹层状态不沿用上一次。
    @State private var groupEditorSessionID = UUID()
    /// 保存后的乐观展示：详情页持有的是打开时的书源快照，不随写库刷新。
    @State private var appliedGroups: [String]?
    @State private var groupEditMessage: String?

    private var discoverEntries: [DiscoverKeywordItem] {
        viewModel.activeEntries.map(DiscoverKeywordItem.init(entry:))
    }

    init(viewModel: SourceDetailViewModel, library: SourceLibraryViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel)
        self.library = library
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                sourceOverview

                if !viewModel.activeEntries.isEmpty {
                    DiscoverKeywordFlow(
                        entries: discoverEntries,
                        selectedEntryID: viewModel.selectedEntry?.id,
                        onSelectEntry: { entryID in
                            guard let entry = viewModel.activeEntries.first(where: { $0.id == entryID }) else {
                                return
                            }
                            Task { await viewModel.selectEntry(entry) }
                        }
                    )
                    .padding(.horizontal, AppSpacing.standard)
                }

                DiscoverBookFeedSection(
                    items: viewModel.items,
                    isLoading: viewModel.isLoading,
                    errorMessage: viewModel.errorMessage,
                    emptyMessage: viewModel.activeEntries.isEmpty
                        ? "当前书源没有可浏览分类。"
                        : "当前分类还没有可展示的书籍。",
                    isLoadingMore: viewModel.isLoadingMore,
                    canLoadMore: viewModel.canLoadMore,
                    onLoadMore: {
                        await viewModel.loadMore()
                    },
                    onReachEnd: { item in
                        await viewModel.loadMoreIfNeeded(currentItem: item)
                    },
                    onRetry: {
                        if let entry = viewModel.selectedEntry {
                            Task { await viewModel.selectEntry(entry) }
                        } else {
                            Task { await viewModel.loadInitial() }
                        }
                    },
                    secondaryActionTitle: nil,
                    onSecondaryAction: nil,
                    onSelectBook: { selectedBook = $0 }
                )
            }
            .padding(.top, AppSpacing.small)
            .padding(.bottom, AppSpacing.small)
        }
        .background(InkPaper.pageCanvas)
        // 沉浸式：系统导航栏背景透明，上滑时内容透过栏显示、不再被一条不透明白 bar 截断。
        // 返回按钮、标题布局保持系统行为，只去掉白底。
        .navigationTitle(viewModel.source.source.sourceName)
        .navigationBarTitleDisplayMode(.inline)
        .immersiveNavigationBarCompat()
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                NavigationLink {
                    SourceDebuggerSettingsPage(container: container, library: library, sourceAlias: viewModel.source.alias)
                } label: {
                    Image(systemName: "ladybug")
                }
                .accessibilityLabel("调试当前书源")
                .accessibilityIdentifier("source.detail.debugger")
            }
        }
        .task {
            if let source = await container.xbsSourceRegistry.xbsSource(alias: viewModel.source.alias) {
                sharingSource = source
                sharesScriptCache = XBSScriptSharing().group(for: source, alias: viewModel.source.alias) != nil
                sharesReadingPreferences = XBSScriptSharing().readingPreferences(for: source, alias: viewModel.source.alias) != nil
                sharesCopyCache = XBSScriptSharing().copyCache(for: source, alias: viewModel.source.alias) != nil
            }
            await viewModel.loadInitial()
        }
        .pageLifecycleLog("SourceDetailView") {
            "source=\(viewModel.source.alias) items=\(viewModel.items.count) loading=\(viewModel.isLoading)"
        }
        .sheet(item: $selectedBook) { item in
            bookDetailSheet(item)
        }
        .sheet(isPresented: $isGroupEditorPresented) {
            SourceGroupEditSheet(
                availableGroups: library.sourceGroups,
                initialSelected: appliedGroups ?? SourceGroupTags.parse(viewModel.source.source.sourceGroup),
                targetCount: 1,
                onCancel: {
                    isGroupEditorPresented = false
                },
                onConfirm: { tags in
                    isGroupEditorPresented = false
                    appliedGroups = tags
                    groupEditMessage = nil
                    Task {
                        let result = await library.setSourceGroups([SourceSummary(viewModel.source)], groups: tags)
                        if result.updatedCount < result.totalCount {
                            appliedGroups = nil
                            groupEditMessage = "分组保存失败，请重试。"
                        }
                    }
                }
            )
            .id(groupEditorSessionID)
        }
    }

    /// 使用系统悬浮卡片从底部升起；目录留在卡片导航中，阅读器则以全屏模态展开。
    private func bookDetailSheet(_ item: SearchBookItem) -> some View {
        CompatibleNavigationRoot {
            makeDetailView(item: item)
        }
        .appContainerEnvironment(container)
        .environmentObject(authCoordinator)
    }

    private var sourceOverview: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: AppSpacing.compact) {
                Image(systemName: sourceTypeIcon)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 42, height: 42)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous))

                VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                    Text(viewModel.source.source.sourceName)
                        .appFont(size: 19, weight: .semibold)
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    Text(viewModel.source.alias)
                        .appFont(size: 12)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 4) {
                    Label(
                        viewModel.source.normalized.isEnabled ? "已启用" : "已禁用",
                        systemImage: viewModel.source.normalized.isEnabled ? "checkmark.circle.fill" : "pause.circle.fill"
                    )
                    .appFont(size: 12, weight: .medium)
                    .foregroundStyle(viewModel.source.normalized.isEnabled ? Color.green : Color.secondary)

                    // 书源健康度 PR4：本次使用期间真实读取过才显示，不虚构一个"良好"的假象。
                    if let healthText = sourceHealthText {
                        Label(healthText, systemImage: sourceHealthSystemImage)
                            .appFont(size: 11.5, weight: .medium)
                            .foregroundStyle(sourceHealthTintColor)
                            .accessibilityIdentifier("source.detail.health")
                    }
                }
            }

            HStack(spacing: AppSpacing.small) {
                sourceMeta("类型", sourceTypeLabel)
                sourceMeta("格式", viewModel.source.format.title)
                sourceMeta("权重", "\(viewModel.source.normalized.weight)")
                Button {
                    groupEditorSessionID = UUID()
                    isGroupEditorPresented = true
                } label: {
                    sourceMeta("分组", sourceGroupLabel ?? "未设置")
                }
                .buttonStyle(.plain)
                .accessibilityHint("点击设置分组")
            }

            if let groupEditMessage {
                Text(groupEditMessage)
                    .appFont(size: 12)
                    .foregroundStyle(InkPaper.danger)
            }

            if hasLoginEntry {
                Button {
                    // 恢复执行体随请求登记，由 SourceAuthenticationHost 凭一次性
                    // 令牌执行；本页不再拥有 .sheet。
                    let alias = viewModel.source.alias
                    authCoordinator.requestLoginAndResume(
                        source: viewModel.source,
                        reason: "书源详情需要登录或验证",
                        intent: AuthResumeIntent(
                            context: nil,
                            action: AuthResumeAction(kind: .reloadSourceDetailEntry) { token in
                                guard token.sourceAlias == alias else { return .skipped }
                                return await viewModel.reloadSelectedEntry() ? .resumed : .failed
                            }
                        )
                    )
                } label: {
                    SourceLoginStatusLabel(source: viewModel.source, loggedOutTitle: hasFunctionMenu ? "登录 / 书源功能" : "登录 / 注册")
                        .appFont(size: 14, weight: .semibold)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("source.detail.login")

                if hasFunctionMenu {
                    Text("登录操作与可用功能由书源提供。")
                        .appFont(size: 12)
                        .foregroundStyle(.secondary)
                }
            }

            Label("由\(viewModel.source.format.engineDescription)执行", systemImage: "cpu")
                .appFont(size: 11.5)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("source.detail.engine")

            if let source = sharingSource, let site = XBSScriptSharing().origin(of: source) {
                Toggle("与同站已授权书源共享脚本缓存和文件", isOn: Binding(get: { sharesScriptCache }, set: { enabled in
                    XBSScriptSharing().setEnabled(enabled, source: source, alias: viewModel.source.alias)
                    sharesScriptCache = enabled
                    if !enabled {
                        sharesReadingPreferences = false
                        sharesCopyCache = false
                    }
                }))
                if sharesScriptCache {
                    Toggle("共享站点新设置的主题和语言", isOn: Binding(get: { sharesReadingPreferences }, set: { enabled in
                        XBSScriptSharing().setSharesReadingPreferences(enabled, source: source, alias: viewModel.source.alias)
                        sharesReadingPreferences = enabled
                    }))
                    if source.loginUrl == nil {
                        Toggle("允许规则相同的副本共用匿名请求的本机缓存", isOn: Binding(get: { sharesCopyCache }, set: { enabled in
                            XBSScriptSharing().setSharesCopyCache(enabled, source: source, alias: viewModel.source.alias)
                            sharesCopyCache = enabled
                        }))
                    }
                }
                Text("首次导入时，规则相同的副本可复用已核实的匿名数据。若要共享更多脚本数据，请在 \(site) 的两个书源上分别开启。规则更新后需重新授权。")
                    .appFont(size: 12)
                    .foregroundStyle(.secondary)
            }

            if !viewModel.source.source.sourceUrl.isEmpty {
                Label(viewModel.source.source.sourceUrl, systemImage: "link")
                    .appFont(size: 11.5)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            if let comment = sourceComment {
                VStack(alignment: .leading, spacing: 6) {
                    Text("书源说明")
                        .appFont(size: 13, weight: .semibold)
                    Text(comment)
                        .appFont(size: 13)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }


        }
        .padding(AppSpacing.standard)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: AppRadius.large, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        )
        .padding(.horizontal, AppSpacing.standard)
    }

    private func sourceMeta(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .appFont(size: 11)
                .foregroundStyle(.secondary)
            Text(value)
                .appFont(size: 13, weight: .medium)
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sourceTypeLabel: String {
        switch SiteReplicaType(sourceTypeValue: viewModel.source.normalized.sourceType) {
        case .text:
            return "小说"
        case .comic:
            return "漫画"
        case .audio:
            return "音频"
        case .video:
            return "视频"
        }
    }

    private var sourceTypeIcon: String {
        switch SiteReplicaType(sourceTypeValue: viewModel.source.normalized.sourceType) {
        case .text:
            return "book.closed.fill"
        case .comic:
            return "photo.on.rectangle.angled"
        case .audio:
            return "headphones"
        case .video:
            return "play.rectangle.fill"
        }
    }

    private var sourceGroupLabel: String? {
        let tags = appliedGroups ?? SourceGroupTags.parse(viewModel.source.source.sourceGroup)
        return tags.isEmpty ? nil : tags.joined(separator: " · ")
    }

    /// 书源健康度 PR4：读一次真实阅读期间累积的状态，不额外发请求。
    private var sourceHealthState: SourceHealthState {
        SourceHealthTracker.shared.state(for: viewModel.source.alias)
    }

    private var sourceHealthText: String? {
        SourceHealthLabel.text(for: sourceHealthState)
    }

    private var sourceHealthSystemImage: String {
        SourceHealthLabel.systemImage(for: sourceHealthState)
    }

    private var sourceHealthTintColor: Color {
        SourceHealthLabel.tintColor(for: sourceHealthState)
    }

    private var hasLoginEntry: Bool {
        let source = LegadoExecutionSourceFactory.makeForAuthentication(from: viewModel.source)
        return container.legadoAccessActionService.hasLoginEntry(for: source) || LegadoAccessActionService.manualSiteLoginRequest(for: source) != nil
    }

    private var hasFunctionMenu: Bool {
        let source = LegadoExecutionSourceFactory.make(from: viewModel.source.normalized)
        return source.loginUi?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private var sourceComment: String? {
        let source = LegadoExecutionSourceFactory.make(from: viewModel.source.normalized)
        let comment = source.bookSourceComment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return comment.isEmpty ? nil : comment
    }

    private func makeDetailView(item: SearchBookItem) -> some View {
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
                appLogger: container.logger,
                comicProgressRepository: container.comicReadingProgressRepository
            ),
            authorSearchFactory: { author in
                AnyView(makeAuthorSearchView(author: author))
            },
            // 书目或相关搜索都由本页在栈内推入；卡片详情打开阅读器时改用全屏呈现。
            allowsRootFullScreenBack: true,
            presentsReadersFullScreen: true
        )
    }

    private func makeAuthorSearchView(author: String) -> some View {
        StableViewModelHost {
            SearchViewModel(
                searchBooksUseCase: container.searchBooksUseCase,
                fetchSearchHistoryUseCase: container.fetchSearchHistoryUseCase,
                saveSearchHistoryUseCase: container.saveSearchHistoryUseCase,
                logger: container.logger,
                sessionMode: .temporaryAuthor
            )
        } content: { vm in
            SearchView(
                viewModel: vm,
                initialQuery: author,
                detailFactory: { makeDetailView(item: $0) }
            )
            .task {
                await refreshAuthorSearchBookshelfKeys(for: vm)
            }
            .onReceive(NotificationCenter.default.publisher(for: .bookshelfDidChange)) { notification in
                guard BookshelfChangeEvent.decode(from: notification).affectsMembershipOrIdentity else { return }
                Task { await refreshAuthorSearchBookshelfKeys(for: vm) }
            }
        }
    }

    private func refreshAuthorSearchBookshelfKeys(for vm: SearchViewModel) async {
        do {
            let records = try await container.progressRepository.fetchBookshelfIdentityRecords()
            guard !Task.isCancelled else { return }
            vm.updateBookshelfKeys(from: records)
        } catch {}
    }
}
