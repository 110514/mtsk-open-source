//
//  ReaderCatalogReadableNavigationTests.swift
//  mtskTests
//
//  覆盖目录可读章节邻接判定与单章开局种子防自环（R03）：
//  - S3 非连续目录：0=甲, 1=分卷, 2=空链, 3=导航, 4=乙, 5=丙；
//  - 0.prev == .boundary（无 index 0 自环），越界/负值/空目录统一返回 .boundary；
//  - 合法“分页当章节”条目保留为可读章节；
//  - 单章、全导航、连续分卷边界条件与不可读分卷头/占位符跳过；
//  - ReaderStore 单章开局种子 `[ChapterItem(index: 19)]` 在目录补全前不自环，补全后切入第 19 章（index 18）。
//

import Foundation
import XCTest
@testable import mtsk

final class ReaderCatalogReadableNavigationTests: XCTestCase {
    private let bookID = "src-1::https://example.com/book/123"

    private func makeChapter(
        index: Int,
        title: String,
        url: String,
        isVolume: Bool = false,
        ruleVariables: [String: String] = [:]
    ) -> ChapterItem {
        ChapterItem(
            sourceID: "src-1",
            title: title,
            url: url,
            detailUrl: "https://example.com/book/123",
            bookUrl: "https://example.com/book/123",
            index: index,
            isVolume: isVolume,
            ruleVariables: ruleVariables
        )
    }

    private func makeS3Chapters() -> [ChapterItem] {
        [
            makeChapter(index: 0, title: "第一章 甲", url: "https://example.com/ch/0"),
            makeChapter(index: 1, title: "第一卷 正文卷", url: "https://example.com/vol/1", isVolume: true),
            makeChapter(index: 2, title: "第二章 空链", url: "   "),
            makeChapter(index: 3, title: "返回目录", url: "https://example.com/book/123"),
            makeChapter(index: 4, title: "第三章 乙", url: "https://example.com/ch/4"),
            makeChapter(index: 5, title: "第四章 丙", url: "https://example.com/ch/5")
        ]
    }

