//
//  XBSCommunityViews.swift
//  mtsk
//
//  原生香色书源的书单与书评页面（`XBSKernelService+Community`）。照原版的分法：
//  发现页里有「书单」「书评」入口——书单页按分类切换、可搜书单，点开看书单里的书（与发现页同一套书籍列表，可直接进详情）；
//  书评广场按 `requestFilters` 分版块；书籍详情页里的「书评」看这本书的书评。
//

import SwiftUI

/// 一个原生香色书源及其执行所需的全部东西。只在书源真的配了对应动作时才会生成入口。
struct XBSCommunityContext {
    let source: XBSSource
    let normalized: NormalizedBookSource
    let kernel: XBSKernelService

    @MainActor
    static func load(alias: String, container: DependencyContainer) async -> XBSCommunityContext? {
        guard let stored = try? await container.sourceRepository.fetchSource(alias: alias) else { return nil }
        return await load(stored: stored, container: container)
    }

    @MainActor
    static func load(stored: StoredSource, container: DependencyContainer) async -> XBSCommunityContext? {
        guard SourceRuntimeEngine.isNativeXiangse(stored.normalized.ruleEngine),
              let source = await container.xbsSourceRegistry.xbsSource(alias: stored.alias) else { return nil }
        return XBSCommunityContext(source: source, normalized: stored.normalized, kernel: container.xbsKernelService)
    }
}

/// 逐页加载：一页为空、或一页里全是已有条目时就算到底（书源常把末页重复返回）。
@MainActor
final class XBSPagedList<Item: Identifiable & Hashable>: ObservableObject {
    @Published private(set) var items: [Item] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var reachedEnd = false
    private var nextPage = 1
    private var generation = 0
    private var fetch: (Int) async throws -> [Item]

    init(fetch: @escaping (Int) async throws -> [Item] = { _ in [] }) { self.fetch = fetch }

    func reset(fetch: @escaping (Int) async throws -> [Item]) async {
        self.fetch = fetch
        generation += 1
        items = []
        errorMessage = nil
        reachedEnd = false
        nextPage = 1
        isLoading = false
        await loadMore()
    }

    func loadMore() async {
        guard !isLoading, !reachedEnd else { return }
        let token = generation
        isLoading = true
        defer { if token == generation { isLoading = false } }
        do {
            let page = try await fetch(nextPage)
            guard token == generation else { return }
            let known = Set(items.map(\.id))
            let fresh = page.filter { !known.contains($0.id) }
            items += fresh
            nextPage += 1
            if fresh.isEmpty { reachedEnd = true }
        } catch is CancellationError {
        } catch {
            guard token == generation else { return }
            errorMessage = items.isEmpty ? String(localized: "加载失败：\(error.localizedDescription)") : nil
            reachedEnd = true
        }
    }
}

// MARK: - 书单

struct XBSBookListHomeView: View {
    let context: XBSCommunityContext
    let onSelectBook: (SearchBookItem) -> Void
    @StateObject private var pager = XBSPagedList<XBSBookList>()
    @State private var selectedCategory: String?
    @State private var keyword = ""
    @State private var activeKeyword: String?

    private var categories: [String] { context.source.bookListCategories }
    private var canSearch: Bool { context.source.action(.searchShudan)?.isConfigured ?? false }

    var body: some View {
        List {
            if canSearch {
                Section {
                    AppSearchBar(text: $keyword, placeholder: String(localized: "搜索书单"), style: .capsule,
                                 textFieldAccessibilityIdentifier: "xbs.bookList.search",
                                 clearAccessibilityLabel: String(localized: "清空书单搜索"),
                                 onSubmit: { Task { await search() } },
                                 onClear: { Task { await clearSearch() } })
                        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                }
            }
            if activeKeyword == nil, categories.count > 1 {
                Section {
                    XBSChipRow(titles: categories, selected: selectedCategory) { category in
                        Task { await select(category) }
                    }
                }
            }
            Section {
                ForEach(pager.items) { list in
                    NavigationLink {
                        XBSBookListDetailView(context: context, list: list, onSelectBook: onSelectBook)
                    } label: {
                        XBSBookListRow(sourceID: context.normalized.alias, list: list)
                    }
                    .task { if list.id == pager.items.last?.id { await pager.loadMore() } }
                }
                XBSPagerFooter(isLoading: pager.isLoading, errorMessage: pager.errorMessage,
                               isEmpty: pager.items.isEmpty && pager.reachedEnd, emptyText: String(localized: "没有书单"))
            }
        }
        .listStyle(.plain)
        .navigationTitle("书单 · \(context.normalized.sourceName)")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard pager.items.isEmpty, !pager.isLoading else { return }
            if let first = categories.first { await select(first) }
        }
    }

    private func select(_ category: String) async {
        selectedCategory = category
        let context = context
        await pager.reset { page in
            try await context.kernel.bookLists(source: context.source, normalized: context.normalized, category: category, page: page)
        }
    }

    private func search() async {
        let text = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return await clearSearch() }
        activeKeyword = text
        let context = context
        await pager.reset { page in
            try await context.kernel.searchBookLists(source: context.source, normalized: context.normalized, keyword: text, page: page)
        }
    }

    private func clearSearch() async {
        keyword = ""
        activeKeyword = nil
        if let category = selectedCategory ?? categories.first { await select(category) } else { await pager.reset { _ in [] } }
    }
}

