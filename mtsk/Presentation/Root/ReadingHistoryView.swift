//
//  ReadingHistoryView.swift
//  mtsk
//
//  阅读足迹页面：纯粹的阅读历史列表，按最近阅读时间分组展示读过的书与当前章节，
//  点击即可快速续读；阅读统计与清空未入书架足迹收敛至右上角「···」菜单。
//

import SwiftUI

struct ReadingHistoryView: View {
    @StateObject var viewModel: ReadingHistoryViewModel
    let onOpenBook: (ReadingHistoryItem) -> Void
    let onOpenDetail: (ReadingHistoryItem) -> Void
    var onOpenStats: (() -> Void)? = nil
    var refreshRevision: Int = 0
    let detailZoomNamespace: Namespace.ID
    @State private var showsClearConfirmation = false
    @State private var hasAppearedOnce = false

    private var showsMoreMenu: Bool {
        onOpenStats != nil || viewModel.removableFootprintCount > 0
    }

    var body: some View {
        Group {
            if viewModel.isLoading && viewModel.items.isEmpty {
                VStack(spacing: AppSpacing.compact) {
                    ProgressView()
                    Text("正在整理阅读足迹…")
                        .appFont(size: 14)
                        .foregroundStyle(InkPaper.inkSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.items.isEmpty {
                emptyState(
                    symbol: "clock.arrow.circlepath",
                    title: String(localized: "还没有阅读足迹"),
                    subtitle: String(localized: "开始阅读任意在线或本地书籍后，这里会记录你看过的每一本书和看到的章节进度。")
                )
            } else {
                List {
                    Section {
                        AppSegmentedControl(
                            options: ReadingHistoryFilter.allCases.map { ($0, $0.title) },
                            selection: $viewModel.filter,
                            style: .surface,
                            height: 34,
                            accessibilityIdentifier: "readingHistory.filter"
                        )
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                        .listRowBackground(Color.clear)
                    }

                    if viewModel.sections.isEmpty {
                        Section {
                            emptyState(
                                symbol: "magnifyingglass",
                                title: String(localized: "没有匹配的阅读足迹"),
                                subtitle: String(localized: "可以切换筛选条件，或更换关键词重新查找。")
                            )
                            .frame(minHeight: 240)
                            .listRowBackground(Color.clear)
                        }
                    } else {
                        ForEach(viewModel.sections) { section in
                            Section {
                                ForEach(section.items) { item in
                                    row(for: item)
                                        .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                            if item.canAddToBookshelf {
                                                Button {
                                                    Task { await viewModel.addToBookshelf(item) }
                                                } label: {
                                                    Label("加入书架", systemImage: "plus.circle")
                                                }
                                                .tint(.accentColor)
                                            }
                                            if !item.isLocal {
                                                Button {
                                                    onOpenDetail(item)
                                                } label: {
                                                    Label("详情", systemImage: "info.circle")
                                                }
                                                .tint(.secondary)
                                            }
                                        }
                                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                            if item.canDeleteFootprint {
                                                Button(role: .destructive) {
                                                    Task { await viewModel.removeFootprint(item) }
                                                } label: {
                                                    Label("删除足迹", systemImage: "trash")
                                                }
                                            }
                                        }
                                        .contextMenu {
                                            Button {
                                                onOpenBook(item)
                                            } label: {
                                                Label("继续阅读", systemImage: "book")
                                            }
                                            if !item.isLocal {
                                                Button {
                                                    onOpenDetail(item)
                                                } label: {
                                                    Label("查看书籍详情", systemImage: "info.circle")
                                                }
                                            }
                                            if item.canAddToBookshelf {
                                                Button {
                                                    Task { await viewModel.addToBookshelf(item) }
                                                } label: {
                                                    Label("加入书架", systemImage: "plus.circle")
                                                }
                                            }
                                            if item.canDeleteFootprint {
                                                Divider()
                                                Button(role: .destructive) {
                                                    Task { await viewModel.removeFootprint(item) }
                                                } label: {
                                                    Label("删除这条足迹", systemImage: "trash")
                                                }
                                            }
                                        }
                                }
                            } header: {
                                HStack {
                                    Text(section.title)
                                        .appFont(size: 13.5, weight: .semibold)
                                        .foregroundStyle(InkPaper.inkSecondary)
                                    Spacer()
                                    Text("\(section.items.count) 本")
                                        .appFont(size: 12)
                                        .foregroundStyle(InkPaper.inkTertiary)
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .appReadableListWidth()
                .refreshable {
                    await viewModel.load()
                }
            }
        }
        .inkScrollBackground()
        .navigationTitle("阅读足迹")
        .navigationBarTitleDisplayMode(.inline)
        .immersiveNavigationBarCompat()
        .searchable(text: $viewModel.searchQuery, prompt: Text("搜索书名、作者或章节"))
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if showsMoreMenu {
                    Menu {
                        if let onOpenStats {
                            Button {
                                AppHaptics.light()
                                onOpenStats()
                            } label: {
                                Label("查看阅读统计", systemImage: "chart.bar")
                            }
                            .accessibilityIdentifier("readingHistory.statsButton")
                        }
                        if viewModel.removableFootprintCount > 0 {
                            Button(role: .destructive) {
                                showsClearConfirmation = true
                            } label: {
                                Label("清理未入书架的足迹", systemImage: "trash")
                            }
                            .accessibilityIdentifier("readingHistory.clearButton")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 17, weight: .regular))
                    }
                    .accessibilityLabel("更多操作")
                    .accessibilityIdentifier("readingHistory.moreMenu")
                }
            }
        }
        .confirmationDialog(
            "清空未入书架的阅读足迹？",
            isPresented: $showsClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("清空 \(viewModel.removableFootprintCount) 条未入书架足迹", role: .destructive) {
                Task { await viewModel.clearRemovableFootprints() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅删除尚未加入书架的试读足迹，已在书架上的书籍与进度不受影响。")
        }
        .alert("提示", isPresented: Binding(
            get: { viewModel.actionMessage != nil },
            set: { if !$0 { viewModel.actionMessage = nil } }
        )) {
            Button("知道了", role: .cancel) {
                viewModel.actionMessage = nil
            }
        } message: {
            Text(viewModel.actionMessage ?? "")
        }
        .task {
            await viewModel.load()
        }
        .onAppear {
            if hasAppearedOnce {
                Task { await viewModel.load() }
            } else {
                hasAppearedOnce = true
            }
        }
        .onChangeCompat(of: refreshRevision) { _ in
            Task { await viewModel.load() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .bookshelfDidChange)) { _ in
            viewModel.requestReload()
        }
        .pageLifecycleLog("ReadingHistoryView") {
            "items=\(viewModel.items.count) filter=\(viewModel.filter.rawValue)"
        }
    }

    @ViewBuilder
    private func row(for item: ReadingHistoryItem) -> some View {
        if item.onlineBookID != nil {
            rowContent(for: item)
                .appZoomSource(id: item.id, in: detailZoomNamespace)
        } else {
            rowContent(for: item)
        }
    }

    private func rowContent(for item: ReadingHistoryItem) -> some View {
        let sourceID: String = {
            if case .online(_, let id, _, _, _, _, _) = item.origin { return id }
            return "local"
        }()
        return Button {
            AppHaptics.light()
            onOpenBook(item)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                AppBookCoverView(
                    sourceID: sourceID,
                    coverURL: item.coverURL,
                    localPath: item.localCoverPath,
                    title: item.title,
                    sourceType: item.sourceType,
                    preset: .shelfRow
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .appFont(size: 16, weight: .semibold)
                        .foregroundStyle(InkPaper.ink)
                        .lineLimit(1)

                    Text(cleanedProgressText(item.progressSummary))
                        .appFont(size: 13, weight: .regular)
                        .foregroundStyle(InkPaper.inkSecondary)
                        .lineLimit(1)

                    Text(metaSummaryText(for: item))
                        .appFont(size: 11.5)
                        .foregroundStyle(InkPaper.inkTertiary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Text("续读")
                    .appFont(size: 12, weight: .medium)
                    .foregroundStyle(InkPaper.accent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(InkPaper.accentSoft)
                    )
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(AppRowHighlightButtonStyle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.title)，\(cleanedProgressText(item.progressSummary))，\(metaSummaryText(for: item))，点击续读")
        .accessibilityIdentifier("readingHistory.row.\(item.id)")
    }

    private func cleanedProgressText(_ raw: String) -> String {
        if raw.hasPrefix("看到：") {
            return String(raw.dropFirst(3))
        }
        return raw
    }

    private func metaSummaryText(for item: ReadingHistoryItem) -> String {
        let timeText = ReadingHistoryViewModel.formattedReadTime(item.lastReadAt)
        let statusText: String
        if item.isLocal {
            statusText = String(localized: "本地")
        } else if item.isInBookshelf {
            statusText = String(localized: "已在书架")
        } else {
            statusText = String(localized: "未入书架")
        }
        let author = item.author.trimmingCharacters(in: .whitespacesAndNewlines)
        if !author.isEmpty && author != "未知作者" {
            return "\(timeText) · \(author) · \(statusText)"
        }
        return "\(timeText) · \(statusText)"
    }

    private func emptyState(
        symbol: String,
        title: String,
        subtitle: String
    ) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(InkPaper.inkSecondary)
            Text(title)
                .appFont(size: 16, weight: .semibold)
                .foregroundStyle(InkPaper.ink)
            Text(subtitle)
                .appFont(size: 13.5)
                .foregroundStyle(InkPaper.inkSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 32)
    }
}
