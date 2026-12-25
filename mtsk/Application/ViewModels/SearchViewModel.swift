//
//  SearchViewModel.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Combine
import Foundation

enum LegadoListPaginationPolicy {
    static func canContinue(
        rawItemCount: Int,
        blocksAutomaticPagination: Bool = false
    ) -> Bool {
        rawItemCount > 0 && !blocksAutomaticPagination
    }
}

/// 对标安卓空结果自动扩范围建议（SearchActivity.kt:436-455）
enum SearchEmptySuggestion: Equatable, Identifiable {
    case disablePrecisionSearch
    case switchToAllSources

    var id: String {
        switch self {
        case .disablePrecisionSearch: return "disablePrecision"
        case .switchToAllSources: return "switchToAll"
        }
    }

    var title: String {
        switch self {
        case .disablePrecisionSearch:
            return String(localized: "精准搜索未找到结果，是否关闭精准搜索？")
        case .switchToAllSources:
            return String(localized: "当前分组搜索无结果，是否切换到全部书源？")
        }
    }

    var actionTitle: String {
        switch self {
        case .disablePrecisionSearch: return String(localized: "关闭精准搜索并重新搜索")
        case .switchToAllSources: return String(localized: "切换到全部分组并重新搜索")
        }
    }
}

@MainActor
final class SearchViewModel: ObservableObject {
    enum SessionMode: Equatable {
        case standard
        case temporaryAuthor
    }

    @Published var keyword = ""
    @Published var scope: SearchScope = .all
    @Published var sourceTypeFilter: SearchSourceTypeFilter = .all
    @Published var resultFilterMode: SearchResultFilterMode = .noFilter
    @Published private(set) var availableGroups: [String] = []
    @Published private(set) var histories: [SearchHistoryItem] = []
    @Published private(set) var results: [SearchBookItem] = []
    @Published var rawItems: [SearchBookItem] = []
    @Published private(set) var reports: [SourceRunReport] = []
    @Published private(set) var sessionState = SearchSessionViewState()
    @Published private(set) var isSearching = false
    @Published private(set) var isLoadingNextPage = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var preferredSourceAlias: String?
    @Published private(set) var preferredSourceName: String?
    @Published private(set) var canLoadNextPage = false
    @Published private(set) var skippedWebViewSourceCount = 0
    /// 这一轮要跑多少个书源。由 `SearchProgressObserver.searchStarted` 在第一批请求发出前填上。
    @Published private(set) var targetSourceCount = 0
    var completedSourceCount: Int { reports.count }
    var successfulSourceCount: Int { reports.filter(\.success).count }
    var failedSourceCount: Int { reports.filter { !$0.success }.count }

    /// 搜索进行中给用户看的一行：进度、已出结果数、以及有多少个源没回。
    /// 全源搜索要 40–120 秒收敛（86 个源实测），没有分母就只能干等。
    var searchProgressSummary: String? {
        guard isSearching else { return nil }
        guard targetSourceCount > 0 else { return String(localized: "正在挑选书源…") }
        var line = String(localized: "已搜索 \(completedSourceCount)/\(targetSourceCount) 个书源")
        if !results.isEmpty {
            line += String(localized: " · 找到 \(results.count) 条")
        }
        if failedSourceCount > 0 {
            line += String(localized: " · \(failedSourceCount) 个没有结果")
        }
        return line
    }

    /// 0…1，给进度条用；目标数还没拿到时返回 nil（界面退回不确定进度）。
    var searchProgressFraction: Double? {
        guard isSearching, targetSourceCount > 0 else { return nil }
        return min(1, Double(completedSourceCount) / Double(targetSourceCount))
    }

    fileprivate func searchStarted(targetSourceCount count: Int, sessionID: Int) {
        guard isCurrentSearchSession(sessionID) else { return }
        targetSourceCount = count
    }
    /// 对标安卓 bookshelf: MutableSet<String> — 存储书架匹配键（name-author / name / detailUrl）
    @Published private(set) var bookshelfKeys: Set<String> = []
    /// 与 bookshelfKeys 的书名键对应的繁简归一集合（不含 URL），仅在比较时使用，不混进 bookshelfKeys。
    private var canonicalBookshelfKeys: Set<String> = []
    /// 对标安卓空结果自动扩范围建议
    @Published private(set) var emptySuggestion: SearchEmptySuggestion?
    /// Latest session diagnostic line (mirrored to the log): session, scope,
    /// target/completed counts. Tests and triage read this instead of guessing.
    @Published private(set) var lastSessionDiagnostic: String?

    private enum StorageKey {
        static let sourceTypeFilter = "search_filterSourceT"
        static let resultFilterMode = "search_filterResultT"
    }

    private struct ActiveSearchContext: Equatable {
        let sessionID: Int
        let keyword: String
        let scope: SearchScope
        let resultFilterMode: SearchResultFilterMode
    }

