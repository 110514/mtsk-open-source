import Foundation
import XCTest
@testable import mtsk

/// 覆盖数据访问层 4 批优化的回归验证：
/// 1. 书源代次缓存（fetchSource / fetchSummaries）、纯计数、批量类型及同站 XBS 窄查询；
/// 2. 书架四表联查、批量目录时间戳校验、轻量书架身份投影；
/// 3. 正文缓存无解码目录角标、读命中 last_access_at 写入节流、批量淘汰；
/// 4. BookshelfChangeEvent 编解码与 BookshelfViewModel 单书原地增量刷新。
final class DataAccessPerformanceRegressionTests: XCTestCase {

    // MARK: - Batch 1: Source Repository Caches & Narrow Queries

    func testSourceRepositoryCachesAliasAndSummariesAndInvalidatesOnWrite() async throws {
        let (database, cleanup) = try makeTempDatabase(prefix: "source-cache")
        defer { cleanup() }

        let repository = SQLiteSourceRepository(database: database)
        let xbsA = makeStoredSource(
            alias: "xbs-a",
            name: "香色A",
            url: "https://same-xbs.example",
            sourceType: "comic",
            ruleEngine: "xiangse-adapter",
            loginUrl: "https://same-xbs.example/login"
        )
        let xbsB = makeStoredSource(
            alias: "xbs-b",
            name: "香色B",
            url: "https://same-xbs.example/alt",
            sourceType: "audio",
            ruleEngine: "xiangse-adapter",
            loginUrl: "https://same-xbs.example/login"
        )
        let xbsOther = makeStoredSource(
            alias: "xbs-other",
            name: "香色他站",
            url: "https://other-xbs.example",
            sourceType: "text",
            ruleEngine: "xiangse-adapter",
            loginUrl: "https://other-xbs.example/login"
        )
        let legadoSameHost = makeStoredSource(
            alias: "legado-same",
            name: "阅读同站",
            url: "https://same-xbs.example",
            sourceType: "text",
            ruleEngine: "legado",
            isLegado: true
        )

        for source in [xbsA, xbsB, xbsOther, legadoSameHost] {
            _ = try await repository.upsert(source)
        }

        let count = try await repository.fetchSourceCount()
        XCTAssertEqual(count, 4)

        // 1. fetchSource(alias:) 命中代次缓存后不再重复解码
        let beforeAlias = await repository.executionDiagnostics().rowDecodes
        let first = try await repository.fetchSource(alias: "xbs-a")
        let afterFirst = await repository.executionDiagnostics().rowDecodes
        let second = try await repository.fetchSource(alias: "xbs-a")
        let afterSecond = await repository.executionDiagnostics().rowDecodes
        XCTAssertEqual(first?.alias, "xbs-a")
        XCTAssertEqual(second?.alias, "xbs-a")
        XCTAssertEqual(afterFirst - beforeAlias, 1)
        XCTAssertEqual(afterSecond, afterFirst)

        // 未命中同样在代次内缓存
        let missing1 = try await repository.fetchSource(alias: "no-such-source")
        let missing2 = try await repository.fetchSource(alias: "no-such-source")
        XCTAssertNil(missing1)
        XCTAssertNil(missing2)

        // 2. 同主机原生 XBS 窄查询仅解码命中的同站 XBS，不解码 Legado 与他站 XBS
        let beforeXBS = await repository.executionDiagnostics().rowDecodes
        let sameHostXBS = try await repository.fetchEnabledNativeXBSSources(matchingHost: "same-xbs.example")
        let afterXBS = await repository.executionDiagnostics().rowDecodes
        XCTAssertEqual(Set(sameHostXBS.map(\.alias)), ["xbs-a", "xbs-b"])
        // xbs-a 已在 decodedByRowID 缓存中，仅需解码 xbs-b 一行
        XCTAssertEqual(afterXBS - beforeXBS, 1)

        // 3. 批量类型查询保持 alias > id > book_source_url > source_url 优先级
        let types = try await repository.fetchSourceTypes(
            aliases: ["xbs-a", "xbs-b", "https://same-xbs.example", "missing"]
        )
        XCTAssertEqual(types["xbs-a"], "comic")
        XCTAssertEqual(types["xbs-b"], "audio")
        XCTAssertEqual(types["https://same-xbs.example"], "text")
        XCTAssertNil(types["missing"])

        // 4. 写入后 sourceGeneration 递增，fetchSummaries 与 fetchSource 同步失效并反映最新状态
        let summariesBefore = try await repository.fetchSummaries()
        XCTAssertEqual(summariesBefore.count, 4)
        XCTAssertEqual(summariesBefore.first { $0.alias == "xbs-a" }?.isEnabled, true)

        try await repository.setSourceEnabled("xbs-a", enabled: false)
        let summariesAfter = try await repository.fetchSummaries()
        XCTAssertEqual(summariesAfter.first { $0.alias == "xbs-a" }?.isEnabled, false)
        let reloaded = try await repository.fetchSource(alias: "xbs-a")
        XCTAssertEqual(reloaded?.normalized.isEnabled, false)

        await database.closeForAppReset()
    }

    // MARK: - Batch 2: Bookshelf 4-Table Join, Batch Timestamps & Identity Projection