    func testS3NonContiguousCatalogSkipsVolumeEmptyAndNavigation() {
        let classifier = ReaderCatalogCoordinator.NavigationClassifier(bookID: bookID)
        let chapters = makeS3Chapters()

        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 0, in: chapters), .boundary)
        XCTAssertEqual(
            classifier.adjacentReadableChapter(direction: .next, from: 0, in: chapters),
            .chapter(index: 4, chapter: chapters[4])
        )
        XCTAssertEqual(
            classifier.adjacentReadableChapter(direction: .previous, from: 4, in: chapters),
            .chapter(index: 0, chapter: chapters[0])
        )
        XCTAssertEqual(
            classifier.adjacentReadableChapter(direction: .next, from: 4, in: chapters),
            .chapter(index: 5, chapter: chapters[5])
        )
        XCTAssertEqual(
            classifier.adjacentReadableChapter(direction: .previous, from: 5, in: chapters),
            .chapter(index: 4, chapter: chapters[4])
        )
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 5, in: chapters), .boundary)
    }

    func testOutOfRangeNegativeAndSingleChapterSeedNeverClampOrSelfLoop() {
        let classifier = ReaderCatalogCoordinator.NavigationClassifier(bookID: bookID)
        let chapters = makeS3Chapters()

        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 0, in: chapters), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: -3, in: chapters), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: -3, in: chapters), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 5, in: chapters), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 99, in: chapters), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 99, in: chapters), .boundary)

        let seed20 = [makeChapter(index: 19, title: "第20章", url: "https://example.com/ch/19")]
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 19, in: seed20), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 19, in: seed20), .boundary)

        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 0, in: []), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 0, in: []), .boundary)
    }

    func testLegitimatePagedAsChapterEntriesRemainReadable() {
        let rootURL = "https://example.com/"
        let detailBookID = "src-1::https://example.com/"
        let classifier = ReaderCatalogCoordinator.NavigationClassifier(bookID: detailBookID)
        let chapters = [
            makeChapter(index: 0, title: "第1页", url: rootURL),
            makeChapter(
                index: 1,
                title: "正文第一部分",
                url: rootURL,
                ruleVariables: [XBSKernelService.catalogPageChapterKey: "1"]
            ),
            makeChapter(index: 2, title: "返回", url: rootURL),
            makeChapter(index: 3, title: "第2页", url: "https://example.com/p2")
        ]

        XCTAssertTrue(classifier.isReadable(chapters[0]))
        XCTAssertTrue(classifier.isReadable(chapters[1]))
        XCTAssertFalse(classifier.isReadable(chapters[2]))
        XCTAssertTrue(classifier.isReadable(chapters[3]))
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 1, in: chapters).index, 3)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 3, in: chapters).index, 1)
    }

    func testSingleChapterAllNavigationAndConsecutiveVolumes() {
        let classifier = ReaderCatalogCoordinator.NavigationClassifier(bookID: bookID)
        let single = [makeChapter(index: 0, title: "唯一章节", url: "https://example.com/only")]
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 0, in: single), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 0, in: single), .boundary)

        let allNavigation = [
            makeChapter(index: 0, title: "第一卷", url: "第一卷0", isVolume: true),
            makeChapter(index: 1, title: "返回目录", url: "https://example.com/book/123"),
            makeChapter(index: 2, title: "空链接", url: "")
        ]
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 0, in: allNavigation), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 2, in: allNavigation), .boundary)

        let consecutiveVolumes = [
            makeChapter(index: 0, title: "第一卷", url: "第一卷0", isVolume: true),
            makeChapter(index: 1, title: "第二卷", url: "第二卷1", isVolume: true),
            makeChapter(index: 2, title: "第一章 启程", url: "https://example.com/ch/start"),
            makeChapter(index: 3, title: "第三卷", url: "第三卷3", isVolume: true),
            makeChapter(index: 4, title: "第四卷", url: "第四卷4", isVolume: true),
            makeChapter(index: 5, title: "第二章 远航", url: "https://example.com/ch/voyage")
        ]
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 0, in: consecutiveVolumes).index, 2)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 2, in: consecutiveVolumes), .boundary)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 2, in: consecutiveVolumes).index, 5)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 5, in: consecutiveVolumes).index, 2)
    }

    func testUnreadableVolumeHeadersAndPlaceholdersAreSkippedWhileRealVolumeLinksStayReadable() {
        let classifier = ReaderCatalogCoordinator.NavigationClassifier(bookID: bookID)
        let chapters = [
            makeChapter(index: 0, title: "第一章 甲", url: "https://example.com/ch/0"),
            makeChapter(index: 1, title: "第一卷", url: "#"),
            makeChapter(index: 2, title: "第二卷", url: "#vol1"),
            makeChapter(index: 3, title: "第三卷", url: "javascript:void(0)"),
            makeChapter(index: 4, title: "第四卷", url: "https://example.com/book/123"),
            makeChapter(index: 5, title: "第五卷", url: "https://example.com/book/123/vol1.html"),
            makeChapter(index: 6, title: "第二章 乙", url: "https://example.com/ch/2")
        ]

        XCTAssertTrue(classifier.isReadable(chapters[0]))
        XCTAssertFalse(classifier.isReadable(chapters[1]))
        XCTAssertFalse(classifier.isReadable(chapters[2]))
        XCTAssertFalse(classifier.isReadable(chapters[3]))
        XCTAssertFalse(classifier.isReadable(chapters[4]))
        XCTAssertTrue(classifier.isReadable(chapters[5]))
        XCTAssertTrue(classifier.isReadable(chapters[6]))
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 0, in: chapters).index, 5)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .next, from: 5, in: chapters).index, 6)
        XCTAssertEqual(classifier.adjacentReadableChapter(direction: .previous, from: 5, in: chapters).index, 0)

        XCTAssertFalse(ReaderCatalogCoordinator.shouldRestoreSavedProgress(chapterURL: "#", chapterTitle: "第一卷", bookID: bookID))
        XCTAssertFalse(ReaderCatalogCoordinator.shouldRestoreSavedProgress(chapterURL: "#vol1", chapterTitle: "第二卷", bookID: bookID))
        XCTAssertFalse(ReaderCatalogCoordinator.shouldRestoreSavedProgress(chapterURL: "javascript:void(0)", chapterTitle: "第三卷", bookID: bookID))
        XCTAssertFalse(ReaderCatalogCoordinator.shouldRestoreSavedProgress(chapterURL: "https://example.com/book/123", chapterTitle: "第四卷", bookID: bookID))
        XCTAssertTrue(ReaderCatalogCoordinator.shouldRestoreSavedProgress(chapterURL: "https://example.com/book/123/vol1.html", chapterTitle: "第五卷", bookID: bookID))
        XCTAssertTrue(ReaderCatalogCoordinator.shouldRestoreSavedProgress(chapterURL: nil, chapterTitle: "第一章", bookID: bookID))
    }

    @MainActor
    func testSingleChapterOpeningSeedDoesNotSelfLoopBeforeCatalogSync() async {
        let allChapters = (0..<25).map { idx in
            makeChapter(index: idx, title: "第\(idx + 1)章", url: "https://example.com/ch/\(idx)")
        }
        let seedChapter = allChapters[19]
        let runner = CatalogNavTestRunner(chapters: allChapters)
        let sourceRepo = CatalogNavSourceRepo(alias: "src-1")
        let cacheRepo = CatalogNavCacheRepo()
        let progressRepo = CatalogNavProgressRepo()
        let extraRepo = CatalogNavExtraRepo()

        let syncFinished = expectation(description: "catalog sync finished")
        actor SyncGate {
            private var continuation: CheckedContinuation<[ChapterItem], Never>?
            func wait() async -> [ChapterItem] {
                await withCheckedContinuation { cont in
                    continuation = cont
                }
            }
            func release(_ chapters: [ChapterItem]) {
                continuation?.resume(returning: chapters)
                continuation = nil
            }
        }
        let gate = SyncGate()
        let store = ReaderStore(
            bookID: bookID,
            bookTitle: "测试书",
            bookAuthor: "作者",
            sourceType: "text",
            chapter: seedChapter,
            chapters: [seedChapter],
            chapterListLoader: { _, _ in
                let result = await gate.wait()
                syncFinished.fulfill()
                return result
            },
            initialCatalogNeedsRefresh: true,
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
            restoreSavedProgress: false,
            commitPreparedSourceSwitchUseCase: CatalogNavCommitSpy()
        )

        await store.load()
        let initialContent = store.content?.cleanContent
        XCTAssertEqual(store.chapterIndex, 19)
        XCTAssertEqual(store.readableAdjacentChapter(direction: .previous, from: store.chapterIndex), .boundary)
        let movedBeforeSync = await store.goToPreviousChapter()
        XCTAssertFalse(movedBeforeSync)
        XCTAssertEqual(store.currentChapter.id, seedChapter.id)
        XCTAssertEqual(store.content?.cleanContent, initialContent)
        let contentCallsBeforeSync = await runner.contentCalls(for: seedChapter.url)
        XCTAssertEqual(contentCallsBeforeSync, 1)

        try? await Task.sleep(nanoseconds: 650_000_000)
        await gate.release(allChapters)
        await fulfillment(of: [syncFinished], timeout: 2.0)
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(store.chapters.count, 25)
        XCTAssertEqual(
            store.readableAdjacentChapter(direction: .previous, from: store.chapterIndex),
            .chapter(index: 18, chapter: allChapters[18])
        )
        let movedAfterSync = await store.goToPreviousChapter()
        XCTAssertTrue(movedAfterSync)
        XCTAssertEqual(store.currentChapter.id, allChapters[18].id)
    }
}

