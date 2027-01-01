//
//  SearchBooksUseCase.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation

enum SearchSourceTypeFilter: String, CaseIterable, Identifiable, Codable {
    case all = "all"
    case text = "text"
    case comic = "comic"
    case audio = "audio"
    case video = "video"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            return "全部(不推荐)"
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

    static func fromPersistedValue(_ value: String?) -> SearchSourceTypeFilter {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let trimmed, !trimmed.isEmpty else {
            // 目标 App 的“不过滤”项没有 kv_value，这里兼容成 all。
            return .all
        }
        return SearchSourceTypeFilter(rawValue: trimmed) ?? .text
    }

    func matches(sourceType: String) -> Bool {
        guard self != .all else { return true }
        return sourceType
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == rawValue
    }
}

enum SearchResultFilterMode: String, CaseIterable, Identifiable, Codable {
    case noFilter = "0"
    case exactMatch = "2"
    case containsKeyword = "1"
    case authorContains = "3"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .noFilter:
            return String(localized: "不过滤")
        case .exactMatch:
            return String(localized: "匹配关键字")
        case .containsKeyword:
            return String(localized: "包含关键字(推荐)")
        case .authorContains:
            return String(localized: "按作者")
        }
    }

    static func fromPersistedValue(_ value: String?) -> SearchResultFilterMode {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return SearchResultFilterMode(rawValue: trimmed ?? "") ?? .noFilter
    }

    var usesXBSKeywordPrefilter: Bool {
        switch self {
        case .noFilter, .authorContains:
            return false
        case .containsKeyword, .exactMatch:
            return true
        }
    }
}

struct SearchBooksResponse {
    let items: [SearchBookItem]
    let rawItems: [SearchBookItem]
    let sourceReports: [SourceRunReport]
    let page: Int
    let skippedWebViewSourceCount: Int
    /// Whether the source returned results that can justify requesting another page.
    let hasMore: Bool
    /// Enabled sources before scope filtering (session diagnostics).
    let enabledSourceCount: Int
    /// Sources actually scheduled after scope filtering and exclusions.
    let targetSourceCount: Int
    /// Sources served from the recommendation result cache (no request sent).
    let cachedSourceCount: Int

    init(
        items: [SearchBookItem],
        rawItems: [SearchBookItem] = [],
        sourceReports: [SourceRunReport],
        page: Int,
        skippedWebViewSourceCount: Int,
        enabledSourceCount: Int = 0,
        targetSourceCount: Int = 0,
        cachedSourceCount: Int = 0,
        hasMore: Bool? = nil
    ) {
        self.items = items
        self.rawItems = rawItems.isEmpty ? items : rawItems
        self.sourceReports = sourceReports
        self.page = page
        self.skippedWebViewSourceCount = skippedWebViewSourceCount
        self.hasMore = hasMore ?? !items.isEmpty
        self.enabledSourceCount = enabledSourceCount
        self.targetSourceCount = targetSourceCount
        self.cachedSourceCount = cachedSourceCount
    }
}

/// 对标安卓 SearchModel.CallBack — 搜索进度回调协议
protocol SearchProgressObserver: Sendable {
    /// 书源已选定、第一批请求发出之前调用，带上这一轮要跑多少个源。
    /// 搜索页用它把「转圈」变成「已搜索 N/M 个书源」——86 个源的全源搜索要 40–120 秒，
    /// 没有分母的话用户无从判断还要等多久。
    func searchStarted(targetSourceCount: Int) async
    /// 每批书源完成时调用（对标安卓 onSearchSuccess）
    /// - Parameters:
    ///   - items: 当前已去重、三梯队排序的累积结果
    ///   - reports: 当前已完成书源的运行报告
    func searchProgressUpdated(_ items: [SearchBookItem], reports: [SourceRunReport]) async
    /// 包含未去重原始条目的流式进度回调
    func searchProgressUpdated(_ items: [SearchBookItem], rawItems: [SearchBookItem], reports: [SourceRunReport]) async
    /// 全部搜索完成（对标安卓 onSearchFinish）
    func searchFinished(isEmpty: Bool, hasMore: Bool) async
    /// 搜索被取消（对标安卓 onSearchCancel）
    func searchCancelled(reason: String?) async
}

extension SearchProgressObserver {
    func searchProgressUpdated(_ items: [SearchBookItem], rawItems: [SearchBookItem], reports: [SourceRunReport]) async {
        await searchProgressUpdated(items, reports: reports)
    }

    func searchStarted(targetSourceCount: Int) async {}
}

/// 默认空实现，允许调用方只关注需要的回调
struct NoOpSearchProgressObserver: SearchProgressObserver {
    func searchProgressUpdated(_ items: [SearchBookItem], reports: [SourceRunReport]) async {}
    func searchProgressUpdated(_ items: [SearchBookItem], rawItems: [SearchBookItem], reports: [SourceRunReport]) async {}
    func searchFinished(isEmpty: Bool, hasMore: Bool) async {}
    func searchCancelled(reason: String?) async {}
}

enum SearchSchedulingPolicy {
    static let progressInterval: TimeInterval = 0.35

    static func concurrency(configured: Int, thermalState: ProcessInfo.ThermalState) -> Int {
        // 过热只往下收；正常温度下完全尊重用户配置的并发数。
        switch thermalState {
        case .critical: return 1
        case .serious: return max(1, min(configured, 2))
        default: return max(1, configured)
        }
    }

    /// WebView 源同时最多几个：每个都是一个真实的 WKWebView，内存和主线程都贵。
    /// 内存 4 GB 档（系统报约 3.6 GiB 起）的机型放到 3 个；SE 这类 2–3 GB 的保持 2 个。
    /// 10-28 真机（13 Pro Max，6 GB）：普通源 55 秒就跑完，剩下 78 个 WebView 源两个两个排到第 164 秒。
    static func webViewLaneLimit(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
        physicalMemory >= 3_500 * 1_024 * 1_024 ? 3 : 2
    }

    /// 一个源最多等多久。真机实测（10-28，906 源搜「斗破」）：成功的 285 个香色源里只有 1 个超过 8 秒，
    /// 而 106 个跑满 20 秒后被取消、一条结果都没有，白占了 81% 的并发名额时间。
    /// 全局搜索里普通源只等 10 秒；WebView 要先加载页面，单源搜索是用户点名要的，这两种仍按原来的 15–20 秒。
    static func perSourceTimeout(
        requestTimeout: TimeInterval,
        isSingleSource: Bool,
        usesWebView: Bool,
        latencyMs: Int? = nil
    ) -> TimeInterval {
        let patient = max(min(requestTimeout, 20), 15)
        if isSingleSource || usesWebView { return patient }
        // 全局搜索：已知很快的源 8 秒就放行，慢源仍按原来的 10 秒，不因一次慢就掐断。
        return SourceLatencyPolicy.adaptedTimeout(min(patient, 10), latencyMs: latencyMs)
    }

    /// 失败报告的前缀：`[blocked]` 被拦、`[empty]` 站点正常但没搜到、其余 `[fail]`。
    /// 健康记录只认 `[fail]`：真机 10-28 的日志里「列表为空」占了香色搜索失败的一大半，
    /// 多半只是这个站没有这本书，算作失败的话，冷门书搜几次就能把好源标红、排到最后。
    static func taggedFailureMessage(for error: Error, outcome: SourceExecutionOutcome) -> String {
        if outcome == .blocked { return "[blocked] \(error.localizedDescription)" }
        if isNoResults(error) { return "[empty] \(error.localizedDescription)" }
        return "[fail] \(error.localizedDescription)"
    }

    /// 两个内核「请求成功、但列表里一本也没有」时抛的错。
    /// Legado 这条也包括字段映射没命中（规则坏了）；区分不了，宁可不记账，也不误标。
    static func isNoResults(_ error: Error) -> Bool {
        if case XBSActionError.invalidResponse(let reason) = error { return reason == "列表为空" }
        if case ReaderError.parserFailure(let message) = error { return message.hasPrefix("legado.search：书籍列表为空") }
        return false
    }

    /// 推荐等聚合场景的书源采样窗口：源不多时全跑（不牺牲覆盖），
    /// 源很多时只跑排序靠前的一窗，`offset` 轮换让「换一批」换到不同源；
    /// WebView 源在窗内封顶（单源成本高、车道只有 2–3 个），空位由普通源补。
    /// 纯函数供单测锁定上限与轮换语义。
    static func sampleWindow<Source>(
        _ ranked: [Source],
        limit: Int,
        offset: Int,
        isWebView: (Source) -> Bool,
        webViewCap: Int = 8,
        fullRunThreshold: Int = 120
    ) -> [Source] {
        guard limit > 0, ranked.count > fullRunThreshold, ranked.count > limit else { return ranked }
        let start = ((offset % ranked.count) + ranked.count) % ranked.count
        let rotated = Array(ranked[start...]) + Array(ranked[..<start])
        var picked: [Source] = []
        var webViewCount = 0
        var deferredWebView: [Source] = []
        for source in rotated {
            if picked.count >= limit { break }
            if isWebView(source) {
                if webViewCount >= webViewCap {
                    deferredWebView.append(source)
                    continue
                }
                webViewCount += 1
            }
            picked.append(source)
        }
        // 普通源不足填满窗口时，用暂缓的 WebView 源补位（仍不超 limit）。
        for source in deferredWebView where picked.count < limit {
            picked.append(source)
        }
        return picked
    }

