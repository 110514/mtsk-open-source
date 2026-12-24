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

    init(
        items: [SearchBookItem],
        rawItems: [SearchBookItem] = [],
        sourceReports: [SourceRunReport],
        page: Int,
        skippedWebViewSourceCount: Int,
        enabledSourceCount: Int = 0,
        targetSourceCount: Int = 0,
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

    /// 排序：权重 → 用过的次数 → 名字；连续失败到阈值的源（站点管理里已标红）整体排到最后，
    /// 只是晚点轮到，不跳过——要不要停用由用户决定。
    static func rank<Source: SearchRankable>(
        _ sources: [Source],
        usage: [String: Int],
        flagged: Set<String> = [],
        latencies: [String: Int] = [:]
    ) -> [Source] {
        // Normalize once per source, rather than rematerializing a full source
        // (including its scripts) for every sort comparison.
        sources.map {
            (
                source: $0,
                alias: $0.searchRankAlias,
                weight: $0.searchRankWeight,
                flagged: flagged.contains($0.searchRankAlias),
                speed: SourceLatencyPolicy.speed(for: latencies[$0.searchRankAlias]).rawValue
            )
        }.sorted {
            if $0.flagged != $1.flagged { return !$0.flagged }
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

struct SearchBooksUseCase {
    private let environment: AppEnvironment
    private let sourceRepository: SourceRepositoryProtocol
    private let runner: SourceActionRunning
    private let deduplicator: SearchResultDeduplicator
    /// Set by the container; per-search summaries land in exports when present.
    private let appLogger: AppLogger?
    private let progressRepository: (any ProgressRepositoryProtocol)?
    private let userDefaults: UserDefaults
    /// 累计每个源的连续失败次数，供站点管理页标出「搜索屡次失败」。nil 时不记账。
    private let healthStore: SourceSearchHealthStore?
    /// 记下哪些源的结果完全一样（同一个站换了域名），供站点管理提示「每组留一个」。nil 时不记。
    private let mirrorStore: SourceMirrorStore?
    /// 成功请求的耗时记忆：慢源排后面，快源早释放名额。失败/超时不写。
    private let latencyStore: SourceLatencyStore

    init(
        environment: AppEnvironment,
        sourceRepository: SourceRepositoryProtocol,
        runner: SourceActionRunning,
        deduplicator: SearchResultDeduplicator,
        appLogger: AppLogger? = nil,
        progressRepository: (any ProgressRepositoryProtocol)? = nil,
        userDefaults: UserDefaults = .standard,
        healthStore: SourceSearchHealthStore? = nil,
        mirrorStore: SourceMirrorStore? = nil,
        latencyStore: SourceLatencyStore = .shared
    ) {
        self.environment = environment
        self.sourceRepository = sourceRepository
        self.runner = runner
        self.deduplicator = deduplicator
        self.appLogger = appLogger
        self.progressRepository = progressRepository
        self.userDefaults = userDefaults
        self.healthStore = healthStore
        self.mirrorStore = mirrorStore
        self.latencyStore = latencyStore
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
            let (items, report) = try await withSearchSourceTimeout(seconds: perSourceTimeout) {
                let usesPrefilter = resultFilter.usesXBSKeywordPrefilter
                // iOS 16.0–16.3 TaskLocal.withValue 崩溃（详见 SourcePipelineAdmission.withPermit 注释），
                // 旧系统通过普通参数传递过滤策略，避免触发 TaskLocal 写操作。
                if #available(iOS 17.0, *) {
                    return try await XBSSearchKeywordFilter.$isEnabled.withValue(usesPrefilter) {
                        try await runner.runSearch(
                            source: storedSource.normalized,
                            keyword: trimmed,
                            page: max(page, 1),
                            usesXBSKeywordPrefilter: usesPrefilter
                        )
                    }
                } else {
                    return try await runner.runSearch(
                        source: storedSource.normalized,
                        keyword: trimmed,
                        page: max(page, 1),
                        usesXBSKeywordPrefilter: usesPrefilter
                    )
                }
            }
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
        publishFirstNonemptyImmediately: Bool = false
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
        var usage: [String: Int] = [:]
        if userDefaults.object(forKey: "search.prioritizeUsedSources") as? Bool != false,
           let history = try? await progressRepository?.fetchAll(limit: 2_000) {
            for entry in history {
                if let sourceID = entry.locator?.sourceID, !sourceID.isEmpty {
                    usage[sourceID, default: 0] += 1
                }
            }
        }
        try Task.checkCancellation()
        let latencies = latencyStore.latencies(for: executionPool.map(\.alias))
        let rankedSources = SearchSchedulingPolicy.rank(
            executionPool, usage: usage, flagged: healthStore?.flaggedAliases() ?? [], latencies: latencies
        )
            .filter { !excludingSourceIDs.contains($0.alias) }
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
        if let appLogger {
            await appLogger.log(
                "search start: keyword=\(trimmed) targets=\(rankedSources.count) concurrency=\(environment.maxSearchConcurrency)"
                    + " loadSources=\(loadSourcesMs)ms ready=\(elapsedMs())ms",
                category: .search
            )
        }
        await observer.searchStarted(targetSourceCount: rankedSources.count)
        // 两条车道并行：普通源一条（用户配置的并发数），WebView 源一条（webViewLaneLimit()）。
        // 原来是两批先后跑，WebView 源要等最后一个普通源超时才开始——真机上空等 12–13 秒，
        // 906 源时第一个 WebView 源排到第 118 秒。
        let thermalState = ProcessInfo.processInfo.thermalState
        var lanes: [SearchLane] = isSingleSourceSearch
            ? [SearchLane(kind: .http, candidates: rankedSources, limit: 1)]
            : [
                SearchLane(
                    kind: .http,
                    candidates: rankedSources.filter { !$0.usesWebViewForSearch },
                    limit: SearchSchedulingPolicy.concurrency(configured: environment.maxSearchConcurrency, thermalState: thermalState)
                ),
                SearchLane(
                    kind: .webView,
                    candidates: rankedSources.filter { $0.usesWebViewForSearch },
                    limit: SearchSchedulingPolicy.concurrency(configured: SearchSchedulingPolicy.webViewLaneLimit(), thermalState: thermalState)
                )
            ]
        let skippedWebViewSourceCount = 0

        var accumulatedRawItems: [SearchBookItem] = []
        var allReports: [SourceRunReport] = []
        var hasAnySuccess = false
        var lastProgressAt: TimeInterval?
        var firstResultLogged = false
        var didPublishNonemptyResults = false
        var timedOutCount = 0
        var mirrorSignatures: [String: String] = [:]

        try await withThrowingTaskGroup(of: SearchExecutionResult.self) { group in
            var nextIndex = 0

            func enqueue(lane laneIndex: Int) -> Bool {
                guard let source = lanes[laneIndex].takeNext() else { return false }
                let index = nextIndex
                nextIndex += 1
                let timeout = SearchSchedulingPolicy.perSourceTimeout(
                    requestTimeout: environment.requestTimeout,
                    isSingleSource: isSingleSourceSearch,
                    usesWebView: lanes[laneIndex].kind == .webView,
                    latencyMs: latencies[source.alias]
                )
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        guard let stored = try await sourceRepository.loadSearchSource(source) else {
                            // 规则解不出来（或刚被停用、删除）：记一条失败，进度照样走完。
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
                        let success = try await withSearchSourceTimeout(seconds: timeout) {
                            let usesPrefilter = resultFilter.usesXBSKeywordPrefilter
                            // iOS 16.0–16.3 TaskLocal.withValue 崩溃（详见 SourcePipelineAdmission 注释），
                            // 旧系统通过普通参数传递过滤策略，避免触发 TaskLocal 写操作。
                            if #available(iOS 17.0, *) {
                                return try await XBSSearchKeywordFilter.$isEnabled.withValue(usesPrefilter) {
                                    try await runner.runSearch(
                                        source: stored.normalized,
                                        keyword: trimmed,
                                        page: searchPage,
                                        usesXBSKeywordPrefilter: usesPrefilter
                                    )
                                }
                            } else {
                                return try await runner.runSearch(
                                    source: stored.normalized,
                                    keyword: trimmed,
                                    page: searchPage,
                                    usesXBSKeywordPrefilter: usesPrefilter
                                )
                            }
                        }
                        try Task.checkCancellation()
                        return SearchExecutionResult(index: index, lane: laneIndex, items: success.0, report: success.1, timedOut: false)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        let outcome = SourceExecutionOutcomeClassifier.classify(error)
                        let taggedMessage = SearchSchedulingPolicy.taggedFailureMessage(for: error, outcome: outcome)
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

            while let result = try await group.next() {
                if result.timedOut { timedOutCount += 1 }
                if mirrorStore != nil, !isSingleSourceSearch, searchPage == 1,
                   let signature = SourceMirrorStore.signature(of: result.items) {
                    mirrorSignatures[result.report.sourceID] = signature
                }
                let filtered = Self.applyPerSourceFilter(result.items, keyword: trimmed, mode: resultFilter)
                accumulatedRawItems.append(contentsOf: filtered)
                allReports.append(result.report)
                if result.report.success, result.report.elapsedMs > 0 {
                    latencyStore.record(alias: result.report.sourceID, elapsedMs: result.report.elapsedMs)
                }
                if !result.items.isEmpty {
                    hasAnySuccess = true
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
                // 谁空出名额就补谁的车道，两条车道互不等待。
                _ = enqueue(lane: result.lane)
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
        bookAuthorMatchText(text).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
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
        text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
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
    private let runner: SourceActionRunning
    private let defaultKeyword: String
    private let timeout: TimeInterval
    private let options: SourceCheckOptions

    init(
        sourceRepository: SourceRepositoryProtocol,
        runner: SourceActionRunning,
        defaultKeyword: String = "我的",
        timeout: TimeInterval = 180,
        options: SourceCheckOptions = SourceCheckOptions()
    ) {
        self.sourceRepository = sourceRepository
        self.runner = runner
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
        let normalized = source.normalized
        var failureGroups: [String] = []
        // Reading samples one flow: search when the source can search,
        // otherwise discovery. Full runs both (honoring custom toggles).
        let canSearch = hasSearchRule(source)
        let runSearchFlow = options.mode == .full ? options.checkSearch : canSearch
        let runDiscoveryFlow = options.mode == .full ? options.checkDiscovery : !canSearch

        if runSearchFlow {
            if canSearch {
                let searchOutput = try await runner.runSearch(source: normalized, keyword: keyword, page: 1)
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
                let discoveryOutput = try await runner.runBookWorld(
                    source: normalized,
                    category: discoveryAction.category,
                    filterKey: nil,
                    filterValue: nil,
                    extraFilters: [:],
                    actionOverride: discoveryAction.action,
                    pageIndex: 1
                )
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
        let normalized = source.normalized
        if hasSearchRule(source) {
            let output = try await runner.runSearch(source: normalized, keyword: keyword, page: 1)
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
        let output = try await runner.runBookWorld(
            source: normalized,
            category: discoveryAction.category,
            filterKey: nil,
            filterValue: nil,
            extraFilters: [:],
            actionOverride: discoveryAction.action,
            pageIndex: 1
        )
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
        let normalized = source.normalized
        let searchBookContext = SourceProbeBookContext.search(item)
        let detailOutput = try await runner.runBookDetail(
            source: normalized,
            inputURL: item.detailUrl,
            book: searchBookContext
        )
        try Task.checkCancellation()
        collector.report(stage: "\(stagePrefix).detail", outcome: .success)

        guard options.checkCategory, !isFileSource(source) else {
            return []
        }

        let detail = detailOutput.0
        let chapterListURL = (detail.chapterListUrl ?? detail.url ?? item.detailUrl)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chapterListURL.isEmpty else {
            collector.report(stage: "\(stagePrefix).chapterList", outcome: .fail, message: "目录 URL 为空")
            return ["\(groupPrefix)目录失效"]
        }

        let bookContext = SourceProbeBookContext.catalog(searchBookContext, detail: detail, chapterListURL: chapterListURL)
        let chapterOutput = try await runner.runChapterList(
            source: normalized,
            inputURL: chapterListURL,
            book: bookContext,
            runPreUpdateJs: true
        )
        try Task.checkCancellation()
        let readableChapters = chapterOutput.0.filter { !$0.isVolume }
        guard let firstChapter = readableChapters.first else {
            collector.report(stage: "\(stagePrefix).chapterList", outcome: .fail, message: "目录为空")
            return ["\(groupPrefix)目录失效"]
        }
        collector.report(stage: "\(stagePrefix).chapterList", outcome: .success, message: "chapters=\(readableChapters.count)")

        guard options.checkContent else {
            return []
        }

        let nextChapterURL = readableChapters.dropFirst().first?.url ?? firstChapter.url
        let runtimeKind = await BookRuntimeKindStore.shared.automaticSourceType(
            sourceID: source.alias, urls: [item.detailUrl, detail.url, chapterListURL]
        )
        let itemKind = (item.sourceType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // 列表解析时按书声明的类型可能是别名或数字，统一与 BookSourceKind 对齐后再参与探测。
        let declaredItemKind: String? = {
            guard !itemKind.isEmpty else { return nil }
            let normalized = normalizedSourceType(itemKind)
            guard isKnownCanonicalSourceType(normalized) else { return nil }
            return BookSourceKind(stringValue: normalized).stringValue
        }()
        let kind = runtimeKind ?? declaredItemKind ?? normalized.sourceType.lowercased()
        try Task.checkCancellation()
        // iOS 16.0–16.3 TaskLocal.withValue 崩溃（详见 SourcePipelineAdmission 注释）。
        // 老系统跳过：正文按默认 decodeInlineImages（true）解析，漫画封面探测行为略有差异但不崩。
        let runChapterContentForProbe: () async throws -> (ChapterContentModel, SourceRunReport) = {
            try await runner.runChapterContent(
                source: normalized,
                inputURL: firstChapter.url,
                maxPageCount: 2,
                nextChapterURL: nextChapterURL,
                chapterTitle: firstChapter.title,
                book: bookContext,
                chapterVariables: firstChapter.ruleVariables
            )
        }
        let contentOutput: (ChapterContentModel, SourceRunReport)
        if #available(iOS 17.0, *) {
            contentOutput = try await ChapterContentManifestOptions.$decodeInlineImages.withValue(kind != "comic") {
                try await runChapterContentForProbe()
            }
        } else {
            contentOutput = try await runChapterContentForProbe()
        }
        try Task.checkCancellation()
        let readable = Self.isProbeChapterContentReadable(
            contentOutput.0,
            report: contentOutput.1,
            chapterURL: firstChapter.url,
            expectedKind: kind
        )
        guard readable else {
            collector.report(stage: "\(stagePrefix).chapterContent", outcome: .fail, message: "正文为空或不可读")
            return ["\(groupPrefix)正文失效"]
        }
        collector.report(stage: "\(stagePrefix).chapterContent", outcome: .success)

        return []
    }

    static func isProbeChapterContentReadable(
        _ content: ChapterContentModel,
        report: SourceRunReport? = nil,
        chapterURL: String,
        expectedKind: String
    ) -> Bool {
        let normalizedKind = expectedKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalizedKind {
        case "audio", "video":
            let url = URL(string: content.cleanContent.trimmingCharacters(in: .whitespacesAndNewlines))
            return ["http", "https"].contains(url?.scheme?.lowercased() ?? "") && url?.host?.isEmpty == false
        case "comic":
            if case .success(let images) = ComicImageListExtractor.extract(
                from: content.rawContent, chapterURL: content.finalURL ?? chapterURL
            ) {
                return !images.isEmpty
            }
            return false
        default:
            if ReadingDataHealth.isReadableChapterContent(content, requestedURL: chapterURL) {
                return true
            }
            guard let detected = BookContentModeDetector.detect(
                content: content,
                chapterURL: chapterURL,
                report: report
            ) else {
                return false
            }
            switch detected {
            case .audio, .video:
                return true
            case .comic:
                if case .success(let images) = ComicImageListExtractor.extract(
                    from: content.rawContent, chapterURL: content.finalURL ?? chapterURL
                ) {
                    return !images.isEmpty
                }
                return false
            case .text, .file:
                return false
            }
        }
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
        let outcome: SourceCheckOutcome
        switch error as? ReaderError {
        case .sourceBlocked?, .sourceAccessDenied?:
            outcome = .blocked
        default:
            outcome = SourceCheckOutcome(executionOutcome: SourceExecutionOutcomeClassifier.classify(error ?? ReaderError.parserFailure(group)))
        }
        return SourceCheckResult(
            sourceAlias: source.alias,
            sourceName: source.source.sourceName,
            keyword: keyword,
            outcome: outcome,
            failureGroup: group,
            stages: stages.isEmpty
                ? [SourceCheckStageReport(stage: "check", outcome: .fail, message: error?.localizedDescription ?? group)]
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