    private let searchBooksUseCase: SearchBooksUseCase
    private let fetchSearchHistoryUseCase: FetchSearchHistoryUseCase
    private let saveSearchHistoryUseCase: SaveSearchHistoryUseCase
    private let userDefaults: UserDefaults
    private let logger: AppLogger
    private let sessionMode: SessionMode
    private var persistsFilterPreferences: Bool { sessionMode == .standard }
    private var currentPage = 1
    // Progress and final responses are snapshots of one page, not the whole session.
    private var rawItemsByPage: [Int: [SearchBookItem]] = [:]
    private var activeResultPage = 1
    private var nextPageBaseResults: [SearchBookItem]?
    private var activeSearchSessionID = 0
    private var isSearchCancelled = false
    private var activeSearchSignature: String?
    private var completedSearchSignature: String?
    private var activeSearchContext: ActiveSearchContext?
    private var pendingProgressItems: [SearchBookItem]?
    private var pendingProgressRawItems: [SearchBookItem]?
    private var pendingProgressReports: [SourceRunReport]?
    private var progressFlushTask: Task<Void, Never>?
    private var activeSearchTask: Task<Void, Never>?
    private var activeNextPageTask: Task<Void, Never>?
    private var lastProgressFlushAt = Date.distantPast
    /// 这一轮搜索把进度刷到界面时在主线程上花的时间（次数、合计、最长一次），搜索结束时记一笔。
    private var progressFlushStats = (count: 0, totalMs: 0.0, maxMs: 0.0)
    private let progressUpdateInterval: TimeInterval = 0.65
    /// True while a resume continuation streams. Observer payloads then cover
    /// only the not-yet-reported sources, so they must merge into the running
    /// accumulation instead of replacing it (otherwise completed results
    /// would flicker out until the final merge).
    private var isResuming = false
    private var activeOperationID = UUID()
    private var pausedPagination = false

    init(
        searchBooksUseCase: SearchBooksUseCase,
        fetchSearchHistoryUseCase: FetchSearchHistoryUseCase,
        saveSearchHistoryUseCase: SaveSearchHistoryUseCase,
        userDefaults: UserDefaults = .standard,
        logger: AppLogger,
        sessionMode: SessionMode = .standard
    ) {
        self.searchBooksUseCase = searchBooksUseCase
        self.fetchSearchHistoryUseCase = fetchSearchHistoryUseCase
        self.saveSearchHistoryUseCase = saveSearchHistoryUseCase
        self.userDefaults = userDefaults
        self.logger = logger
        self.sessionMode = sessionMode
        switch sessionMode {
        case .standard:
            sourceTypeFilter = SearchSourceTypeFilter.fromPersistedValue(
                userDefaults.string(forKey: StorageKey.sourceTypeFilter)
            )
            resultFilterMode = SearchResultFilterMode.fromPersistedValue(
                userDefaults.string(forKey: StorageKey.resultFilterMode)
            )
            scope = sourceTypeFilter == .all ? .all : .type(sourceTypeFilter)
        case .temporaryAuthor:
            sourceTypeFilter = .all
            resultFilterMode = .authorContains
            scope = .all
        }
        updateSessionState()
    }

    // MARK: - Public API

    func search(force: Bool = false) async {
        let signature = searchSignature(page: 1)
        guard force || shouldStartSearch(signature: signature) else { return }
        activeSearchTask?.cancel()
        activeNextPageTask?.cancel()
        activeSearchTask = Task { [weak self] in
            await self?.runSearch(signature: signature)
        }
        await activeSearchTask?.value
    }

    private func runSearch(signature: String) async {
        guard !Task.isCancelled else { return }
        pausedPagination = false
        let operationID = UUID()
        activeOperationID = operationID
        let sessionID = beginSearchSession(signature: signature)
        isSearching = true
        canLoadNextPage = false
        emptySuggestion = nil
        currentPage = 1
        activeResultPage = 1
        rawItemsByPage.removeAll()
        errorMessage = nil
        results = []
        rawItems = []
        reports = []
        targetSourceCount = 0
        skippedWebViewSourceCount = 0

        let context = ActiveSearchContext(
            sessionID: sessionID,
            keyword: keyword,
            scope: scope,
            resultFilterMode: resultFilterMode
        )
        activeSearchContext = context
        // Save the submitted query before any source finishes: leaving the
        // search, opening a result, or a failed request must not lose it.
        saveSearchHistoryUseCase.save(keyword: context.keyword)
        histories = fetchSearchHistoryUseCase.execute()
        isResuming = false
        logSession(event: "start", detail: "")
        updateSessionState(isPaused: false)

        defer {
            if isCurrentSearchOperation(sessionID, operationID: operationID) {
                isResuming = false
                isSearching = false
                activeSearchTask = nil
                updateSessionState()
            }
        }

        do {
            let response = try await searchBooksUseCase.execute(
                keyword: context.keyword,
                scope: context.scope,
                resultFilter: context.resultFilterMode,
                page: 1,
                observer: SearchProgressSessionObserver(owner: self, sessionID: sessionID, operationID: operationID),
                publishFirstNonemptyImmediately: true
            )
            guard isCurrentSearchOperation(sessionID, operationID: operationID) else { return }
            clearProgressThrottle()
            results = response.items
            replaceRawItems(response.rawItems, page: response.page)
            reports = response.sourceReports
            skippedWebViewSourceCount = response.skippedWebViewSourceCount
            currentPage = response.page
            canLoadNextPage = response.hasMore
            completedSearchSignature = signature
            errorMessage = searchFeedback(from: response)
            logSession(
                event: "finish",
                detail: "targets=\(response.targetSourceCount) enabled=\(response.enabledSourceCount) completed=\(reports.count) raw=\(rawItems.count) merged=\(results.count)"
            )
            updateSessionState()
        } catch is CancellationError {
            guard isCurrentSearchOperation(sessionID, operationID: operationID) else { return }
            canLoadNextPage = false
            emptySuggestion = nil
            updateSessionState()
        } catch {
            guard isCurrentSearchOperation(sessionID, operationID: operationID) else { return }
            errorMessage = error.localizedDescription
            results = []
            rawItems = []
            rawItemsByPage.removeAll()
            reports = []
            targetSourceCount = 0
            canLoadNextPage = false
            emptySuggestion = nil
            updateSessionState()
        }
    }

    func loadNextPage() async {
        guard canLoadNextPage, !isSearching, !isLoadingNextPage else { return }
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        activeNextPageTask?.cancel()
        activeNextPageTask = Task { [weak self] in
            await self?.runLoadNextPage()
        }
        await activeNextPageTask?.value
    }