    /// 排序：连续失败到阈值的源（站点管理里已标红）整体排到最后，只是晚点轮到，不跳过。
    /// 传入 `effectiveScores` 时由 `EffectiveSourceScore` 主导排队（客观测信誉 + 用户亲和 + 镜像折叠，
    /// 写源人 weight 退化为 0...1 同分微调）；未传入时保持原比较器供纯逻辑单测使用。
    static func rank<Source: SearchRankable>(
        _ sources: [Source],
        usage: [String: Int],
        flagged: Set<String> = [],
        latencies: [String: Int] = [:],
        effectiveScores: [String: SourceIntelligenceScorer.EffectiveSourceScore] = [:]
    ) -> [Source] {
        // Normalize once per source, rather than rematerializing a full source
        // (including its scripts) for every sort comparison.
        sources.map {
            (
                source: $0,
                alias: $0.searchRankAlias,
                weight: $0.searchRankWeight,
                flagged: flagged.contains($0.searchRankAlias),
                speed: SourceLatencyPolicy.speed(for: latencies[$0.searchRankAlias]).rawValue,
                effective: effectiveScores[$0.searchRankAlias]
            )
        }.sorted {
            if $0.flagged != $1.flagged { return !$0.flagged }
            if let lhsScore = $0.effective, let rhsScore = $1.effective {
                return SourceIntelligenceScorer.isPreferred(lhsScore, over: rhsScore)
            }
            // 慢源仍会跑，只是晚点排队：一个慢站不该长期占住前面的并发名额。
            if $0.speed != $1.speed { return $0.speed < $1.speed }
            if $0.weight != $1.weight { return $0.weight > $1.weight }
            let lhsUsage = usage[$0.alias, default: 0]
            let rhsUsage = usage[$1.alias, default: 0]
            if lhsUsage != rhsUsage { return lhsUsage > rhsUsage }
            return $0.alias.localizedStandardCompare($1.alias) == .orderedAscending
        }.map { $0.source }
    }
}

/// 搜索关键词的繁简异体字：简体输入给繁体候选，繁体输入给简体候选，无差异返回 nil。
enum SearchKeywordVariant {
    static func alternate(for keyword: String) -> String? {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let traditional = ChineseConverter.simplifiedToTraditional(trimmed)
        if traditional != trimmed { return traditional }
        let simplified = ChineseConverter.traditionalToSimplified(trimmed)
        if simplified != trimmed { return simplified }
        return nil
    }
}

struct SearchBooksUseCase {
    private let environment: AppEnvironment
    private let sourceRepository: SourceRepositoryProtocol
    private let workflow: SourceReadingWorkflow
    private let deduplicator: SearchResultDeduplicator
    /// Set by the container; per-search summaries land in exports when present.
    private let appLogger: AppLogger?
    private let progressRepository: (any ProgressRepositoryProtocol)?
    private let readingStatsRepository: (any ReadingStatsRepositoryProtocol)?
    private let userDefaults: UserDefaults
    /// 累计每个源的连续失败次数，供站点管理页标出「搜索屡次失败」。nil 时不记账。
    private let healthStore: SourceSearchHealthStore?
    /// 记下哪些源的结果完全一样（同一个站换了域名），供站点管理提示「每组留一个」。nil 时不记。
    private let mirrorStore: SourceMirrorStore?
    /// 成功请求的耗时记忆：慢源排后面，快源早释放名额。失败/超时不写。
    private let latencyStore: SourceLatencyStore
    /// 推荐管线专用搜索结果短缓存（关键词+书源，10 分钟 TTL）。
    /// 仅 execute 传 maxTargetSources 时读写，普通搜索行为不变。
    private let recommendationResultCache: RecommendationSearchResultCache

    init(
        environment: AppEnvironment,
        sourceRepository: SourceRepositoryProtocol,
        runner: SourceActionRunning,
        deduplicator: SearchResultDeduplicator,
        appLogger: AppLogger? = nil,
        progressRepository: (any ProgressRepositoryProtocol)? = nil,
        readingStatsRepository: (any ReadingStatsRepositoryProtocol)? = nil,
        userDefaults: UserDefaults = .standard,
        healthStore: SourceSearchHealthStore? = nil,
        mirrorStore: SourceMirrorStore? = nil,
        latencyStore: SourceLatencyStore = .shared,
        recommendationResultCache: RecommendationSearchResultCache = .shared
    ) {
        self.environment = environment
        self.sourceRepository = sourceRepository
        self.workflow = SourceReadingWorkflow(runner: runner, environment: environment)
        self.deduplicator = deduplicator
        self.appLogger = appLogger
        self.progressRepository = progressRepository
        self.readingStatsRepository = readingStatsRepository
        self.userDefaults = userDefaults
        self.healthStore = healthStore
        self.mirrorStore = mirrorStore
        self.latencyStore = latencyStore
        self.recommendationResultCache = recommendationResultCache
    }

    /// 获取所有启用书源中出现过的可用分组列表
    func fetchAvailableGroups() async throws -> [String] {
        let enabledSources = try await sourceRepository.fetchSummaries().filter(\.isEnabled)
        var seen = Set<String>()
        var groups: [String] = []
        for source in enabledSources {
            for part in SourceGroupTags.parse(source.group) where seen.insert(part).inserted {
                groups.append(part)
            }
        }
        return groups.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// 针对单个书源执行搜索（用于单源快速重试与恢复）
    func executeSingleSource(
        sourceID: String,
        keyword: String,
        page: Int = 1,
        resultFilter: SearchResultFilterMode = .containsKeyword
    ) async throws -> (items: [SearchBookItem], report: SourceRunReport) {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ReaderError.emptySearchKeyword
        }
        let storedSource: StoredSource
        if let resolved = try await sourceRepository.resolveExecutionSource(alias: sourceID) {
            storedSource = resolved
        } else if let fetched = try await sourceRepository.fetchSource(alias: sourceID) {
            storedSource = fetched
        } else {
            throw ReaderError.invalidSource("未找到指定书源：\(sourceID)")
        }
        let perSourceTimeout = SearchSchedulingPolicy.perSourceTimeout(
            requestTimeout: environment.requestTimeout,
            isSingleSource: true,
            usesWebView: false
        )
        do {
            let (items, report) = try await runSearchWithVariantFallback(
                source: storedSource.normalized,
                keyword: trimmed,
                page: max(page, 1),
                resultFilter: resultFilter,
                timeout: perSourceTimeout
            )
            return (items, report)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let outcome = SourceExecutionOutcomeClassifier.classify(error)
            let taggedMessage = SearchSchedulingPolicy.taggedFailureMessage(for: error, outcome: outcome)
            if let appLogger {
                await appLogger.log(
                    "search single failed: sourceID=\(storedSource.alias) keyword=\(trimmed) outcome=\(outcome == .blocked ? "blocked" : "fail") error=\(error.localizedDescription)",
                    category: .search,
                    level: .warning
                )
            }
            let report = SourceRunReport(
                sourceID: storedSource.alias,
                sourceName: storedSource.source.sourceName,
                actionID: storedSource.normalized.searchBook.actionID,
                success: false,
                runtimeEngine: "http",
                requestURL: nil,
                resolvedSourceAlias: storedSource.alias,
                message: taggedMessage,
                elapsedMs: 0
            )
            return ([], report)
        }
    }

    /// 支持 SearchScope 的统一多源流式搜索方法
    ///
    /// - Parameter excludingSourceIDs: resume path — sources that already
    ///   reported in this session are not executed again; their results stay.
    func execute(
        keyword: String,
        scope: SearchScope,
        resultFilter: SearchResultFilterMode = .noFilter,
        page: Int = 1,
        observer: SearchProgressObserver = NoOpSearchProgressObserver(),
        excludingSourceIDs: Set<String> = [],
        publishFirstNonemptyImmediately: Bool = false,
        maxTargetSources: Int? = nil,
        sourceWindowOffset: Int = 0,
        maxItemsPerSource: Int? = nil,
        recallBudget: RecommendationRecallBudget? = nil
    ) async throws -> SearchBooksResponse {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ReaderError.emptySearchKeyword
        }
        let searchPage = max(page, 1)
        // 各阶段耗时进日志：真机上「点了搜索要等几秒」要能分清是取书源、排序，还是第一个源慢。
        let startedAt = ProcessInfo.processInfo.systemUptime
        func elapsedMs(since start: TimeInterval = startedAt) -> Int {
            Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }

        // 只取调度用的几列，完整规则等每个源开搜时再解（SE 上一次解完九百多个源要数秒）。
        let enabledSources = try await sourceRepository.fetchSearchCandidates()
        let loadSourcesMs = elapsedMs()
        guard !enabledSources.isEmpty else {
            throw ReaderError.invalidSource("当前没有可用书源，请先导入并启用书源")
        }

