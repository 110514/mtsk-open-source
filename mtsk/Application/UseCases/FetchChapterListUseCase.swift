//
//  FetchChapterListUseCase.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import CryptoKit
import Foundation

struct ChapterListRefreshContext: Equatable {
    enum Reason: String, Equatable {
        case readerInitial
        case readerBackground
        case readerOpening
        case readerRepair
        case bookshelfRefresh
        case explicitReload
    }

    let currentChapterIndex: Int
    let totalChapters: Int
    let hasUsableCatalog: Bool
    let lastRefreshAt: Date?
    let reason: Reason
    let now: Date
    let currentChapter: ChapterItem?

    init(
        currentChapterIndex: Int,
        totalChapters: Int,
        hasUsableCatalog: Bool,
        lastRefreshAt: Date?,
        reason: Reason,
        now: Date = Date(),
        currentChapter: ChapterItem? = nil
    ) {
        self.currentChapterIndex = currentChapterIndex
        self.totalChapters = totalChapters
        self.hasUsableCatalog = hasUsableCatalog
        self.lastRefreshAt = lastRefreshAt
        self.reason = reason
        self.now = now
        self.currentChapter = currentChapter
    }
}

enum ChapterListRefreshPolicy {
    static let nearEndChapterThreshold = 3
    static let cooldown: TimeInterval = 10 * 60

    static func shouldScheduleBackgroundSync(
        hasUsableCatalog: Bool,
        currentIndex: Int,
        totalChapters: Int,
        lastRefreshAt: Date?,
        now: Date = Date()
    ) -> Bool {
        guard hasUsableCatalog, totalChapters > 1 else {
            return true
        }
        let remaining = totalChapters - currentIndex - 1
        guard remaining < nearEndChapterThreshold else {
            return false
        }
        if let lastRefreshAt, now.timeIntervalSince(lastRefreshAt) < cooldown {
            return false
        }
        return true
    }

    static func shouldRefreshCachedCatalog(
        cachedLooksIncomplete: Bool,
        cacheAge: TimeInterval,
        cacheMaxAge: TimeInterval,
        context: ChapterListRefreshContext?
    ) -> Bool {
        guard let context else {
            return cachedLooksIncomplete || cacheAge > cacheMaxAge
        }
        guard context.hasUsableCatalog, context.totalChapters > 1 else {
            return true
        }
        if context.reason == .readerOpening, cacheAge >= min(cacheMaxAge, cooldown) {
            return true
        }
        let shouldRefreshForPosition = shouldScheduleBackgroundSync(
            hasUsableCatalog: context.hasUsableCatalog,
            currentIndex: context.currentChapterIndex,
            totalChapters: context.totalChapters,
            lastRefreshAt: context.lastRefreshAt,
            now: context.now
        )
        if shouldRefreshForPosition {
            return true
        }
        return false
    }
}

private enum ChapterListInFlightStore {
    static let shared = ReaderCatalogSessionStore(failureTTL: 20)
}

struct FetchChapterListUseCase {
    private let sourceRepository: SourceRepositoryProtocol
    private let cacheRepository: CacheRepositoryProtocol
    private let runner: SourceActionRunning
    /// 也供临时组装的换源用例复用，保证换源各阶段日志写进诊断文件。
    let logger: AppLogger?
    private let cacheMaxAge: TimeInterval = 6 * 60 * 60

    init(
        sourceRepository: SourceRepositoryProtocol,
        cacheRepository: CacheRepositoryProtocol,
        runner: SourceActionRunning,
        logger: AppLogger? = nil
    ) {
        self.sourceRepository = sourceRepository
        self.cacheRepository = cacheRepository
        self.runner = runner
        self.logger = logger
    }

    func sourceRepositoryForOpeningSnapshot(_ sourceID: String) async throws -> StoredSource? {
        try await sourceRepository.resolveBookSource(alias: sourceID)
    }

