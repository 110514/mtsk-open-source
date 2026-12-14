//
//  ReaderProtocols.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation

protocol SourceRepositoryProtocol: Sendable {
    func upsert(_ storedSource: StoredSource) async throws -> Bool
    /// Commit only if this exact source revision still exists. Group and disable
    /// share one atomic guard; a stale check must never reinsert or overwrite a source.
    func commitSourceCheck(source: StoredSource, group: String?, disable: Bool) async throws -> Bool
    func fetchSummaries() async throws -> [SourceSummary]
    /// 搜索调度用的轻量候选（启用的源，顺序同 `fetchEnabled`），不带完整规则。
    func fetchSearchCandidates() async throws -> [SearchSourceCandidate]
    /// 某个候选真正要搜时才取完整规则；规则已解不出来返回 nil。
    func loadSearchSource(_ candidate: SearchSourceCandidate) async throws -> StoredSource?
    func fetchAll() async throws -> [StoredSource]
    func fetchEnabled() async throws -> [StoredSource]
    func fetchEnabledForExecution() async throws -> [StoredSource]
    func fetchSourceType(alias: String) async throws -> String?
    func fetchSource(alias: String) async throws -> StoredSource?
    func fetchSource(bookSourceUrl: String) async throws -> StoredSource?
    func resolveExecutionSource(alias: String) async throws -> StoredSource?
    /// Book and chapter URLs belong to the source that produced them.
    func resolveBookSource(alias: String) async throws -> StoredSource?
    /// 禁用书源（对标 Android menu_disable_source）
    /// 将 enable 设为 0，下次 fetchEnabled 不会返回该书源
    func disableSource(_ alias: String) async throws
    /// 仅按主键 id 精确禁用单个书源，避免同 URL 多别名书源被连带修改。
    func disableSourceByID(_ id: String) async throws
    /// Explicit state change; production repositories must update their authoritative flag.
    func setSourceEnabled(_ alias: String, enabled: Bool) async throws
    /// 删除书源（对标 Android menu_delete_source）
    /// 从 sources 表中完全移除该记录
    func deleteSource(_ alias: String) async throws
    /// 仅按主键 id 精确删除单个书源，避免同 URL 多别名书源被连带删除。
    func deleteSourceByID(_ id: String) async throws
    /// 批量删除：生产实现在一个事务里完成，避免逐条提交（每条一次落盘 + 一次全表扫描）。
    func deleteSources(_ aliases: [String]) async throws
}

extension SourceRepositoryProtocol {
    func resolveBookSource(alias: String) async throws -> StoredSource? {
        if let source = try await fetchSource(alias: alias) {
            return source
        }
        return try await resolveExecutionSource(alias: alias)
    }

    func fetchSourceType(alias: String) async throws -> String? {
        try await fetchSource(alias: alias)?.normalized.sourceType
    }

    func fetchSummaries() async throws -> [SourceSummary] {
        try await fetchAll().map(SourceSummary.init)
    }

    func fetchSearchCandidates() async throws -> [SearchSourceCandidate] {
        try await fetchEnabled().map(SearchSourceCandidate.init)
    }

    func loadSearchSource(_ candidate: SearchSourceCandidate) async throws -> StoredSource? {
        if let preloaded = candidate.preloaded { return preloaded }
        return try await fetchSource(alias: candidate.alias)
    }

    func commitSourceCheck(source: StoredSource, group: String?, disable: Bool) async throws -> Bool {
        // A read followed by upsert is not an atomic substitute. Repositories
        // without conditional writes must fail closed.
        throw ReaderError.storageFailure("当前书源仓库不支持检测结果的条件写入")
    }

    func deleteSources(_ aliases: [String]) async throws {
        for alias in aliases { try await deleteSource(alias) }
    }

    func disableSourceByID(_ id: String) async throws {
        try await disableSource(id)
    }

    func deleteSourceByID(_ id: String) async throws {
        try await deleteSource(id)
    }

    func setSourceEnabled(_ alias: String, enabled: Bool) async throws {
        guard !enabled else {
            throw ReaderError.storageFailure("当前书源仓库不支持重新启用")
        }
        try await disableSource(alias)
    }

    func fetchSource(bookSourceUrl: String) async throws -> StoredSource? {
        let trimmed = bookSourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        return try await fetchAll().first {
            $0.source.sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }
    }
}

