import Foundation
import XCTest
@testable import mtsk

@MainActor
final class DetailExplicitChapterSelectionTests: XCTestCase {
    private let bookID = "src-1::https://example.com/book/1"

    func testExplicitChapterSelectionSurvivesDelayedCatalogSyncAndPersistsTarget() async throws {
        let chapters = makeChapters(count: 25)
        let savedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let savedProgress = makeSavedProgress(chapter: chapters[2], updatedAt: savedAt)
        let runner = ExplicitSelectionRunner(chapters: chapters)
        let progressRepo = CapturingProgressRepo(initial: savedProgress)
        let syncCounter = SyncCallCounter()

        let store = makeStore(
            chapter: chapters[19],
            chapters: [chapters[19]],
            initialCatalogNeedsRefresh: true,
            runner: runner,
            progressRepo: progressRepo,
            restoreSavedProgress: false,
            chapterListLoader: { _, _ in
                try? await Task.sleep(nanoseconds: 100_000_000)
                await syncCounter.increment()
                return chapters
            }
        )

        await store.load()
        try? await Task.sleep(nanoseconds: 850_000_000)

        let syncCalls = await syncCounter.count
        XCTAssertGreaterThanOrEqual(syncCalls, 1)
        XCTAssertEqual(store.chapters.count, 25)
        XCTAssertEqual(store.currentChapter.index, 19)
        XCTAssertEqual(store.currentChapter.title, "第20章")
        XCTAssertEqual(store.content?.cleanContent.contains("第20章正文"), true)

        store.acceptConfirmedProgress(
            chapterID: store.currentChapter.id,
            chapterURL: store.currentChapter.url,
            chapterTitle: store.currentChapter.title,
            chapterIndex: store.currentChapter.index,
            sourceID: store.currentChapter.sourceID,
            update: ReaderProgressUpdate(
                pageIndex: 0,
                totalPages: 1,
                paragraphIndex: 0,
                textOffset: 0,
                scrollOffset: 0,
                progressPercent: 0,
                fontSize: 18,
                lineHeight: 1.5,
                screenSize: ReaderScreenSize(width: 390, height: 844),
                readingMode: .verticalScroll
            ), deferWrite: true
        )
        let saveTask = try XCTUnwrap(store.flushConfirmedProgressInBackground(notifyBookshelfWhenSaved: false))
        await saveTask.value

        let saved = try? await progressRepo.fetch(bookID: bookID)
        XCTAssertEqual(saved?.chapterURL, chapters[19].url)
        XCTAssertEqual(saved?.chapterTitle, "第20章")
        XCTAssertEqual(saved?.locator?.chapterIndex, 19)
    }

    func testImmediateSaveRejectsDifferentContentOrLayoutUntilConfirmed() async throws {
        let chapters = makeChapters(count: 3)
        let chapter = chapters[0]
        let repository = CapturingProgressRepo(initial: makeSavedProgress(chapter: chapter, updatedAt: .distantPast))
        let store = makeStore(chapter: chapter, chapters: chapters, initialCatalogNeedsRefresh: false,
                              runner: ExplicitSelectionRunner(chapters: chapters), progressRepo: repository,
                              restoreSavedProgress: false, chapterListLoader: { _, _ in chapters })
        let reader = ReaderViewportReader()
        func frame(_ revision: String, _ layout: UInt64) -> ReaderViewportIdentity {
            ReaderViewportIdentity(engineID: ObjectIdentifier(reader), bookID: bookID, chapterID: chapter.id,
                                   chapterIndex: 0, pageIndex: 1, totalPages: 5, contentRevision: revision,
                                   layoutRevision: layout, size: CGSize(width: 390, height: 844))
        }
        func save(_ candidate: ReaderViewportIdentity, signature: String, offset: Int, fraction: Double) async throws -> Int? {
            if reader.accepts(candidate, signature: signature) {
                store.acceptConfirmedProgress(
                    chapterID: chapter.id, chapterURL: chapter.url, chapterTitle: chapter.title,
                    chapterIndex: 0, sourceID: chapter.sourceID,
                    update: ReaderProgressUpdate(pageIndex: 1, totalPages: 5, paragraphIndex: 0, textOffset: offset,
                        scrollOffset: 1, progressPercent: 0.25, fontSize: 18, lineHeight: 22,
                        screenSize: ReaderScreenSize(width: 390, height: 844), readingMode: .verticalScroll,
                        lineOffsetFraction: fraction, layoutSignature: signature), deferWrite: true
                )
            }
            let task = try XCTUnwrap(store.flushConfirmedProgressInBackground(notifyBookshelfWhenSaved: false))
            await task.value
            let entry = try await repository.fetch(bookID: bookID)
            return entry?.locator?.textOffset
        }
        let first = frame("v1", 1), second = frame("v2", 2)
        reader.confirm(first, layoutSignature: "small")
        let initial = try await save(first, signature: "small", offset: 40, fraction: 0)
        XCTAssertEqual(initial, 40)
        let wrongContent = try await save(frame("v2", 1), signature: "small", offset: 80, fraction: 0)
        let wrongLayout = try await save(frame("v1", 2), signature: "small", offset: 90, fraction: 0)
        let wrongSignature = try await save(first, signature: "big", offset: 100, fraction: 0)
        XCTAssertEqual([wrongContent, wrongLayout, wrongSignature], [40, 40, 40])
        let moved = try await save(first, signature: "small", offset: 45, fraction: 0.5)
        XCTAssertEqual(moved, 45)
        reader.confirm(second, layoutSignature: "big")
        let accepted = try await save(second, signature: "big", offset: 80, fraction: 0)
        XCTAssertEqual(accepted, 80)
    }