    /// A persisted chapter carries the TOC RuleData handoff. Require an exact
    /// context scope (legacy unscoped rows are insufficient for fast entry).
    /// Source updates invalidate this row transactionally; recheck the rules
    /// after the read to avoid selecting a row across an update.
    func readerOpeningCatalog(
        sourceID: String, chapterListURL: String, bookContext: [String: String]
    ) async throws -> [ChapterItem] {
        guard let before = try await sourceRepository.resolveBookSource(alias: sourceID),
              let entry = try await cacheRepository.fetchChapterList(sourceID: sourceID, chapterListURL: chapterListURL),
              entry.contextScope == Self.bookContextScope(Self.chapterListBookContext(bookContext, chapterListURL: chapterListURL)),
              Self.catalogMatchesSource(entry, source: before),
              let after = try await sourceRepository.resolveBookSource(alias: sourceID),
              Self.ruleFingerprint(before) == Self.ruleFingerprint(after) else { return [] }
        let chapters = filterPlausibleChapterList(ReaderCatalogOrder.normalize(entry.chapters), chapterListURL: chapterListURL)
        guard !cachedChapterListLooksIncomplete(entry, requestedURL: chapterListURL, normalizedChapters: chapters) else { return [] }
        if let html = entry.tocHtml {
            await ChapterListHTMLRuntimeStore.shared.store(html, sourceID: sourceID, chapterListURL: chapterListURL)
        }
        return chapters
    }

    /// 懒加载入口：只解析目录最前面的若干章（不翻页、不写缓存），让“开始阅读”不必等整本目录。
    /// 完整目录由阅读器进入后在后台同步（ReaderStore.syncChapterList）。
    func openingHead(
        sourceID: String,
        chapterListURL: String,
        bookContext: [String: String],
        limit: Int = 12
    ) async throws -> [ChapterItem] {
        guard let source = try await sourceRepository.resolveBookSource(alias: sourceID) else {
            throw ReaderError.sourceNotFound(sourceID)
        }
        let context = Self.chapterListBookContext(bookContext, chapterListURL: chapterListURL)
        // 倒序目录（规则带 "-" 或书设了 reverseToc）的开头在原始结果末尾，前缀不是第 1 章：
        // 不走懒加载，交回完整目录路径。
        let listRule = source.normalized.legadoSource?.ruleToc?.chapterList ?? source.normalized.chapterList.list
        guard LegadoChapterListOrderPipeline.preservesRawOrder(
            listRule: listRule,
            reverseToc: LegadoSourceActionRunner.isReverseToc(context)
        ) else { return [] }
        // iOS 16.0–16.3 TaskLocal.withValue 崩溃（详见 SourcePipelineAdmission.withPermit 注释）。
        // 老系统跳过 headLimit 标记：目录按完整列表解析，懒加载前缀优化降级不崩。
        let (chapters, _) = try await loadChapterListWithHeadLimit(context: context, source: source, chapterListURL: chapterListURL, limit: limit)
        return filterPlausibleChapterList(ReaderCatalogOrder.normalize(chapters), chapterListURL: chapterListURL)
    }