struct XBSBookListDetailView: View {
    let context: XBSCommunityContext
    let list: XBSBookList
    let onSelectBook: (SearchBookItem) -> Void
    @StateObject private var pager = XBSPagedList<SearchBookItem>()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                XBSBookListRow(sourceID: context.normalized.alias, list: list, expanded: true)
                    .padding(.horizontal, AppSpacing.standard)
                    .padding(.vertical, AppSpacing.small)
                Divider()
                DiscoverBookFeedSection(
                    items: pager.items,
                    isLoading: pager.isLoading,
                    errorMessage: pager.errorMessage,
                    emptyMessage: String(localized: "书单里没有书"),
                    isLoadingMore: pager.isLoading && !pager.items.isEmpty,
                    canLoadMore: !pager.reachedEnd,
                    onLoadMore: { await pager.loadMore() },
                    onReachEnd: { item in if item.id == pager.items.last?.id { await pager.loadMore() } },
                    onRetry: { Task { await reload() } },
                    secondaryActionTitle: nil,
                    onSecondaryAction: nil,
                    onSelectBook: onSelectBook
                )
            }
        }
        .navigationTitle(list.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { if pager.items.isEmpty, !pager.isLoading { await reload() } }
    }

    private func reload() async {
        let context = context
        let list = list
        await pager.reset { page in
            try await context.kernel.bookListBooks(source: context.source, normalized: context.normalized, list: list, page: page)
        }
    }
}

private struct XBSBookListRow: View {
    let sourceID: String
    let list: XBSBookList
    var expanded = false

    var body: some View {
        HStack(alignment: .top, spacing: AppSpacing.standard) {
            if list.cover != nil {
                AppBookCoverView(sourceID: sourceID, coverURL: list.cover, title: list.title)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(list.title)
                    .appFont(size: 16, weight: .semibold)
                    .lineLimit(expanded ? nil : 2)
                if let subtitle = list.subtitle {
                    Text(subtitle).appFont(size: 13).foregroundStyle(.secondary).lineLimit(1)
                }
                if let detail = list.detail {
                    Text(detail).appFont(size: 13).foregroundStyle(.secondary).lineLimit(expanded ? nil : 3)
                }
                if let count = list.count {
                    Text(count).appFont(size: 12).foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 书评

struct XBSBookReviewSheet: View {
    let context: XBSCommunityContext
    let detailURL: String
    let book: [String: String]
    let title: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            XBSReviewListView(context: context, scope: .book(detailURL: detailURL, book: book, title: title))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { dismiss() }
                    }
                }
        }
        .navigationViewStyle(.stack)
    }
}

struct XBSReviewListView: View {
    enum Scope {
        case home
        case book(detailURL: String, book: [String: String], title: String)
    }

    let context: XBSCommunityContext
    let scope: Scope
    @StateObject private var pager = XBSPagedList<XBSReview>()
    @State private var selectedFilter: XBSFilterOption?

    private var filters: [XBSFilterOption] {
        if case .home = scope { return context.source.reviewFilters() }
        return []
    }

    var body: some View {
        List {
            if filters.count > 1 {
                Section {
                    XBSChipRow(titles: filters.map(\.title), selected: selectedFilter?.title) { title in
                        guard let option = filters.first(where: { $0.title == title }) else { return }
                        Task { await load(filter: option) }
                    }
                }
            }
            Section {
                ForEach(pager.items) { review in
                    XBSReviewRow(sourceID: context.normalized.alias, review: review)
                        .task { if review.id == pager.items.last?.id { await pager.loadMore() } }
                }
                XBSPagerFooter(isLoading: pager.isLoading, errorMessage: pager.errorMessage,
                               isEmpty: pager.items.isEmpty && pager.reachedEnd, emptyText: String(localized: "暂无书评"))
            }
        }
        .listStyle(.plain)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task { if pager.items.isEmpty, !pager.isLoading { await load(filter: filters.first) } }
    }

    private var title: String {
        switch scope {
        case .home: return String(localized: "书评 · \(context.normalized.sourceName)")
        case .book(_, _, let title): return String(localized: "《\(title)》书评")
        }
    }