        let executionPool = try filterSources(enabledSources, for: scope)
        let isSingleSourceSearch = scope.isSingleSource
        let prioritizeUsedSources = userDefaults.object(forKey: "search.prioritizeUsedSources") as? Bool != false
        var usage: [String: Int] = [:]
        var usageByAlias: [String: RecentSourceUsage] = [:]
        var durationByAlias: [String: SourceDurationTotal] = [:]
        if prioritizeUsedSources {
            if let recentUsage = try? await progressRepository?.fetchRecentSourceUsage(limit: 2_000) {
                usageByAlias = recentUsage
                usage = recentUsage.mapValues(\.usageCount)
            }
            if let readingStatsRepository {
                let calendar = Calendar.current
                let now = Date()
                let dayKeys = (0..<90).compactMap { calendar.date(byAdding: .day, value: -$0, to: now) }
                    .map { ReadingSessionTiming.dayKey(for: $0, calendar: calendar) }
                durationByAlias = (try? await readingStatsRepository.fetchSourceDurationTotals(dayKeys: dayKeys)) ?? [:]
            }
        }
        try Task.checkCancellation()
        let latencies = latencyStore.latencies(for: executionPool.map(\.alias))
        let effectiveScores = SourceIntelligenceLiveScores.scores(
            for: executionPool.map {
                SourceIntelligenceLiveScores.EntryInput(
                    alias: $0.alias,
                    rawWeight: $0.weight,
                    latencyMsOverride: latencies[$0.alias]
                )
            },
            usageByAlias: usageByAlias,
            durationByAlias: durationByAlias,
            affinityEnabled: prioritizeUsedSources,
            defaults: userDefaults,
            healthStore: healthStore ?? .shared,
            latencyStore: latencyStore,
            mirrorStore: mirrorStore ?? .shared
        )
        let rankedAll = SearchSchedulingPolicy.rank(
            executionPool,
            usage: usage,
            flagged: healthStore?.flaggedAliases() ?? [],
            latencies: latencies,
            effectiveScores: effectiveScores
        )
            .filter { !excludingSourceIDs.contains($0.alias) }
        // 推荐聚合传 maxTargetSources 时采样一窗源；普通搜索不传、行为不变。
        // 采样叠加镜像去重（同域名同规则只跑代表 + 实测同后端组）、健康分排序
        // （成功率/连续失败/延迟，快稳优先）、死源跳过 + 半开探测（每轮至多
        // 2 个、按上次失败时间轮换）与域名分组轮换，底层仍是 sampleWindow
        // 的窗口/轮换/WebView 封顶语义。
        let rankedSources: [SearchSourceCandidate]
        if let limit = maxTargetSources {
            let health = healthStore?.healthByAlias() ?? [:]
            rankedSources = RecommendationSourceSampling.select(
                rankedAll,
                limit: limit,
                offset: sourceWindowOffset,
                alias: { $0.alias },
                mirrorKey: { candidate in
                    RecommendationSourceSampling.mirrorKey(
                        host: RecommendationSourceSampling.host(of: candidate.bookSourceUrl),
                        searchActionID: candidate.searchActionID,
                        ruleEngine: candidate.ruleEngine,
                        sourceType: candidate.sourceType
                    )
                },
                mirrorGroups: mirrorStore?.groups(among: rankedAll.map(\.alias)) ?? [],
                groupKey: { candidate in
                    RecommendationSourceSampling.groupKey(
                        host: RecommendationSourceSampling.host(of: candidate.bookSourceUrl),
                        sourceType: candidate.sourceType,
                        alias: candidate.alias
                    )
                },
                healthScore: { candidate in
                    if let effective = effectiveScores[candidate.alias] {
                        return min(1.0, max(0.0, effective.totalScore / 130.0))
                    }
                    let record = health[candidate.alias]
                    return SourceHealthScore.score(
                        consecutiveFailures: record?.consecutiveFailures ?? 0,
                        successRate: record?.successRate,
                        sampleCount: record?.sampleCount ?? 0,
                        latencyMs: latencies[candidate.alias]
                    )
                },
                isDead: { candidate in
                    SourceHealthScore.isDead(
                        consecutiveFailures: health[candidate.alias]?.consecutiveFailures ?? 0
                    )
                },
                isWebView: { $0.usesWebViewForSearch },
                lastFailureAt: { health[$0.alias]?.lastFailureAt },
                sampleCount: { health[$0.alias]?.sampleCount ?? 0 }
            )
        } else {
            rankedSources = rankedAll
        }
        if rankedSources.isEmpty {
            // Resume path with nothing left: not an error, just no work.
            guard excludingSourceIDs.isEmpty else {
                return SearchBooksResponse(
                    items: [],
                    rawItems: [],
                    sourceReports: [],
                    page: searchPage,
                    skippedWebViewSourceCount: 0,
                    enabledSourceCount: enabledSources.count,
                    targetSourceCount: 0
                )
            }
            throw ReaderError.invalidSource("当前没有可用于搜索的书源")
        }
        // 两条车道并行：普通源一条（用户配置的并发数），WebView 源一条（webViewLaneLimit()）。
        // 原来是两批先后跑，WebView 源要等最后一个普通源超时才开始——真机上空等 12–13 秒，
        // 906 源时第一个 WebView 源排到第 118 秒。
        // 推荐召回传预算时两条车道合计封顶（每路 8）：四路并行全局峰值约 32，
        // 不再照抄普通搜索的 32/路；普通搜索不传预算、并发完全不变。
        let thermalState = ProcessInfo.processInfo.thermalState
        let httpCandidates = rankedSources.filter { !$0.usesWebViewForSearch }
        let webViewCandidates = rankedSources.filter { $0.usesWebViewForSearch }
        let configuredHTTP = SearchSchedulingPolicy.concurrency(
            configured: environment.maxSearchConcurrency, thermalState: thermalState
        )
        let configuredWebView = SearchSchedulingPolicy.concurrency(
            configured: SearchSchedulingPolicy.webViewLaneLimit(), thermalState: thermalState
        )
        let laneLimits = recallBudget?.laneLimits(
            configuredHTTP: configuredHTTP,
            configuredWebView: configuredWebView,
            hasWebViewCandidates: !webViewCandidates.isEmpty
        ) ?? (http: configuredHTTP, webView: configuredWebView)
        var lanes: [SearchLane] = isSingleSourceSearch
            ? [SearchLane(kind: .http, candidates: rankedSources, limit: 1)]
            : [
                SearchLane(kind: .http, candidates: httpCandidates, limit: laneLimits.http),
                SearchLane(kind: .webView, candidates: webViewCandidates, limit: laneLimits.webView)
            ]
        let skippedWebViewSourceCount = 0
        if let appLogger {
            await appLogger.log(
                "search start: keyword=\(trimmed) targets=\(rankedSources.count)"
                    + " concurrency=\(lanes.filter { !$0.sources.isEmpty }.map(\.limit).reduce(0, +))"
                    + " loadSources=\(loadSourcesMs)ms ready=\(elapsedMs())ms",
                category: .search
            )
        }
        await observer.searchStarted(targetSourceCount: rankedSources.count)

        var accumulatedRawItems: [SearchBookItem] = []
        var allReports: [SourceRunReport] = []
        var hasAnySuccess = false
        var lastProgressAt: TimeInterval?
        var firstResultLogged = false
        var didPublishNonemptyResults = false
        var timedOutCount = 0
        var cachedHitCount = 0
        var earlyStopReason: String?
        let earlyStopFlag = SearchEarlyStopFlag()
        var mirrorSignatures: [String: String] = [:]
        var searchMetadataBatch: [String: [SearchBookItem]] = [:]
        /// 截止时仍在飞且已跑满大半个截止期的慢源（候选 + 已耗时）：
        /// 任务组 break 后子任务的 [skipped] 结果被丢弃，这里在 break 前
        /// 登记，组外合成 [slow] 报告记健康账 + 负缓存。候选够量早停
        /// （sufficient）不登记——那不是慢的证据。
        var deadlineSlowSources: [(candidate: SearchSourceCandidate, elapsed: TimeInterval)] = []