    private func runLoadNextPage() async {
        guard !Task.isCancelled else { return }
        guard let context = activeSearchContext else { return }
        let sessionID = context.sessionID
        guard isCurrentSearchSession(sessionID) else { return }
        let operationID = UUID()
        activeOperationID = operationID
        canLoadNextPage = false
        isLoadingNextPage = true
        activeResultPage = currentPage + 1
        let baseResults = results
        nextPageBaseResults = baseResults
        updateSessionState()
        defer {
            if isCurrentSearchOperation(sessionID, operationID: operationID) {
                nextPageBaseResults = nil
                isLoadingNextPage = false
                activeNextPageTask = nil
                updateSessionState()
            }
        }

        do {
            let response = try await searchBooksUseCase.execute(
                keyword: context.keyword,
                scope: context.scope,
                resultFilter: context.resultFilterMode,
                page: activeResultPage,
                observer: SearchProgressSessionObserver(owner: self, sessionID: sessionID, operationID: operationID)
            )
            guard isCurrentSearchOperation(sessionID, operationID: operationID) else { return }
            clearProgressThrottle()
            currentPage = response.page
            mergeSourceReports(response.sourceReports)
            replaceRawItems(response.rawItems, page: response.page)
            skippedWebViewSourceCount = max(skippedWebViewSourceCount, response.skippedWebViewSourceCount)
            canLoadNextPage = response.hasMore
            let merged = SearchResultDeduplicator().mergeSearchResults(
                rawItems,
                keyword: context.keyword,
                mode: context.resultFilterMode
            )
            results = preservingVisibleOrder(in: merged)
            if merged.isEmpty, !response.hasMore {
                emptySuggestion = buildEmptySuggestion()
            }
            updateSessionState()
        } catch is CancellationError {
            guard isCurrentSearchOperation(sessionID, operationID: operationID) else { return }
            canLoadNextPage = false
            updateSessionState()
        } catch {
            guard isCurrentSearchOperation(sessionID, operationID: operationID) else { return }
            canLoadNextPage = false
            errorMessage = error.localizedDescription
            updateSessionState()
        }
    }

    func loadHistories() {
        histories = fetchSearchHistoryUseCase.execute()
    }

    func loadHistoriesAsync() async {
        let fetchSearchHistoryUseCase = fetchSearchHistoryUseCase
        let loaded = await Task.detached(priority: .utility) {
            fetchSearchHistoryUseCase.execute()
        }.value
        histories = loaded
    }

    func searchByHistory(_ item: SearchHistoryItem) async {
        keyword = item.keyword
        await search()
    }

    func deleteHistories(at offsets: IndexSet) {
        let targets = offsets.compactMap { index in
            histories.indices.contains(index) ? histories[index] : nil
        }
        for target in targets {
            saveSearchHistoryUseCase.remove(keyword: target.keyword)
        }
        histories = fetchSearchHistoryUseCase.execute()
    }

    func clearHistories() {
        saveSearchHistoryUseCase.clear()
        histories = []
    }

    func setSourceTypeFilter(_ filter: SearchSourceTypeFilter) {
        sourceTypeFilter = filter
        if persistsFilterPreferences {
            userDefaults.set(filter.rawValue, forKey: StorageKey.sourceTypeFilter)
        }
        if filter == .all {
            scope = .all
        } else {
            scope = .type(filter)
        }
        updateSessionState()
    }

    func setResultFilterMode(_ mode: SearchResultFilterMode) {
        resultFilterMode = mode
        if persistsFilterPreferences {
            userDefaults.set(mode.rawValue, forKey: StorageKey.resultFilterMode)
        }
        updateSessionState()
    }

    @discardableResult
    func refreshSourceTypeFilterPreference() -> Bool {
        guard persistsFilterPreferences else { return false }
        let preferredFilter = SearchSourceTypeFilter.fromPersistedValue(
            userDefaults.string(forKey: StorageKey.sourceTypeFilter)
        )
        guard preferredFilter != sourceTypeFilter else { return false }
        sourceTypeFilter = preferredFilter
        switch scope {
        case .all, .type(_):
            scope = preferredFilter == .all ? .all : .type(preferredFilter)
        case .single(_, _), .group(_):
            break
        }
        updateSessionState()
        return true
    }

    @discardableResult
    func refreshResultFilterModePreference() -> Bool {
        guard persistsFilterPreferences else { return false }
        let preferredMode = SearchResultFilterMode.fromPersistedValue(
            userDefaults.string(forKey: StorageKey.resultFilterMode)
        )
        guard preferredMode != resultFilterMode else { return false }
        resultFilterMode = preferredMode
        updateSessionState()
        return true
    }

    @discardableResult
    func refreshFilterPreferences() -> Bool {
        let didRefreshSourceType = refreshSourceTypeFilterPreference()
        let didRefreshResultFilter = refreshResultFilterModePreference()
        return didRefreshSourceType || didRefreshResultFilter
    }

    func setScope(_ newScope: SearchScope) {
        scope = newScope
        switch newScope {
        case .single(let sourceID, let sourceName):
            preferredSourceAlias = sourceID
            preferredSourceName = sourceName
        case .type(let filter):
            sourceTypeFilter = filter
            if persistsFilterPreferences {
                userDefaults.set(filter.rawValue, forKey: StorageKey.sourceTypeFilter)
            }
            preferredSourceAlias = nil
            preferredSourceName = nil
        case .all:
            sourceTypeFilter = .all
            if persistsFilterPreferences {
                userDefaults.set(SearchSourceTypeFilter.all.rawValue, forKey: StorageKey.sourceTypeFilter)
            }
            preferredSourceAlias = nil
            preferredSourceName = nil
        case .group:
            preferredSourceAlias = nil
            preferredSourceName = nil
        }
        updateSessionState()
    }

