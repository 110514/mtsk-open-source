//
//  SourceDetailViewModel.swift
//  mtsk
//
//  Created by Codex on 2026/3/20.
//

import Foundation

@MainActor
final class SourceDetailViewModel: ObservableObject {
    @Published private(set) var currentMode: SourceDiscoverMode = .category
    @Published private(set) var categoryEntries: [SourceDiscoverFilterEntry] = []
    @Published private(set) var rankingEntries: [SourceDiscoverFilterEntry] = []
    @Published private(set) var activeEntries: [SourceDiscoverFilterEntry] = []
    @Published private(set) var selectedEntry: SourceDiscoverFilterEntry?
    @Published private(set) var items: [SearchBookItem] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var canLoadMore = false
    @Published private(set) var currentPage = 1
    @Published private(set) var errorMessage: String?
    @Published private(set) var latestReport: SourceRunReport?

    private var entryMap: [String: SourceDiscoverFilterEntry] = [:]
    private var entryActionOverrides: [String: NormalizedSourceAction] = [:]
    private var didResolveEntries = false
    private var entryResolutionTask: Task<[ResolvedDiscoverEntry], Never>?
    private var activeLoadToken = UUID()
    let source: StoredSource
    private let fetchSourceBookWorldUseCase: FetchSourceBookWorldUseCase
    private let discoverEntryResolver: DiscoverEntryResolver

    init(
        source: StoredSource,
        fetchSourceBookWorldUseCase: FetchSourceBookWorldUseCase,
        discoverEntryResolver: DiscoverEntryResolver
    ) {
        self.source = source
        self.fetchSourceBookWorldUseCase = fetchSourceBookWorldUseCase
        self.discoverEntryResolver = discoverEntryResolver
    }

    func loadInitial() async {
        guard items.isEmpty else { return }
        await resolveEntriesIfNeeded()
        guard let first = selectedEntry else {
            errorMessage = "当前书源没有可浏览分类。"
            return
        }
        _ = await selectEntry(first)
    }

    func switchMode() async {
        await resolveEntriesIfNeeded()
        activeLoadToken = UUID()
        isLoading = false
        isLoadingMore = false
        currentMode = currentMode == .category ? .ranking : .category
        activeEntries = currentMode == .category ? categoryEntries : rankingEntries
        selectedEntry = activeEntries.first
        items = []
        resetPagination()
        errorMessage = nil

        guard let firstEntry = selectedEntry else {
            errorMessage = "当前书源没有可用的\(currentMode.title)项。"
            return
        }
        await selectEntry(firstEntry)
    }

    @discardableResult
    func selectEntry(_ entry: SourceDiscoverFilterEntry) async -> Bool {
        await resolveEntriesIfNeeded()
        guard entryMap[entry.id] != nil else {
            errorMessage = "分类配置无效：\(entry.label)"
            return false
        }
        let token = UUID()
        activeLoadToken = token
        isLoadingMore = false
        if let mode = entry.group.mode {
            currentMode = mode
        }
        selectedEntry = entry
        isLoading = true
        errorMessage = nil
        defer { if activeLoadToken == token { isLoading = false } }

        do {
            let output = try await fetchSourceBookWorldUseCase.execute(
                sourceAlias: source.alias,
                category: entry.actionKey,
                filterKey: entry.filterKey,
                filterValue: entry.filterValue,
                extraFilters: entry.additionalFilters,
                preferredGroup: entry.group,
                actionOverride: entryActionOverrides[entry.id],
                allowAutoFallback: false
            )
            // 被新加载取代：本次结果作废，调用方按未恢复处理。
            guard activeLoadToken == token else {
                return false
            }
            items = output.items
            currentPage = 1
            canLoadMore = canLoadMore(after: output)
            latestReport = output.report
            if items.isEmpty {
                errorMessage = emptyResultMessage(from: output)
                return false
            }
            return true
        } catch {
            guard activeLoadToken == token else {
                return false
            }
            items = []
            resetPagination()
            errorMessage = stageMessage(from: error)
            return false
        }
    }