        try await withThrowingTaskGroup(of: SearchExecutionResult.self) { group in
            var nextIndex = 0
            // 在飞登记（仅推荐预算时）：index → 候选与开跑时刻。
            // 只在任务组父任务里读写（enqueue/收结果同线程），子任务不碰。
            var inFlight: [Int: (candidate: SearchSourceCandidate, startedAt: TimeInterval)] = [:]

            func collectDeadlineSlowSources() {
                guard let recallBudget else { return }
                let now = ProcessInfo.processInfo.systemUptime
                // 临截止才开跑的源不算慢：至少跑满截止期的 3/4 仍无结果
                // 才记慢失败，避免补位源被误伤降分。
                let threshold = recallBudget.deadline * 0.75
                for entry in inFlight.values {
                    let elapsed = now - entry.startedAt
                    if elapsed >= threshold {
                        deadlineSlowSources.append((entry.candidate, elapsed))
                    }
                }
                inFlight.removeAll()
            }

            func enqueue(lane laneIndex: Int) -> Bool {
                guard let source = lanes[laneIndex].takeNext() else { return false }
                let index = nextIndex
                nextIndex += 1
                if recallBudget != nil {
                    inFlight[index] = (source, ProcessInfo.processInfo.systemUptime)
                }
                let policyTimeout = SearchSchedulingPolicy.perSourceTimeout(
                    requestTimeout: environment.requestTimeout,
                    isSingleSource: isSingleSourceSearch,
                    usesWebView: lanes[laneIndex].kind == .webView,
                    latencyMs: latencies[source.alias]
                )
                // 推荐召回预算收紧单源超时（慢源尾巴不等 10 秒）；普通搜索不传预算不变。
                let timeout = recallBudget?.cappedTimeout(policyTimeout) ?? policyTimeout
                // 推荐结果缓存只在采样分支启用；普通搜索（含单源/翻页）不读不写。
                let resultCache = maxTargetSources != nil && searchPage == 1
                    ? recommendationResultCache : nil
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        if let resultCache,
                           let cached = resultCache.outcome(
                               keyword: trimmed, alias: source.alias,
                               fingerprint: RecommendationSearchResultCache.fingerprint(for: source)
                           ) {
                            // 命中免请求（含失败/空结果负缓存）；elapsedMs 0 不写延迟记忆，
                            // [cached] 标记让健康记账不把命中算作新的成功/失败证据。
                            return SearchExecutionResult(
                                index: index,
                                lane: laneIndex,
                                items: cached.items,
                                report: SourceRunReport(
                                    sourceID: source.alias,
                                    sourceName: source.name,
                                    actionID: source.searchActionID,
                                    success: !cached.isNegative,
                                    runtimeEngine: "http",
                                    requestURL: nil,
                                    resolvedSourceAlias: source.alias,
                                    message: cached.isNegative ? "[cached-fail]" : "[cached]",
                                    elapsedMs: 0
                                ),
                                timedOut: false
                            )
                        }
                        guard let stored = try await sourceRepository.loadSearchSource(source) else {
                            // 规则解不出来（或刚被停用、删除）：记一条失败并负缓存，短时不重试。
                            resultCache?.storeNegative(
                                keyword: trimmed, alias: source.alias,
                                fingerprint: RecommendationSearchResultCache.fingerprint(for: source)
                            )
                            return SearchExecutionResult(
                                index: index,
                                lane: laneIndex,
                                items: [],
                                report: SourceRunReport(
                                    sourceID: source.alias,
                                    sourceName: source.name,
                                    actionID: source.searchActionID,
                                    success: false,
                                    runtimeEngine: "http",
                                    requestURL: nil,
                                    resolvedSourceAlias: source.alias,
                                    message: "书源规则无法读取",
                                    elapsedMs: 0
                                ),
                                timedOut: false
                            )
                        }
                        try Task.checkCancellation()
                        let success = try await runSearchWithVariantFallback(
                            source: stored.normalized,
                            keyword: trimmed,
                            page: searchPage,
                            resultFilter: resultFilter,
                            timeout: timeout
                        )
                        if let resultCache {
                            if success.1.success {
                                resultCache.store(
                                    success.0, keyword: trimmed, alias: source.alias,
                                    fingerprint: RecommendationSearchResultCache.fingerprint(for: source)
                                )
                            } else {
                                // 成功返回但报告为失败（空结果等）同样负缓存，短时不重打。
                                resultCache.storeNegative(
                                    keyword: trimmed, alias: source.alias,
                                    fingerprint: RecommendationSearchResultCache.fingerprint(for: source)
                                )
                            }
                        }
                        try Task.checkCancellation()
                        return SearchExecutionResult(index: index, lane: laneIndex, items: success.0, report: success.1, timedOut: false)
                    } catch is CancellationError {
                        // 召回预算早停触发的取消不是用户取消：转成跳过结果，
                        // 让任务组正常收尾并保留已到候选；外部取消照常抛出。
                        if earlyStopFlag.isTriggered {
                            return SearchExecutionResult(
                                index: index,
                                lane: laneIndex,
                                items: [],
                                report: SourceRunReport(
                                    sourceID: source.alias,
                                    sourceName: source.name,
                                    actionID: source.searchActionID,
                                    success: true,
                                    runtimeEngine: "http",
                                    requestURL: nil,
                                    resolvedSourceAlias: source.alias,
                                    message: "[skipped] early-stop",
                                    elapsedMs: 0
                                ),
                                timedOut: false
                            )
                        }
                        throw CancellationError()
                    } catch {
                        let outcome = SourceExecutionOutcomeClassifier.classify(error)
                        let taggedMessage = SearchSchedulingPolicy.taggedFailureMessage(for: error, outcome: outcome)
                        // 失败/超时/无结果负缓存（被拦需用户处理登录验证，不缓存）：
                        // 同关键词短时重复不再把这批源全量重打。
                        if let resultCache, outcome != .blocked {
                            resultCache.storeNegative(
                                keyword: trimmed, alias: source.alias,
                                fingerprint: RecommendationSearchResultCache.fingerprint(for: source)
                            )
                        }
                        return SearchExecutionResult(
                            index: index,
                            lane: laneIndex,
                            items: [],
                            report: SourceRunReport(
                                sourceID: source.alias,
                                sourceName: source.name,
                                actionID: source.searchActionID,
                                success: false,
                                runtimeEngine: "http",
                                requestURL: nil,
                                resolvedSourceAlias: source.alias,
                                message: taggedMessage,
                                elapsedMs: 0
                            ),
                            timedOut: error is SearchSourceTimeoutError
                        )
                    }
                }
                return true
            }

            for laneIndex in lanes.indices {
                for _ in 0 ..< lanes[laneIndex].limit {
                    guard enqueue(lane: laneIndex) else { break }
                }
            }
            // 召回预算截止哨兵：所有在途源都慢时也要到点收尾，
            // 不能等某个结果回来才检查截止时间。lane = -1 标识哨兵。
            if let recallBudget {
                group.addTask {
                    try? await Task.sleep(
                        nanoseconds: UInt64(recallBudget.deadline * 1_000_000_000)
                    )
                    return SearchExecutionResult(
                        index: -1,
                        lane: -1,
                        items: [],
                        report: SourceRunReport(
                            sourceID: "", sourceName: "", actionID: "",
                            success: true, runtimeEngine: "http", requestURL: nil,
                            resolvedSourceAlias: "", message: "[skipped] deadline",
                            elapsedMs: 0
                        ),
                        timedOut: false
                    )
                }
            }

            while let result = try await group.next() {
                // 截止哨兵到达：截断慢源尾巴，保留已到候选；
                // 在飞慢源先登记，组外记 [slow] 健康账。
                if result.lane == -1 {
                    earlyStopReason = "deadline"
                    collectDeadlineSlowSources()
                    earlyStopFlag.trigger()
                    group.cancelAll()
                    break
                }
                inFlight[result.index] = nil
                if result.timedOut { timedOutCount += 1 }
                if (result.report.message ?? "").hasPrefix("[cached") {
                    cachedHitCount += 1
                }
                let isSkipped = (result.report.message ?? "").hasPrefix("[skipped]")
                if mirrorStore != nil, !isSingleSourceSearch, searchPage == 1,
                   let signature = SourceMirrorStore.signature(of: result.items) {
                    mirrorSignatures[result.report.sourceID] = signature
                }
                var filtered = Self.applyPerSourceFilter(result.items, keyword: trimmed, mode: resultFilter)
                // 聚合推荐只需每源头部结果；封顶避免单源刷屏撑大累积池与去重成本。
                if let maxItemsPerSource, filtered.count > maxItemsPerSource {
                    filtered = Array(filtered.prefix(maxItemsPerSource))
                }
                accumulatedRawItems.append(contentsOf: filtered)
                // 单路候选硬封顶：超出部分不进合并/去重/排序。
                if let recallBudget, accumulatedRawItems.count > recallBudget.maxItems {
                    accumulatedRawItems = Array(
                        accumulatedRawItems.prefix(recallBudget.cappedCount(accumulatedRawItems.count))
                    )
                }
                if !isSkipped {
                    allReports.append(result.report)
                }
                if result.report.success, result.report.elapsedMs > 0 {
                    latencyStore.record(alias: result.report.sourceID, elapsedMs: result.report.elapsedMs)
                }
                if !result.items.isEmpty {
                    hasAnySuccess = true
                    let isCachedReport = (result.report.message ?? "").hasPrefix("[cached")
                    if searchPage == 1, !isCachedReport, !isSkipped {
                        searchMetadataBatch[result.report.sourceID] = result.items
                    }
                }
                if !firstResultLogged, !filtered.isEmpty {
                    firstResultLogged = true
                    let source = result.report.sourceID
                    let ms = elapsedMs()
                    let done = allReports.count
                    if let appLogger {
                        await appLogger.log("search first result: \(ms)ms from=\(source) after \(done) sources", category: .search)
                    }
                    PerfTrace.mark("search.first", "ms=\(ms) after=\(done) targets=\(rankedSources.count) single=\(isSingleSourceSearch)")
                }

                try Task.checkCancellation()
                // 召回预算：候选已够或到截止时间即早停，不再补源、不等慢源尾巴；
                // 全部源已报告时同样收尾（不等截止哨兵）。
                if let recallBudget,
                   recallBudget.shouldStop(
                       elapsed: TimeInterval(elapsedMs()) / 1000,
                       accumulatedItems: accumulatedRawItems.count
                   ) {
                    earlyStopReason = accumulatedRawItems.count >= recallBudget.sufficientItems
                        ? "sufficient" : "deadline"
                    if earlyStopReason == "deadline" {
                        collectDeadlineSlowSources()
                    }
                    earlyStopFlag.trigger()
                    group.cancelAll()
                    break
                }
                if recallBudget != nil, allReports.count >= rankedSources.count {
                    earlyStopFlag.trigger()
                    group.cancelAll()
                    break
                }
                // 谁空出名额就补谁的车道，两条车道互不等待。
                if !isSkipped {
                    _ = enqueue(lane: result.lane)
                }
                let now = ProcessInfo.processInfo.systemUptime
                // Merge at the producer: UI throttling alone still performs
                // a full dedup/sort for every source in a burst.
                let needsFirstResults = publishFirstNonemptyImmediately
                    && !didPublishNonemptyResults
                    && !filtered.isEmpty
                let intervalElapsed = lastProgressAt == nil
                    || now - (lastProgressAt ?? 0) >= SearchSchedulingPolicy.progressInterval
                if needsFirstResults || intervalElapsed {
                    lastProgressAt = now
                    let incrementalDeduplicated = deduplicator.mergeSearchResults(
                        accumulatedRawItems, keyword: trimmed, mode: resultFilter
                    )
                    await observer.searchProgressUpdated(
                        incrementalDeduplicated, rawItems: accumulatedRawItems, reports: allReports
                    )
                    if !incrementalDeduplicated.isEmpty {
                        didPublishNonemptyResults = true
                    }
                }
            }
        }
        try Task.checkCancellation()

        // 截止慢源记账：合成 [slow] 失败报告进 allReports，健康记账
        // （连续计数 + 成功率）与日志口径与普通失败一致、消息可区分；
        // 同步负缓存，同关键词短时不重打。截止后刚成功并已入正缓存的
        // 源不误伤（子任务在取消检查前已写缓存）。
        if !deadlineSlowSources.isEmpty {
            let resultCache = maxTargetSources != nil && searchPage == 1
                ? recommendationResultCache : nil
            for slow in deadlineSlowSources {
                let fingerprint = RecommendationSearchResultCache.fingerprint(for: slow.candidate)
                if let resultCache,
                   let cached = resultCache.outcome(
                       keyword: trimmed, alias: slow.candidate.alias, fingerprint: fingerprint
                   ), !cached.isNegative, !cached.items.isEmpty {
                    continue
                }
                resultCache?.storeNegative(
                    keyword: trimmed, alias: slow.candidate.alias, fingerprint: fingerprint
                )
                timedOutCount += 1
                allReports.append(SourceRunReport(
                    sourceID: slow.candidate.alias,
                    sourceName: slow.candidate.name,
                    actionID: slow.candidate.searchActionID,
                    success: false,
                    runtimeEngine: "http",
                    requestURL: nil,
                    resolvedSourceAlias: slow.candidate.alias,
                    message: "[slow] deadline",
                    elapsedMs: Int(slow.elapsed * 1000)
                ))
            }
        }

        let finalDeduplicated = deduplicator.mergeSearchResults(
            accumulatedRawItems,
            keyword: trimmed,
            mode: resultFilter
        )

        await observer.searchProgressUpdated(
            finalDeduplicated, rawItems: accumulatedRawItems, reports: allReports
        )
        let isEmpty = finalDeduplicated.isEmpty
        let supportsEmptyFilteredPage = resultFilter == .authorContains && !Self.authorSearchKey(trimmed).isEmpty
        let hasMore = hasAnySuccess && (!isEmpty || supportsEmptyFilteredPage)
        await observer.searchFinished(isEmpty: isEmpty, hasMore: hasMore)
        PerfTrace.mark("search.done", "ms=\(elapsedMs()) targets=\(rankedSources.count) items=\(finalDeduplicated.count) single=\(isSingleSourceSearch) page=\(searchPage)")

        // 只看第一页：翻页时没有下一页的源报错是正常的。整轮都没结果多半是断网，不记账。
        if searchPage == 1, hasAnySuccess {
            healthStore?.record(reports: allReports)
            mirrorStore?.record(signatures: mirrorSignatures)
            if !searchMetadataBatch.isEmpty {
                SourceExecutionSignalsStore.shared.recordSearchMetadataBatch(searchMetadataBatch)
                SourceTaxonomyStore.shared.recordRuntimeOutputsBatch(
                    searchMetadataBatch.mapValues { items in
                        items.prefix(20).map { (category: $0.category, desc: $0.desc, sourceType: $0.sourceType) }
                    }
                )
            }
        }

        if let appLogger {
            let failedReports = allReports.filter { !$0.success }
            let blockedAliases = failedReports
                .filter { ($0.message ?? "").hasPrefix("[blocked]") }
                .prefix(5)
                .map(\.sourceID)
            let emptyCount = failedReports.filter { ($0.message ?? "").hasPrefix("[empty]") }.count
            let failedAliases = failedReports
                .filter { SourceSearchHealthStore.countsAsFailure($0) }
                .prefix(5)
                .map(\.sourceID)
            var summary = "search finish: keyword=\(trimmed) targets=\(rankedSources.count) items=\(finalDeduplicated.count) total=\(elapsedMs())ms"
                + " lanes=" + lanes.map { "\($0.kind.rawValue):\($0.sources.count)/\($0.limit)" }.joined(separator: ",")
                + " timedOut=\(timedOutCount) empty=\(emptyCount)"
            if let earlyStopReason {
                summary += " earlyStop=\(earlyStopReason) slow=\(deadlineSlowSources.count)"
            }
            if !failedReports.isEmpty {
                summary += " failed=\(failedReports.count)"
            }
            if !blockedAliases.isEmpty {
                summary += " blocked=[\(blockedAliases.joined(separator: ","))]"
            }
            if !failedAliases.isEmpty {
                summary += " failedAliases=[\(failedAliases.joined(separator: ","))]"
            }
            // 卡顿复现时的证据：闸门里还压着谁、压了多久。
            let admission = SourcePipelineAdmission.shared.snapshot()
            if admission.inFlight > 0 || admission.waiting > 0 {
                summary += " admission=\(admission.inFlight)/\(admission.limit) waiting=\(admission.waiting)"
                if let holder = admission.longestHolder, let held = admission.longestHold {
                    summary += " longest=\(holder)@\(String(format: "%.1f", held))s"
                }
            }
            await appLogger.log(summary, category: .search, level: hasAnySuccess ? .info : .warning)
        }

        return SearchBooksResponse(
            items: finalDeduplicated,
            rawItems: accumulatedRawItems,
            sourceReports: allReports,
            page: searchPage,
            skippedWebViewSourceCount: skippedWebViewSourceCount,
            enabledSourceCount: enabledSources.count,
            targetSourceCount: rankedSources.count,
            cachedSourceCount: cachedHitCount,
            hasMore: hasMore
        )
    }

    /// 向后兼容的执行重载
    func execute(
        keyword: String,
        sourceTypeFilter: SearchSourceTypeFilter = .all,
        resultFilter: SearchResultFilterMode = .noFilter,
        preferredSourceAlias: String? = nil,
        page: Int = 1,
        observer: SearchProgressObserver = NoOpSearchProgressObserver()
    ) async throws -> SearchBooksResponse {
        let scope: SearchScope
        if let preferredAlias = preferredSourceAlias?.trimmingCharacters(in: .whitespacesAndNewlines), !preferredAlias.isEmpty {
            scope = .single(sourceID: preferredAlias, sourceName: "")
        } else if sourceTypeFilter != .all {
            scope = .type(sourceTypeFilter)
        } else {
            scope = .all
        }
        return try await execute(
            keyword: keyword,
            scope: scope,
            resultFilter: resultFilter,
            page: page,
            observer: observer
        )
    }

    /// 简繁自动补搜开关（默认开启）：原词没有可用结果时，用另一字形再搜一次。
    static let autoVariantFallbackDefaultsKey = "search.autoVariantFallback"

    private var autoVariantFallbackEnabled: Bool {
        userDefaults.object(forKey: Self.autoVariantFallbackDefaultsKey) as? Bool != false
    }

    /// 单次搜索请求：套上单源超时与 XBS 关键词预筛开关。
    private func runSearchAttempt(
        source: NormalizedBookSource,
        keyword: String,
        page: Int,
        usesXBSKeywordPrefilter: Bool,
        timeout: TimeInterval
    ) async throws -> ([SearchBookItem], SourceRunReport) {
        let workflow = self.workflow
        return try await withSearchSourceTimeout(seconds: timeout) {
            try await workflow.search(source: source, keyword: keyword, page: page,
                                      usesXBSKeywordPrefilter: usesXBSKeywordPrefilter)
        }
    }

    /// 搜索请求 + 简繁异体字回退：原词没有可用结果（空列表、过滤后为空，或抛「列表为空」）时，
    /// 用另一字形再搜一次；补搜仍为空或失败时保留原结果 / 原错误。
    /// 超时、被拦、规则错误不补搜；每次请求各自计超时。
    private func runSearchWithVariantFallback(
        source: NormalizedBookSource,
        keyword: String,
        page: Int,
        resultFilter: SearchResultFilterMode,
        timeout: TimeInterval
    ) async throws -> ([SearchBookItem], SourceRunReport) {
        let usesPrefilter = resultFilter.usesXBSKeywordPrefilter
        let variant = autoVariantFallbackEnabled ? SearchKeywordVariant.alternate(for: keyword) : nil
        do {
            let primary = try await runSearchAttempt(
                source: source,
                keyword: keyword,
                page: page,
                usesXBSKeywordPrefilter: usesPrefilter,
                timeout: timeout
            )
            guard primary.1.success,
                  !Self.hasUsableSearchResults(primary.0, keyword: keyword, resultFilter: resultFilter),
                  let variant else {
                return primary
            }
            if let fallback = try await runVariantFallback(
                source: source,
                variant: variant,
                page: page,
                resultFilter: resultFilter,
                timeout: timeout
            ) {
                return fallback
            }
            return primary
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard SearchSchedulingPolicy.isNoResults(error), let variant else { throw error }
            if let fallback = try await runVariantFallback(
                source: source,
                variant: variant,
                page: page,
                resultFilter: resultFilter,
                timeout: timeout
            ) {
                return fallback
            }
            throw error
        }
    }

    /// 用异体字补搜一次；仍没有可用结果或失败返回 nil（取消照常抛出）。
    private func runVariantFallback(
        source: NormalizedBookSource,
        variant: String,
        page: Int,
        resultFilter: SearchResultFilterMode,
        timeout: TimeInterval
    ) async throws -> ([SearchBookItem], SourceRunReport)? {
        do {
            let result = try await runSearchAttempt(
                source: source,
                keyword: variant,
                page: page,
                usesXBSKeywordPrefilter: resultFilter.usesXBSKeywordPrefilter,
                timeout: timeout
            )
            guard Self.hasUsableSearchResults(result.0, keyword: variant, resultFilter: resultFilter) else {
                return nil
            }
            let marker = "简繁补搜(\(variant))"
            let message = [result.1.message, marker].compactMap { $0 }.joined(separator: " · ")
            if let appLogger {
                await appLogger.log(
                    "search variant fallback hit: source=\(source.alias) variant=\(variant) page=\(page) items=\(result.0.count)",
                    category: .search
                )
            }
            return (result.0, result.1.replacingMessage(message))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    /// 该源这次返回的条目里有没有能通过当前过滤方式的结果。
    private static func hasUsableSearchResults(
        _ items: [SearchBookItem],
        keyword: String,
        resultFilter: SearchResultFilterMode
    ) -> Bool {
        !applyPerSourceFilter(items, keyword: keyword, mode: resultFilter).isEmpty
    }

    private func filterSources(_ sources: [SearchSourceCandidate], for scope: SearchScope) throws -> [SearchSourceCandidate] {
        switch scope {
        case .all:
            return sources
        case .group(let groupName):
            let target = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
            let matched = sources.filter { source in
                SourceGroupTags.parse(source.group).contains(target)
            }
            guard !matched.isEmpty else {
                throw ReaderError.invalidSource("分组“\(groupName)”下没有可用书源")
            }
            return matched
        case .single(let sourceID, let sourceName):
            let targetID = sourceID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let source = sources.first(where: {
                $0.alias == targetID || $0.bookSourceUrl == targetID
            }) else {
                let name = sourceName.isEmpty ? targetID : sourceName
                throw ReaderError.invalidSource("书源“\(name)”不可用，请检查书源设置")
            }
            return [source]
        case .type(let typeFilter):
            let matched = sources.filter { typeFilter.matches(sourceType: $0.sourceType) }
            guard !matched.isEmpty else {
                throw ReaderError.invalidSource("当前类型过滤下没有可用书源：\(typeFilter.title)")
            }
            return matched
        }
    }

    /// Per-source 精准过滤（对标安卓 WebBook.searchBookAwait 的 filter 参数）
    ///
    /// 安卓逻辑（SearchModel.kt:94-97）：
    /// ```kotlin
    /// filter = { name, author ->
    ///     !precision || name.contains(searchKey) || author.contains(searchKey)
    /// }
    /// ```
    /// 即 precision=true 时只保留 name/author 包含关键字的结果
    static func applyPerSourceFilter(
        _ items: [SearchBookItem],
        keyword: String,
        mode: SearchResultFilterMode
    ) -> [SearchBookItem] {
        switch mode {
        case .noFilter:
            return items
        case .containsKeyword:
            let nk = normalizeForCompare(keyword)
            return items.filter { item in
                normalizeForCompare(item.bookName).contains(nk)
                    || normalizeForCompare(item.author ?? "").contains(nk)
            }
        case .exactMatch:
            let nk = normalizeForCompare(keyword)
            return items.filter { item in
                normalizeForCompare(item.bookName) == nk
                    || normalizeForCompare(item.author ?? "") == nk
            }
        case .authorContains:
            let authorQuery = authorSearchKey(keyword)
            guard !authorQuery.isEmpty else { return [] }
            return items.filter { authorSearchKey($0.author).contains(authorQuery) }
        }
    }

    fileprivate static func authorSearchKey(_ text: String?) -> String {
        bookAuthorMatchText(text)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    static func searchableAuthorQuery(_ rawAuthor: String?) -> String? {
        guard let rawAuthor else { return nil }
        let trimmed = rawAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withoutPrefix = trimmed.replacingOccurrences(
            of: #"^\s*作\s*者\s*[:：]\s*"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !withoutPrefix.isEmpty, !SearchBookCoversUseCase.isUnknownAuthor(withoutPrefix) else {
            return nil
        }
        return withoutPrefix
    }

    static func normalizeForCompare(_ text: String) -> String {
        TextMatchNormalizer.canonical(text)
    }
}

extension SearchResultDeduplicator {
    func mergeSearchResults(
        _ items: [SearchBookItem], keyword: String, mode: SearchResultFilterMode
    ) -> [SearchBookItem] {
        guard mode == .authorContains else { return deduplicate(items, keyword: keyword, mode: mode) }
        let matchingAuthors = SearchBooksUseCase.applyPerSourceFilter(items, keyword: keyword, mode: mode)
        let merged = deduplicate(matchingAuthors, keyword: keyword, mode: .noFilter)
        let authorQuery = SearchBooksUseCase.authorSearchKey(keyword)
        var exact: [SearchBookItem] = []
        var partial: [SearchBookItem] = []
        for item in merged {
            if SearchBooksUseCase.authorSearchKey(item.author) == authorQuery {
                exact.append(item)
            } else {
                partial.append(item)
            }
        }
        return exact + partial
    }
}

/// 召回预算早停标记：区分「预算截断触发的取消」与外部取消，
/// 前者转成跳过结果保留已到候选，后者照常抛出。
private final class SearchEarlyStopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var triggered = false

    var isTriggered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return triggered
    }

    func trigger() {
        lock.lock()
        triggered = true
        lock.unlock()
    }
}