    func loadAvailableGroups() async {
        do {
            availableGroups = try await searchBooksUseCase.fetchAvailableGroups()
        } catch {
            availableGroups = []
        }
    }

    func prepareForPresentation(sourceID: String, sourceName: String) {
        cancelSearch()
        setScope(.single(sourceID: sourceID, sourceName: sourceName))
        refreshFilterPreferences()
        clearTransientSearchState()
    }

    func prepareForPresentation(source: StoredSource?) {
        cancelSearch()
        if let source {
            setScope(.single(sourceID: source.alias, sourceName: source.source.sourceName))
        } else if persistsFilterPreferences {
            let preferredFilter = SearchSourceTypeFilter.fromPersistedValue(
                userDefaults.string(forKey: StorageKey.sourceTypeFilter)
            )
            setScope(preferredFilter == .all ? .all : .type(preferredFilter))
        } else {
            setScope(.all)
        }
        refreshFilterPreferences()
        clearTransientSearchState()
    }

    func clearTransientSearchState() {
        cancelSearch()
        keyword = ""
        results = []
        rawItems = []
        rawItemsByPage.removeAll()
        reports = []
        targetSourceCount = 0
        errorMessage = nil
        canLoadNextPage = false
        skippedWebViewSourceCount = 0
        currentPage = 1
        emptySuggestion = nil
        completedSearchSignature = nil
        activeSearchContext = nil
        isResuming = false
        updateSessionState()
    }

    func cancelSearch() {
        pausedPagination = false
        isResuming = false
        logSession(event: "cancel", detail: "completed=\(reports.count) results=\(results.count)")
        logProgressFlushStats(outcome: "cancelled")
        activeSearchSessionID += 1
        activeOperationID = UUID()
        isSearchCancelled = true
        activeSearchSignature = nil
        activeSearchTask?.cancel()
        activeSearchTask = nil
        activeNextPageTask?.cancel()
        activeNextPageTask = nil
        clearProgressThrottle()
        isSearching = false
        isLoadingNextPage = false
        nextPageBaseResults = nil
        canLoadNextPage = false
        emptySuggestion = nil
        skippedWebViewSourceCount = 0
        activeSearchContext = nil
        updateSessionState(isPaused: false)
    }

    /// 进入详情或页面挂起时调用：刷新待合并进度并暂停后台任务，保留当前已有结果
    func pauseSearch(reason: String? = nil) {
        guard !sessionState.isPaused else { return }
        flushPendingProgress(sessionID: activeSearchSessionID)
        isResuming = false
        pausedPagination = isLoadingNextPage
        if pausedPagination { canLoadNextPage = true }
        nextPageBaseResults = nil
        activeOperationID = UUID()
        activeSearchTask?.cancel()
        activeSearchTask = nil
        activeNextPageTask?.cancel()
        activeNextPageTask = nil
        clearProgressThrottle()
        isSearching = false
        isLoadingNextPage = false
        logSession(
            event: "pause",
            detail: "reason=\(reason ?? "unspecified") completed=\(reports.count) results=\(results.count)"
        )
        updateSessionState(isPaused: true)
    }

    /// 从详情或外部返回搜索页时恢复活跃会话（若处于挂起状态）
    ///
    /// Resumes only the sources that never reported: completed sources keep
    /// their results and are excluded from the continuation run. Never clears
    /// results or re-runs the whole batch (that would double requests and
    /// regress the pause it just recovered from).
    func resumeSessionFromPause() {
        guard sessionState.isPaused else { return }
        guard let context = activeSearchContext else {
            updateSessionState(isPaused: false)
            return
        }
        // The session moved on (new keyword/scope/filter while paused):
        // unpause and let the next explicit search start fresh.
        guard context.keyword == keyword,
              context.scope == scope,
              context.resultFilterMode == resultFilterMode else {
            logSession(event: "resume-stale", detail: "context changed while paused")
            updateSessionState(isPaused: false)
            return
        }
        updateSessionState(isPaused: false)
        if pausedPagination {
            pausedPagination = false
            Task { await loadNextPage() }
            return
        }
        let completed = Set(reports.map(\.sourceID))
        isResuming = true
        logSession(event: "resume", detail: "excluding=\(completed.count) results=\(results.count)")
        activeSearchTask?.cancel()
        activeSearchTask = Task { [weak self] in
            await self?.runSearchContinuation(context: context, excluding: completed)
        }
    }

    /// Continuation run for a paused session: same session ID (late results
    /// still belong here), append-merge only, completed sources excluded.
    private func runSearchContinuation(context: ActiveSearchContext, excluding: Set<String>) async {
        guard !Task.isCancelled, isCurrentSearchSession(context.sessionID) else { return }
        let operationID = UUID()
        activeOperationID = operationID
        guard isCurrentSearchOperation(context.sessionID, operationID: operationID) else { return }
        isSearching = true
        activeResultPage = 1
        updateSessionState()
        defer {
            if isCurrentSearchOperation(context.sessionID, operationID: operationID) {
                isResuming = false
                isSearching = false
                activeSearchTask = nil
                updateSessionState()
            }
        }
        do {
            let response = try await searchBooksUseCase.execute(
                keyword: context.keyword,
                scope: context.scope,
                resultFilter: context.resultFilterMode,
                page: 1,
                observer: SearchProgressSessionObserver(owner: self, sessionID: context.sessionID, operationID: operationID),
                excludingSourceIDs: excluding
            )
            guard isCurrentSearchOperation(context.sessionID, operationID: operationID) else { return }
            clearProgressThrottle()
            for report in response.sourceReports {
                if let idx = reports.firstIndex(where: { $0.sourceID == report.sourceID }) {
                    reports[idx] = report
                } else {
                    reports.append(report)
                }
            }
            replaceRawItems(SearchResultDeduplicator().mergeRawItems(rawItemsByPage[1] ?? [], response.rawItems), page: 1)
            let merged = SearchResultDeduplicator().mergeSearchResults(
                rawItems,
                keyword: context.keyword,
                mode: context.resultFilterMode
            )
            results = currentPage > 1 ? preservingVisibleOrder(in: merged) : merged
            logSession(
                event: "resume-finish",
                detail: "completed=\(reports.count) raw=\(rawItems.count) merged=\(results.count) targets=\(response.targetSourceCount)"
            )
            updateSessionState()
        } catch is CancellationError {
            guard isCurrentSearchOperation(context.sessionID, operationID: operationID) else { return }
            logSession(event: "resume-cancelled", detail: "completed=\(reports.count)")
            updateSessionState()
        } catch {
            guard isCurrentSearchOperation(context.sessionID, operationID: operationID) else { return }
            errorMessage = error.localizedDescription
            updateSessionState()
        }
    }