    private func load(filter: XBSFilterOption?) async {
        selectedFilter = filter
        let context = context
        switch scope {
        case .home:
            let value = filter?.value
            await pager.reset { page in
                try await context.kernel.reviewHome(source: context.source, normalized: context.normalized, filter: value, page: page)
            }
        case .book(let detailURL, let book, _):
            await pager.reset { page in
                try await context.kernel.bookReviews(source: context.source, normalized: context.normalized,
                                                     detailURL: detailURL, book: book, page: page)
            }
        }
    }
}

struct XBSReviewRow: View {
    let sourceID: String
    let review: XBSReview
    var isParagraph = false
    @State private var expanded = false

    private var displayTime: String? {
        guard isParagraph, let value = review.time, let seconds = Double(value),
              seconds.isFinite, seconds > 0, seconds < 253402300800 else { return review.time }
        return Date(timeIntervalSince1970: seconds).formatted(date: .abbreviated, time: .shortened)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let avatar = review.avatar {
                    DecodedCoverImageView(sourceID: sourceID, coverURL: avatar, localPath: nil, width: 28, height: 28, cornerRadius: 14) {
                        Circle().fill(Color(.systemGray5))
                    }
                }
                VStack(alignment: .leading, spacing: 1) {
                    if let author = review.author { Text(author).appFont(size: 13, weight: .medium) }
                    if let time = displayTime { Text(time).appFont(size: 11).foregroundStyle(.tertiary) }
                }
                Spacer(minLength: 0)
                if isParagraph, let likes = review.score {
                    Label(likes, systemImage: "hand.thumbsup").appFont(size: 12).foregroundStyle(.secondary)
                }
                if let replies = review.replyCount {
                    Label(replies, systemImage: "bubble.left").appFont(size: 12).foregroundStyle(.secondary)
                }
            }
            if let title = review.title { Text(title).appFont(size: 15, weight: .semibold) }
            if let detail = review.detail {
                Text(detail)
                    .appFont(size: 14)
                    .foregroundStyle(.secondary)
                    .lineLimit(expanded ? nil : 5)
                    .onTapGesture { expanded.toggle() }
            }
        }
        .padding(.vertical, 6)
    }
}

// MARK: - 共用

struct XBSChipRow: View {
    let titles: [String]
    let selected: String?
    let onSelect: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(titles, id: \.self) { title in
                    Button { onSelect(title) } label: {
                        Text(title)
                            .appFont(size: 14, weight: title == selected ? .semibold : .regular)
                            .foregroundStyle(title == selected ? XiangseStyle.accent : .primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color(.systemGray6))
                            .clipShape(Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
        }
        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
    }
}

private struct XBSPagerFooter: View {
    let isLoading: Bool
    let errorMessage: String?
    let isEmpty: Bool
    let emptyText: String

    var body: some View {
        if isLoading {
            HStack { Spacer(); ProgressView(); Spacer() }.listRowSeparator(.hidden)
        } else if let errorMessage {
            Text(errorMessage).appFont(size: 13).foregroundStyle(.secondary).listRowSeparator(.hidden)
        } else if isEmpty {
            Text(emptyText).appFont(size: 13).foregroundStyle(.secondary).listRowSeparator(.hidden)
        }
    }
}

/// 发现页顶部的「书单」「书评」入口：只对配了这些动作的原生香色书源显示。
struct XBSCommunityEntryBar: View {
    let alias: String?
    let onSelectBook: (SearchBookItem) -> Void
    @EnvironmentObject private var container: DependencyContainer
    @State private var context: XBSCommunityContext?

    var body: some View {
        Group {
            if let context, context.source.supportsBookLists || context.source.supportsReviewHome {
                HStack(spacing: AppSpacing.standard) {
                    if context.source.supportsBookLists {
                        NavigationLink {
                            XBSBookListHomeView(context: context, onSelectBook: onSelectBook)
                        } label: {
                            Label("书单", systemImage: "list.bullet.rectangle")
                        }
                        .accessibilityIdentifier("discover.xbs.bookLists")
                    }
                    if context.source.supportsReviewHome {
                        NavigationLink {
                            XBSReviewListView(context: context, scope: .home)
                        } label: {
                            Label("书评", systemImage: "text.bubble")
                        }
                        .accessibilityIdentifier("discover.xbs.reviews")
                    }
                    Spacer(minLength: 0)
                }
                .appFont(size: 14, weight: .medium)
                .foregroundStyle(XiangseStyle.accent)
                .frame(minHeight: 40)
                .padding(.horizontal, AppSpacing.standard)
            }
        }
        .task(id: alias) {
            guard let alias else { context = nil; return }
            context = await XBSCommunityContext.load(alias: alias, container: container)
        }
    }
}