private struct SearchExecutionResult {
    let index: Int
    let lane: Int
    let items: [SearchBookItem]
    let report: SourceRunReport
    let timedOut: Bool
}

/// 一条搜索车道：按排好的顺序逐个放源，同时最多 `limit` 个在跑。
/// 排序只看别名和权重：完整书源和搜索候选都能排。
protocol SearchRankable {
    var searchRankAlias: String { get }
    var searchRankWeight: Int { get }
}

extension StoredSource: SearchRankable {
    var searchRankAlias: String { alias }
    var searchRankWeight: Int { normalized.weight }
}

extension SearchSourceCandidate: SearchRankable {
    var searchRankAlias: String { alias }
    var searchRankWeight: Int { weight }
}

struct SearchLane {
    enum Kind: String { case http, webView }

    let kind: Kind
    let sources: [SearchSourceCandidate]
    let limit: Int
    private var cursor = 0

    init(kind: Kind, candidates: [SearchSourceCandidate], limit: Int) {
        self.kind = kind
        self.sources = candidates
        self.limit = max(1, min(limit, max(candidates.count, 1)))
    }

    init(kind: Kind, sources: [StoredSource], limit: Int) {
        self.init(kind: kind, candidates: sources.map(SearchSourceCandidate.init), limit: limit)
    }