    private func logSession(event: String, detail: String) {
        let line = "search session=\(activeSearchSessionID) event=\(event) scope=\(scope.title) keywordLen=\(keyword.count) \(detail)"
        lastSessionDiagnostic = line
        logger.log(line, category: "search")
    }

    /// 单源重试：不重置其他源结果，仅重跑指定源并增量合并
    ///
    /// The retry runs outside `activeSearchTask`, so it can not rely on task cancellation to
    /// invalidate it. It therefore pins the session it was started for and re-checks it after the
    /// await, exactly like `runSearch` / `loadNextPage`: a retry that lands after `cancelSearch()`
    /// or after a new search must not repopulate the session it no longer belongs to.
    func retrySource(sourceID: String) async {
        guard let snapshot = makeRetrySnapshot(sourceID: sourceID) else { return }
        _ = await retrySource(snapshot)
    }

    /// 登录前冻结快照：session、关键词、页码取自调用时刻。
    /// 关键词为空时返回 nil（与原有 guard 语义一致）。
    func makeRetrySnapshot(sourceID: String) -> SearchSourceRetrySnapshot? {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return SearchSourceRetrySnapshot(
            sessionID: activeSearchSessionID,
            sourceID: sourceID,
            keyword: trimmed,
            page: currentPage
        )
    }

    /// 快照重跑：先校验 snapshot 会话仍是当前会话，再用冻结的关键词/页码
    /// 请求，落地前再校验一次。调用方按返回值区分 applied/stale/busy/failed。
    @discardableResult
    func retrySource(_ snapshot: SearchSourceRetrySnapshot) async -> SearchSourceRetryOutcome {
        guard !isSearching, !isLoadingNextPage else { return .busy }
        guard isCurrentSearchSession(snapshot.sessionID) else { return .stale }
        let operationID = activeOperationID
        sessionState.perSourceStates[snapshot.sourceID] = .running

        do {
            let (newItems, newReport) = try await searchBooksUseCase.executeSingleSource(
                sourceID: snapshot.sourceID,
                keyword: snapshot.keyword,
                page: snapshot.page,
                resultFilter: resultFilterMode
            )
            guard isCurrentSearchOperation(snapshot.sessionID, operationID: operationID) else { return .stale }

            if let idx = reports.firstIndex(where: { $0.sourceID == snapshot.sourceID }) {
                reports[idx] = newReport
            } else {
                reports.append(newReport)
            }

            let filtered = SearchBooksUseCase.applyPerSourceFilter(newItems, keyword: snapshot.keyword, mode: resultFilterMode)
            var pageItems = rawItemsByPage[snapshot.page] ?? []
            pageItems.removeAll { $0.sourceID == snapshot.sourceID }
            pageItems.append(contentsOf: filtered)
            replaceRawItems(pageItems, page: snapshot.page)

            let merged = SearchResultDeduplicator().mergeSearchResults(
                rawItems,
                keyword: snapshot.keyword,
                mode: resultFilterMode
            )
            results = currentPage > 1 ? preservingVisibleOrder(in: merged) : merged
            updateSessionState()
            // executeSingleSource 把执行失败收敛为 success:false 的报告而非抛出，
            // 真正的失败信号在这里判定，调用方不再无脑 .resumed。
            return newReport.success ? .applied : .failed
        } catch is CancellationError {
            return .stale
        } catch {
            guard isCurrentSearchSession(snapshot.sessionID) else { return .stale }
            updateSessionState()
            return .failed
        }
    }

    /// 获取多来源书籍的原始候选条目列表
    func originCandidates(for item: SearchBookItem) -> [SearchBookItem] {
        // 书名/作者按繁简归一后比较：合并后的条目可能来自简体源和繁体源。
        let targetName = TextMatchNormalizer.canonical(item.bookName)
        let targetAuthor = TextMatchNormalizer.canonical(item.author ?? "")
        let candidates = rawItems.filter {
            TextMatchNormalizer.canonical($0.bookName) == targetName
                && TextMatchNormalizer.canonical($0.author ?? "") == targetAuthor
        }
        if candidates.isEmpty {
            return [item]
        }
        var seen = Set<String>()
        var unique: [SearchBookItem] = []
        for candidate in candidates {
            if seen.insert(candidate.sourceID).inserted {
                unique.append(candidate)
            }
        }
        return sortedSearchOrigins(unique)
    }

    var isScopedToSource: Bool {
        preferredSourceAlias != nil
    }

    var searchPlaceholder: String {
        if let preferredSourceName, !preferredSourceName.isEmpty {
            return String(localized: "搜索\(preferredSourceName)")
        }
        return String(localized: "输入书名或作者")
    }

    // MARK: - Bookshelf Status（对标安卓 SearchViewModel.isInBookShelf / bookshelf set）