    @MainActor
    func testBookshelfFourTableJoinBatchTimestampsAndIdentityKeys() async throws {
        let (database, cleanup) = try makeTempDatabase(prefix: "bookshelf-batch")
        defer { cleanup() }

        let progressRepo = SQLiteProgressRepository(database: database)
        let extraRepo = SQLiteBookExtraRepository(database: database)
        let cacheRepo = SQLiteCacheRepository(database: database)
        let sourceRepo = SQLiteSourceRepository(database: database)

        let source = makeStoredSource(alias: "src-1", name: "测试源", url: "https://src1.example", sourceType: "text", ruleEngine: "legado", isLegado: true)
        _ = try await sourceRepo.upsert(source)

        let now = Date(timeIntervalSince1970: 1_730_000_000)
        let bookID1 = "src-1::https://src1.example/book/1"
        let bookID2 = "src-1::https://src1.example/book/2"
        let trialID = "src-1::https://src1.example/book/trial"

        try await progressRepo.save(ReadingProgressEntry(
            bookID: bookID1, bookTitle: "原书名一", author: "作者甲",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://src1.example/book/1/c1", chapterTitle: "第一章",
            offset: 0, createdAt: now, updatedAt: now.addingTimeInterval(10), isInBookshelf: true
        ))
        try await progressRepo.save(ReadingProgressEntry(
            bookID: bookID2, bookTitle: "原书名二", author: "作者乙",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://src1.example/book/2/c1", chapterTitle: "第一章",
            offset: 0, createdAt: now, updatedAt: now, isInBookshelf: true
        ))
        try await progressRepo.save(ReadingProgressEntry(
            bookID: trialID, bookTitle: "试读书", author: "作者丙",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://src1.example/book/trial/c1", chapterTitle: "第一章",
            offset: 0, createdAt: now, updatedAt: now.addingTimeInterval(20), isInBookshelf: false
        ))

        var extra1 = BookExtraEntry(bookID: bookID1)
        extra1.customTitle = "自定义书名一"
        try await extraRepo.save(extra1)

        let tocURL1 = "https://src1.example/book/1"
        let chapters1 = [
            ChapterItem(sourceID: "src-1", title: "第一章", url: "https://src1.example/book/1/c1", detailUrl: tocURL1, index: 0),
            ChapterItem(sourceID: "src-1", title: "第二章", url: "https://src1.example/book/1/c2", detailUrl: tocURL1, index: 1)
        ]
        let fetchedAt1 = Date(timeIntervalSince1970: 1_730_001_000)
        try await cacheRepo.saveChapterList(ChapterListCacheEntry(
            sourceID: "src-1", chapterListURL: tocURL1, chapters: chapters1, fetchedAt: fetchedAt1, tocHtml: nil
        ))
        try await cacheRepo.saveBookshelfCatalogSummary(BookshelfCatalogSummary(
            bookID: bookID1,
            sourceID: "src-1",
            cacheChapterListURL: tocURL1,
            cacheFetchedAt: fetchedAt1.timeIntervalSince1970,
            chapterCount: 2,
            latestChapterTitle: "第二章",
            catalogURL: tocURL1
        ))

        // 1. 四表联查带出 catalogSummary，未入架试读不返回
        let snapshots = try await progressRepo.fetchBookshelfProgress(limit: 10)
        XCTAssertEqual(snapshots.map(\.entry.bookID), [bookID1, bookID2])
        XCTAssertTrue(snapshots[0].hasJoinedCatalogSummary)
        XCTAssertEqual(snapshots[0].catalogSummary?.chapterCount, 2)
        XCTAssertEqual(snapshots[0].catalogSummary?.latestChapterTitle, "第二章")
        XCTAssertTrue(snapshots[1].hasJoinedCatalogSummary)
        XCTAssertNil(snapshots[1].catalogSummary)

        // 2. 单书快照查询
        let single1 = try await progressRepo.fetchBookshelfProgress(bookID: bookID1)
        XCTAssertEqual(single1?.customTitle, "自定义书名一")
        XCTAssertEqual(single1?.catalogSummary?.chapterCount, 2)
        let singleTrial = try await progressRepo.fetchBookshelfProgress(bookID: trialID)
        XCTAssertNil(singleTrial)

        // 3. 批量目录时间戳查询与单查等价
        let key1 = ChapterListTimestampKey(sourceID: "src-1", chapterListURL: tocURL1)
        let keyMissing = ChapterListTimestampKey(sourceID: "src-1", chapterListURL: "https://src1.example/book/missing")
        let batchTimestamps = try await cacheRepo.chapterListFetchedAtBatch([key1, keyMissing])
        XCTAssertEqual(batchTimestamps[key1]?.count, 1)
        XCTAssertEqual(batchTimestamps[key1]?.first ?? 0, fetchedAt1.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(batchTimestamps[keyMissing], [])

        // 4. 轻量书架身份投影与完整书架键匹配语义一致（保留原书名 + 自定义书名 + detailURL）
        let records = try await progressRepo.fetchBookshelfIdentityRecords()
        XCTAssertEqual(Set(records.map(\.bookID)), [bookID1, bookID2])
        let searchDBName = "search-keys-\(UUID().uuidString).sqlite"
        let searchDBDir = try XCTUnwrap(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ).appendingPathComponent("mtsk", isDirectory: true)
        let container = DependencyContainer(databaseFilename: searchDBName)
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: searchDBDir.appendingPathComponent(searchDBName + suffix))
            }
        }
        let searchVM = SearchViewModel(
            searchBooksUseCase: container.searchBooksUseCase,
            fetchSearchHistoryUseCase: container.fetchSearchHistoryUseCase,
            saveSearchHistoryUseCase: container.saveSearchHistoryUseCase,
            logger: container.logger,
            sessionMode: .temporaryAuthor
        )
        searchVM.updateBookshelfKeys(from: records)
        let itemByOriginal = SearchBookItem(
            sourceID: "src-1", sourceName: "测试源", sourceType: "text", weight: 0,
            bookName: "原书名一", author: "作者甲", detailUrl: "https://other.example/x",
            url: nil, cover: nil, desc: nil, category: nil, status: nil, lastChapterTitle: nil, wordCount: nil
        )
        let itemByCustom = SearchBookItem(
            sourceID: "src-1", sourceName: "测试源", sourceType: "text", weight: 0,
            bookName: "自定义书名一", author: "作者甲", detailUrl: "https://other.example/y",
            url: nil, cover: nil, desc: nil, category: nil, status: nil, lastChapterTitle: nil, wordCount: nil
        )
        let itemTrial = SearchBookItem(
            sourceID: "src-1", sourceName: "测试源", sourceType: "text", weight: 0,
            bookName: "试读书", author: "作者丙", detailUrl: "https://src1.example/book/trial",
            url: nil, cover: nil, desc: nil, category: nil, status: nil, lastChapterTitle: nil, wordCount: nil
        )
        XCTAssertTrue(searchVM.isInBookshelf(itemByOriginal))
        XCTAssertTrue(searchVM.isInBookshelf(itemByCustom))
        XCTAssertFalse(searchVM.isInBookshelf(itemTrial))

        await container.database.closeForAppReset()
        await database.closeForAppReset()
    }

    // MARK: - Batch 3: Chapter Cache Mark Scan, Read-Hit Write Throttle & Batch Prune

    func testChapterCacheMarkScanReadThrottleAndBatchPrune() async throws {
        let (database, cleanupDB) = try makeTempDatabase(prefix: "chapter-cache")
        defer { cleanupDB() }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChapterCachePerf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fileStore = ChapterContentFileStore(rootURL: tempRoot)
        let cacheRepo = SQLiteCacheRepository(database: database, fileStore: fileStore)
        let baseDate = Date(timeIntervalSince1970: 1_730_000_000)

        let e1 = ChapterCacheEntry(
            sourceID: "s1", chapterURL: "https://s1.example/c1", bookURL: "https://s1.example/b1",
            title: "第1章", rawContent: String(repeating: "甲", count: 400),
            cleanContent: String(repeating: "甲", count: 400), fetchedAt: baseDate
        )
        let e2 = ChapterCacheEntry(
            sourceID: "s1", chapterURL: "https://s1.example/c2", bookURL: "https://s1.example/b1",
            title: "第2章", rawContent: String(repeating: "乙", count: 400),
            cleanContent: String(repeating: "乙", count: 400), fetchedAt: baseDate.addingTimeInterval(10)
        )
        let e3 = ChapterCacheEntry(
            sourceID: "s1", chapterURL: "https://s1.example/c3", bookURL: "https://s1.example/b1",
            title: "第3章", rawContent: String(repeating: "丙", count: 400),
            cleanContent: String(repeating: "丙", count: 400), fetchedAt: baseDate.addingTimeInterval(20)
        )
        try await cacheRepo.save(e1)
        try await cacheRepo.save(e2)
        try await cacheRepo.save(e3)

        // 1. 读命中在 lastAccessTouchInterval 内不写库，超过间隔后才刷新 last_access_at
        let initialRows = try await database.query(
            "SELECT last_access_at, file_path FROM chapter_cache WHERE id = ?;",
            bindings: [.text(e1.id)]
        )
        let initialRow = try XCTUnwrap(initialRows.first)
        let initialAccess = initialRow.double("last_access_at")
        _ = try await cacheRepo.fetch(sourceID: "s1", chapterURL: e1.chapterURL, bookURL: e1.bookURL)
        let afterQuickReadRows = try await database.query(
            "SELECT last_access_at FROM chapter_cache WHERE id = ?;",
            bindings: [.text(e1.id)]
        )
        let afterQuickRead = try XCTUnwrap(afterQuickReadRows.first).double("last_access_at")
        XCTAssertEqual(afterQuickRead, initialAccess, accuracy: 0.0001)

        let staleAccess = Date().timeIntervalSince1970 - SQLiteCacheRepository.lastAccessTouchInterval - 60
        try await database.execute(
            "UPDATE chapter_cache SET last_access_at = ? WHERE id = ?;",
            bindings: [.double(staleAccess), .text(e1.id)]
        )
        _ = try await cacheRepo.fetch(sourceID: "s1", chapterURL: e1.chapterURL, bookURL: e1.bookURL)
        let afterStaleReadRows = try await database.query(
            "SELECT last_access_at FROM chapter_cache WHERE id = ?;",
            bindings: [.text(e1.id)]
        )
        let afterStaleRead = try XCTUnwrap(afterStaleReadRows.first).double("last_access_at")
        XCTAssertGreaterThan(afterStaleRead, staleAccess + 30)

        // 2. 目录角标扫描不解码正文文件；文件缺失时二次核验并清理陈旧行
        let chapters = [e1, e2, e3].enumerated().map { idx, entry in
            ChapterItem(sourceID: "s1", title: entry.title ?? "", url: entry.chapterURL, bookUrl: entry.bookURL, index: idx)
        }
        let allCached = try await cacheRepo.cachedChapterIDs(sourceID: "s1", chapters: chapters, fallbackBookURL: "https://s1.example/b1")
        XCTAssertEqual(allCached, Set(chapters.map(\.id)))

        let e2Rows = try await database.query(
            "SELECT file_path FROM chapter_cache WHERE id = ?;",
            bindings: [.text(e2.id)]
        )
        let e2Row = try XCTUnwrap(e2Rows.first)
        try fileStore.remove(filePath: e2Row.string("file_path"))

        let afterMissingFile = try await cacheRepo.cachedChapterIDs(sourceID: "s1", chapters: chapters, fallbackBookURL: "https://s1.example/b1")
        XCTAssertEqual(afterMissingFile, Set([chapters[0].id, chapters[2].id]))
        let remainingE2 = try await database.query("SELECT id FROM chapter_cache WHERE id = ?;", bindings: [.text(e2.id)])
        XCTAssertTrue(remainingE2.isEmpty)

        // 3. 批量淘汰一次通知，保留受保护章节
        let notifyCounter = DataAccessTestCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: SQLiteCacheRepository.chapterContentDidChange,
            object: cacheRepo,
            queue: nil
        ) { _ in
            notifyCounter.increment()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        try await cacheRepo.pruneChapterContentCache(maxBytes: 1, keeping: [e3.id])
        XCTAssertEqual(notifyCounter.value, 1)
        let keptRows = try await database.query("SELECT id FROM chapter_cache;")
        XCTAssertEqual(keptRows.map { $0.string("id") }, [e3.id])

        await database.closeForAppReset()
    }

    // MARK: - Batch 4: Typed Bookshelf Change Events & Incremental Patch

    @MainActor
    func testBookshelfChangeEventCodingAndIncrementalPatch() async throws {
        // 1. 事件编解码与旧通知兼容
        let center = NotificationCenter()
        let decodedEvents = DataAccessLockedEvents()
        let token = center.addObserver(forName: .bookshelfDidChange, object: nil, queue: nil) { notification in
            decodedEvents.append(BookshelfChangeEvent.decode(from: notification))
        }
        defer { center.removeObserver(token) }

        BookshelfChangeEvent.post(.progressUpdated(bookID: "b1"), center: center)
        BookshelfChangeEvent.post(.bookUpserted(bookID: "b2"), center: center)
        BookshelfChangeEvent.post(.bookRemoved(bookID: "b3"), center: center)
        BookshelfChangeEvent.post(.bulkReload, center: center)
        center.post(name: .bookshelfDidChange, object: nil)

        XCTAssertEqual(decodedEvents.snapshot(), [
            .progressUpdated(bookID: "b1"),
            .bookUpserted(bookID: "b2"),
            .bookRemoved(bookID: "b3"),
            .bulkReload,
            .bulkReload
        ])
        XCTAssertFalse(BookshelfChangeEvent.progressUpdated(bookID: "b1").affectsMembershipOrIdentity)
        XCTAssertTrue(BookshelfChangeEvent.bookUpserted(bookID: "b2").affectsMembershipOrIdentity)
        XCTAssertTrue(BookshelfChangeEvent.bookRemoved(bookID: "b3").affectsMembershipOrIdentity)
        XCTAssertTrue(BookshelfChangeEvent.bulkReload.affectsMembershipOrIdentity)

        // 2. BookshelfViewModel 单书增量刷新不触发全量 load()
        let filename = "bookshelf-patch-\(UUID().uuidString).sqlite"
        let directory = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
            .appendingPathComponent("mtsk", isDirectory: true)
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(filename + suffix))
            }
        }
        let container = DependencyContainer(databaseFilename: filename)

        let t0 = Date(timeIntervalSince1970: 1_730_000_000)
        let book1 = "src::https://example.com/1"
        let book2 = "src::https://example.com/2"
        try await container.progressRepository.save(ReadingProgressEntry(
            bookID: book1, bookTitle: "书一", author: "作者一",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/1/c1", chapterTitle: "第一章",
            offset: 0, createdAt: t0, updatedAt: t0.addingTimeInterval(10), isInBookshelf: true
        ))
        try await container.progressRepository.save(ReadingProgressEntry(
            bookID: book2, bookTitle: "书二", author: "作者二",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/2/c1", chapterTitle: "第一章",
            offset: 0, createdAt: t0, updatedAt: t0, isInBookshelf: true
        ))

        let vm = container.makeBookshelfViewModel()
        await vm.load()
        XCTAssertEqual(vm.loadCount, 1)
        XCTAssertEqual(vm.incrementalPatchCount, 0)
        XCTAssertEqual(vm.books.map(\.bookID), [book1, book2])
        let identityRevAfterLoad = vm.identityRevision

        // 仅更新 book2 的阅读进度：增量 patch 后置顶，loadCount 与 identityRevision 保持不变，且不影响成员集合
        try await container.progressRepository.save(ReadingProgressEntry(
            bookID: book2, bookTitle: "书二", author: "作者二",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/2/c5", chapterTitle: "第五章",
            offset: 3, createdAt: t0, updatedAt: t0.addingTimeInterval(60), isInBookshelf: true
        ))
        let membershipChanged = await vm.patchBook(bookID: book2)
        XCTAssertFalse(membershipChanged)
        XCTAssertEqual(vm.loadCount, 1)
        XCTAssertEqual(vm.incrementalPatchCount, 1)
        XCTAssertEqual(vm.identityRevision, identityRevAfterLoad)
        XCTAssertEqual(vm.books.map(\.bookID), [book2, book1])
        XCTAssertEqual(vm.books.first?.chapterTitle, "第五章")

        await container.database.closeForAppReset()
    }

    // MARK: - Review Fixes & Optimizations Regressions

    func testCatalogSummaryCleanedOnRemoveSwitchOverwriteAndCacheClear() async throws {
        let (database, cleanup) = try makeTempDatabase(prefix: "summary-cleanup")
        defer { cleanup() }

        let progressRepo = SQLiteProgressRepository(database: database)
        let removalRepo = SQLiteBookshelfRemovalRepository(database: database)
        let migrationRepo = SQLiteSourceSwitchMigrationRepository(database: database)
        let cacheRepo = SQLiteCacheRepository(database: database)

        let now = Date(timeIntervalSince1970: 1_730_000_000)
        let oldBookID = "s1::https://s1.example/book/old"
        let targetBookID = "s2::https://s2.example/book/target"
        let clearBookID = "s3::https://s3.example/book/clear"

        for id in [oldBookID, targetBookID, clearBookID] {
            try await progressRepo.save(ReadingProgressEntry(
                bookID: id, bookTitle: id, author: "作者",
                coverURL: "", coverLocalPath: "",
                chapterURL: "https://example.com/c1", chapterTitle: "第一章",
                offset: 0, createdAt: now, updatedAt: now, isInBookshelf: true
            ))
            try await cacheRepo.saveBookshelfCatalogSummary(BookshelfCatalogSummary(
                bookID: id, sourceID: "s1",
                cacheChapterListURL: "https://example.com/toc",
                cacheFetchedAt: now.timeIntervalSince1970,
                chapterCount: 10, latestChapterTitle: "第十章", catalogURL: "https://example.com/toc"
            ))
        }

        // 1. 删书同步清理 bookshelf_catalog_summary
        try await removalRepo.remove(bookID: clearBookID)
        let afterRemove = try await cacheRepo.fetchBookshelfCatalogSummary(bookID: clearBookID)
        XCTAssertNil(afterRemove)

        // 2. 换源覆盖目标并删除旧书时，双方旧摘要均应清理
        let migrated = ReadingProgressEntry(
            bookID: targetBookID, bookTitle: "换源书", author: "作者",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://s2.example/c1", chapterTitle: "第一章",
            offset: 0, createdAt: now, updatedAt: now.addingTimeInterval(5), isInBookshelf: true
        )
        try await migrationRepo.commitMigration(SourceSwitchMigrationPayload(
            previousBookID: oldBookID,
            targetProgress: migrated,
            targetExtra: nil,
            overwriteTarget: true,
            requireTargetNotBookshelf: false
        ))
        let oldSummary = try await cacheRepo.fetchBookshelfCatalogSummary(bookID: oldBookID)
        let targetSummary = try await cacheRepo.fetchBookshelfCatalogSummary(bookID: targetBookID)
        XCTAssertNil(oldSummary)
        XCTAssertNil(targetSummary)

        // 3. 全量清缓存同步清理 bookshelf_catalog_summary
        try await cacheRepo.saveBookshelfCatalogSummary(BookshelfCatalogSummary(
            bookID: targetBookID, sourceID: "s2",
            cacheChapterListURL: "https://s2.example/toc",
            cacheFetchedAt: now.timeIntervalSince1970,
            chapterCount: 20, latestChapterTitle: "第二十章", catalogURL: "https://s2.example/toc"
        ))
        try await cacheRepo.clear()
        let afterClear = try await cacheRepo.fetchBookshelfCatalogSummary(bookID: targetBookID)
        XCTAssertNil(afterClear)

        await database.closeForAppReset()
    }

    @MainActor
    func testBookshelfMoveAndClearGroupUpdateInPlaceAndRemovePostsEvent() async throws {
        let filename = "bookshelf-group-remove-\(UUID().uuidString).sqlite"
        let directory = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
            .appendingPathComponent("mtsk", isDirectory: true)
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(filename + suffix))
            }
        }
        let container = DependencyContainer(databaseFilename: filename)

        let t0 = Date(timeIntervalSince1970: 1_730_000_000)
        let b1 = "src::https://example.com/g1"
        let b2 = "src::https://example.com/g2"
        for (id, offset) in [(b1, 10.0), (b2, 0.0)] {
            try await container.progressRepository.save(ReadingProgressEntry(
                bookID: id, bookTitle: id, author: "作者",
                coverURL: "", coverLocalPath: "",
                chapterURL: "https://example.com/c1", chapterTitle: "第一章",
                offset: 0, createdAt: t0, updatedAt: t0.addingTimeInterval(offset), isInBookshelf: true
            ))
        }

        let vm = container.makeBookshelfViewModel()
        await vm.load()
        XCTAssertEqual(vm.loadCount, 1)
        let identityRevAfterLoad = vm.identityRevision

        // 单本移组、批量移组、清空分组均原地更新且不触发全量 load() 或 identityRevision 递增
        try await vm.move(bookID: b1, toGroupID: "grp-a")
        XCTAssertEqual(vm.books.first { $0.bookID == b1 }?.groupID, "grp-a")
        XCTAssertEqual(vm.loadCount, 1)
        XCTAssertEqual(vm.identityRevision, identityRevAfterLoad)

        let moved = await vm.move(bookIDs: [b1, b2], toGroupID: "grp-b")
        XCTAssertEqual(moved, [b1, b2])
        XCTAssertTrue(vm.books.allSatisfy { $0.groupID == "grp-b" })
        XCTAssertEqual(vm.loadCount, 1)
        XCTAssertEqual(vm.identityRevision, identityRevAfterLoad)

        try await vm.clearGroupID("grp-b")
        XCTAssertTrue(vm.books.allSatisfy { $0.groupID == nil })
        XCTAssertEqual(vm.loadCount, 1)
        XCTAssertEqual(vm.identityRevision, identityRevAfterLoad)

        // 书架直接删书发出 .bookRemoved(bookID:) 事件并递增 identityRevision
        let captured = DataAccessLockedEvents()
        let token = NotificationCenter.default.addObserver(forName: .bookshelfDidChange, object: nil, queue: nil) { note in
            captured.append(BookshelfChangeEvent.decode(from: note))
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let removed = await vm.remove(bookID: b1)
        XCTAssertTrue(removed)
        XCTAssertEqual(vm.books.map(\.bookID), [b2])
        XCTAssertGreaterThan(vm.identityRevision, identityRevAfterLoad)
        XCTAssertTrue(captured.snapshot().contains(.bookRemoved(bookID: b1)))

        await container.database.closeForAppReset()
    }

    func testCustomCoverReferenceCheckAndLegacySummaryMetadata() async throws {
        let (database, cleanup) = try makeTempDatabase(prefix: "cover-ref")
        defer { cleanup() }

        let extraRepo = SQLiteBookExtraRepository(database: database)
        let coverFile = "shared-cover.jpg"
        let initiallyReferenced = try await extraRepo.isCustomCoverReferenced(coverFile)
        XCTAssertFalse(initiallyReferenced)

        try await extraRepo.save(BookExtraEntry(bookID: "b1", customCover: coverFile))
        let referencedNow = try await extraRepo.isCustomCoverReferenced(coverFile)
        XCTAssertTrue(referencedNow)

        try await extraRepo.remove(bookID: "b1")
        let referencedAfterDelete = try await extraRepo.isCustomCoverReferenced(coverFile)
        XCTAssertFalse(referencedAfterDelete)

        // 旧版 list_metadata JSON 不含 discoverRequiresWebView 仍可解码且为 nil
        let legacyJSON = #"{"sourceType":"text","format":"legado","lastModifyTime":null,"hasCopyrightNotice":false,"supportsDiscover":true}"#
        let decodedLegacy = try JSONDecoder().decode(SourceSummary.Metadata.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decodedLegacy.discoverRequiresWebView)

        // 新构造的带 WebView bookWorld 源应标记 discoverRequiresWebView == true
        let webAction = NormalizedSourceAction(
            actionID: "bookWorld", parserID: "DOM", host: "https://wv.example", httpHeaders: [:],
            validConfig: nil, responseFormatType: "html", responseDecryptType: nil, jsParser: nil,
            requestInfo: "https://wv.example/discover?useWebView=true", list: nil, bookName: nil,
            title: nil, detailUrl: nil, url: nil, author: nil, cover: nil, desc: nil, cat: nil,
            status: nil, lastChapterTitle: nil, updateTime: nil, chapterListUrl: nil, content: nil,
            nextPageUrl: nil, moreKeys: [:]
        )
        let baseSource = makeStoredSource(
            alias: "wv-src", name: "WebView发现源", url: "https://wv.example",
            sourceType: "text", ruleEngine: "xiangse-adapter"
        )
        let webNormalized = NormalizedBookSource(
            alias: baseSource.alias, sourceName: baseSource.normalized.sourceName,
            sourceUrl: baseSource.normalized.sourceUrl, sourceType: baseSource.normalized.sourceType,
            isEnabled: true, weight: 0, miniAppVersion: nil, lastModifyTime: nil, httpHeaders: [:],
            searchBook: baseSource.normalized.searchBook, bookDetail: baseSource.normalized.bookDetail,
            chapterList: baseSource.normalized.chapterList, chapterContent: baseSource.normalized.chapterContent,
            bookWorld: ["推荐": webAction], ruleEngine: "xiangse-adapter", legadoSource: nil
        )
        let webStored = StoredSource(
            alias: baseSource.alias, rawJSON: "", importedAt: baseSource.importedAt,
            updatedAt: baseSource.updatedAt, source: baseSource.source, normalized: webNormalized
        )
        XCTAssertEqual(SourceSummary(webStored).discoverRequiresWebView, true)

        await database.closeForAppReset()
    }

    @MainActor
    func testSiteRootURLUppercaseSchemeDuplicateHistoryAliasesAndHistoryThreeTableJoin() async throws {
        // 1. 大写 HTTPS scheme 兼容
        let rootURL = LegadoAccessActionService.siteRootURL(for: "HTTPS://Example.com/login")
        XCTAssertEqual(rootURL?.host?.lowercased(), "example.com")

        // 2. fetchAllProgress 不联查 bookshelf_catalog_summary（hasJoinedCatalogSummary == false）
        let (database, cleanup) = try makeTempDatabase(prefix: "history-3table")
        defer { cleanup() }

        let progressRepo = SQLiteProgressRepository(database: database)
        let now = Date(timeIntervalSince1970: 1_730_000_000)
        try await progressRepo.save(ReadingProgressEntry(
            bookID: "dup::https://dup.example/1", bookTitle: "足迹书", author: "作者",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://dup.example/1/c1", chapterTitle: "第一章",
            offset: 0, createdAt: now, updatedAt: now, isInBookshelf: false
        ))
        let historySnapshots = try await progressRepo.fetchAllProgress(limit: 10)
        XCTAssertEqual(historySnapshots.count, 1)
        XCTAssertFalse(historySnapshots[0].hasJoinedCatalogSummary)
        XCTAssertNil(historySnapshots[0].catalogSummary)

        // 3. ReadingHistoryViewModel.load 面对重复 alias 书源摘要不闪退
        let dupA = makeStoredSource(alias: "dup", name: "重复源A", url: "https://dup.example", sourceType: "text", ruleEngine: "legado", isLegado: true)
        let dupB = makeStoredSource(alias: "dup", name: "重复源B", url: "https://dup.example", sourceType: "text", ruleEngine: "legado", isLegado: true)
        let dupRepo = DuplicateAliasSourceRepo(summaries: [SourceSummary(dupA), SourceSummary(dupB)])
        let historyVM = ReadingHistoryViewModel(progressRepository: progressRepo, sourceRepository: dupRepo)
        await historyVM.load()
        XCTAssertEqual(historyVM.items.count, 1)
        XCTAssertEqual(historyVM.items.first?.sourceLabel, "重复源A")

        await database.closeForAppReset()
    }

    // MARK: - Second-Pass Review Fixes Regressions

    @MainActor
    func testPatchBookDoesNotDropConcurrentUpdateArrivingMidSuspension() async throws {
        let filename = "patch-concurrent-race-\(UUID().uuidString).sqlite"
        let directory = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
            .appendingPathComponent("mtsk", isDirectory: true)
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(filename + suffix))
            }
        }
        let container = DependencyContainer(databaseFilename: filename)

        let t0 = Date(timeIntervalSince1970: 1_730_000_000)
        let bookID = "src::https://example.com/race-1"
        let v0 = ReadingProgressEntry(
            bookID: bookID, bookTitle: "竞态书", author: "作者",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/race-1/c1", chapterTitle: "第一章",
            offset: 0, createdAt: t0, updatedAt: t0, isInBookshelf: true
        )
        let repo = ControlledBookshelfProgressRepo(initialEntries: [v0])
        let vm = makeBookshelfViewModel(container: container, progressRepository: repo)

        await vm.load()
        XCTAssertEqual(vm.loadCount, 1)
        XCTAssertEqual(vm.books.first?.chapterTitle, "第一章")
        let identityRevBefore = vm.identityRevision

        // 准备 V1 并阻塞单书读取，模拟 patchBook 正在挂起读取旧快照
        let v1 = ReadingProgressEntry(
            bookID: bookID, bookTitle: "竞态书", author: "作者",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/race-1/c2", chapterTitle: "第二章",
            offset: 1, createdAt: t0, updatedAt: t0.addingTimeInterval(10), isInBookshelf: true
        )
        await repo.upsertEntry(v1)
        await repo.armSingleFetchPause(for: bookID)

        let patchTask = Task { await vm.patchBook(bookID: bookID) }
        await repo.waitUntilSingleFetchPaused()

        // patchBook 挂起期间，V2 写入并发出 .progressUpdated(bookID:)
        let v2 = ReadingProgressEntry(
            bookID: bookID, bookTitle: "竞态书", author: "作者",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/race-1/c3", chapterTitle: "第三章",
            offset: 2, createdAt: t0, updatedAt: t0.addingTimeInterval(20), isInBookshelf: true
        )
        await repo.upsertEntry(v2)
        let coalescedDone = AsyncMainSignal()
        vm.requestChange(.progressUpdated(bookID: bookID)) { _ in
            coalescedDone.signal()
        }

        // 放行 V1 后，V1 恢复不得吞掉已排队的 V2；合并刷新应最终收敛到第三章
        await repo.releasePausedSingleFetch()
        _ = await patchTask.value
        await coalescedDone.wait()

        XCTAssertEqual(vm.books.first?.chapterTitle, "第三章")
        XCTAssertEqual(vm.loadCount, 1)
        XCTAssertEqual(vm.identityRevision, identityRevBefore)

        await container.database.closeForAppReset()
    }

    @MainActor
    func testFailedInitialLoadKeepsPlaceholderExitedAndRecoversOnNextSingleBookEvent() async throws {
        let filename = "failed-load-recover-\(UUID().uuidString).sqlite"
        let directory = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
            .appendingPathComponent("mtsk", isDirectory: true)
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(filename + suffix))
            }
        }
        let container = DependencyContainer(databaseFilename: filename)

        let t0 = Date(timeIntervalSince1970: 1_730_000_000)
        let b1 = ReadingProgressEntry(
            bookID: "src::https://example.com/rec-1", bookTitle: "恢复书一", author: "作者甲",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/rec-1/c1", chapterTitle: "第一章",
            offset: 0, createdAt: t0, updatedAt: t0.addingTimeInterval(10), isInBookshelf: true
        )
        let b2 = ReadingProgressEntry(
            bookID: "src::https://example.com/rec-2", bookTitle: "恢复书二", author: "作者乙",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/rec-2/c1", chapterTitle: "第一章",
            offset: 0, createdAt: t0, updatedAt: t0, isInBookshelf: true
        )
        let repo = ControlledBookshelfProgressRepo(initialEntries: [b1, b2])
        await repo.setFailNextBulkLoad(true)
        let vm = makeBookshelfViewModel(container: container, progressRepository: repo)

        // 初次全量加载失败：hasLoadedOnce 置 true 以退出占位显示错误，但不可把空列表当成有效快照
        await vm.load()
        XCTAssertTrue(vm.hasLoadedOnce)
        XCTAssertTrue(vm.books.isEmpty)
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertEqual(vm.loadCount, 1)

        // 后续收到单书进度事件时，应升级为全量重载并恢复全部 2 本书（而非只插入 1 本）
        let recovered = AsyncMainSignal()
        vm.requestChange(.progressUpdated(bookID: b1.bookID)) { _ in
            recovered.signal()
        }
        await recovered.wait()

        XCTAssertEqual(vm.loadCount, 2)
        XCTAssertEqual(vm.incrementalPatchCount, 0)
        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(vm.books.map(\.bookID), [b1.bookID, b2.bookID])

        await container.database.closeForAppReset()
    }

    @MainActor
    func testReadingWidgetPublisherCoalescesForegroundAndFlushesImmediatelyInBackground() async throws {
        let filename = "widget-flush-\(UUID().uuidString).sqlite"
        let directory = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
            .appendingPathComponent("mtsk", isDirectory: true)
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(filename + suffix))
            }
        }
        let snapshotURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-snapshot-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }

        let container = DependencyContainer(databaseFilename: filename)
        let futureBase = Date().addingTimeInterval(3600)
        let bookID = "src::https://example.com/widget-book"

        try await container.progressRepository.save(ReadingProgressEntry(
            bookID: bookID, bookTitle: "小组件书", author: "作者",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/widget-book/c10", chapterTitle: "第10章",
            offset: 0, createdAt: futureBase, updatedAt: futureBase, isInBookshelf: true
        ))

        let publisher = ReadingWidgetPublisher()
        let foreground = MainActorFlag(true)
        publisher.isForegroundActive = { foreground.value }
        publisher.coalescingNanoseconds = 120_000_000

        // 1. 前台短时间连发多次刷新合并为单次查询写盘
        publisher.configure(container, fileURL: snapshotURL)
        publisher.refresh()
        publisher.refresh()
        let firstSnapshot = await waitForWidgetSnapshot(at: snapshotURL, expectedChapter: "第10章", timeoutSeconds: 2.0)
        XCTAssertEqual(firstSnapshot?.chapter, "第10章")
        XCTAssertEqual(publisher.publishPassCount, 1)

        // 2. 前台合并等待期间触发失活/退后台立即冲刷，不等满 5 秒休眠窗口
        try await container.progressRepository.save(ReadingProgressEntry(
            bookID: bookID, bookTitle: "小组件书", author: "作者",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/widget-book/c11", chapterTitle: "第11章",
            offset: 0, createdAt: futureBase, updatedAt: futureBase.addingTimeInterval(10), isInBookshelf: true
        ))
        publisher.coalescingNanoseconds = 5_000_000_000
        publisher.refresh()
        // 让刷新任务进入 5 秒合并休眠后再触发失活冲刷，验证 sleepTask.cancel() 真实生效
        try? await Task.sleep(nanoseconds: 30_000_000)
        publisher.flushPendingRefreshImmediately()
        let flushedSnapshot = await waitForWidgetSnapshot(at: snapshotURL, expectedChapter: "第11章", timeoutSeconds: 1.5)
        XCTAssertEqual(flushedSnapshot?.chapter, "第11章")

        // 3. 非活跃态直接调用 refresh() 跳过合并休眠立即落盘
        try await container.progressRepository.save(ReadingProgressEntry(
            bookID: bookID, bookTitle: "小组件书", author: "作者",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/widget-book/c12", chapterTitle: "第12章",
            offset: 0, createdAt: futureBase, updatedAt: futureBase.addingTimeInterval(20), isInBookshelf: true
        ))
        foreground.value = false
        publisher.refresh()
        let backgroundSnapshot = await waitForWidgetSnapshot(at: snapshotURL, expectedChapter: "第12章", timeoutSeconds: 1.5)
        XCTAssertEqual(backgroundSnapshot?.chapter, "第12章")

        await container.database.closeForAppReset()
    }

    func testSourceSwitchWithoutOverwriteClearsOrphanTargetCatalogSummary() async throws {
        let (database, cleanup) = try makeTempDatabase(prefix: "orphan-switch")
        defer { cleanup() }

        let progressRepo = SQLiteProgressRepository(database: database)
        let migrationRepo = SQLiteSourceSwitchMigrationRepository(database: database)
        let cacheRepo = SQLiteCacheRepository(database: database)

        let now = Date(timeIntervalSince1970: 1_730_000_000)
        let oldBookID = "s1::https://s1.example/book/old"
        let targetBookID = "s2::https://s2.example/book/orphan-target"

        try await progressRepo.save(ReadingProgressEntry(
            bookID: oldBookID, bookTitle: "旧源书", author: "作者",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://s1.example/c1", chapterTitle: "第一章",
            offset: 0, createdAt: now, updatedAt: now, isInBookshelf: true
        ))
        // 仅在 bookshelf_catalog_summary 写入目标孤儿摘要（无 reading_progress 与 book_extra）
        try await cacheRepo.saveBookshelfCatalogSummary(BookshelfCatalogSummary(
            bookID: targetBookID, sourceID: "s2",
            cacheChapterListURL: "https://s2.example/old-toc",
            cacheFetchedAt: now.timeIntervalSince1970,
            chapterCount: 99, latestChapterTitle: "孤儿旧章", catalogURL: "https://s2.example/old-toc"
        ))

        let migrated = ReadingProgressEntry(
            bookID: targetBookID, bookTitle: "新源书", author: "作者",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://s2.example/c1", chapterTitle: "第一章",
            offset: 0, createdAt: now, updatedAt: now.addingTimeInterval(5), isInBookshelf: true
        )
        try await migrationRepo.commitMigration(SourceSwitchMigrationPayload(
            previousBookID: oldBookID,
            targetProgress: migrated,
            targetExtra: nil,
            overwriteTarget: false,
            requireTargetNotBookshelf: true
        ))

        let targetSummary = try await cacheRepo.fetchBookshelfCatalogSummary(bookID: targetBookID)
        XCTAssertNil(targetSummary)

        await database.closeForAppReset()
    }

    func testFetchSourceByBookSourceURLUsesGenerationCacheAndInvalidatesOnWrite() async throws {
        let (database, cleanup) = try makeTempDatabase(prefix: "source-url-cache")
        defer { cleanup() }

        let repository = SQLiteSourceRepository(database: database)
        let legado = makeStoredSource(
            alias: "https://cached-url.example",
            name: "网址缓存源",
            url: "https://cached-url.example",
            sourceType: "text",
            ruleEngine: "legado",
            isLegado: true
        )
        _ = try await repository.upsert(legado)

        let beforeFirst = await repository.executionDiagnostics().rowDecodes
        let first = try await repository.fetchSource(bookSourceUrl: "https://cached-url.example")
        let afterFirst = await repository.executionDiagnostics().rowDecodes
        let second = try await repository.fetchSource(bookSourceUrl: "https://cached-url.example")
        let afterSecond = await repository.executionDiagnostics().rowDecodes
        // 与 fetchSource(alias:) 共享 decodedByRowID，不再重复解码
        let viaAlias = try await repository.fetchSource(alias: "https://cached-url.example")
        let afterAlias = await repository.executionDiagnostics().rowDecodes

        XCTAssertEqual(first?.alias, legado.alias)
        XCTAssertEqual(second?.alias, legado.alias)
        XCTAssertEqual(viaAlias?.alias, legado.alias)
        XCTAssertEqual(afterFirst - beforeFirst, 1)
        XCTAssertEqual(afterSecond, afterFirst)
        XCTAssertEqual(afterAlias, afterFirst)

        let miss1 = try await repository.fetchSource(bookSourceUrl: "https://missing-url.example")
        let miss2 = try await repository.fetchSource(bookSourceUrl: "https://missing-url.example")
        XCTAssertNil(miss1)
        XCTAssertNil(miss2)

        try await repository.setSourceEnabled(legado.alias, enabled: false)
        let afterDisable = try await repository.fetchSource(bookSourceUrl: "https://cached-url.example")
        XCTAssertEqual(afterDisable?.normalized.isEnabled, false)

        await database.closeForAppReset()
    }

    // MARK: - PR #141 Review Feedback Regressions

    @MainActor
    func testGroupMutationsSurviveInFlightPatchBookAndBulkLoad() async throws {
        let filename = "group-mutation-race-\(UUID().uuidString).sqlite"
        let directory = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
            .appendingPathComponent("mtsk", isDirectory: true)
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(filename + suffix))
            }
        }
        let container = DependencyContainer(databaseFilename: filename)

        let t0 = Date(timeIntervalSince1970: 1_730_000_000)
        let a = ReadingProgressEntry(
            bookID: "src::https://example.com/grp-a", bookTitle: "分组书A", author: "作者A",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/grp-a/c1", chapterTitle: "第一章",
            offset: 0, createdAt: t0, updatedAt: t0.addingTimeInterval(10), isInBookshelf: true
        )
        let b = ReadingProgressEntry(
            bookID: "src::https://example.com/grp-b", bookTitle: "分组书B", author: "作者B",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/grp-b/c1", chapterTitle: "第一章",
            offset: 0, createdAt: t0, updatedAt: t0, isInBookshelf: true
        )
        try await container.progressRepository.save(a)
        try await container.progressRepository.save(b)
        try await container.bookExtraRepository.setGroupID("G1", bookID: a.bookID)
        try await container.bookExtraRepository.setGroupID("G1", bookID: b.bookID)

        let repo = ControlledBookshelfProgressRepo(
            initialEntries: [a, b],
            bookExtraRepository: container.bookExtraRepository
        )
        let vm = makeBookshelfViewModel(container: container, progressRepository: repo)
        await vm.load()
        XCTAssertEqual(vm.books.first { $0.bookID == a.bookID }?.groupID, "G1")
        XCTAssertEqual(vm.books.first { $0.bookID == b.bookID }?.groupID, "G1")

        // 1. 在途 patchBook 读到旧分组 G1 + 新进度“第二章”后挂起，期间单本移组到 G2
        let aV2 = ReadingProgressEntry(
            bookID: a.bookID, bookTitle: "分组书A", author: "作者A",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/grp-a/c2", chapterTitle: "第二章",
            offset: 1, createdAt: t0, updatedAt: t0.addingTimeInterval(20), isInBookshelf: true
        )
        await repo.upsertEntry(aV2)
        await repo.armSingleFetchPause(for: a.bookID)

        let patchMoveTask = Task { await vm.patchBook(bookID: a.bookID) }
        await repo.waitUntilSingleFetchPaused()

        try await vm.move(bookID: a.bookID, toGroupID: "G2")
        XCTAssertEqual(vm.books.first { $0.bookID == a.bookID }?.groupID, "G2")

        // 放行旧快照：不得回退到 G1，且补排的收敛刷新最终同时具备 G2 与“第二章”
        await repo.releasePausedSingleFetch()
        _ = await patchMoveTask.value
        XCTAssertEqual(vm.books.first { $0.bookID == a.bookID }?.groupID, "G2")

        let convergedAfterMove = await waitUntil(timeoutSeconds: 2.0) {
            let item = vm.books.first { $0.bookID == a.bookID }
            return item?.groupID == "G2" && item?.chapterTitle == "第二章"
        }
        XCTAssertTrue(convergedAfterMove)
        let dbGroupAfterMove = try await container.bookExtraRepository.fetch(bookID: a.bookID)?.groupID
        XCTAssertEqual(dbGroupAfterMove, "G2")

        // 2. 在途 patchBook 读到 G2 + “第三章”后挂起，期间清空分组 G2
        let aV3 = ReadingProgressEntry(
            bookID: a.bookID, bookTitle: "分组书A", author: "作者A",
            coverURL: "", coverLocalPath: "",
            chapterURL: "https://example.com/grp-a/c3", chapterTitle: "第三章",
            offset: 2, createdAt: t0, updatedAt: t0.addingTimeInterval(30), isInBookshelf: true
        )
        await repo.upsertEntry(aV3)
        await repo.armSingleFetchPause(for: a.bookID)

        let patchClearTask = Task { await vm.patchBook(bookID: a.bookID) }
        await repo.waitUntilSingleFetchPaused()

        try await vm.clearGroupID("G2")
        XCTAssertNil(vm.books.first { $0.bookID == a.bookID }?.groupID)

        await repo.releasePausedSingleFetch()
        _ = await patchClearTask.value
        XCTAssertNil(vm.books.first { $0.bookID == a.bookID }?.groupID)

        let convergedAfterClear = await waitUntil(timeoutSeconds: 2.0) {
            let item = vm.books.first { $0.bookID == a.bookID }
            return item?.groupID == nil && item?.chapterTitle == "第三章"
        }
        XCTAssertTrue(convergedAfterClear)
        let dbGroupAfterClear = try await container.bookExtraRepository.fetch(bookID: a.bookID)?.groupID
        XCTAssertNil(dbGroupAfterClear)

        // 3. 在途全量 load() 读到 [A(G1), B(G1)] 后挂起，期间批量移组 A->G2 并清空 G1
        let resetMoved = await vm.move(bookIDs: [a.bookID, b.bookID], toGroupID: "G1")
        XCTAssertEqual(resetMoved, [a.bookID, b.bookID])
        await repo.armBulkLoadPause()

        let bulkLoadTask = Task { await vm.load() }
        await repo.waitUntilBulkLoadPaused()

        let movedA = await vm.move(bookIDs: [a.bookID], toGroupID: "G2")
        XCTAssertEqual(movedA, [a.bookID])
        try await vm.clearGroupID("G1")

        await repo.releasePausedBulkLoad()
        await bulkLoadTask.value

        XCTAssertEqual(vm.books.first { $0.bookID == a.bookID }?.groupID, "G2")
        XCTAssertNil(vm.books.first { $0.bookID == b.bookID }?.groupID)
        let dbGroupA = try await container.bookExtraRepository.fetch(bookID: a.bookID)?.groupID
        let dbGroupB = try await container.bookExtraRepository.fetch(bookID: b.bookID)?.groupID
        XCTAssertEqual(dbGroupA, "G2")
        XCTAssertNil(dbGroupB)

        await container.database.closeForAppReset()
    }

    @MainActor
    func testReadingHistoryDoesNotTruncateAt5000AndClearsAllRemovableFootprints() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_730_000_000)
        var entries: [ReadingProgressEntry] = []
        entries.reserveCapacity(5_001)
        // 1 条在架书籍 + 5,000 条未入架试读足迹（总计 5,001 条）
        entries.append(ReadingProgressEntry(
            bookID: "src::https://example.com/shelf-keep",
            bookTitle: "在架保留书",
            author: "作者",
            coverURL: "",
            coverLocalPath: "",
            chapterURL: "https://example.com/shelf-keep/c1",
            chapterTitle: "第一章",
            offset: 0,
            createdAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(10_000),
            isInBookshelf: true
        ))
        for idx in 1...5_000 {
            let title = idx == 5_000 ? "最早第5001条试读足迹" : "试读足迹-\(idx)"
            entries.append(ReadingProgressEntry(
                bookID: "src::https://example.com/trial/\(idx)",
                bookTitle: title,
                author: "试读作者",
                coverURL: "",
                coverLocalPath: "",
                chapterURL: "https://example.com/trial/\(idx)/c1",
                chapterTitle: "第一章",
                offset: 0,
                createdAt: baseDate,
                updatedAt: baseDate.addingTimeInterval(Double(5_000 - idx)),
                isInBookshelf: false
            ))
        }

        let repo = StubReadingHistoryRepo(initialEntries: entries)
        let vm = ReadingHistoryViewModel(progressRepository: repo)
        await vm.load()

        XCTAssertEqual(vm.items.count, 5_001)
        XCTAssertEqual(vm.removableFootprintCount, 5_000)

        // 第 5,001 条最早记录必须可被搜索命中
        vm.searchQuery = "最早第5001条试读足迹"
        XCTAssertEqual(vm.filteredItems.count, 1)
        XCTAssertEqual(vm.filteredItems.first?.title, "最早第5001条试读足迹")

        // 一键清空未入架足迹应一次性删完 5,000 条，且绝不误删在架书
        vm.searchQuery = ""
        await vm.clearRemovableFootprints()
        XCTAssertEqual(vm.items.count, 1)
        XCTAssertEqual(vm.items.first?.title, "在架保留书")
        XCTAssertEqual(vm.items.first?.isInBookshelf, true)
        let remainingTotal = try await repo.count()
        XCTAssertEqual(remainingTotal, 1)
    }

    // MARK: - Helpers

    @MainActor
    private func waitUntil(
        timeoutSeconds: TimeInterval,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    @MainActor
    private func makeBookshelfViewModel(
        container: DependencyContainer,
        progressRepository: ProgressRepositoryProtocol
    ) -> BookshelfViewModel {
        let fetchUseCase = FetchBookshelfUseCase(
            progressRepository: progressRepository,
            coverStore: container.coverStore
        )
        return BookshelfViewModel(
            fetchBookshelfUseCase: fetchUseCase,
            searchBooksUseCase: container.searchBooksUseCase,
            fetchBookDetailUseCase: container.fetchBookDetailUseCase,
            fetchChapterListUseCase: container.fetchChapterListUseCase,
            fetchChapterContentUseCase: container.fetchChapterContentUseCase,
            saveReadingProgressUseCase: container.saveReadingProgressUseCase,
            progressRepository: progressRepository,
            removeBookFromBookshelfUseCase: container.removeBookFromBookshelfUseCase,
            commitPreparedSourceSwitchUseCase: container.commitPreparedSourceSwitchUseCase,
            bookExtraRepository: container.bookExtraRepository,
            sourceRepository: container.sourceRepository
        )
    }

    @MainActor
    private func waitForWidgetSnapshot(
        at url: URL,
        expectedChapter: String,
        timeoutSeconds: TimeInterval
    ) async -> ReadingWidgetSnapshot? {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let snapshot = try? ReadingWidgetSnapshot.read(from: url),
               snapshot.chapter == expectedChapter {
                return snapshot
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return try? ReadingWidgetSnapshot.read(from: url)
    }

    private func makeTempDatabase(prefix: String) throws -> (Database, () -> Void) {
        let filename = "\(prefix)-\(UUID().uuidString).sqlite"
        let directory = try XCTUnwrap(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ).appendingPathComponent("mtsk", isDirectory: true)
        let database = Database(filename: filename)
        let cleanup = {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(filename + suffix))
            }
        }
        return (database, cleanup)
    }

    private func makeStoredSource(
        alias: String,
        name: String,
        url: String,
        sourceType: String,
        ruleEngine: String,
        loginUrl: String? = nil,
        isLegado: Bool = false
    ) -> StoredSource {
        let action = SourceAction(
            actionID: "searchBook", parserID: isLegado ? "Legado" : "DOM", host: url, httpHeaders: nil,
            validConfig: nil, responseFormatType: "json", responseDecryptType: nil, jsParser: nil,
            requestInfo: "\(url)/search", list: nil, bookName: nil, title: nil, detailUrl: nil,
            url: nil, author: nil, cover: nil, desc: nil, cat: nil, status: nil,
            lastChapterTitle: nil, updateTime: nil, chapterListUrl: nil, content: nil,
            nextPageUrl: nil, moreKeys: nil
        )
        let normalizedAction = NormalizedSourceAction(
            actionID: "searchBook", parserID: isLegado ? "Legado" : "DOM", host: url, httpHeaders: [:],
            validConfig: nil, responseFormatType: "json", responseDecryptType: nil, jsParser: nil,
            requestInfo: "\(url)/search", list: nil, bookName: nil, title: nil, detailUrl: nil,
            url: nil, author: nil, cover: nil, desc: nil, cat: nil, status: nil,
            lastChapterTitle: nil, updateTime: nil, chapterListUrl: nil, content: nil,
            nextPageUrl: nil, moreKeys: [:]
        )
        let legado: LegadoBookSource? = isLegado ? try? JSONDecoder().decode(
            LegadoBookSource.self,
            from: Data("""
            {"bookSourceName":"\(name)","bookSourceUrl":"\(url)","enabled":true,"enabledExplore":false}
            """.utf8)
        ) : nil
        let bookSource = BookSource(
            sourceName: name, sourceUrl: url, sourceGroup: nil, sourceType: sourceType,
            enable: 1, weight: "0", miniAppVersion: nil, lastModifyTime: nil, httpHeaders: nil,
            searchBook: action, bookDetail: action, chapterList: action, chapterContent: action,
            bookWorld: nil, legadoSource: legado, loginUrl: loginUrl
        )
        let normalized = NormalizedBookSource(
            alias: alias, sourceName: name, sourceUrl: url, sourceType: sourceType,
            isEnabled: true, weight: 0, miniAppVersion: nil, lastModifyTime: nil, httpHeaders: [:],
            searchBook: normalizedAction, bookDetail: normalizedAction, chapterList: normalizedAction,
            chapterContent: normalizedAction, bookWorld: [:], ruleEngine: ruleEngine, legadoSource: legado
        )
        let now = Date(timeIntervalSince1970: 1_730_000_000)
        return StoredSource(
            alias: alias, rawJSON: "", importedAt: now, updatedAt: now,
            source: bookSource, normalized: normalized
        )
    }
}