    mutating func takeNext() -> SearchSourceCandidate? {
        guard cursor < sources.count else { return nil }
        defer { cursor += 1 }
        return sources[cursor]
    }
}

struct SearchSourceTimeoutError: LocalizedError, Sendable {
    let seconds: TimeInterval

    init(seconds: TimeInterval = 30) {
        self.seconds = seconds
    }

    var errorDescription: String? {
        let rounded = max(1, Int(seconds.rounded()))
        return "搜索超时，未在 \(rounded) 秒内返回结果"
    }
}

/// 超时后立刻放行并取消、抛下仍在跑的操作，不再等它返回。
/// 结构化任务组会等所有子任务结束才返回；某个书源卡在不响应取消的同步调用里时，
/// 旧实现的超时形同虚设，并发名额永久被占，全局搜索就停在原地。
func withSearchSourceTimeout<T: Sendable>(
    seconds: TimeInterval,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let race = SearchTimeoutRace<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let work = Task {
                do { race.finish(.success(try await operation())) }
                catch { race.finish(.failure(error)) }
            }
            // 计时器不走 Task.sleep：书源脚本在协作线程池上同步阻塞时，sleep 自己都排不上线程，
            // 超时会迟到甚至不来（见 docs/KERNEL_MIGRATION_AND_HANG_AUDIT_2026-10-24.md）。
            // 边界：GCD 能保证「按时判超时并取消工作任务」，但调用方的续体仍要等一个空闲的协作线程
            // 才能恢复——池子不被占满这件事由 SourcePipelineAdmission 保证，两者缺一不可。
            // 回归：SourcePipelineAdmissionTests 的两条超时用例。
            let timer = DispatchWorkItem {
                race.finish(.failure(SearchSourceTimeoutError(seconds: seconds)))
            }
            DispatchQueue.global(qos: .userInitiated)
                .asyncAfter(deadline: .now() + max(0.1, seconds), execute: timer)
            race.install(continuation: continuation) {
                work.cancel()
                timer.cancel()
            }
        }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}

private final class SearchTimeoutRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var cleanup: (() -> Void)?
    private var pending: Result<T, Error>?
    private var finished = false

    func install(continuation: CheckedContinuation<T, Error>, cleanup: @escaping () -> Void) {
        lock.lock()
        if let pending {
            finished = true
            lock.unlock()
            cleanup()
            continuation.resume(with: pending)
            return
        }
        self.continuation = continuation
        self.cleanup = cleanup
        lock.unlock()
    }

    func finish(_ result: Result<T, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        guard let continuation else {
            // 先于 install 到达（例如已取消）：暂存，install 时立刻兑现。
            if pending == nil { pending = result }
            lock.unlock()
            return
        }
        finished = true
        let cleanup = self.cleanup
        self.continuation = nil
        self.cleanup = nil
        lock.unlock()
        cleanup?()
        continuation.resume(with: result)
    }
}

/// Fired only by the check watchdog itself. Never confused with
/// `CancellationError`, which means the surrounding task was cancelled
/// (user stop, system expiry) — a cancelled check is not a source verdict.
struct SourceCheckTimeoutError: Error, Sendable {
    let seconds: TimeInterval
}

struct SourceCheckStageReport: Codable, Hashable {
    let stage: String
    let outcome: SourceCheckOutcome
    let message: String?
    /// Milliseconds since the previous stage report (nil when untracked).
    let elapsedMs: Double?

    init(stage: String, outcome: SourceCheckOutcome, message: String? = nil, elapsedMs: Double? = nil) {
        self.stage = stage
        self.outcome = outcome
        self.message = message
        self.elapsedMs = elapsedMs
    }
}

struct SourceCheckResult: Codable, Hashable, Identifiable {
    var id: String { sourceAlias }

    let sourceAlias: String
    let sourceName: String
    let keyword: String
    let outcome: SourceCheckOutcome
    let failureGroup: String?
    let stages: [SourceCheckStageReport]
    /// Which depth produced this verdict (nil = unknown/legacy). Row badges
    /// use it so a quick-mode pass reads "搜索通过" instead of "可用".
    var checkMode: SourceCheckMode? = nil
    /// Present only when this verdict atomically disabled its checked revision.
    var didAutoDisable: Bool? = nil
    var checkedAt: Date? = nil

    /// Matches the failures reported by the batch, including timeouts and blocked checks.
    var countsAsFailure: Bool {
        switch outcome {
        case .fail, .blocked: return true
        case .success: return failureGroup != nil
        case .skipped, .cancelled: return false
        }
    }
}

struct SourceCheckOptions: Codable, Hashable, Sendable {
    var checkSearch: Bool
    var checkDiscovery: Bool
    var checkInfo: Bool
    var checkCategory: Bool
    var checkContent: Bool
    var mode: SourceCheckMode

    init(
        checkSearch: Bool = true,
        checkDiscovery: Bool = true,
        checkInfo: Bool = true,
        checkCategory: Bool = true,
        checkContent: Bool = true,
        mode: SourceCheckMode = .full
    ) {
        self.checkSearch = checkSearch
        self.checkDiscovery = checkDiscovery
        self.checkInfo = checkInfo
        self.checkCategory = checkCategory
        self.checkContent = checkContent
        self.mode = mode
    }
}

/// Detection depth. Quick answers "can it search", reading samples one book
/// end-to-end, full runs both search and discovery flows with custom stages.
enum SourceCheckMode: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case quick
    case reading
    case full

    var id: String { rawValue }

    var title: String {
        switch self {
        case .quick:
            return "快速"
        case .reading:
            return "阅读"
        case .full:
            return "完整"
        }
    }

    var subtitle: String {
        switch self {
        case .quick:
            return "仅搜索首屏"
        case .reading:
            return "抽一本书读首章"
        case .full:
            return "搜索与发现全链路"
        }
    }
}

struct SourceCheckService {
    private let sourceRepository: SourceRepositoryProtocol
    private let workflow: SourceReadingWorkflow
    private let defaultKeyword: String
    private let timeout: TimeInterval
    private let options: SourceCheckOptions