    /// 从书架数据更新匹配键集合（对标安卓 init 块：bookDao.flowAll → bookshelf keys）
    func updateBookshelfKeys(from books: [BookshelfItemViewData]) {
        var keys = Set<String>()
        var canonicalKeys = Set<String>()
        for book in books {
            Self.insertBookshelfKeys(
                title: book.title,
                originalTitle: book.originalTitle,
                author: book.author,
                detailURL: book.detailURL,
                into: &keys,
                canonicalKeys: &canonicalKeys
            )
        }
        bookshelfKeys = keys
        canonicalBookshelfKeys = canonicalKeys
    }

    /// 从轻量书架身份投影更新匹配键集合，避免仅判断「已在书架」时执行完整书架补全。
    func updateBookshelfKeys(from records: [BookshelfIdentityRecord]) {
        var keys = Set<String>()
        var canonicalKeys = Set<String>()
        for record in records {
            Self.insertBookshelfKeys(
                title: record.title,
                originalTitle: record.originalTitle,
                author: record.author,
                detailURL: ReadingDataHealth.detailURL(from: record.bookID),
                into: &keys,
                canonicalKeys: &canonicalKeys
            )
        }
        bookshelfKeys = keys
        canonicalBookshelfKeys = canonicalKeys
    }

    private static func insertBookshelfKeys(
        title: String,
        originalTitle: String?,
        author rawAuthor: String,
        detailURL: String?,
        into keys: inout Set<String>,
        canonicalKeys: inout Set<String>
    ) {
        let author = rawAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonicalAuthor = TextMatchNormalizer.canonical(author)
        // 用户改过书名后，搜索结果里的原书名仍要能识别为“已在书架”。
        for candidateTitle in Set([title, originalTitle ?? title]) {
            keys.insert(author.isEmpty || author == "未知作者" ? candidateTitle : "\(candidateTitle)-\(author)")
            keys.insert(candidateTitle)
            // 繁简归一后的派生键：搜索结果是繁体书名时也能识别为已在书架。
            let canonicalTitle = TextMatchNormalizer.canonical(candidateTitle)
            canonicalKeys.insert(canonicalAuthor.isEmpty || author == "未知作者" ? canonicalTitle : "\(canonicalTitle)-\(canonicalAuthor)")
            canonicalKeys.insert(canonicalTitle)
        }
        if let url = detailURL, !url.isEmpty {
            keys.insert(url)
        }
    }