protocol CacheRepositoryProtocol: Sendable {
    func fetch(sourceID: String, chapterURL: String) async throws -> ChapterCacheEntry?
    func fetch(sourceID: String, chapterURL: String, bookURL: String?) async throws -> ChapterCacheEntry?
    func cachedChapterIDs(sourceID: String, chapterIDs: [String]) async throws -> Set<String>
    func cachedChapterIDs(sourceID: String, chapters: [ChapterItem], fallbackBookURL: String?) async throws -> Set<String>
    func save(_ entry: ChapterCacheEntry) async throws
    func remove(sourceID: String, chapterURL: String) async throws
    func remove(sourceID: String, chapterURL: String, bookURL: String?) async throws
    func fetchChapterList(sourceID: String, chapterListURL: String) async throws -> ChapterListCacheEntry?
    func fetchChapterListContaining(sourceID: String, chapterURL: String) async throws -> ChapterListCacheEntry?
    func saveChapterList(_ entry: ChapterListCacheEntry) async throws
    /// PR-16/F1: 条件落库 —— 期望规则载荷仍存在于 sources.raw_json 才允许写目录缓存。
    /// nil = 不设条件(旧行为)。extension 默认路由到无条件实现; 需要条件语义的类型覆写。
    func saveChapterList(_ entry: ChapterListCacheEntry, expectingRawJSON: String?) async throws
    /// 书架目录摘要（见 `BookshelfCatalogSummary`）。默认实现不存摘要，书架每次走完整目录（旧行为）。
    func fetchBookshelfCatalogSummary(bookID: String) async throws -> BookshelfCatalogSummary?
    func saveBookshelfCatalogSummary(_ summary: BookshelfCatalogSummary) async throws
    /// 该目录地址对应缓存行（规范 id 与旧 id 可能各有一行）的抓取时间，秒，1970 起；没有行为空。只读一列，不解码目录。
    func chapterListFetchedAt(sourceID: String, chapterListURL: String) async throws -> [Double]
    /// 该目录地址缓存行里存的目录页 HTML，选行规则与 `fetchChapterList` 相同。只读一列，不解码目录：
    /// 取正文时只要这一列，书山一份目录的 JSON 约 2 MB，SE 上整份解码要一两秒。
    func chapterListTocHtml(sourceID: String, chapterListURL: String) async throws -> String?
}

extension CacheRepositoryProtocol {
    func cachedChapterIDs(sourceID: String, chapters: [ChapterItem], fallbackBookURL: String?) async throws -> Set<String> {
        try await cachedChapterIDs(sourceID: sourceID, chapterIDs: chapters.map(\.id))
    }

    func fetch(sourceID: String, chapterURL: String, bookURL: String?) async throws -> ChapterCacheEntry? {
        try await fetch(sourceID: sourceID, chapterURL: chapterURL)
    }

    func remove(sourceID: String, chapterURL: String, bookURL: String?) async throws {
        try await remove(sourceID: sourceID, chapterURL: chapterURL)
    }

    func fetchChapterListContaining(sourceID: String, chapterURL: String) async throws -> ChapterListCacheEntry? {
        nil
    }

    func fetchBookshelfCatalogSummary(bookID: String) async throws -> BookshelfCatalogSummary? {
        nil
    }

    func saveBookshelfCatalogSummary(_ summary: BookshelfCatalogSummary) async throws {}

    func chapterListFetchedAt(sourceID: String, chapterListURL: String) async throws -> [Double] {
        []
    }

    func chapterListTocHtml(sourceID: String, chapterListURL: String) async throws -> String? {
        try await fetchChapterList(sourceID: sourceID, chapterListURL: chapterListURL)?.tocHtml
    }
}

struct BookshelfProgressSnapshot: Sendable {
    struct ComicPosition: Sendable {
        let chapterIndex: Int
        let chapterURL: String
        let pageIndex: Int
        let pageCount: Int
        let progressInPage: Double
        let mode: String
        let updatedAt: Date

        var hasFinishedChapter: Bool {
            guard pageCount > 0, pageIndex == pageCount - 1 else { return false }
            return mode == ComicReadingMode.page.rawValue || progressInPage >= 1
        }
    }

    let entry: ReadingProgressEntry
    let comic: ComicPosition?
    let groupID: String?

    init(entry: ReadingProgressEntry, comic: ComicPosition?, groupID: String? = nil) {
        self.entry = entry
        self.comic = comic
        self.groupID = groupID
    }
}

