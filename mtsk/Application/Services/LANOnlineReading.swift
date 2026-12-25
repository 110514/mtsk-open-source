import Foundation

/// Online bookshelf access for a short-lived LAN session. Source credentials, URLs and rule context stay on the phone.
@MainActor
final class LANOnlineReading {
    struct Summary: Sendable {
        let bookID: String
        let title: String
        let author: String
        let chapterTitle: String
        let chapterIndex: Int
        let progression: Double
        let groupID: String?
        let totalChapters: Int
        let latestChapterTitle: String
    }

    struct Opened {
        let summary: Summary
        let chapters: [ChapterItem]
        let progress: ReadingProgressEntry
        let revision: String
    }

    /// 网页保存进度成功后返回的实际落库版本与时间，用于响应体，不再凭空构造成功版本。
    struct SavedProgress: Sendable {
        let revision: String
        let updatedAt: Date
    }

    private let cache: SQLiteCacheRepository
    private let progress: SQLiteProgressRepository
    private let fetchList: FetchChapterListUseCase
    private let fetchContent: FetchChapterContentUseCase
    private let filters = ContentProcessor()
    private let cleaner = ContentCleaner()

    init(
        cache: SQLiteCacheRepository,
        progress: SQLiteProgressRepository,
        fetchList: FetchChapterListUseCase,
        fetchContent: FetchChapterContentUseCase
    ) {
        self.cache = cache
        self.progress = progress
        self.fetchList = fetchList
        self.fetchContent = fetchContent
    }

    func summaries() async -> [Summary] {
        guard let entries = try? await progress.fetchBookshelfProgress(limit: 10_000) else { return [] }
        var result: [Summary] = []
        for snapshot in entries {
            let entry = snapshot.entry
            let index = max(entry.locator?.chapterIndex ?? 0, 0)
            let phase = entry.locator?.progressPercent ?? entry.offset
            let stored = try? await cache.fetchBookshelfCatalogSummary(bookID: entry.bookID)
            let total = max(snapshot.totalChapterNum, stored?.chapterCount ?? 0)
            let whole = total > 0 ? (Double(min(index, total - 1)) + min(max(phase, 0), 1)) / Double(total) : phase
            guard !entry.bookTitle.isEmpty, !ReadingDataHealth.sourceID(from: entry.bookID).isEmpty else { continue }
            result.append(Summary(bookID: entry.bookID, title: entry.bookTitle, author: entry.author,
                           chapterTitle: entry.chapterTitle, chapterIndex: index,
                           progression: whole.isFinite ? min(max(whole, 0), 1) : 0, groupID: snapshot.groupID,
                           totalChapters: total, latestChapterTitle: stored?.latestChapterTitle ?? ""))
        }
        return result
    }

    nonisolated static func revision(_ entry: ReadingProgressEntry) -> String {
        LANReadingContent.digest("\(entry.bookID)|\(entry.updatedAt.timeIntervalSince1970)|\(entry.chapterURL)|\(entry.offset)|\(entry.locator?.textOffset ?? -1)")
    }

    private func cachedCatalog(for summary: Summary) async throws -> ChapterListCacheEntry {
        let sourceID = ReadingDataHealth.sourceID(from: summary.bookID)
        if let stored = try? await cache.fetchBookshelfCatalogSummary(bookID: summary.bookID),
           let list = try? await cache.fetchChapterList(sourceID: sourceID, chapterListURL: stored.cacheChapterListURL),
           !list.chapters.isEmpty { return list }
        if let detail = ReadingDataHealth.detailURL(from: summary.bookID),
           let list = try? await cache.fetchChapterList(sourceID: sourceID, chapterListURL: detail),
           !list.chapters.isEmpty { return list }
        if let entry = try? await progress.fetch(bookID: summary.bookID),
           !entry.chapterURL.isEmpty,
           let list = try? await cache.fetchChapterListContaining(sourceID: sourceID, chapterURL: entry.chapterURL),
           !list.chapters.isEmpty { return list }
        throw LANReadingError.uncached
    }

    func open(_ summary: Summary, allowNetwork: Bool) async throws -> Opened {
        guard let entry = try await progress.fetch(bookID: summary.bookID) else { throw LANReadingError.missing }
        let sourceID = ReadingDataHealth.sourceID(from: summary.bookID)
        var chapters: [ChapterItem]
        do {
            chapters = try await cachedCatalog(for: summary).chapters
        } catch LANReadingError.uncached where allowNetwork {
            guard let url = ReadingDataHealth.detailURL(from: summary.bookID) else { throw LANReadingError.uncached }
            let (list, _) = try await fetchList.execute(sourceID: sourceID, chapterListURL: url)
            chapters = list
        }
        let visible = ReaderCatalogOrder.normalize(chapters).filter { !$0.isVolume && !$0.url.isEmpty && !$0.title.isEmpty }
        guard !visible.isEmpty else { throw LANReadingError.unavailable }
        return Opened(summary: summary, chapters: visible, progress: entry, revision: Self.revision(entry))
    }