    func testDefaultResumeStillRestoresSavedChapterThree() async {
        let chapters = makeChapters(count: 25)
        let savedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let savedProgress = makeSavedProgress(chapter: chapters[2], updatedAt: savedAt)
        let runner = ExplicitSelectionRunner(chapters: chapters)
        let progressRepo = CapturingProgressRepo(initial: savedProgress)

        let store = makeStore(
            chapter: chapters[0],
            chapters: chapters,
            initialCatalogNeedsRefresh: false,
            runner: runner,
            progressRepo: progressRepo,
            restoreSavedProgress: true,
            chapterListLoader: nil
        )

        await store.load()

        XCTAssertEqual(store.currentChapter.index, 2)
        XCTAssertEqual(store.currentChapter.title, "第3章")
        XCTAssertEqual(store.content?.cleanContent.contains("第3章正文"), true)
    }

    private func makeChapters(count: Int) -> [ChapterItem] {
        (0..<count).map { idx in
            ChapterItem(
                sourceID: "src-1",
                title: "第\(idx + 1)章",
                url: "https://example.com/book/1/ch-\(idx + 1).html",
                index: idx
            )
        }
    }

    private func makeSavedProgress(chapter: ChapterItem, updatedAt: Date) -> ReadingProgressEntry {
        ReadingProgressEntry(
            bookID: bookID,
            bookTitle: "测试书",
            author: "作者",
            coverURL: "",
            coverLocalPath: "",
            chapterURL: chapter.url,
            chapterTitle: chapter.title,
            offset: 0,
            createdAt: updatedAt,
            updatedAt: updatedAt,
            locator: ReaderLocator(
                bookID: bookID,
                sourceID: chapter.sourceID,
                chapterID: chapter.id,
                chapterURL: chapter.url,
                chapterTitle: chapter.title,
                chapterIndex: chapter.index,
                paragraphIndex: 0,
                textOffset: 0,
                scrollOffset: 0,
                pageIndex: 0,
                totalPages: 1,
                progressPercent: 0,
                fontSize: 18,
                lineHeight: 1.5,
                screenSize: ReaderScreenSize(width: 390, height: 844),
                readingMode: .verticalScroll,
                updatedAt: updatedAt
            ),
            isInBookshelf: true
        )
    }

