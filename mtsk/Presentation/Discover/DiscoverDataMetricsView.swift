import SwiftUI

/// 「数据」标签自己的统计缓存：按作品读取详情统计并去重，生命周期跟随当前书源/筛选 scope。
/// 列表分页仍复用 `DiscoverCollectionStore`；本对象只负责统计值，方便其他发现布局复用数据排行。
@MainActor
final class DiscoverMetricStore: ObservableObject {
    enum MetricLoadState: Equatable {
        case loading
        case loaded([String: String])
        case failed
    }

    @Published private(set) var metricStates: [String: MetricLoadState] = [:]
    private var scope = ""
    private var generation = 0
    private var metricTasks: [String: Task<Void, Never>] = [:]

    func reset(scope: String) {
        guard scope != self.scope else { return }
        self.scope = scope
        generation &+= 1
        metricStates = [:]
        metricTasks.values.forEach { $0.cancel() }
        metricTasks = [:]
    }

    func state(for itemID: String) -> MetricLoadState? {
        metricStates[itemID]
    }

    /// 生成对作品的统计请求（同一作品复用进行中/已完成的请求）。
    @discardableResult
    func requestStatistics(for item: SearchBookItem, using viewModel: DiscoverViewModel) -> Task<Void, Never>? {
        if let existing = metricTasks[item.id] { return existing }
        if metricStates[item.id] != nil { return nil }
        guard let sourceAlias = viewModel.selectedSource?.alias, item.sourceID == sourceAlias else { return nil }
        let requestGeneration = generation
        metricStates[item.id] = .loading
        let task = Task { @MainActor [weak self] in
            let statistics = await viewModel.fetchBookStatistics(for: item)
            guard let self, requestGeneration == self.generation else { return }
            self.metricStates[item.id] = statistics.map { MetricLoadState.loaded($0) } ?? .failed
            self.metricTasks[item.id] = nil
        }
        metricTasks[item.id] = task
        return task
    }

    func loadMetricStatistics(for item: SearchBookItem, using viewModel: DiscoverViewModel) async {
        await requestStatistics(for: item, using: viewModel)?.value
    }

    /// 本地排序前先读完候选作品的统计；所有请求同时发起，由网络层限制并发连接。
    func loadAllMetricStatistics(for items: [SearchBookItem], using viewModel: DiscoverViewModel) async {
        let tasks = items.compactMap { requestStatistics(for: $0, using: viewModel) }
        for task in tasks {
            await task.value
        }
    }
}

/// 可复用的「数据」排行面板：指标切换、真实数值按需读取、本地排序与加载/空/失败状态。
/// 只依赖 `DiscoverViewModel` 的发现数据接口和传入的集合列表 store，可供其他发现布局复用。
struct DiscoverDataMetricsView: View {
    @ObservedObject var viewModel: DiscoverViewModel
    @ObservedObject var collectionStore: DiscoverCollectionStore
    let scope: String
    let onSelectBook: (SearchBookItem) -> Void

    @StateObject private var metricStore = DiscoverMetricStore()
    @State private var metricEntryID: String?

    init(
        viewModel: DiscoverViewModel,
        collectionStore: DiscoverCollectionStore,
        scope: String,
        onSelectBook: @escaping (SearchBookItem) -> Void
    ) {
        self.viewModel = viewModel
        self.collectionStore = collectionStore
        self.scope = scope
        self.onSelectBook = onSelectBook
    }

    private var entries: [DiscoverFilterEntry] { viewModel.dataEntries }