private actor CatalogNavProgressRepo: ProgressRepositoryProtocol {
    func fetch(bookID: String) async throws -> ReadingProgressEntry? { nil }
    func fetchAll(limit: Int) async throws -> [ReadingProgressEntry] { [] }
    func save(_ entry: ReadingProgressEntry) async throws {}
    func remove(bookID: String) async throws {}
    func count() async throws -> Int { 0 }
}

private actor CatalogNavExtraRepo: BookExtraRepositoryProtocol {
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

private actor CatalogNavCommitSpy: CommitPreparedSourceSwitchUseCaseProtocol {
    func execute(request: SourceSwitchCommitRequest) async throws -> SourceSwitchCommitResult {
        throw ReaderError.storageFailure("unused")
    }
}

private actor CatalogNavCacheRepo: CacheRepositoryProtocol {
    func fetch(sourceID: String, chapterURL: String) async throws -> ChapterCacheEntry? { nil }
    func cachedChapterIDs(sourceID: String, chapterIDs: [String]) async throws -> Set<String> { [] }
    func save(_ entry: ChapterCacheEntry) async throws {}
    func remove(sourceID: String, chapterURL: String) async throws {}
    func fetchChapterList(sourceID: String, chapterListURL: String) async throws -> ChapterListCacheEntry? { nil }
    func saveChapterList(_ entry: ChapterListCacheEntry) async throws {}
    func saveChapterList(_ entry: ChapterListCacheEntry, expectingRawJSON: String?) async throws {}
}

private actor CatalogNavSourceRepo: SourceRepositoryProtocol {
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

private actor CatalogNavTestRunner: SourceActionRunning {
    private let chapters: [ChapterItem]
    private var counts: [String: Int] = [:]

    init(chapters: [ChapterItem]) {
        self.chapters = chapters
    }

    func contentCalls(for url: String) -> Int {
        counts[url, default: 0]
    }

    nonisolated func runSearch(source: NormalizedBookSource, keyword: String, page: Int) async throws -> ([SearchBookItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    nonisolated func runBookWorld(source: NormalizedBookSource, category: String, filterKey: String?, filterValue: String?, extraFilters: [String: String], actionOverride: NormalizedSourceAction?, pageIndex: Int) async throws -> ([SearchBookItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    nonisolated func runBookDetail(source: NormalizedBookSource, inputURL: String, book: [String: String]) async throws -> (BookDetailModel, SourceRunReport) {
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
        counts[inputURL, default: 0] += 1
        let matched = chapters.first { $0.url == inputURL }
        let body = "\(matched?.title ?? "未知")正文内容。"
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

    nonisolated func runChapterReviews(source: NormalizedBookSource, chapterURL: String, title: String?, nextChapterURL: String?) async throws -> ([LegadoChapterReviewItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }
}