    /// 对标安卓 SearchViewModel.isInBookShelf(book):
    /// ```kotlin
    /// val key = if (author.isNotBlank()) "$name-$author" else name
    /// return bookshelf.contains(key) || bookshelf.contains(bookUrl)
    /// ```
    func isInBookshelf(_ item: SearchBookItem) -> Bool {
        let author = (item.author ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let nameAuthor = author.isEmpty ? item.bookName : "\(item.bookName)-\(author)"
        if bookshelfKeys.contains(nameAuthor)
            || bookshelfKeys.contains(item.bookName)
            || bookshelfKeys.contains(item.detailUrl) {
            return true
        }
        // 书架里存的是简体书名、搜索结果是繁体书名（或反过来）时，再用归一键比一次。
        let canonicalName = TextMatchNormalizer.canonical(item.bookName)
        let canonicalAuthor = TextMatchNormalizer.canonical(author)
        let canonicalNameAuthor = canonicalAuthor.isEmpty ? canonicalName : "\(canonicalName)-\(canonicalAuthor)"
        return canonicalBookshelfKeys.contains(canonicalNameAuthor)
            || canonicalBookshelfKeys.contains(canonicalName)
    }

    // MARK: - Empty Result Auto-Expansion（对标安卓 SearchActivity.onSearchFinish alert）

    /// 执行空结果建议对应的操作（对标安卓 yesButton { ... }）
    func applyEmptySuggestion() async {
        guard let suggestion = emptySuggestion else { return }
        switch suggestion {
        case .disablePrecisionSearch:
            setResultFilterMode(.noFilter)
            emptySuggestion = nil
            await search(force: true)
        case .switchToAllSources:
            setScope(.all)
            emptySuggestion = nil
            await search(force: true)
        }
    }

    // MARK: - Private

    private func replaceRawItems(_ items: [SearchBookItem], page: Int) {
        rawItemsByPage[page] = items
        let allPages = rawItemsByPage.keys.sorted().flatMap { rawItemsByPage[$0] ?? [] }
        rawItems = SearchResultDeduplicator().mergeRawItems([], allPages)
    }

    private func mergeSourceReports(_ incoming: [SourceRunReport]) {
        var merged = reports
        var indices: [String: Int] = [:]
        for (index, report) in merged.enumerated() { indices[report.sourceID] = index }
        for report in incoming {
            if let index = indices[report.sourceID] {
                merged[index] = report
            } else {
                indices[report.sourceID] = merged.count
                merged.append(report)
            }
        }
        if merged != reports { reports = merged }
    }

    /// 对标安卓 SearchActivity.kt:436-455 空结果弹窗逻辑：
    /// - precision=true → 建议"关闭精准搜索"
    /// - precision=false 且非全部源 → 建议"切换到全部分组"
    private func buildEmptySuggestion() -> SearchEmptySuggestion? {
        if resultFilterMode != .noFilter {
            return .disablePrecisionSearch
        }
        if scope != .all && preferredSourceAlias == nil {
            return .switchToAllSources
        }
        return nil
    }

    private func beginSearchSession(signature: String?) -> Int {
        activeSearchSessionID += 1
        isSearchCancelled = false
        activeSearchSignature = signature
        clearProgressThrottle()
        lastProgressFlushAt = .distantPast
        return activeSearchSessionID
    }

    private func searchSignature(page: Int) -> String {
        [
            keyword.trimmingCharacters(in: .whitespacesAndNewlines),
            scope.title,
            preferredSourceAlias ?? "",
            sourceTypeFilter.rawValue,
            resultFilterMode.rawValue,
            String(page)
        ].joined(separator: "\u{1f}")
    }

    private func shouldStartSearch(signature: String) -> Bool {
        if isSearching, activeSearchSignature == signature {
            return false
        }
        if !isSearching,
           completedSearchSignature == signature,
           !results.isEmpty {
            return false
        }
        return true
    }

    fileprivate func isCurrentSearchOperation(_ sessionID: Int, operationID: UUID) -> Bool {
        activeOperationID == operationID && isCurrentSearchSession(sessionID)
    }

    private func isCurrentSearchSession(_ sessionID: Int) -> Bool {
        activeSearchSessionID == sessionID && !isSearchCancelled
    }

    func searchProgressUpdated(
        _ items: [SearchBookItem],
        rawItems: [SearchBookItem],
        reports: [SourceRunReport],
        sessionID: Int
    ) {
        guard isCurrentSearchSession(sessionID) else { return }
        guard isSearching || isLoadingNextPage else { return }
        if isResuming {
            var mergedReports = pendingProgressReports ?? self.reports
            for report in reports {
                if let idx = mergedReports.firstIndex(where: { $0.sourceID == report.sourceID }) {
                    mergedReports[idx] = report
                } else {
                    mergedReports.append(report)
                }
            }
            pendingProgressReports = mergedReports
            let baseRaw = pendingProgressRawItems ?? rawItemsByPage[activeResultPage] ?? []
            pendingProgressRawItems = SearchResultDeduplicator().mergeRawItems(baseRaw, rawItems)
            pendingProgressItems = SearchResultDeduplicator().mergeSearchResults(
                pendingProgressRawItems ?? [],
                keyword: keyword,
                mode: resultFilterMode
            )
        } else {
            pendingProgressItems = items
            if !rawItems.isEmpty {
                pendingProgressRawItems = rawItems
            }
            pendingProgressReports = reports
        }
        if isSearching, !isLoadingNextPage, !isResuming,
           activeResultPage == 1, results.isEmpty,
           pendingProgressItems?.isEmpty == false {
            flushPendingProgress(sessionID: sessionID)
            return
        }
        let elapsed = Date().timeIntervalSince(lastProgressFlushAt)
        if elapsed >= progressUpdateInterval {
            flushPendingProgress(sessionID: sessionID)
        } else {
            scheduleProgressFlush(after: progressUpdateInterval - elapsed, sessionID: sessionID)
        }
    }

    private func scheduleProgressFlush(after delay: TimeInterval, sessionID: Int) {
        guard progressFlushTask == nil else { return }
        let operationID = activeOperationID
        progressFlushTask = Task { [weak self] in
            let nanoseconds = UInt64(max(0, delay) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !Task.isCancelled,
                      let self,
                      self.isCurrentSearchOperation(sessionID, operationID: operationID) else { return }
                self.flushPendingProgress(sessionID: sessionID)
            }
        }
    }

    private func flushPendingProgress(sessionID: Int) {
        let flushStart = ProcessInfo.processInfo.systemUptime
        defer {
            let ms = (ProcessInfo.processInfo.systemUptime - flushStart) * 1000
            progressFlushStats.count += 1
            progressFlushStats.totalMs += ms
            progressFlushStats.maxMs = max(progressFlushStats.maxMs, ms)
        }
        guard isCurrentSearchSession(sessionID) else {
            clearProgressThrottle()
            return
        }
        guard pendingProgressItems != nil || pendingProgressReports != nil || pendingProgressRawItems != nil else {
            progressFlushTask?.cancel()
            progressFlushTask = nil
            return
        }
        let items = pendingProgressItems
        let nextReports = pendingProgressReports
        let nextRaw = pendingProgressRawItems
        pendingProgressItems = nil
        pendingProgressReports = nil
        pendingProgressRawItems = nil
        progressFlushTask?.cancel()
        progressFlushTask = nil
        lastProgressFlushAt = Date()
        if let nextReports, shouldApplyReportsUpdate(nextReports) {
            if isLoadingNextPage { mergeSourceReports(nextReports) } else { reports = nextReports }
        }
        if let nextRaw {
            replaceRawItems(nextRaw, page: activeResultPage)
        }
        guard let items else {
            updateSessionState()
            return
        }
        let merged: [SearchBookItem]
        if isLoadingNextPage || isResuming {
            let ranked = SearchResultDeduplicator().mergeSearchResults(
                rawItems,
                keyword: keyword,
                mode: resultFilterMode
            )
            merged = isLoadingNextPage || currentPage > 1 ? preservingVisibleOrder(in: ranked) : ranked
        } else {
            merged = items
        }
        if shouldApplyResultsUpdate(merged) {
            results = merged
        }
        updateSessionState()
    }

    private func shouldApplyReportsUpdate(_ next: [SourceRunReport]) -> Bool {
        next != reports
    }

    private func shouldApplyResultsUpdate(_ next: [SearchBookItem]) -> Bool {
        next != results
    }

    /// Keep visible search rows anchored while later pages merge new sources and titles.
    private func preservingVisibleOrder(in ranked: [SearchBookItem]) -> [SearchBookItem] {
        var byID = Dictionary(ranked.map { ($0.searchResultID, $0) }, uniquingKeysWith: { first, _ in first })
        let updated = results.compactMap { byID.removeValue(forKey: $0.searchResultID) }
        let appended = ranked.filter { byID.removeValue(forKey: $0.searchResultID) != nil }
        return updated + appended
    }

    fileprivate func searchFinished(isEmpty: Bool, hasMore: Bool, sessionID: Int) {
        guard isCurrentSearchSession(sessionID) else { return }
        flushPendingProgress(sessionID: sessionID)
        logProgressFlushStats(outcome: "finished")
        // 对标安卓 onSearchFinish(isEmpty, hasMore)
        canLoadNextPage = hasMore
        if nextPageBaseResults != nil {
            updateSessionState()
            return
        }
        if isEmpty, !hasMore {
            emptySuggestion = buildEmptySuggestion()
        }
        updateSessionState()
    }

    fileprivate func searchCancelled(reason: String?, sessionID: Int) {
        guard isCurrentSearchSession(sessionID) else { return }
        logProgressFlushStats(outcome: "cancelled")
        clearProgressThrottle()
        errorMessage = reason
        canLoadNextPage = false
        updateSessionState()
    }

    private func logProgressFlushStats(outcome: String) {
        guard progressFlushStats.count > 0 else { return }
        PerfTrace.mark(
            "search.mainFlush",
            "outcome=\(outcome) count=\(progressFlushStats.count) totalMs=\(Int(progressFlushStats.totalMs)) maxMs=\(Int(progressFlushStats.maxMs)) results=\(results.count) reports=\(reports.count)"
        )
        progressFlushStats = (0, 0, 0)
    }

    private func clearProgressThrottle() {
        progressFlushTask?.cancel()
        progressFlushTask = nil
        pendingProgressItems = nil
        pendingProgressRawItems = nil
        pendingProgressReports = nil
    }

    /// Rebuilds the derived session view state.
    ///
    /// `isPaused` defaults to `nil`, which preserves the current pause flag. That matters because
    /// `pauseSearch()` cancels the running task rather than invalidating its session, so the task's
    /// own cleanup (`defer` / cancellation `catch`) reaches this method afterwards. A `false`
    /// default here would silently un-pause the session and make `resumeSessionFromPause()` a no-op.
    /// Callers that genuinely change the pause state pass it explicitly.
    private func updateSessionState(runID: String? = nil, isPaused: Bool? = nil) {
        var states: [String: SourceOperationStatus] = [:]
        var rawCountBySource: [String: Int] = [:]
        for item in rawItems {
            rawCountBySource[item.sourceID, default: 0] += 1
        }
        for report in reports {
            let count = rawCountBySource[report.sourceID] ?? 0
            states[report.sourceID] = SourceOperationStatus.classify(report: report, resultCount: count)
        }
        var originSummary: [String: Int] = [:]
        for item in results {
            let key = item.bookName + "::" + (item.author ?? "")
            originSummary[key] = max(originSummary[key] ?? 1, item.originCount)
        }
        let effectiveRunID = runID ?? (activeSearchContext != nil ? "\(activeSearchContext!.sessionID)" : "")
        let resolvedIsPaused = isPaused ?? sessionState.isPaused
        sessionState = SearchSessionViewState(
            query: keyword,
            page: currentPage,
            scope: scope,
            resultFilter: resultFilterMode,
            runID: effectiveRunID,
            isPaused: resolvedIsPaused,
            perSourceStates: states,
            results: results,
            deduplicatedOriginSummary: originSummary,
            hasMore: canLoadNextPage
        )
    }

    private func searchFeedback(from response: SearchBooksResponse) -> String? {
        guard response.items.isEmpty else {
            return nil
        }

        let failures = response.sourceReports.filter { !$0.success }
        guard !failures.isEmpty else {
            return nil
        }

        if failures.count == response.sourceReports.count {
            if let firstMessage = failures.compactMap(\.message).first, !firstMessage.isEmpty {
                return firstMessage
            }
            return String(localized: "当前书源都没有返回可用结果。")
        }

        return nil
    }
}

private final class SearchProgressSessionObserver: SearchProgressObserver, @unchecked Sendable {
    private weak var owner: SearchViewModel?
    private let sessionID: Int
    private let operationID: UUID