    private func makeStore(
        chapter: ChapterItem,
        chapters: [ChapterItem],
        initialCatalogNeedsRefresh: Bool,
        runner: ExplicitSelectionRunner,
        progressRepo: CapturingProgressRepo,
        restoreSavedProgress: Bool,
        chapterListLoader: ReaderChapterListLoader?
    ) -> ReaderStore {
        let sourceRepo = ExplicitSourceRepo(alias: "src-1")
        let cacheRepo = ExplicitCacheRepo()
        let extraRepo = ExplicitExtraRepo()
        return ReaderStore(
            bookID: bookID,
            bookTitle: "测试书",
            bookAuthor: "作者",
            sourceType: "text",
            chapter: chapter,
            chapters: chapters,
            chapterListLoader: chapterListLoader,
            initialCatalogNeedsRefresh: initialCatalogNeedsRefresh,
            searchBooksUseCase: SearchBooksUseCase(
                environment: .current,
                sourceRepository: sourceRepo,
                runner: runner,
                deduplicator: SearchResultDeduplicator()
            ),
            fetchBookDetailUseCase: FetchBookDetailUseCase(sourceRepository: sourceRepo, runner: runner),
            fetchChapterListUseCase: FetchChapterListUseCase(sourceRepository: sourceRepo, cacheRepository: cacheRepo, runner: runner),
            fetchChapterContentUseCase: FetchChapterContentUseCase(
                environment: .current,
                sourceRepository: sourceRepo,
                cacheRepository: cacheRepo,
                runner: runner,
                contentCleaner: ContentCleaner()
            ),
            saveReadingProgressUseCase: SaveReadingProgressUseCase(progressRepository: progressRepo, coverStore: CoverStore()),
            progressRepository: progressRepo,
            bookExtraRepository: extraRepo,
            restoreSavedProgress: restoreSavedProgress,
            commitPreparedSourceSwitchUseCase: ExplicitCommitSpy()
        )
    }
}

private actor SyncCallCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private actor CapturingProgressRepo: ProgressRepositoryProtocol {
    private var entry: ReadingProgressEntry?
    init(initial: ReadingProgressEntry?) { self.entry = initial }
    func fetch(bookID: String) async throws -> ReadingProgressEntry? {
        entry?.bookID == bookID ? entry : nil
    }
    func fetchAll(limit: Int) async throws -> [ReadingProgressEntry] {
        entry.map { [$0] } ?? []
    }
    func save(_ entry: ReadingProgressEntry) async throws {
        self.entry = entry
    }
    func remove(bookID: String) async throws {
        if entry?.bookID == bookID { entry = nil }
    }
    func count() async throws -> Int { entry == nil ? 0 : 1 }
}

private actor ExplicitCommitSpy: CommitPreparedSourceSwitchUseCaseProtocol {
    func execute(request: SourceSwitchCommitRequest) async throws -> SourceSwitchCommitResult {
        throw ReaderError.storageFailure("unused")
    }
}

private actor ExplicitExtraRepo: BookExtraRepositoryProtocol {
    func fetch(bookID: String) async throws -> BookExtraEntry? { nil }
    func fetchAll() async throws -> [BookExtraEntry] { [] }
    func save(_ entry: BookExtraEntry) async throws {}
    func update(bookID: String, _ mutation: @Sendable (inout BookExtraEntry) throws -> Void) async throws -> BookExtraEntry {
        var entry = BookExtraEntry(bookID: bookID)
        try mutation(&entry)
        return entry
    }
    func remove(bookID: String) async throws {}
    func clearGroupID(_ groupID: String) async throws {}
}

private actor ExplicitCacheRepo: CacheRepositoryProtocol {
    func fetch(sourceID: String, chapterURL: String) async throws -> ChapterCacheEntry? { nil }
    func cachedChapterIDs(sourceID: String, chapterIDs: [String]) async throws -> Set<String> { [] }
    func save(_ entry: ChapterCacheEntry) async throws {}
    func remove(sourceID: String, chapterURL: String) async throws {}
    func fetchChapterList(sourceID: String, chapterListURL: String) async throws -> ChapterListCacheEntry? { nil }
    func saveChapterList(_ entry: ChapterListCacheEntry) async throws {}
    func saveChapterList(_ entry: ChapterListCacheEntry, expectingRawJSON: String?) async throws {}
}