    var body: some View {
        let selected = entries.first { $0.id == metricEntryID } ?? entries.first
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(entries) { entry in
                        DengxiaChip(title: entry.label, isSelected: entry.id == selected?.id) {
                            metricEntryID = entry.id
                        }
                        .accessibilityIdentifier("dengxia.discover.metric.\(entry.metricKey ?? entry.id)")
                    }
                }
                .padding(.horizontal, 24)
            }
            .padding(.top, 16)
            if let selected {
                Text(Self.caption(for: selected))
                    .appFont(size: 12)
                    .foregroundStyle(InkPaper.inkSecondary)
                    .padding(.horizontal, 24)
                    .padding(.top, 8)
                    .accessibilityIdentifier("dengxia.discover.metric.caption")
                board(selected)
                    .task(id: "\(scope)#\(selected.id)") {
                        await collectionStore.load(selected, using: viewModel, priority: .interactive)
                    }
            }
        }
        .onAppear { metricStore.reset(scope: scope) }
        .onChangeCompat(of: scope) { metricStore.reset(scope: $0) }
    }

    static func caption(for entry: DiscoverFilterEntry) -> String {
        if let note = entry.metricNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            return note
        }
        if entry.localSort == true {
            return String(localized: "在当前列表中按\(entry.label)从高到低 · 数值读取自作品详情")
        }
        return String(localized: "按\(entry.label)从高到低 · 数值读取自作品详情")
    }

    @ViewBuilder
    private func board(_ entry: DiscoverFilterEntry) -> some View {
        let rawItems = collectionStore.items(entry)
        if let rawItems, !rawItems.isEmpty {
            if entry.localSort == true {
                let candidates = Self.localSortCandidates(rawItems, limit: entry.candidateLimit)
                let statesFinished = candidates.allSatisfy { item in
                    switch metricStore.state(for: item.id) {
                    case .loaded, .failed: return true
                    case .loading, .none: return false
                    }
                }
                if statesFinished {
                    let statistics = statisticsByItemID(candidates)
                    let sorted = DiscoverMetricRanking.sorted(
                        items: candidates,
                        statistics: statistics,
                        metricKey: entry.metricKey ?? ""
                    )
                    rows(sorted, entry: entry)
                } else {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在按\(entry.label)统计…")
                            .appFont(size: 13)
                            .foregroundStyle(InkPaper.inkSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 44)
                    .accessibilityIdentifier("dengxia.discover.metric.localSorting")
                    .task(id: "\(scope)#\(entry.id)#local") {
                        await metricStore.loadAllMetricStatistics(for: candidates, using: viewModel)
                    }
                }
            } else {
                rows(rawItems, entry: entry)
            }
        } else if case .loaded = collectionStore.rows[entry.id] {
            Text("这个数据榜暂时没有书").appFont(size: 13).foregroundStyle(InkPaper.inkSecondary)
                .frame(maxWidth: .infinity).padding(.top, 60)
        } else if case .failed = collectionStore.rows[entry.id] {
            Text("数据榜没有取到，下拉可重试").appFont(size: 13).foregroundStyle(InkPaper.inkSecondary)
                .frame(maxWidth: .infinity).padding(.top, 60)
        } else {
            ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
        }
    }

    /// 本地排序只统计前 `limit` 个候选（candidateLimit ≤ 0 或未设为全部）。
    private static func localSortCandidates(_ items: [SearchBookItem], limit: Int?) -> [SearchBookItem] {
        guard let limit, limit > 0, items.count > limit else { return items }
        return Array(items.prefix(limit))
    }

    private func statisticsByItemID(_ items: [SearchBookItem]) -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        for item in items {
            if case .loaded(let statistics) = metricStore.state(for: item.id) {
                result[item.id] = statistics
            }
        }
        return result
    }

    private func rows(_ items: [SearchBookItem], entry: DiscoverFilterEntry) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                row(item, rank: index + 1, entry: entry)
                if index < items.count - 1 {
                    Rectangle().fill(InkPaper.hairline).frame(height: 0.5)
                }
            }
        }
        .padding(.vertical, 4)
        .modifier(DengxiaGlassCard())
        .padding(.horizontal, 16)
        .padding(.top, 14)
    }

    private func row(_ item: SearchBookItem, rank: Int, entry: DiscoverFilterEntry) -> some View {
        Button { onSelectBook(item) } label: {
            HStack(spacing: 12) {
                Text("\(rank)")
                    .dengxiaTitle(size: 17, bold: rank <= 3)
                    .foregroundStyle(rank <= 3 ? Dengxia.link : InkPaper.inkTertiary)
                    .frame(width: 26, alignment: .leading)
                DengxiaCover(sourceID: item.sourceID, coverURL: item.cover, title: item.bookName,
                             width: 42, height: 58, cornerRadius: 5, shadow: false)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.bookName).appFont(size: 15, weight: .medium)
                        .foregroundStyle(InkPaper.ink).lineLimit(1)
                    if let meta = Self.meta(item) {
                        Text(meta).appFont(size: 12).foregroundStyle(InkPaper.inkSecondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                value(item, entry: entry)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(AppPressableButtonStyle())
        .accessibilityIdentifier("dengxia.discover.metric.row.\(entry.metricKey ?? entry.id).\(item.id)")
        .task(id: "\(scope)#\(entry.id)#\(item.id)") {
            await metricStore.loadMetricStatistics(for: item, using: viewModel)
        }
    }

    @ViewBuilder
    private func value(_ item: SearchBookItem, entry: DiscoverFilterEntry) -> some View {
        switch metricStore.state(for: item.id) {
        case .loaded(let statistics):
            if let key = entry.metricKey,
               let raw = statistics[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                Text(DiscoverMetricRanking.formattedValue(raw))
                    .appFont(size: 15, weight: .semibold)
                    .foregroundStyle(InkPaper.ink)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .frame(maxWidth: 100, alignment: .trailing)
                    .accessibilityLabel("\(entry.label) \(raw)")
            } else {
                unavailable(entry)
            }
        case .failed:
            unavailable(entry)
        case .loading, .none:
            ProgressView()
                .scaleEffect(0.7)
                .frame(width: 24, height: 24, alignment: .trailing)
                .accessibilityLabel("正在读取\(entry.label)")
        }
    }

    private func unavailable(_ entry: DiscoverFilterEntry) -> some View {
        Text("—")
            .appFont(size: 15)
            .foregroundStyle(InkPaper.inkTertiary)
            .frame(minWidth: 24, alignment: .trailing)
            .accessibilityLabel("\(entry.label) 暂无")
    }

    private static func meta(_ item: SearchBookItem) -> String? {
        let parts = [item.author, item.status, item.category].compactMap { $0?.nonEmptySingleLine }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