    init(owner: SearchViewModel, sessionID: Int, operationID: UUID) {
        self.owner = owner
        self.sessionID = sessionID
        self.operationID = operationID
    }

    func searchProgressUpdated(_ items: [SearchBookItem], reports: [SourceRunReport]) async {
        await MainActor.run { [weak owner] in
            guard let owner, owner.isCurrentSearchOperation(sessionID, operationID: operationID) else { return }
            owner.searchProgressUpdated(items, rawItems: [], reports: reports, sessionID: sessionID)
        }
    }

    func searchProgressUpdated(_ items: [SearchBookItem], rawItems: [SearchBookItem], reports: [SourceRunReport]) async {
        await MainActor.run { [weak owner] in
            guard let owner, owner.isCurrentSearchOperation(sessionID, operationID: operationID) else { return }
            owner.searchProgressUpdated(items, rawItems: rawItems, reports: reports, sessionID: sessionID)
        }
    }

    func searchStarted(targetSourceCount: Int) async {
        await MainActor.run { [weak owner] in
            guard let owner, owner.isCurrentSearchOperation(sessionID, operationID: operationID) else { return }
            owner.searchStarted(targetSourceCount: targetSourceCount, sessionID: sessionID)
        }
    }

    func searchFinished(isEmpty: Bool, hasMore: Bool) async {
        await MainActor.run { [weak owner] in
            guard let owner, owner.isCurrentSearchOperation(sessionID, operationID: operationID) else { return }
            owner.searchFinished(isEmpty: isEmpty, hasMore: hasMore, sessionID: sessionID)
        }
    }

    func searchCancelled(reason: String?) async {
        await MainActor.run { [weak owner] in
            guard let owner, owner.isCurrentSearchOperation(sessionID, operationID: operationID) else { return }
            owner.searchCancelled(reason: reason, sessionID: sessionID)
        }
    }
}