private actor ExplicitSourceRepo: SourceRepositoryProtocol {
    private let source: StoredSource
    init(alias: String) {
        let action = SourceAction(
            actionID: "searchBook", parserID: "Legado", host: nil, httpHeaders: nil, validConfig: nil,
            responseFormatType: "json", responseDecryptType: nil, jsParser: nil, requestInfo: "",
            list: nil, bookName: nil, title: nil, detailUrl: nil, url: nil, author: nil, cover: nil,
            desc: nil, cat: nil, status: nil, lastChapterTitle: nil, updateTime: nil, chapterListUrl: nil,
            content: nil, nextPageUrl: nil, moreKeys: nil
        )
        let normAction = NormalizedSourceAction(
            actionID: "searchBook", parserID: "Legado", host: "", httpHeaders: [:], validConfig: nil,
            responseFormatType: "json", responseDecryptType: nil, jsParser: nil, requestInfo: "",
            list: nil, bookName: nil, title: nil, detailUrl: nil, url: nil, author: nil, cover: nil,
            desc: nil, cat: nil, status: nil, lastChapterTitle: nil, updateTime: nil, chapterListUrl: nil,
            content: nil, nextPageUrl: nil, moreKeys: [:]
        )
        let bookSource = BookSource(
            sourceName: "测试源", sourceUrl: "https://example.com", sourceGroup: nil, sourceType: "text",
            enable: 1, weight: "0", miniAppVersion: nil, lastModifyTime: nil, httpHeaders: nil,
            searchBook: action, bookDetail: action, chapterList: action,
            chapterContent: action, bookWorld: nil, legadoSource: nil, loginUrl: nil
        )
        let normalized = NormalizedBookSource(
            alias: alias, sourceName: "测试源", sourceUrl: "https://example.com", sourceType: "text",
            isEnabled: true, weight: 0, miniAppVersion: nil, lastModifyTime: nil, httpHeaders: [:],
            searchBook: normAction, bookDetail: normAction, chapterList: normAction,
            chapterContent: normAction, bookWorld: [:], ruleEngine: "legado", legadoSource: nil
        )
        self.source = StoredSource(
            alias: alias, rawJSON: "{}", importedAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000), source: bookSource, normalized: normalized
        )
    }
    func upsert(_ storedSource: StoredSource) async throws -> Bool { true }
    func fetchAll() async throws -> [StoredSource] { [source] }
    func fetchEnabled() async throws -> [StoredSource] { [source] }
    func fetchEnabledForExecution() async throws -> [StoredSource] { [source] }
    func fetchSource(alias: String) async throws -> StoredSource? { source.alias == alias ? source : nil }
    func resolveExecutionSource(alias: String) async throws -> StoredSource? { source.alias == alias ? source : nil }
    func disableSource(_ alias: String) async throws {}
    func deleteSource(_ alias: String) async throws {}
}

private struct ExplicitSelectionRunner: SourceActionRunning {
    let chapters: [ChapterItem]

    func runSearch(source: NormalizedBookSource, keyword: String, page: Int) async throws -> ([SearchBookItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runBookWorld(source: NormalizedBookSource, category: String, filterKey: String?, filterValue: String?, extraFilters: [String: String], actionOverride: NormalizedSourceAction?, pageIndex: Int) async throws -> ([SearchBookItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runBookDetail(source: NormalizedBookSource, inputURL: String, book: [String: String]) async throws -> (BookDetailModel, SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runChapterList(source: NormalizedBookSource, inputURL: String, book: [String: String], runPreUpdateJs: Bool) async throws -> ([ChapterItem], SourceRunReport) {
        let report = SourceRunReport(
            sourceID: source.alias, sourceName: source.sourceName, actionID: "chapterList",
            success: true, runtimeEngine: "legado", requestURL: nil, message: nil, elapsedMs: 5
        )
        return (chapters, report)
    }

    func runChapterContent(source: NormalizedBookSource, inputURL: String, maxPageCount: Int, nextChapterURL: String?, chapterTitle: String?, book: [String: String]) async throws -> (ChapterContentModel, SourceRunReport) {
        let matched = chapters.first { $0.url == inputURL }
        let body = "\(matched?.title ?? "未知")正文内容，用于验证详情显式选章与默认续读路径。"
        let content = ChapterContentModel(
            sourceID: source.alias,
            title: matched?.title,
            rawContent: body,
            cleanContent: body,
            nextPageUrl: nil,
            finalURL: nil
        )
        let report = SourceRunReport(
            sourceID: source.alias, sourceName: source.sourceName, actionID: "chapterContent",
            success: true, runtimeEngine: "legado", requestURL: nil, message: nil, elapsedMs: 5
        )
        return (content, report)
    }

    func runChapterReviews(source: NormalizedBookSource, chapterURL: String, title: String?, nextChapterURL: String?) async throws -> ([LegadoChapterReviewItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }
}