    init(
        sourceRepository: SourceRepositoryProtocol,
        workflow: SourceReadingWorkflow,
        defaultKeyword: String = "我的",
        timeout: TimeInterval = 180,
        options: SourceCheckOptions = SourceCheckOptions()
    ) {
        self.sourceRepository = sourceRepository
        self.workflow = workflow
        self.defaultKeyword = defaultKeyword
        self.timeout = timeout
        self.options = options
    }

    /// Health checks must remain non-interactive. These Legado APIs open a
    /// browser or wait for a user to finish a login/captcha flow, so executing
    /// them from a batch check would leave the app and suspend the whole run.
    static func interactiveBrowserHint(in source: NormalizedBookSource) -> String? {
        let encoded = try? JSONEncoder().encode(source)
        let sourceText = encoded.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let lowercased = sourceText.lowercased()
        let hints = [
            ("startbrowserawait", "startBrowserAwait"),
            ("startbrowser", "startBrowser"),
            ("showbrowser", "showBrowser"),
            ("startbrowserdp", "startBrowserDp"),
            ("getverificationcode", "getVerificationCode")
        ]
        return hints.first { lowercased.contains($0.0) }?.1
    }

    /// Owns stage reports for one check run. A reference type (instead of an
    /// inout array) so reports survive throws, watchdog timeouts, and
    /// cancellation: `checkAndUpdate` reads `snapshot()` after any exit.
    final class SourceCheckStageCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var reports: [SourceCheckStageReport] = []
        private var lastTick: Date

        init(now: Date = Date()) {
            lastTick = now
        }

        func report(stage: String, outcome: SourceCheckOutcome, message: String? = nil) {
            let now = Date()
            lock.lock()
            reports.append(
                SourceCheckStageReport(
                    stage: stage,
                    outcome: outcome,
                    message: message,
                    elapsedMs: now.timeIntervalSince(lastTick) * 1000
                )
            )
            lastTick = now
            lock.unlock()
        }

        /// 拒绝访问会抛错，调用方只有在成功返回后才记录正常阶段。
        /// 在这里记录真正中断的阶段，不保存登录地址等请求信息。
        func run<T>(_ stage: String, _ operation: () async throws -> T) async throws -> T {
            do {
                return try await operation()
            } catch {
                if !Task.isCancelled, SourceExecutionOutcomeClassifier.classify(error) == .blocked {
                    report(stage: stage, outcome: .blocked, message: "访问受限")
                }
                throw error
            }
        }