    @discardableResult
    func reloadSelectedEntry() async -> Bool {
        // iOS 16.0–16.3 TaskLocal.withValue 崩溃（详见 SourcePipelineAdmission.withPermit 注释）。
        // 老系统跳过 bypassRead 标记：reload 走默认缓存策略，功能降级不崩。
        if #available(iOS 17.0, *) {
            return await XBSRequestCacheContext.$bypassRead.withValue(true) {
                guard let selectedEntry else {
                    await loadInitial()
                    return errorMessage == nil && !items.isEmpty
                }
                return await selectEntry(selectedEntry)
            }
        } else {
            guard let selectedEntry else {
                await loadInitial()
                return errorMessage == nil && !items.isEmpty
            }
            return await selectEntry(selectedEntry)
        }
    }

    func loadMoreIfNeeded(currentItem item: SearchBookItem) async {
        guard item.id == items.last?.id else { return }
        await loadMore()
    }

    func loadMore() async {
        guard !isLoading else { return }
        guard !isLoadingMore else { return }
        guard canLoadMore else { return }
        guard let entry = selectedEntry else { return }

        let token = activeLoadToken
        let nextPage = currentPage + 1

        isLoadingMore = true
        defer { if activeLoadToken == token { isLoadingMore = false } }

        do {
            let output = try await fetchSourceBookWorldUseCase.execute(
                sourceAlias: source.alias,
                category: entry.actionKey,
                filterKey: entry.filterKey,
                filterValue: entry.filterValue,
                extraFilters: entry.additionalFilters,
                preferredGroup: entry.group,
                actionOverride: entryActionOverrides[entry.id],
                pageIndex: nextPage,
                allowAutoFallback: false
            )
            guard activeLoadToken == token else {
                return
            }

            let existingIDs = Set(items.map(\.id))
            let appended = output.items.filter { !existingIDs.contains($0.id) }
            if appended.isEmpty {
                canLoadMore = false
                return
            }

            items.append(contentsOf: appended)
            currentPage = nextPage
            canLoadMore = canLoadMore(after: output)
            latestReport = output.report
        } catch {
            guard activeLoadToken == token else {
                return
            }
            canLoadMore = false
        }
    }

    private func canLoadMore(after output: FetchSourceBookWorldOutput) -> Bool {
        guard !output.items.isEmpty else { return false }
        return output.bookWorldParseDiagnostics?.blocksAutomaticPagination != true
    }

    private func resolveEntriesIfNeeded() async {
        guard !didResolveEntries else { return }
        if entryResolutionTask == nil {
            entryResolutionTask = Task { await discoverEntryResolver.entries(for: source).orderedLikeXiangse(source) }
        }
        guard let task = entryResolutionTask else { return }
        let resolved = await task.value
        guard !didResolveEntries else { return }
        didResolveEntries = true
        entryResolutionTask = nil
        let entries = resolved.map(\.entry)
        entryActionOverrides = Dictionary(resolved.map { ($0.entry.id, $0.action) }, uniquingKeysWith: { first, _ in first })
        entryMap = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        categoryEntries = entries.filter { $0.group == .category }
        rankingEntries = entries.filter { $0.group == .ranking }
        currentMode = categoryEntries.isEmpty ? .ranking : .category
        activeEntries = currentMode == .category ? categoryEntries : rankingEntries
        selectedEntry = activeEntries.first
    }

    private func stageMessage(from error: Error) -> String {
        let message = SourceUserFacingMessage.sanitize(
            error.localizedDescription,
            fallback: "加载失败，请稍后重试。"
        )
        if message.contains("URL 无效") || message.contains("HTTP") {
            return "书源请求失败：\(message)"
        }
        if message.contains("解析规则不匹配") {
            return "内容解析失败：\(message)"
        }
        return message
    }

    private func emptyResultMessage(from output: FetchSourceBookWorldOutput) -> String {
        let report = output.report
        if looksLikeLoginRedirect(report.finalResponseURL) || looksLikeLoginRedirect(report.requestURL) {
            return "该站点跳转到了登录页，需要先登录后才能浏览。请先完成站点登录，或换一个可公开访问的站点。"
        }
        switch output.bookWorldParseDiagnostics?.parseFailureKind {
        case .invalidXPathPredicate, .jsonRuleMismatch, .unsupportedRule:
            return "当前分类内容解析失败，请更新书源规则。"
        case .apiRejected:
            return "分类接口返回失败，请重试或检查登录与验证状态。"
        case .emptyNodes:
            return "当前分类暂未获取到书籍，可能是页面结构变化或规则不匹配。"
        case .weakFallbackOnly:
            return "当前分类暂无有效内容，请切换分类或更新书源规则。"
        case .emptyConfirmed:
            return "该分类暂无结果。"
        case nil:
            if report.runtimeEngine == "local", report.message?.contains("blockedBySourceStructuralFuse=true") == true {
                return "当前书源分类暂不可用，请切换分类或更新书源规则。"
            }
            // 不再把内部 runner 调试报告（如 page=1、items=xx、legado.bookWorld ...）直接展示给用户；
            // 完整诊断信息保留在书源调试器中。
            return "该分类暂无结果。"
        }
    }

    private func looksLikeLoginRedirect(_ url: String?) -> Bool {
        guard let url = url?.lowercased(), !url.isEmpty else { return false }
        return url.contains("login")
            || url.contains("logging")
            || url.contains("signin")
            || url.contains("member.php?mod=logging")
    }

    private func resetPagination() {
        currentPage = 1
        canLoadMore = false
    }
}

typealias SourceDiscoverMode = DiscoverMode
typealias SourceDiscoverFilterEntry = DiscoverFilterEntry

/// 过滤书源运行器产生的内部技术调试字段（如 `page=1`、`items=xx`、`nodes=` 等），
/// 保留登录、验证、网络失败等面向用户的必要提示；完整技术报告保留在书源调试器中。
enum SourceUserFacingMessage {
    private static let technicalDebugMarkers: [String] = [
        "page=",
        "pages=",
        "items=",
        "nodes=",
        "dropped=",
        "rawItems=",
        "parseFailureKind=",
        "weakFallbackOnly=",
        "blockedBySourceStructuralFuse=",
        "legado.bookWorld",
        "legado.search",
        "legado.js.",
        "fieldError=",
        "ruleSource=",
        "runtimeEngine=",
        "detailURL=",
        "fallbackDetailURL="
    ]

    static func isTechnicalDiagnostic(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return technicalDebugMarkers.contains { trimmed.contains($0) }
    }

    static func sanitize(_ raw: String?, fallback: String) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !isTechnicalDiagnostic(trimmed) else {
            return fallback
        }
        return trimmed
    }
}