    /// 目录加载的 TaskLocal 兼容封装：iOS 16.4+ 传 headLimit，老系统直接执行。
    private func loadChapterListWithHeadLimit(
        context: [String: String], source: StoredSource, chapterListURL: String, limit: Int
    ) async throws -> ([ChapterItem], SourceRunReport) {
        if #available(iOS 17.0, *) {
            return try await LegadoSourceActionRunner.$catalogHeadLimit.withValue(max(1, limit)) {
                try await self.runner.runChapterList(
                    source: source.normalized,
                    inputURL: chapterListURL,
                    book: context,
                    runPreUpdateJs: true
                )
            }
        } else {
            return try await runner.runChapterList(
                source: source.normalized,
                inputURL: chapterListURL,
                book: context,
                runPreUpdateJs: true
            )
        }
    }

    /// Returns a stable prefix as soon as the requested chapter and its next
    /// chapter are known. A full subscriber keeps this same parse running and
    /// persists only its complete result through execute's existing guards.
    func readerOpeningPrefix(
        sourceID: String, chapterListURL: String, bookContext: [String: String],
        chapterURL: String? = nil, chapterIndex: Int? = nil, followingCount: Int = 1
    ) async throws -> [ChapterItem] {
        try await readerOpeningCatalogResult(sourceID: sourceID, chapterListURL: chapterListURL,
            bookContext: bookContext, chapterURL: chapterURL, chapterIndex: chapterIndex,
            followingCount: followingCount).0
    }

    func readerOpeningCatalogResult(
        sourceID: String, chapterListURL: String, bookContext: [String: String],
        chapterURL: String? = nil, chapterIndex: Int? = nil, followingCount: Int = 1
    ) async throws -> ([ChapterItem], SourceRunReport) {
        if let cached = try? await readerOpeningCatalog(
            sourceID: sourceID, chapterListURL: chapterListURL, bookContext: bookContext), !cached.isEmpty {
            return (cached, cacheHitReport(sourceID: sourceID, chapterListURL: chapterListURL,
                chapters: cached.count, cachedLooksIncomplete: false, refreshContext: nil))
        }
        let result = try await execute(sourceID: sourceID, chapterListURL: chapterListURL,
            refreshContext: ChapterListRefreshContext(currentChapterIndex: 0, totalChapters: 0,
                hasUsableCatalog: false, lastRefreshAt: nil, reason: .readerInitial),
            bookContext: bookContext,
            openingTarget: .init(chapterURL: chapterURL, chapterIndex: chapterIndex, followingCount: max(1, followingCount)))
        try Task.checkCancellation()
        return result
    }

    func execute(
        sourceID: String, chapterListURL: String, forceRefresh: Bool = false,
        refreshContext: ChapterListRefreshContext? = nil,
        bookContext: [String: String] = [:],
        openingTarget: ReaderCatalogSessionStore.Target? = nil
    ) async throws -> ([ChapterItem], SourceRunReport) {
        if forceRefresh {
            // catalogProgress 为 @Sendable async 闭包类型，先单独对齐 Swift 6 的 @backDeployed(before: iOS 18.0) 边界；
            // iOS 18 以下跳过 TaskLocal 绑定直接执行，待真机验证后再决定是否扩大范围或改用具名包装类型。
            let run = { try await self.executeUnshared(sourceID: sourceID, chapterListURL: chapterListURL,
                forceRefresh: true, refreshContext: refreshContext, bookContext: bookContext) }
            if #available(iOS 18.0, *) {
                logger?.logRuntime("[detail.stage] stage=catalogSessionEnter sourceID=\(sourceID) forceRefresh=true usesCatalogProgress=true", category: "diagnostic", level: .info)
                return try await LegadoSourceActionRunner.$catalogProgress.withValue(nil) {
                    try await run()
                }
            } else {
                logger?.logRuntime("[detail.stage] stage=catalogSessionEnter sourceID=\(sourceID) forceRefresh=true usesCatalogProgress=false", category: "diagnostic", level: .info)
                return try await run()
            }
        }
        guard let source = try await sourceRepository.resolveBookSource(alias: sourceID) else {
            return try await executeUnshared(sourceID: sourceID, chapterListURL: chapterListURL,
                refreshContext: refreshContext, bookContext: bookContext)
        }
        let scope = Self.bookContextScope(Self.chapterListBookContext(bookContext, chapterListURL: chapterListURL))
        let target = refreshContext?.currentChapter
        let targetScope = target.map { "\($0.url)::\($0.title)" } ?? ""
        let key = "\(sourceID)::\(normalizedChapterURLMatchText(chapterListURL))::rules=\(Self.ruleFingerprint(source))::ctx=\(scope)::target=\(targetScope)"
        let result = try await ChapterListInFlightStore.shared.value(for: key, target: openingTarget) { progressChannel in
            // 保持 iOS 18.0+ TaskLocal 边界；iOS 18 以下直接执行而不传递进度发布器，仅失去流式前缀共享。
            if #available(iOS 18.0, *) {
                logger?.logRuntime("[detail.stage] stage=catalogSessionEnter sourceID=\(sourceID) forceRefresh=false openingTarget=\(openingTarget != nil) usesCatalogProgress=true", category: "diagnostic", level: .info)
                return try await LegadoSourceActionRunner.$catalogProgress.withValue(progressChannel) {
                    try await executeUnshared(sourceID: sourceID, chapterListURL: chapterListURL,
                        refreshContext: refreshContext, bookContext: bookContext)
                }
            } else {
                logger?.logRuntime("[detail.stage] stage=catalogSessionEnter sourceID=\(sourceID) forceRefresh=false openingTarget=\(openingTarget != nil) usesCatalogProgress=false", category: "diagnostic", level: .info)
                return try await executeUnshared(sourceID: sourceID, chapterListURL: chapterListURL,
                    refreshContext: refreshContext, bookContext: bookContext)
            }
        }
        try Task.checkCancellation()
        if openingTarget != nil {
            guard let current = try await sourceRepository.resolveBookSource(alias: sourceID),
                  Self.ruleFingerprint(current) == Self.ruleFingerprint(source) else { throw CancellationError() }
        }
        return result
    }

    func pauseCatalogSessions() async {
        await ChapterListInFlightStore.shared.cancelOrphans()
    }

    private func executeUnshared(
        sourceID: String,
        chapterListURL: String,
        forceRefresh: Bool = false,
        refreshContext: ChapterListRefreshContext? = nil,
        bookContext: [String: String] = [:]
    ) async throws -> ([ChapterItem], SourceRunReport) {
        logger?.logRuntime("[detail.stage] stage=catalogParseEnter sourceID=\(sourceID) forceRefresh=\(forceRefresh) hasURL=\(!chapterListURL.isEmpty)", category: "diagnostic", level: .info)
        let trace = logger.map { ReaderOpeningTrace(logger: $0) }
        trace?.mark("catalogCacheLookup")
        defer { trace?.mark("catalogUseCaseFinished") }
        let now = refreshContext?.now ?? Date()
        // Bind a cache rewrite to the rules observed before reading the cache.
        // A rule update between read and rewrite must not resurrect the old row.
        let cachedSourceSnapshot = try? await sourceRepository.resolveBookSource(alias: sourceID)
        let fetched = try await cacheRepository.fetchChapterList(
            sourceID: sourceID,
            chapterListURL: chapterListURL
        )
        // PR-18/F4: context 作用域过滤 —— 异 scope 一律视作未命中(重抓并以本 ctx 的
        // scope 覆写落库); 空串 = 升级前旧行/测试手工构造行, 宽容放行(保既有 hit 测试
        // 与旧数据, 6h TTL 后自然重抓升级为带 scope 行), 无全量冷启动。
        let normalizedContext = Self.chapterListBookContext(bookContext, chapterListURL: chapterListURL)
        let contextScope = Self.bookContextScope(normalizedContext)
        let cached = Self.scopeFiltered(fetched, contextScope: contextScope, source: cachedSourceSnapshot)
        let normalizedCachedChapters = cached.map {
            filterPlausibleChapterList(
                ReaderCatalogOrder.normalize($0.chapters),
                chapterListURL: chapterListURL
            )
        }
        let cachedLooksIncomplete = cached.map {
            cachedChapterListLooksIncomplete(
                $0,
                requestedURL: chapterListURL,
                normalizedChapters: normalizedCachedChapters ?? $0.chapters
            )
        } ?? false
        if let cacheHit = try await cacheHitResult(
            sourceID: sourceID,
            chapterListURL: chapterListURL,
            forceRefresh: forceRefresh,
            refreshContext: refreshContext,
            now: now,
            cached: cached,
            normalizedCachedChapters: normalizedCachedChapters,
            cachedLooksIncomplete: cachedLooksIncomplete,
            expectingRawJSON: cachedSourceSnapshot?.rawJSON
        ) {
            return cacheHit
        }

        guard let source = try await sourceRepository.resolveBookSource(alias: sourceID) else {
            throw ReaderError.sourceNotFound(sourceID)
        }
        // PR-3（审计 F3）：本次运行绑定的规则代数；在飞键与落库守卫都用它隔离
        // “同源同 URL 但规则已变”的旧任务/旧结果。
        let runFingerprint = Self.ruleFingerprint(source)
        do {
            let result = try await loadRemoteChapters(
                source: source,
                sourceID: sourceID,
                chapterListURL: chapterListURL,
                bookContext: bookContext
            )
            trace?.mark("catalogRemoteReady", count: result.0.count)
            let normalizedChapters = filterPlausibleChapterList(
                ReaderCatalogOrder.normalize(result.0),
                chapterListURL: chapterListURL
            )
            if let preservationReason = cachedCatalogPreservationReason(
                cachedChapters: normalizedCachedChapters,
                cachedLooksIncomplete: cachedLooksIncomplete,
                remoteChapters: normalizedChapters,
                report: result.1,
                forceRefresh: forceRefresh,
                reason: refreshContext?.reason
            ) {
                return (
                    normalizedCachedChapters ?? [],
                    preservedCacheReport(
                        sourceID: sourceID,
                        chapterListURL: chapterListURL,
                        remoteReport: result.1,
                        cachedCount: normalizedCachedChapters?.count ?? 0,
                        remoteCount: normalizedChapters.count,
                        reason: preservationReason
                    )
                )
            }
            // F1（审计 2026-09-22）：部分目录不得以完整身份落库，与正文路径
            // FetchChapterContentUseCase 的 `nextPageUrl == nil` 守卫同构。
            // 分页中途失败/预算截断的 partial 结果本次仍返回给调用方，但不写
            // chapter_list_cache —— 否则缺章列表会被后续读取当完整目录命中
            //（cachedChapterListLooksIncomplete 启发式识别不了真实章节 URL 形态）。
            // PR-3：再叠一层规则代数守卫 —— 飞行中规则被更新则本次结果已过期，
            // 跳过落库（与 upsert 失效互补：失效清旧行，这里阻止旧任务写回新行）。
            let currentFingerprint = (try? await sourceRepository
                .resolveBookSource(alias: sourceID)).map(Self.ruleFingerprint)
            // 被取消的任务里 `try?` 的 JS 规则会静默返回空；取消后不要把可能残缺的结果落库。
            try Task.checkCancellation()
            if !normalizedChapters.isEmpty,
               !result.1.isPartialChapterList,
               (refreshContext?.currentChapter.map { current in
                   normalizedChapters.contains { chaptersRepresentSameChapter($0, current) }
               } ?? true),
               currentFingerprint == runFingerprint {
                try await cacheRepository.saveChapterList(
                    ChapterListCacheEntry(
                        sourceID: sourceID,
                        chapterListURL: chapterListURL,
                        chapters: normalizedChapters,
                        fetchedAt: now,
                        // PR-6（Android 对照 BookInfo.kt:153 / WebBook.kt:236,314）：
                        // Android 的 book.tocHtml 是**持久共享槽** —— 写入一次、读取
                        // 从不消费（仅 releaseHtmlData 生命周期清理）。此处原用消费式
                        // take：读后清槽会让后续正文阶段拿不到 tocHtml（Android 永久
                        // 保留）；同 key 共享读取本身就是 Android 语义（共享槽非缺陷）。
                        tocHtml: await ChapterListHTMLRuntimeStore.shared.get(
                            sourceID: sourceID,
                            chapterListURL: chapterListURL
                        ) ?? cached?.tocHtml,
                        contextScope: contextScope
                    ),
                    expectingRawJSON: source.rawJSON
                )
                trace?.mark("catalogPersisted", count: normalizedChapters.count)
            }
            return (normalizedChapters, result.1)
        } catch {
            if let normalizedCachedChapters, !cachedLooksIncomplete, !normalizedCachedChapters.isEmpty {
                return (
                    normalizedCachedChapters,
                    staleCacheFallbackReport(
                        sourceID: sourceID,
                        chapterListURL: chapterListURL,
                        error: error
                    )
                )
            }
            throw error
        }
    }

    /// 远端 partial 刷新命中完整旧缓存时保留缓存的报告（从 execute 抽出）。
    private func preservedCacheReport(
        sourceID: String,
        chapterListURL: String,
        remoteReport: SourceRunReport,
        cachedCount: Int,
        remoteCount: Int,
        reason: String
    ) -> SourceRunReport {
        SourceRunReport(
            sourceID: sourceID,
            sourceName: sourceID,
            actionID: "chapterList",
            success: true,
            runtimeEngine: "cache",
            requestURL: chapterListURL,
            executedRequestURL: remoteReport.executedRequestURL,
            finalResponseURL: remoteReport.finalResponseURL,
            attemptedRequestURLs: remoteReport.attemptedRequestURLs,
            resolvedSourceAlias: sourceID,
            message: "cache-preserved over \(reason) cached=\(cachedCount), remote=\(remoteCount); \(remoteReport.message ?? "")",
            elapsedMs: remoteReport.elapsedMs
        )
    }

    /// 远端失败时回退到可用旧缓存的报告（从 execute 抽出）。
    private func staleCacheFallbackReport(
        sourceID: String,
        chapterListURL: String,
        error: Error
    ) -> SourceRunReport {
        SourceRunReport(
            sourceID: sourceID,
            sourceName: sourceID,
            actionID: "chapterList",
            success: true,
            runtimeEngine: "cache",
            requestURL: chapterListURL,
            executedRequestURL: chapterListURL,
            finalResponseURL: chapterListURL,
            resolvedSourceAlias: sourceID,
            message: "stale-cache fallback after error: \(error.localizedDescription)",
            elapsedMs: 0
        )
    }

    /// 缓存命中分支（从 execute 抽出，行为逐分支等价）：
    /// 1) 不完整缓存 + 刷新策略未要求 → 直接用原始缓存返回（incomplete-cache-deferred）；
    /// 2) 归一化后可用的缓存 → 用归一化结果返回（必要时回写归一化形态）。
    /// 两个分支共享同一份刷新决策（入参相同，结果必然相同）。
    private func cacheHitResult(
        sourceID: String,
        chapterListURL: String,
        forceRefresh: Bool,
        refreshContext: ChapterListRefreshContext?,
        now: Date,
        cached: ChapterListCacheEntry?,
        normalizedCachedChapters: [ChapterItem]?,
        cachedLooksIncomplete: Bool,
        expectingRawJSON: String?
    ) async throws -> ([ChapterItem], SourceRunReport)? {
        guard !forceRefresh, let cached else { return nil }
        let shouldRefresh = ChapterListRefreshPolicy.shouldRefreshCachedCatalog(
            cachedLooksIncomplete: cachedLooksIncomplete,
            cacheAge: now.timeIntervalSince(cached.fetchedAt),
            cacheMaxAge: cacheMaxAge,
            context: refreshContext
        )
        if cachedLooksIncomplete, !cached.chapters.isEmpty, !shouldRefresh {
            return (
                cached.chapters,
                cacheHitReport(
                    sourceID: sourceID,
                    chapterListURL: chapterListURL,
                    chapters: cached.chapters.count,
                    cachedLooksIncomplete: cachedLooksIncomplete,
                    refreshContext: refreshContext
                )
            )
        }
        if let normalizedCachedChapters, !normalizedCachedChapters.isEmpty, !shouldRefresh {
            if normalizedCachedChapters != cached.chapters, let expectingRawJSON {
                try? await cacheRepository.saveChapterList(
                    ChapterListCacheEntry(
                        sourceID: cached.sourceID,
                        chapterListURL: cached.chapterListURL,
                        chapters: normalizedCachedChapters,
                        fetchedAt: cached.fetchedAt,
                        tocHtml: cached.tocHtml,
                        contextScope: cached.contextScope
                    ),
                    expectingRawJSON: expectingRawJSON
                )
            }
            return (
                normalizedCachedChapters,
                cacheHitReport(
                    sourceID: sourceID,
                    chapterListURL: chapterListURL,
                    chapters: normalizedCachedChapters.count,
                    cachedLooksIncomplete: cachedLooksIncomplete,
                    refreshContext: refreshContext
                )
            )
        }
        return nil
    }

    private func cacheHitReport(
        sourceID: String,
        chapterListURL: String,
        chapters: Int,
        cachedLooksIncomplete: Bool,
        refreshContext: ChapterListRefreshContext?
    ) -> SourceRunReport {
        SourceRunReport(
            sourceID: sourceID,
            sourceName: sourceID,
            actionID: "chapterList",
            success: true,
            runtimeEngine: "cache",
            requestURL: chapterListURL,
            executedRequestURL: chapterListURL,
            finalResponseURL: chapterListURL,
            resolvedSourceAlias: sourceID,
            message: cacheHitMessage(
                chapters: chapters,
                cachedLooksIncomplete: cachedLooksIncomplete,
                refreshContext: refreshContext
            ),
            elapsedMs: 0
        )
    }

    /// 审计 F3：规则代数指纹。规则载荷变化 → 指纹变化；同载荷重复导入不变。
    /// Used by in-flight tasks, guarded cache writes and reader checkpoints.
    static func ruleFingerprint(_ source: StoredSource) -> String {
        let payload = source.rawJSON.isEmpty
            ? String(describing: source.source)
            : source.rawJSON
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// PR-18/F4: bookContext 归一作用域哈希(排序键拼接→SHA256 前8字节=16hex)。
    /// 持久命中过滤与在飞键共用; 同 (sourceID, tocURL, context) → 同 scope。
    static func bookContextScope(_ context: [String: String]) -> String {
        let canonical = context.keys.sorted()
            .map { "\($0)=\(context[$0] ?? "")" }
            .joined(separator: "\u{1f}")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// PR-18/F4: 命中读作用域过滤 —— scope 相等或行未带 scope(空串) 才放行。
    private static func scopeFiltered(
        _ entry: ChapterListCacheEntry?,
        contextScope: String,
        source: StoredSource?
    ) -> ChapterListCacheEntry? {
        guard let entry, catalogMatchesSource(entry, source: source) else { return nil }
        return (entry.contextScope == contextScope || entry.contextScope.isEmpty) ? entry : nil
    }

    /// Older builds could cache a sibling source's chapters under the requested source ID.
    private static func catalogMatchesSource(_ entry: ChapterListCacheEntry, source: StoredSource?) -> Bool {
        guard let source else { return true }
        return entry.chapters.allSatisfy { $0.sourceID == source.alias }
    }

    /// Called within the shared session, with its progress sink inherited. The
    /// enclosing operation owns complete-result persistence after all parsing.
    private func loadRemoteChapters(
        source: StoredSource,
        sourceID: String,
        chapterListURL: String,
        bookContext: [String: String]
    ) async throws -> ([ChapterItem], SourceRunReport) {
        try await runner.runChapterList(source: source.normalized, inputURL: chapterListURL,
            book: Self.chapterListBookContext(bookContext, chapterListURL: chapterListURL),
            runPreUpdateJs: true)
    }

    private static func chapterListBookContext(
        _ bookContext: [String: String],
        chapterListURL: String
    ) -> [String: String] {
        var context = bookContext.reduce(into: [String: String]()) { result, pair in
            let value = pair.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return }
            result[pair.key] = value
        }
        let normalizedChapterListURL = chapterListURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if context["tocUrl"]?.isEmpty != false {
            context["tocUrl"] = normalizedChapterListURL
        }
        if context["chapterListUrl"]?.isEmpty != false {
            context["chapterListUrl"] = normalizedChapterListURL
        }
        if context["bookUrl"]?.isEmpty != false {
            context["bookUrl"] = context["url"] ?? normalizedChapterListURL
        }
        if context["url"]?.isEmpty != false {
            context["url"] = context["bookUrl"] ?? normalizedChapterListURL
        }
        return context.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func cacheHitMessage(
        chapters: Int,
        cachedLooksIncomplete: Bool,
        refreshContext: ChapterListRefreshContext?
    ) -> String {
        var segments = ["cache-hit chapters=\(chapters)"]
        if cachedLooksIncomplete {
            segments.append("incomplete-cache-deferred")
        }
        if let refreshContext {
            segments.append("reason=\(refreshContext.reason.rawValue)")
            segments.append("index=\(refreshContext.currentChapterIndex)/\(refreshContext.totalChapters)")
        }
        return segments.joined(separator: " ")
    }

    private func filterPlausibleChapterList(_ chapters: [ChapterItem], chapterListURL: String) -> [ChapterItem] {
        ChapterListPlausibility.filter(chapters, chapterListURL: chapterListURL)
    }

    private func cachedChapterListLooksIncomplete(
        _ entry: ChapterListCacheEntry,
        requestedURL: String,
        normalizedChapters: [ChapterItem]
    ) -> Bool {
        guard ReadingDataHealth.looksLikeBookRootURL(requestedURL) else {
            return false
        }
        if normalizedChapters.count < entry.chapters.count {
            return true
        }
        if entry.chapters.count <= 1 {
            return true
        }

        let rootLikeChapterCount = entry.chapters.filter {
            ReadingDataHealth.looksLikeBookRootURL($0.url)
        }.count
        if rootLikeChapterCount > 0, entry.chapters.count <= 3 {
            return true
        }

        let uniqueURLs = Set(entry.chapters.map { normalizedChapterURLMatchText($0.url) })
        return uniqueURLs.count < entry.chapters.count && entry.chapters.count <= 3
    }

    private func cachedCatalogPreservationReason(
        cachedChapters: [ChapterItem]?,
        cachedLooksIncomplete: Bool,
        remoteChapters: [ChapterItem],
        report: SourceRunReport,
        forceRefresh: Bool,
        reason: ChapterListRefreshContext.Reason?
    ) -> String? {
        guard !cachedLooksIncomplete,
              let cachedChapters,
              !cachedChapters.isEmpty else {
            return nil
        }
        if ChapterListPlausibility.collapsesToSingleChapter(existing: cachedChapters, incoming: remoteChapters) {
            return "single-chapter refresh of a multi-chapter catalog"
        }
        if reason == .bookshelfRefresh, !remoteChapters.isEmpty, remoteChapters.count < cachedChapters.count,
           zip(remoteChapters, cachedChapters).allSatisfy({ chaptersRepresentSameChapter($0.0, $0.1) }) {
            return "shorter bookshelf catalog prefix"
        }
        // Partial 远端：保留更大的完整缓存（原语义不变；PR-2 已保证 partial 不落库）。
        if report.isPartialChapterList {
            return cachedChapters.count > remoteChapters.count ? "partial refresh" : nil
        }
        // PR-4b 决策（2026-09-22，选项 A = 对齐 Android 只增不减）：非 force 后台
        // 路径上，完整但不更大的远端不覆盖完整缓存 —— 防止“站点只回第一页且无
        // 分页信号”的不可检测 partial 造成目录静默截断（500→50）。Android 依据
        // ReadBook.kt:874 `if (cList.size > chapterSize)` 才写；forceRefresh 保持
        // 可覆盖仍含多章的结果 = Android 手动刷新（ReadBookViewModel.kt:213-228，用户逃生口）。
        guard !forceRefresh, cachedChapters.count >= remoteChapters.count else { return nil }
        return "non-bigger complete remote (Android upToc bigger-wins)"
    }
}

/// 丢掉“章节”里那些只是指回目录页自己的条目（分页链接、返回目录之类）。
enum ChapterListPlausibility {
    static func collapsesToSingleChapter(existing: [ChapterItem], incoming: [ChapterItem]) -> Bool {
        guard incoming.lazy.filter({ !$0.isVolume }).prefix(2).count == 1 else { return false }
        return existing.lazy.filter({ !$0.isVolume }).prefix(2).count == 2
    }

    private static let navigationTitle = try! NSRegularExpression(
        pattern: #"^\s*(上一页|下一页|上页|下页|首页|尾页|末页|最后一页|更多|查看更多|返回|目录|全部章节|展开|收起)"#
    )

    static func filter(_ chapters: [ChapterItem], chapterListURL: String) -> [ChapterItem] {
        guard let listComponents = URLComponents(string: chapterListURL) else {
            return chapters
        }
        return chapters.enumerated().filter { index, chapter in
            if chapter.ruleVariables[XBSKernelService.catalogPageChapterKey] == "1" {
                return !isNavigationTitle(chapter.title)
            }
            guard let components = URLComponents(string: chapter.url) else {
                return true
            }
            let sameHost = (components.host ?? "").lowercased() == (listComponents.host ?? "").lowercased()
            let samePath = components.percentEncodedPath == listComponents.percentEncodedPath
            guard sameHost, samePath else {
                return true
            }
            guard let query = components.percentEncodedQuery, !query.isEmpty else {
                // 「分页当章节」的书源（福书网、腐小说网等）：书页本身就是「第1页」，规则里
                // 第一项的地址正是目录页地址。Legado 保留它；这里只在它排第一、后面还有别的章节、
                // 标题又不是导航词时保留，否则整本书的第一页都会被吞掉。
                return index == 0 && chapters.count >= 3 && !isNavigationTitle(chapter.title)
            }
            if query.range(of: #"^\d+$"#, options: .regularExpression) != nil {
                return false
            }
            if query.range(of: #"(?i)(^|&)(page|p|pageindex|pagenum|pageno)="#, options: .regularExpression) != nil {
                return false
            }
            return true
        }.map(\.element)
    }

    static func isNavigationTitle(_ title: String) -> Bool {
        let range = NSRange(location: 0, length: (title as NSString).length)
        return navigationTitle.firstMatch(in: title, range: range) != nil
    }
}