        func snapshot() -> [SourceCheckStageReport] {
            lock.lock()
            defer { lock.unlock() }
            return reports
        }
    }

    func checkAndUpdate(source: StoredSource, autoDisable: Bool = false) async -> SourceCheckResult {
        var result: SourceCheckResult
        if let browserHint = Self.interactiveBrowserHint(in: source.normalized) {
            // Static preflight only: the source was NOT checked. This must not
            // look like a confirmed login requirement and must not touch the
            // source's groups.
            result = SourceCheckResult(
                sourceAlias: source.alias,
                sourceName: source.source.sourceName,
                keyword: checkKeyword(for: source),
                outcome: .skipped,
                failureGroup: nil,
                stages: [
                    SourceCheckStageReport(
                        stage: "preflight",
                        outcome: .skipped,
                        message: "未自动检测：包含交互式能力（\(browserHint)），需人工验证"
                    )
                ]
            )
            return result
        }
        let collector = SourceCheckStageCollector()
        do {
            result = try await withTimeout(seconds: timeout) {
                try await checkFlow(source: source, collector: collector)
            }
        } catch is SourceCheckTimeoutError {
            // Genuine watchdog timeout: keeps the historical verdict/group,
            // now with the stages completed before the deadline attached.
            result = failureResult(
                source: source,
                keyword: checkKeyword(for: source),
                group: "校验超时",
                error: SourceCheckTimeoutError(seconds: timeout),
                stages: collector.snapshot()
            )
        } catch is CancellationError {
            // User stop / system expiry / offline suspension: not a verdict.
            // Keep partial stages for diagnosis, leave groups untouched.
            result = SourceCheckResult(
                sourceAlias: source.alias,
                sourceName: source.source.sourceName,
                keyword: checkKeyword(for: source),
                outcome: .cancelled,
                failureGroup: nil,
                stages: collector.snapshot()
            )
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                return nonVerdict(source: source, outcome: .cancelled, stages: collector.snapshot())
            }
            if Self.isTransientNetworkFailure(error) {
                return nonVerdict(source: source, outcome: .skipped, stages: collector.snapshot(),
                                  message: "网络异常，未判定书源失效，请网络恢复后重试")
            }
            let group = failureGroup(for: error, fallback: "网站失效")
            result = failureResult(
                source: source,
                keyword: checkKeyword(for: source),
                group: group,
                error: error,
                stages: collector.snapshot()
            )
        }

        // Cancelled / skipped checks carry no verdict: never rewrite groups.
        guard result.outcome == .success || result.outcome == .fail else {
            return result
        }
        guard !Task.isCancelled else {
            return nonVerdict(source: source, outcome: .cancelled, stages: result.stages)
        }
        let group = SourceCheckGroupUpdater.updatedGroup(
            source.source.sourceGroup, failureGroup: result.failureGroup,
            validatedStages: Set(result.stages.filter { $0.outcome == .success }.map(\.stage)),
            mode: options.mode
        )
        let disable = autoDisable && source.source.enable != 0 && SourceCheckAutoDisablePolicy.shouldDisable(result: result)
        do {
            guard try await sourceRepository.commitSourceCheck(source: source, group: group.isEmpty ? nil : group, disable: disable) else {
                return nonVerdict(source: source, outcome: .skipped, stages: result.stages,
                                  message: "书源已变更或删除，丢弃旧检测结果")
            }
            if disable { result.didAutoDisable = true }
        } catch {
            return nonVerdict(source: source, outcome: error is CancellationError ? .cancelled : .skipped,
                              stages: result.stages, message: "检测结果未保存")
        }
        return result
    }

    private func nonVerdict(source: StoredSource, outcome: SourceCheckOutcome,
                            stages: [SourceCheckStageReport], message: String? = nil) -> SourceCheckResult {
        SourceCheckResult(sourceAlias: source.alias, sourceName: source.source.sourceName,
                          keyword: checkKeyword(for: source), outcome: outcome, failureGroup: nil,
                          stages: stages + (message.map { [SourceCheckStageReport(stage: "check", outcome: outcome, message: $0)] } ?? []))
    }

    private static func isTransientNetworkFailure(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return urlError.code != .timedOut
        }
        // Some transports wrap URL errors in ReaderError and lose the code.
        // An ambiguous network failure is not evidence that rules are broken.
        if case ReaderError.networkFailure(let message) = error {
            let lower = message.lowercased()
            if lower.contains("timeout") || message.contains("超时") { return false }
            if SourceExecutionOutcomeClassifier.classify(error) == .blocked { return false }
            return !lower.contains("http 404") && !lower.contains("http 410")
        }
        return false
    }

    func check(source: StoredSource) async throws -> SourceCheckResult {
        try await checkFlow(source: source, collector: SourceCheckStageCollector())
    }

    private func checkFlow(
        source: StoredSource,
        collector: SourceCheckStageCollector
    ) async throws -> SourceCheckResult {
        try Task.checkCancellation()
        if options.mode == .quick {
            return try await checkQuickFlow(source: source, collector: collector)
        }
        let keyword = checkKeyword(for: source)
        var failureGroups: [String] = []
        // Reading samples one flow: search when the source can search,
        // otherwise discovery. Full runs both (honoring custom toggles).
        let canSearch = hasSearchRule(source)
        let runSearchFlow = options.mode == .full ? options.checkSearch : canSearch
        let runDiscoveryFlow = options.mode == .full ? options.checkDiscovery : !canSearch

        if runSearchFlow {
            if canSearch {
                let searchOutput = try await collector.run("search") {
                    try await workflow.probeSearch(source: source, keyword: keyword)
                }
                try Task.checkCancellation()
                if let searchItem = searchOutput.0.first {
                    collector.report(stage: "search", outcome: .success)
                    failureGroups.append(contentsOf: try await checkBook(
                        item: searchItem,
                        source: source,
                        stagePrefix: "search",
                        groupPrefix: "搜索",
                        collector: collector
                    ))
                } else {
                    failureGroups.append("搜索失效")
                    collector.report(stage: "search", outcome: .fail, message: "搜索结果为空")
                }
            } else if firstDiscoveryAction(in: source)?.canRun == true {
                // 发现专用源：没有搜索规则但有可用发现入口，属于健康源。
                // 搜索阶段按跳过处理，不写失败组，避免全量检测+自动禁用时误伤。
                collector.report(stage: "search", outcome: .skipped, message: "无搜索规则，走发现入口")
            } else {
                failureGroups.append("搜索链接规则为空")
                collector.report(stage: "search", outcome: .fail, message: "搜索链接规则为空")
            }
        }

        if runDiscoveryFlow, let discoveryAction = firstDiscoveryAction(in: source) {
            if !discoveryAction.canRun {
                failureGroups.append("发现规则为空")
                collector.report(stage: "discovery", outcome: .fail, message: "发现规则为空")
            } else {
                let discoveryOutput = try await collector.run("discovery") {
                    try await workflow.probeDiscovery(
                        source: source, category: discoveryAction.category, action: discoveryAction.action
                    )
                }
                try Task.checkCancellation()
                if let discoveryItem = discoveryOutput.0.first {
                    collector.report(stage: "discovery", outcome: .success)
                    failureGroups.append(contentsOf: try await checkBook(
                        item: discoveryItem,
                        source: source,
                        stagePrefix: "discovery",
                        groupPrefix: "发现",
                        collector: collector
                    ))
                } else {
                    failureGroups.append("发现失效")
                    collector.report(stage: "discovery", outcome: .fail, message: "发现结果为空")
                }
            }
        }

        var seenFailureGroups = Set<String>()
        let uniqueFailureGroups = failureGroups.filter { seenFailureGroups.insert($0).inserted }
        if !uniqueFailureGroups.isEmpty {
            return failureResult(
                source: source,
                keyword: keyword,
                group: uniqueFailureGroups.joined(separator: ","),
                stages: collector.snapshot()
            )
        }

        return SourceCheckResult(
            sourceAlias: source.alias,
            sourceName: source.source.sourceName,
            keyword: keyword,
            outcome: .success,
            failureGroup: nil,
            stages: collector.snapshot()
        )
    }

    /// Quick probe: first search screen only (or discovery when the source
    /// cannot search). Answers "search works", never "content is readable".
    private func checkQuickFlow(
        source: StoredSource,
        collector: SourceCheckStageCollector
    ) async throws -> SourceCheckResult {
        let keyword = checkKeyword(for: source)
        if hasSearchRule(source) {
            let output = try await collector.run("search") {
                try await workflow.probeSearch(source: source, keyword: keyword)
            }
            try Task.checkCancellation()
            if output.0.first != nil {
                collector.report(stage: "search", outcome: .success)
                return successResult(source: source, keyword: keyword, collector: collector)
            }
            collector.report(stage: "search", outcome: .fail, message: "搜索结果为空")
            return failureResult(source: source, keyword: keyword, group: "搜索失效", stages: collector.snapshot())
        }
        guard let discoveryAction = firstDiscoveryAction(in: source), discoveryAction.canRun else {
            collector.report(stage: "discovery", outcome: .fail, message: "发现规则为空")
            return failureResult(source: source, keyword: keyword, group: "发现规则为空", stages: collector.snapshot())
        }
        let output = try await collector.run("discovery") {
            try await workflow.probeDiscovery(
                source: source, category: discoveryAction.category, action: discoveryAction.action
            )
        }
        try Task.checkCancellation()
        if output.0.first != nil {
            collector.report(stage: "discovery", outcome: .success)
            return successResult(source: source, keyword: keyword, collector: collector)
        }
        collector.report(stage: "discovery", outcome: .fail, message: "发现结果为空")
        return failureResult(source: source, keyword: keyword, group: "发现失效", stages: collector.snapshot())
    }

    private func successResult(
        source: StoredSource,
        keyword: String,
        collector: SourceCheckStageCollector
    ) -> SourceCheckResult {
        SourceCheckResult(
            sourceAlias: source.alias,
            sourceName: source.source.sourceName,
            keyword: keyword,
            outcome: .success,
            failureGroup: nil,
            stages: collector.snapshot()
        )
    }

    /// WebView-backed sources run on an isolated serial lane so heavyweight
    /// page loads never occupy the shared lanes. Static hint only (same
    /// technique as the interactive preflight); the runner still decides
    /// per request.
    static func requiresIsolatedLane(in source: NormalizedBookSource) -> Bool {
        let encoded = try? JSONEncoder().encode(source)
        let sourceText = encoded.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let lowercased = sourceText.lowercased()
        return lowercased.contains("webview") || lowercased.contains("webjs")
    }

    private func checkBook(
        item: SearchBookItem,
        source: StoredSource,
        stagePrefix: String,
        groupPrefix: String,
        collector: SourceCheckStageCollector
    ) async throws -> [String] {
        try Task.checkCancellation()
        guard options.checkInfo else {
            return []
        }
        let probe = try await collector.run("\(stagePrefix).detail") {
            try await workflow.probeDetail(source: source, url: item.detailUrl, item: item)
        }
        collector.report(stage: "\(stagePrefix).detail", outcome: .success)
        guard options.checkCategory, !isFileSource(source) else { return [] }
        guard !probe.catalog.url.isEmpty else {
            collector.report(stage: "\(stagePrefix).chapterList", outcome: .fail, message: "目录 URL 为空")
            return ["\(groupPrefix)目录失效"]
        }

        let (chapters, _) = try await collector.run("\(stagePrefix).chapterList") {
            try await workflow.probeCatalog(source: source, context: probe.catalog)
        }
        guard let request = probe.catalog.firstRequest(in: chapters) else {
            collector.report(stage: "\(stagePrefix).chapterList", outcome: .fail, message: "目录为空")
            return ["\(groupPrefix)目录失效"]
        }
        collector.report(stage: "\(stagePrefix).chapterList", outcome: .success, message: "chapters=\(chapters.count)")
        guard options.checkContent else { return [] }
        let (_, readable) = try await collector.run("\(stagePrefix).chapterContent") {
            try await workflow.probeChapter(source: source, context: probe.catalog, request: request)
        }
        guard readable else {
            collector.report(stage: "\(stagePrefix).chapterContent", outcome: .fail, message: "正文为空或不可读")
            return ["\(groupPrefix)正文失效"]
        }
        collector.report(stage: "\(stagePrefix).chapterContent", outcome: .success)

        return []
    }

    private func hasSearchRule(_ source: StoredSource) -> Bool {
        // JS 源（mainJs）没有 searchUrl，它的搜索入口是脚本里的 search 函数（导入时已校验必备）。
        if source.normalized.legadoSource?.isJsSource == true { return true }
        return hasRequestRule(
            source.normalized.searchBook, original: source.source.searchBook, id: .searchBook, in: source
        )
    }

    private func hasRequestRule(
        _ action: NormalizedSourceAction, original: SourceAction?, id: XBSActionID, in source: StoredSource
    ) -> Bool {
        if SourceRuntimeEngine.isNativeXiangse(source.normalized.ruleEngine),
           let legacy = original?.legacyJavaScriptAction(id) {
            return legacy.hasLegacyJavaScriptRequest
        }
        return !action.requestInfo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func firstDiscoveryAction(in source: StoredSource) -> (category: String, action: NormalizedSourceAction, canRun: Bool)? {
        let entries = source.normalized.bookWorld
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        for (category, action) in entries {
            if hasRequestRule(action, original: source.source.bookWorld?[category], id: .bookWorld, in: source) {
                return (category, action, true)
            }
        }
        return entries.first.map { ($0.key, $0.value, false) }
    }

    private func isFileSource(_ source: StoredSource) -> Bool {
        let sourceType = source.normalized.sourceType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return sourceType == "file" || sourceType == "local"
    }

    private func checkKeyword(for source: StoredSource) -> String {
        let candidates = [
            source.normalized.legadoSource?.ruleSearch?.checkKeyWord,
            source.source.legadoSource?.ruleSearch?.checkKeyWord,
            source.normalized.searchBook.moreKeys["checkKeyWord"]
        ]
        return candidates
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? defaultKeyword
    }

    private func failureGroup(for error: Error, fallback: String) -> String {
        if (error as? URLError)?.code == .timedOut { return "校验超时" }
        let message = error.localizedDescription
        let lower = message.lowercased()
        if lower.contains("timeout") || message.contains("超时") {
            return "校验超时"
        }
        if lower.contains("javascript") || message.contains("脚本") {
            return "js失效"
        }
        if message.contains("目录") || lower.contains("chapterlist") {
            return "目录失效"
        }
        if message.contains("正文") || lower.contains("chaptercontent") {
            return "正文失效"
        }
        if message.contains("搜索") || lower.contains("search") {
            return "搜索失效"
        }
        return fallback
    }

    private func failureResult(
        source: StoredSource,
        keyword: String,
        group: String,
        error: Error? = nil,
        stages: [SourceCheckStageReport] = []
    ) -> SourceCheckResult {
        let outcome = SourceCheckOutcome(executionOutcome:
            SourceExecutionOutcomeClassifier.classify(error ?? ReaderError.parserFailure(group)))
        return SourceCheckResult(
            sourceAlias: source.alias,
            sourceName: source.source.sourceName,
            keyword: keyword,
            outcome: outcome,
            failureGroup: outcome == .blocked ? "访问受限" : group,
            stages: stages.isEmpty
                ? [SourceCheckStageReport(stage: "check", outcome: outcome, message: error?.localizedDescription ?? group)]
                : stages
        )
    }

    private func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        do {
            return try await withSearchSourceTimeout(seconds: seconds, operation: operation)
        } catch is SearchSourceTimeoutError {
            throw SourceCheckTimeoutError(seconds: seconds)
        }
    }
}

enum SourceCheckGroupUpdater {
    static func updatedGroup(_ rawGroup: String?, failureGroup: String?,
                             validatedStages: Set<String>? = nil, mode: SourceCheckMode = .full) -> String {
        var groups = SourceGroupTags.parse(rawGroup)
            .filter { group in
                guard let validatedStages else { return !isInvalidGroup(group) }
                let stageGroups: [String: Set<String>] = [
                    "search": ["搜索失效", "搜索链接规则为空"],
                    "discovery": ["发现失效", "发现规则为空"],
                    "search.detail": ["搜索详情失效"], "discovery.detail": ["发现详情失效"],
                    "search.chapterList": ["搜索目录失效"], "discovery.chapterList": ["发现目录失效"],
                    "search.chapterContent": ["搜索正文失效"], "discovery.chapterContent": ["发现正文失效"]
                ]
                if validatedStages.contains(where: { stageGroups[$0]?.contains(group) == true }) { return false }
                // Unscoped legacy errors cannot be cleared by a shallow probe.
                if mode == .full, failureGroup == nil, validatedStages.contains(where: { $0.hasSuffix(".chapterContent") }),
                   ["网站失效", "js失效", "目录失效", "正文失效", "校验超时", "需要登录/验证"].contains(group) { return false }
                return true
            }
        for failure in SourceGroupTags.parse(failureGroup) where !groups.contains(failure) {
            groups.append(failure)
        }
        return groups.joined(separator: ",")
    }

    private static func isInvalidGroup(_ group: String) -> Bool {
        group.contains("失效") || group == "校验超时"
            // Stale label written by the old static preflight (now `.skipped`
            // and group-free). Stripped on rewrite; never written anymore.
            || group == "需要登录/验证"
    }
}