private final class DataAccessTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private final class DataAccessLockedEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [BookshelfChangeEvent] = []

    func append(_ event: BookshelfChangeEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func snapshot() -> [BookshelfChangeEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

private actor DuplicateAliasSourceRepo: SourceRepositoryProtocol {
    private let summaries: [SourceSummary]

    init(summaries: [SourceSummary]) {
        self.summaries = summaries
    }

    func upsert(_ storedSource: StoredSource) async throws -> Bool { false }
    func fetchSummaries() async throws -> [SourceSummary] { summaries }
    func fetchAll() async throws -> [StoredSource] { [] }
    func fetchEnabled() async throws -> [StoredSource] { [] }
    func fetchEnabledForExecution() async throws -> [StoredSource] { [] }
    func fetchSource(alias: String) async throws -> StoredSource? { nil }
    func resolveExecutionSource(alias: String) async throws -> StoredSource? { nil }
    func disableSource(_ alias: String) async throws {}
    func deleteSource(_ alias: String) async throws {}
}

@MainActor
private final class MainActorFlag {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

@MainActor
private final class AsyncMainSignal {
    private var completed = false
    private var continuation: CheckedContinuation<Void, Never>?

    func signal() {
        completed = true
        continuation?.resume()
        continuation = nil
    }

    func wait() async {
        guard !completed else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }
}

private actor ControlledBookshelfProgressRepo: ProgressRepositoryProtocol {
    private var entries: [String: ReadingProgressEntry] = [:]
    private let bookExtraRepository: (any BookExtraRepositoryProtocol)?
    private var failNextBulkLoad = false
    private var pausedBookID: String?
    private var isPaused = false
    private var pausedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var pauseNextBulkLoad = false
    private var isBulkLoadPaused = false
    private var bulkPausedWaiters: [CheckedContinuation<Void, Never>] = []
    private var bulkReleaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        initialEntries: [ReadingProgressEntry],
        bookExtraRepository: (any BookExtraRepositoryProtocol)? = nil
    ) {
        self.bookExtraRepository = bookExtraRepository
        for entry in initialEntries {
            entries[entry.bookID] = entry
        }
    }

    func upsertEntry(_ entry: ReadingProgressEntry) {
        entries[entry.bookID] = entry
    }

    func setFailNextBulkLoad(_ fail: Bool) {
        failNextBulkLoad = fail
    }

    func armSingleFetchPause(for bookID: String) {
        pausedBookID = bookID
        isPaused = false
    }

    func waitUntilSingleFetchPaused() async {
        if isPaused { return }
        await withCheckedContinuation { continuation in
            pausedWaiters.append(continuation)
        }
    }

    func releasePausedSingleFetch() {
        pausedBookID = nil
        isPaused = false
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func armBulkLoadPause() {
        pauseNextBulkLoad = true
        isBulkLoadPaused = false
    }

    func waitUntilBulkLoadPaused() async {
        if isBulkLoadPaused { return }
        await withCheckedContinuation { continuation in
            bulkPausedWaiters.append(continuation)
        }
    }

    func releasePausedBulkLoad() {
        pauseNextBulkLoad = false
        isBulkLoadPaused = false
        let waiters = bulkReleaseWaiters
        bulkReleaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func fetch(bookID: String) async throws -> ReadingProgressEntry? {
        entries[bookID]
    }

    func fetchAll(limit: Int) async throws -> [ReadingProgressEntry] {
        Array(entries.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.bookID < rhs.bookID
        }.prefix(limit))
    }

    func fetchBookshelfProgress(limit: Int) async throws -> [BookshelfProgressSnapshot] {
        if failNextBulkLoad {
            failNextBulkLoad = false
            throw ReaderError.storageFailure("simulated transient failure")
        }
        let sorted = try await fetchAll(limit: limit).filter(\.isInBookshelf)
        var snapshots: [BookshelfProgressSnapshot] = []
        snapshots.reserveCapacity(sorted.count)
        for entry in sorted {
            let extra = try? await bookExtraRepository?.fetch(bookID: entry.bookID)
            snapshots.append(BookshelfProgressSnapshot(entry: entry, comic: nil, extra: extra))
        }
        if pauseNextBulkLoad {
            isBulkLoadPaused = true
            let waiters = bulkPausedWaiters
            bulkPausedWaiters.removeAll()
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { continuation in
                bulkReleaseWaiters.append(continuation)
            }
        }
        return snapshots
    }

    func fetchBookshelfProgress(bookID: String) async throws -> BookshelfProgressSnapshot? {
        let captured = entries[bookID]
        let capturedExtra = captured != nil ? (try? await bookExtraRepository?.fetch(bookID: bookID)) : nil
        if pausedBookID == bookID {
            isPaused = true
            let waiters = pausedWaiters
            pausedWaiters.removeAll()
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
        guard let entry = captured, entry.isInBookshelf else { return nil }
        return BookshelfProgressSnapshot(entry: entry, comic: nil, extra: capturedExtra)
    }

    func save(_ entry: ReadingProgressEntry) async throws {
        entries[entry.bookID] = entry
    }

    func remove(bookID: String) async throws {
        entries.removeValue(forKey: bookID)
    }

    func count() async throws -> Int {
        entries.count
    }
}

private actor StubReadingHistoryRepo: ReadingHistoryRepositoryProtocol {
    private var entries: [String: ReadingProgressEntry] = [:]

    init(initialEntries: [ReadingProgressEntry]) {
        for entry in initialEntries {
            entries[entry.bookID] = entry
        }
    }

    func fetch(bookID: String) async throws -> ReadingProgressEntry? {
        entries[bookID]
    }

    func fetchAll(limit: Int) async throws -> [ReadingProgressEntry] {
        let sorted = entries.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.bookID < rhs.bookID
        }
        return limit >= sorted.count ? sorted : Array(sorted.prefix(max(0, limit)))
    }

    func fetchAllProgress(limit: Int) async throws -> [BookshelfProgressSnapshot] {
        try await fetchAll(limit: limit).map { BookshelfProgressSnapshot(entry: $0, comic: nil) }
    }

    func removeTrialFootprints(bookIDs: [String]) async throws -> Int {
        var removed = 0
        for id in Set(bookIDs) {
            if let existing = entries[id], !existing.isInBookshelf {
                entries.removeValue(forKey: id)
                removed += 1
            }
        }
        return removed
    }

    func save(_ entry: ReadingProgressEntry) async throws {
        entries[entry.bookID] = entry
    }

    func remove(bookID: String) async throws {
        entries.removeValue(forKey: bookID)
    }

    func count() async throws -> Int {
        entries.count
    }
}