    func content(for opened: Opened, index: Int, allowNetwork: Bool) async throws -> LANReadingContent {
        guard opened.chapters.indices.contains(index) else { throw LANReadingError.invalid }
        let chapter = opened.chapters[index]
        let sourceID = chapter.sourceID
        let bookURL = chapter.contentCacheBookURL(fallback: opened.summary.bookID)
        let raw: String
        if let entry = try await cache.fetch(sourceID: sourceID, chapterURL: chapter.url, bookURL: bookURL) {
            guard !entry.cleanContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LANReadingError.unavailable }
            let restored = filters.restoredSourceParagraphs(raw: entry.rawContent, cached: entry.cleanContent) ?? entry.cleanContent
            raw = ContentCleaner.displayTextWithoutImageMarkup(restored)
        } else if allowNetwork {
            let (model, _) = try await fetchContent.execute(sourceID: sourceID, chapterURL: chapter.url,
                chapterTitle: chapter.title, bookContext: ["bookUrl": opened.summary.bookID],
                validateReadability: true, prepareDisplayRichText: false)
            guard model.nextPageUrl == nil else { throw LANReadingError.unavailable }
            raw = model.readerDisplayableText
        } else {
            throw LANReadingError.uncached
        }
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LANReadingError.unavailable }
        // A web chapter is trusted plain text; never pass arbitrary source markup to its document.
        let text = cleaner.normalizeText(raw)
        guard !text.isEmpty, text.utf8.count <= 4 * 1024 * 1024 else { throw LANReadingError.unavailable }
        let scope = ReaderFilterBookScope(sourceID: sourceID, context: ["bookName": opened.summary.title, "author": opened.summary.author, "bookUrl": opened.summary.bookID])
        let filter = ReaderContentFilterSnapshot.shared.snapshot
        let result = filter.filter.forBook(scope).apply(to: text, mappingAnchors: [:])
        let identity = "online|\(sourceID)|\(chapter.url)|\(filter.revision)|\(opened.revision)"
        return LANReadingContent(projection: result, identity: identity, usesSourceCoordinates: false)
    }

    func currentRevision(bookID: String) async throws -> String {
        guard let entry = try await progress.fetch(bookID: bookID) else { throw LANReadingError.missing }
        return Self.revision(entry)
    }

    func save(opened: Opened, index: Int, nativeOffset: Int, chapterProgress: Double, expectedRevision: String) async throws -> SavedProgress {
        guard opened.chapters.indices.contains(index), nativeOffset >= 0 else { throw LANReadingError.invalid }
        let chapter = opened.chapters[index]
        return try await Self.saveProgress(
            using: progress,
            bookID: opened.summary.bookID,
            sourceID: chapter.sourceID,
            chapterURL: chapter.url,
            chapterTitle: chapter.title,
            index: index,
            nativeOffset: nativeOffset,
            chapterProgress: chapterProgress,
            expectedRevision: expectedRevision
        )
    }

    /// 网页保存在线书进度：读取当前记录、比较 expectedRevision 与写入都在同一个 SQLite 事务内完成。
    /// 手机阅读器在网页校验之后保存了新位置时返回 `LANReadingError.conflict`（服务层映射为 409），
    /// 不会覆盖手机进度，也不会凭空构造成功版本。
    @MainActor
    static func saveProgress(
        using progress: SQLiteProgressRepository,
        bookID: String,
        sourceID: String,
        chapterURL: String,
        chapterTitle: String,
        index: Int,
        nativeOffset: Int,
        chapterProgress: Double,
        expectedRevision: String
    ) async throws -> SavedProgress {
        let phase = min(max(chapterProgress, 0), 1)
        let outcome = try await progress.save(
            bookID: bookID,
            ifRevisionMatches: expectedRevision,
            revision: { Self.revision($0) },
            replacingWith: { existing in
                let updatedAt = max(Date(), existing.updatedAt.addingTimeInterval(0.001))
                // Native locators store the phase inside this chapter; the shelf combines it with the chapter index.
                let locator = ReaderLocator(bookID: existing.bookID, sourceID: sourceID, chapterID: chapterURL,
                    chapterURL: chapterURL, chapterTitle: chapterTitle, chapterIndex: index, paragraphIndex: 0,
                    textOffset: nativeOffset, scrollOffset: 0, pageIndex: 0, totalPages: 1, progressPercent: phase,
                    fontSize: 0, lineHeight: 0, screenSize: .zero, readingMode: .verticalScroll, updatedAt: updatedAt)
                return ReadingProgressEntry(bookID: existing.bookID, bookTitle: existing.bookTitle, author: existing.author,
                    coverURL: existing.coverURL, coverLocalPath: existing.coverLocalPath, chapterURL: chapterURL,
                    chapterTitle: chapterTitle, offset: 0, createdAt: existing.createdAt,
                    updatedAt: updatedAt, locator: locator, isInBookshelf: true)
            }
        )
        switch outcome {
        case .saved(let entry):
            LastActualReadingStore.shared.record(bookID: entry.bookID, sourceID: sourceID, mediaKind: "text",
                isLocal: false, lastReadAt: entry.updatedAt)
            return SavedProgress(revision: Self.revision(entry), updatedAt: entry.updatedAt)
        case .conflict:
            throw LANReadingError.conflict
        case .missing:
            throw LANReadingError.missing
        }
    }
}