protocol ProgressRepositoryProtocol: Sendable {
    func fetch(bookID: String) async throws -> ReadingProgressEntry?
    func fetchAll(limit: Int) async throws -> [ReadingProgressEntry]
    func fetchBookshelf(limit: Int) async throws -> [ReadingProgressEntry]
    func fetchBookshelfProgress(limit: Int) async throws -> [BookshelfProgressSnapshot]
    func save(_ entry: ReadingProgressEntry) async throws
    func saveToBookshelf(_ entry: ReadingProgressEntry, groupID: String?) async throws
    /// 覆盖写：即使本地记录更新也换成 `entry`（恢复备份时用户选择以备份为准）。
    func saveReplacingNewer(_ entry: ReadingProgressEntry) async throws
    func remove(bookID: String) async throws
    func count() async throws -> Int
    func countBookshelf() async throws -> Int
}

protocol ReadingHistoryRepositoryProtocol: ProgressRepositoryProtocol {
    func fetchAllProgress(limit: Int) async throws -> [BookshelfProgressSnapshot]
    func removeTrialFootprints(bookIDs: [String]) async throws -> Int
}

extension ProgressRepositoryProtocol {
    func saveToBookshelf(_ entry: ReadingProgressEntry, groupID: String?) async throws {
        try await save(entry)
    }

    func saveReplacingNewer(_ entry: ReadingProgressEntry) async throws {
        try await save(entry)
    }

    func fetchBookshelf(limit: Int) async throws -> [ReadingProgressEntry] {
        try await fetchAll(limit: limit).filter(\.isInBookshelf)
    }

    func fetchBookshelfProgress(limit: Int) async throws -> [BookshelfProgressSnapshot] {
        try await fetchBookshelf(limit: limit).map { BookshelfProgressSnapshot(entry: $0, comic: nil) }
    }

    func countBookshelf() async throws -> Int {
        try await fetchBookshelf(limit: 10_000).count
    }
}

protocol BookExtraRepositoryProtocol: Sendable {
    func fetch(bookID: String) async throws -> BookExtraEntry?
    func fetchAll() async throws -> [BookExtraEntry]
    func save(_ entry: BookExtraEntry) async throws
    /// Read and mutate inside one transaction; the closure must not suspend.
    @discardableResult
    func update(bookID: String, _ mutation: @Sendable (inout BookExtraEntry) throws -> Void) async throws -> BookExtraEntry
    func remove(bookID: String) async throws
    func setGroupID(_ groupID: String?, bookID: String) async throws
    /// Move selected books still on the shelf, returning the IDs that were moved.
    func setGroupID(_ groupID: String?, shelfBookIDs: [String]) async throws -> Set<String>
    func clearGroupID(_ groupID: String) async throws
}

extension BookExtraRepositoryProtocol {
    func setGroupID(_ groupID: String?, bookID: String) async throws {
        var entry = try await fetch(bookID: bookID) ?? BookExtraEntry(bookID: bookID)
        entry.groupID = groupID
        try await save(entry)
    }

    func setGroupID(_ groupID: String?, shelfBookIDs: [String]) async throws -> Set<String> {
        var moved: Set<String> = []
        for bookID in Set(shelfBookIDs) {
            do {
                try await setGroupID(groupID, bookID: bookID)
                moved.insert(bookID)
            } catch {
                continue
            }
        }
        return moved
    }

    func clearGroupID(_ groupID: String) async throws {
        for entry in try await fetchAll() where entry.groupID == groupID {
            try await setGroupID(nil, bookID: entry.bookID)
        }
    }
}

/// 听书进度仓储（speech-resume）：独立于阅读进度，
/// 避免听书位置覆盖 ReaderLocator。
protocol ReadAloudProgressRepositoryProtocol: Sendable {
    func fetch(bookID: String) async throws -> ReadAloudProgressEntry?
    func save(_ entry: ReadAloudProgressEntry) async throws
    func remove(bookID: String) async throws
    /// 删除时立墓碑：删除事务提交后、墓碑清除前的一切写入一律丢弃，
    /// 防止排队中的 debounce/pause/stop 保存把已删书籍写回来。
    func retire(bookID: String) async throws
    /// 新一次起听：清除墓碑，本次会话写入重新合法。
    func revive(bookID: String) async throws
}

/// 漫画清单缓存仓储（manga PR-2）：结构化清单 JSON + 内容版本。
/// 原文正文仍走章节缓存；清单只存解析结果，revision 失配即重建。
protocol ComicManifestRepositoryProtocol: Sendable {
    func fetch(sourceID: String, chapterURL: String, bookID: String?) async throws -> ComicChapterManifest?
    func save(_ manifest: ComicChapterManifest) async throws
    func remove(sourceID: String, chapterURL: String, bookID: String?) async throws
    /// 按书清理（离线管理/PR-6 复用）。
    func removeBook(bookID: String) async throws
}

/// 漫画阅读位置仓储（manga PR-5）：页序号独立存放，不复用文字 locator 列。
protocol ComicReadingProgressRepositoryProtocol: Sendable {
    func fetch(bookID: String) async throws -> ComicReaderLocator?
    /// 原子双写漫画位置与公共书架进度。
    ///
    /// 协议只暴露原子写入：两份进度分属两张表，任何「先写一张、再写另一张」的实现
    /// 都会在中断时留下撕裂状态。因此这里不提供非原子的单写要求，实现方也无法用
    /// 默认实现静默省略第二份数据。
    ///
    /// - Returns: 是否实际写入。库中该书已存在更新的阅读进度时两表协同跳过，返回 `false`。
    @discardableResult
    func saveAtomic(locator: ComicReaderLocator, generalProgress: ReadingProgressEntry?) async throws -> Bool
    func remove(bookID: String) async throws
}



/// Removes every record whose lifecycle is owned by a bookshelf entry.
/// Chapter caches are intentionally excluded because their schema is keyed by
/// source/chapter URL and the same cached response may be shared by another entry.
protocol BookshelfRemovalRepositoryProtocol: Sendable {
    func remove(bookID: String) async throws
}

protocol BookmarkRepositoryProtocol: Sendable {
    func fetch(bookID: String) async throws -> [BookmarkEntry]
    /// 本章任意位置是否有书签（章节级判断，不区分页码）。
    func exists(bookID: String, chapterURL: String) async throws -> Bool
    func save(_ entry: BookmarkEntry) async throws
    /// 删除本章任意位置的书签。
    func remove(bookID: String, chapterURL: String) async throws
    /// 只针对「具体第几页」的判断：书签是按页存的，同一章翻到别的页不该显示已收藏。
    func exists(bookID: String, chapterURL: String, pageIndex: Int) async throws -> Bool
    /// 只删除落在这一页、且锚点就是该偏移的那条书签。
    func remove(bookID: String, chapterURL: String, pageIndex: Int, utf16Offset: Int) async throws
    /// 按内容坐标删除：同章的其它书签不受影响。
    func remove(bookID: String, chapterURL: String, utf16Offset: Int) async throws
}

protocol BookAnnotationRepositoryProtocol: Sendable {
    func fetch(bookID: String) async throws -> [BookAnnotationEntry]
    func fetch(bookID: String, chapterURL: String, chapterID: String) async throws -> [BookAnnotationEntry]
    func save(_ entry: BookAnnotationEntry) async throws
    func remove(id: String) async throws
    func removeBook(bookID: String) async throws
}

extension CacheRepositoryProtocol {
    /// PR-16/F1: 条件落库默认实现 —— 路由到无条件 save, 保持既有语义。
    /// 需要条件写语义的遵从者(SQLite 实现 + 测试双)覆写本方法。
    func saveChapterList(_ entry: ChapterListCacheEntry, expectingRawJSON: String?) async throws {
        try await saveChapterList(entry)
    }
}

protocol CacheMaintenanceRepositoryProtocol: CacheRepositoryProtocol, Sendable {
    func fetchAll(limit: Int) async throws -> [ChapterCacheEntry]
    func remove(ids: [String]) async throws
    func count() async throws -> Int
}

protocol SourceActionRunning {
    func runSearch(source: NormalizedBookSource, keyword: String, page: Int) async throws -> ([SearchBookItem], SourceRunReport)
    func runBookWorld(
        source: NormalizedBookSource,
        category: String,
        filterKey: String?,
        filterValue: String?,
        extraFilters: [String: String],
        actionOverride: NormalizedSourceAction?,
        pageIndex: Int
    ) async throws -> ([SearchBookItem], SourceRunReport)
    func runBookDetail(
        source: NormalizedBookSource,
        inputURL: String,
        book: [String: String]
    ) async throws -> (BookDetailModel, SourceRunReport)
    func runChapterList(
        source: NormalizedBookSource,
        inputURL: String,
        book: [String: String],
        runPreUpdateJs: Bool
    ) async throws -> ([ChapterItem], SourceRunReport)
    func runChapterContent(
        source: NormalizedBookSource,
        inputURL: String,
        maxPageCount: Int,
        nextChapterURL: String?,
        chapterTitle: String?,
        book: [String: String]
    ) async throws -> (ChapterContentModel, SourceRunReport)
    func runChapterReviews(
        source: NormalizedBookSource,
        chapterURL: String,
        title: String?,
        nextChapterURL: String?
    ) async throws -> ([LegadoChapterReviewItem], SourceRunReport)
}

/// Optional capability for runners that carry Android BookChapter variables
/// from TOC parsing into the subsequent Content evaluation. Keeping this as a
/// secondary protocol preserves existing test doubles and legacy runners.
protocol LegadoChapterRuleVariableCarrying {
    func runChapterContent(
        source: NormalizedBookSource,
        inputURL: String,
        maxPageCount: Int,
        nextChapterURL: String?,
        chapterTitle: String?,
        book: [String: String],
        chapterVariables: [String: String]
    ) async throws -> (ChapterContentModel, SourceRunReport)
}

/// Optional capability for runners that support batch content fetching (contentBatch rule or JS getContentBatch).
protocol BatchContentSourceActionRunning: Sendable {
    func runBatchContent(
        source: NormalizedBookSource,
        book: [String: String],
        chapters: [ChapterItem],
        batchContext: BatchContentContext?
    ) async throws -> ([ChapterItem], SourceRunReport)
}

extension SourceActionRunning {
    func runChapterContent(
        source: NormalizedBookSource,
        inputURL: String,
        maxPageCount: Int,
        nextChapterURL: String?,
        chapterTitle: String?,
        book: [String: String],
        chapterVariables: [String: String]
    ) async throws -> (ChapterContentModel, SourceRunReport) {
        if let carrier = self as? LegadoChapterRuleVariableCarrying {
            return try await carrier.runChapterContent(
                source: source,
                inputURL: inputURL,
                maxPageCount: maxPageCount,
                nextChapterURL: nextChapterURL,
                chapterTitle: chapterTitle,
                book: book,
                chapterVariables: chapterVariables
            )
        }
        return try await runChapterContent(
            source: source,
            inputURL: inputURL,
            maxPageCount: maxPageCount,
            nextChapterURL: nextChapterURL,
            chapterTitle: chapterTitle,
            book: book
        )
    }

    func runSearch(source: NormalizedBookSource, keyword: String) async throws -> ([SearchBookItem], SourceRunReport) {
        try await runSearch(source: source, keyword: keyword, page: 1)
    }

    func runBookDetail(source: NormalizedBookSource, inputURL: String) async throws -> (BookDetailModel, SourceRunReport) {
        try await runBookDetail(source: source, inputURL: inputURL, book: [:])
    }

    func runChapterList(source: NormalizedBookSource, inputURL: String) async throws -> ([ChapterItem], SourceRunReport) {
        try await runChapterList(source: source, inputURL: inputURL, book: [:], runPreUpdateJs: false)
    }

    func runChapterContent(
        source: NormalizedBookSource,
        inputURL: String,
        maxPageCount: Int
    ) async throws -> (ChapterContentModel, SourceRunReport) {
        try await runChapterContent(
            source: source,
            inputURL: inputURL,
            maxPageCount: maxPageCount,
            nextChapterURL: nil,
            chapterTitle: nil,
            book: [:]
        )
    }

    func runChapterContent(
        source: NormalizedBookSource,
        inputURL: String,
        maxPageCount: Int,
        nextChapterURL: String?
    ) async throws -> (ChapterContentModel, SourceRunReport) {
        try await runChapterContent(
            source: source,
            inputURL: inputURL,
            maxPageCount: maxPageCount,
            nextChapterURL: nextChapterURL,
            chapterTitle: nil,
            book: [:]
        )
    }

    func runChapterReviews(
        source: NormalizedBookSource,
        chapterURL: String,
        title: String?,
        nextChapterURL: String?
    ) async throws -> ([LegadoChapterReviewItem], SourceRunReport) {
        throw ReaderError.parserFailure("当前运行器不支持章节段评")
    }

    func runBatchContent(
        source: NormalizedBookSource,
        book: [String: String],
        chapters: [ChapterItem],
        batchContext: BatchContentContext? = nil
    ) async throws -> ([ChapterItem], SourceRunReport) {
        if let batchRunner = self as? BatchContentSourceActionRunning {
            return try await batchRunner.runBatchContent(
                source: source,
                book: book,
                chapters: chapters,
                batchContext: batchContext
            )
        }
        return (chapters, SourceRunReport(
            sourceID: source.alias,
            sourceName: source.sourceName,
            actionID: "batchContent",
            success: false,
            runtimeEngine: "legado",
            requestURL: nil,
            message: "运行器不支持批量正文",
            elapsedMs: 0
        ))
    }
}
