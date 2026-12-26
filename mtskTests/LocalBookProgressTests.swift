import Foundation
import Testing
@testable import mtsk

/// 书架与阅读器页脚必须显示同一个「全书进度」。
///
/// 旧实现里书架直接拿章内 `progression` 当全书百分比（0% 问题的来源），
/// 页脚则用 `(chapter + progression) / chapterCount`；两者对同一本书给出不同数字。
@Suite("Local book whole-book progress")
struct LocalBookProgressTests {
    private func book(chapters count: Int, chapterIndex: Int, progression: Double,
                      format: LocalBook.Format = .txt) -> LocalBook {
        let chapters = (0..<count).map {
            LocalBook.Chapter(path: "chapters/\($0).html", title: "第 \($0 + 1) 章")
        }
        var book = LocalBook(id: String(repeating: "a", count: 64), title: "书", author: "", format: format,
                             chapters: chapters, navigation: [], coverPath: nil, importedAt: Date())
        book.chapterIndex = chapterIndex
        book.progression = progression
        return book
    }

    /// 报告的现象：导入 TXT 后页脚有进度，外侧书架恒为 0%。
    @Test func shelfNoLongerReportsZeroForALaterChapter() {
        let reading = book(chapters: 200, chapterIndex: 100, progression: 0.5)
        // 旧书架算法：只取章内比例 → 0.5 → 50%，而它其实读到了全书一半之后。
        #expect(reading.storedWholeBookProgress > 0.49)
        #expect(reading.storedWholeBookProgress < 0.51)
        #expect(Int((reading.storedWholeBookProgress * 100).rounded()) == 50)
    }

    /// 停在第一章首页时确实是 0%，但翻到第一章中段就该有数字（旧实现里只要在第一页就很正常）。
    @Test func firstChapterFirstPageIsZeroAndLaterPagesAreNot() {
        #expect(book(chapters: 100, chapterIndex: 0, progression: 0).storedWholeBookProgress == 0)
        #expect(book(chapters: 100, chapterIndex: 0, progression: 0.5).storedWholeBookProgress == 0.005)
    }

    /// 短章书的旧表现：整本切成大量短章，章内比例永远很小，书架看起来像卡在 0%。
    @Test func manyShortChaptersAdvanceAcrossTheBook() {
        let start = book(chapters: 1_000, chapterIndex: 300, progression: 0.2)
        let later = book(chapters: 1_000, chapterIndex: 800, progression: 0.2)
        #expect(start.storedWholeBookProgress < later.storedWholeBookProgress)
        #expect(Int((start.storedWholeBookProgress * 100).rounded()) == 30)
    }

    /// 书架（已存状态）与页脚（实时状态）用同一份算法，同一位置必然同值。
    @Test func shelfAndFooterAgreeAtTheSamePosition() {
        let stored = book(chapters: 50, chapterIndex: 12, progression: 0.75)
        // 阅读器实时状态：章 12，章内 0.75，共 50 章。
        let live = stored.wholeBookProgress(chapterCount: 50, chapterProgression: 0.75, chapter: 12)
        #expect(stored.storedWholeBookProgress == live)
    }

    /// 读完全书显示 100%，不会溢出或倒退。
    @Test func endsAtOneHundredPercent() {
        let finished = book(chapters: 40, chapterIndex: 39, progression: 1)
        #expect(finished.storedWholeBookProgress == 1)
    }

    /// 脏数据不应让书架显示 NaN / 越界百分比。
    @Test func clampsOutOfRangeAndNonFiniteInput() {
        var dirty = book(chapters: 10, chapterIndex: 3, progression: 7)
        dirty.progression = .nan
        #expect(dirty.storedWholeBookProgress == 0.3)
        dirty.progression = 7
        #expect(dirty.storedWholeBookProgress == 0.4)
        dirty.chapterIndex = -5
        #expect(dirty.storedWholeBookProgress >= 0)
        dirty.chapterIndex = 999
        #expect(dirty.storedWholeBookProgress <= 1)
    }

    /// 目录为空（或章数未知）时退化为章内进度，而不是除零。
    @Test func fallsBackToChapterProgressionWithoutACatalog() {
        let single = book(chapters: 1, chapterIndex: 0, progression: 0.42)
        #expect(abs(single.storedWholeBookProgress - 0.42) < 0.0001)
        let empty = book(chapters: 0, chapterIndex: 0, progression: 0.25)
        #expect(abs(empty.storedWholeBookProgress - 0.25) < 0.0001)
    }

    /// PDF 没有章内比例，按页码折算，且不影响分页类书籍的既有语义。
    @Test func pdfUsesPageNumbers() {
        let pdf = book(chapters: 10, chapterIndex: 5, progression: 0, format: .pdf)
        #expect(abs(pdf.storedWholeBookProgress - (5.0 / 9.0)) < 0.0001)
        let singlePage = book(chapters: 1, chapterIndex: 0, progression: 0, format: .pdf)
        #expect(singlePage.storedWholeBookProgress == 0)
    }

    /// 无全局实际阅读记录时，B 未确认阅读就关闭（.inactiveSessionFlush）不得刷新 lastReadAt 或抢占 A 的续读。
    @MainActor
    @Test func unconfirmedInactiveFlushDoesNotAdvanceLastReadAtOrPreemptResume() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-progress-inactive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            LastActualReadingStore.shared.clear()
        }
        LastActualReadingStore.shared.clear()

        let fileA = root.appendingPathComponent("book-a.txt")
        let fileB = root.appendingPathComponent("book-b.txt")
        try Data("第1章\n甲书第一章正文内容。\n第2章\n甲书第二章正文内容。\n第3章\n甲书第三章正文内容。".utf8).write(to: fileA)
        try Data("第1章\n乙书第一章正文内容。\n第2章\n乙书第二章正文内容。".utf8).write(to: fileB)

        let library = LocalBookLibrary(rootURL: root.appendingPathComponent("Library", isDirectory: true))
        await library.load()
        try await library.importFile(fileA)
        try await library.importFile(fileB)
        let bookA = try #require(library.books.first { $0.title == "book-a" })
        let bookB = try #require(library.books.first { $0.title == "book-b" })

        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let savedA = await library.saveProgress(
            id: bookA.id,
            chapter: 2,
            progression: 0.4,
            resourcePath: nil,
            textOffset: 80,
            refreshShelf: true,
            eventTime: t1,
            readingUpdateSource: .actualReading
        )
        #expect(savedA)
        LastActualReadingStore.shared.clear()

        let savedB = await library.saveProgress(
            id: bookB.id,
            chapter: 1,
            progression: 0.5,
            resourcePath: nil,
            textOffset: 120,
            refreshShelf: true,
            eventTime: t2,
            readingUpdateSource: .inactiveSessionFlush
        )
        #expect(!savedB)

        let reloaded = LocalBookLibrary(rootURL: root.appendingPathComponent("Library", isDirectory: true))
        await reloaded.load()
        let persistedB = try #require(reloaded.books.first { $0.id == bookB.id })
        #expect(persistedB.lastReadAt == nil)
        #expect(persistedB.chapterIndex == 0)
        #expect(persistedB.textOffset == nil)

        let candidates = reloaded.books.map {
            ShelfResumeCandidate(
                id: .local($0.id),
                bookID: $0.id,
                date: $0.lastReadAt ?? $0.importedAt,
                hasPosition: $0.lastReadAt != nil
            )
        }
        let chosen = ShelfResumeSelector.selectLatest(online: [], local: candidates, lastReading: nil)
        #expect(chosen == .local(bookA.id))
    }

    /// 同书 t2 新位置已落盘后，迟到 t1 不得覆盖位置与时间；正常更晚的 t3 主动回退章节必须成功保存。
    @MainActor
    @Test func staleEventTimeIsRejectedAtomicallyWhileNewerBackwardJumpPersists() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-progress-stale-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            LastActualReadingStore.shared.clear()
        }
        LastActualReadingStore.shared.clear()

        let fileA = root.appendingPathComponent("book-a.txt")
        let chaptersText = (1...6).map { "第\($0)章\n第\($0)章正文内容足够长以供定位。" }.joined(separator: "\n")
        try Data(chaptersText.utf8).write(to: fileA)

        let libURL = root.appendingPathComponent("Library", isDirectory: true)
        let library = LocalBookLibrary(rootURL: libURL)
        await library.load()
        try await library.importFile(fileA)
        let bookA = try #require(library.books.first { $0.title == "book-a" })

        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let t3 = Date(timeIntervalSince1970: 1_700_000_300)

        let savedT2 = await library.saveProgress(
            id: bookA.id,
            chapter: 5,
            progression: 0.8,
            resourcePath: nil,
            textOffset: 500,
            refreshShelf: true,
            eventTime: t2,
            readingUpdateSource: .actualReading
        )
        #expect(savedT2)

        let savedStaleT1 = await library.saveProgress(
            id: bookA.id,
            chapter: 2,
            progression: 0.2,
            resourcePath: nil,
            textOffset: 100,
            refreshShelf: true,
            eventTime: t1,
            readingUpdateSource: .actualReading
        )
        #expect(!savedStaleT1)

        let afterStale = LocalBookLibrary(rootURL: libURL)
        await afterStale.load()
        let persistedAfterStale = try #require(afterStale.books.first { $0.id == bookA.id })
        #expect(persistedAfterStale.chapterIndex == 5)
        #expect(persistedAfterStale.textOffset == 500)
        #expect(persistedAfterStale.lastReadAt == t2)

        let savedBackT3 = await library.saveProgress(
            id: bookA.id,
            chapter: 1,
            progression: 0.1,
            resourcePath: nil,
            textOffset: 40,
            refreshShelf: true,
            eventTime: t3,
            readingUpdateSource: .actualReading
        )
        #expect(savedBackT3)

        let afterBack = LocalBookLibrary(rootURL: libURL)
        await afterBack.load()
        let persistedAfterBack = try #require(afterBack.books.first { $0.id == bookA.id })
        #expect(persistedAfterBack.chapterIndex == 1)
        #expect(persistedAfterBack.textOffset == 40)
        #expect(persistedAfterBack.lastReadAt == t3)
    }

    /// 听书同步 UseCase 必须透传 worker 的真实持久化结果：迟到事件被拒绝时返回 false 且不改进度，新事件返回 true。
    @MainActor
    @Test func syncLocalReadingProgressFromReadAloudPropagatesRejectionAndSuccess() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-progress-sync-ra-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            LastActualReadingStore.shared.clear()
        }
        LastActualReadingStore.shared.clear()

        let fileA = root.appendingPathComponent("book-a.txt")
        let chaptersText = (1...5).map { "第\($0)章\n第\($0)章正文内容足够长以供听书同步。" }.joined(separator: "\n")
        try Data(chaptersText.utf8).write(to: fileA)

        let libURL = root.appendingPathComponent("Library", isDirectory: true)
        let library = LocalBookLibrary(rootURL: libURL)
        await library.load()
        try await library.importFile(fileA)
        let bookA = try #require(library.books.first { $0.title == "book-a" })

        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let t3 = Date(timeIntervalSince1970: 1_700_000_300)

        let savedT2 = await library.saveProgress(
            id: bookA.id,
            chapter: 3,
            progression: 0.6,
            resourcePath: nil,
            textOffset: 300,
            refreshShelf: true,
            eventTime: t2,
            readingUpdateSource: .actualReading
        )
        #expect(savedT2)

        // refreshShelf: false 让 worker 已落盘至 t3，而 library.books 快照仍停留在 t2，
        // 从而真正验证 worker 级原子拒绝仍能通过 UseCase 返回 false。
        let savedByOther = await library.saveProgress(
            id: bookA.id,
            chapter: 4,
            progression: 0.9,
            resourcePath: nil,
            textOffset: 450,
            refreshShelf: false,
            eventTime: t3,
            readingUpdateSource: .actualReading
        )
        #expect(savedByOther)

        let useCase = SyncLocalReadingProgressFromReadAloudUseCase(library: library)
        let staleListening = ReadAloudProgressEntry(
            bookID: LocalBookReadAloudSource.bookID(for: bookA),
            chapterIndex: 1,
            textOffset: 20,
            chapterLength: 100,
            updatedAt: t1
        )
        let staleResult = await useCase.execute(staleListening)
        #expect(!staleResult)

        let newerBetween = ReadAloudProgressEntry(
            bookID: LocalBookReadAloudSource.bookID(for: bookA),
            chapterIndex: 2,
            textOffset: 50,
            chapterLength: 100,
            updatedAt: t2.addingTimeInterval(50)
        )
        let rejectedByWorker = await useCase.execute(newerBetween)
        #expect(!rejectedByWorker)

        let latestListening = ReadAloudProgressEntry(
            bookID: LocalBookReadAloudSource.bookID(for: bookA),
            chapterIndex: 2,
            textOffset: 80,
            chapterLength: 100,
            updatedAt: t3.addingTimeInterval(10)
        )
        let accepted = await useCase.execute(latestListening)
        #expect(accepted)

        let reloaded = LocalBookLibrary(rootURL: libURL)
        await reloaded.load()
        let persisted = try #require(reloaded.books.first { $0.id == bookA.id })
        #expect(persisted.chapterIndex == 2)
        #expect(persisted.textOffset == 80)
        #expect(persisted.lastReadAt == t3.addingTimeInterval(10))
    }

    /// 显式指定 initialChapter 打开本地书时，在目标页真正确认前禁止保存覆盖原书进度；确认后允许写入新位置。
    @MainActor
    @Test func explicitInitialChapterGuardsOriginalProgressUntilConfirmed() async throws {
        #expect(LocalCatalogJumpDecision.awaitsInitialTargetConfirmation(hasInitialChapter: true, isEPUB: false, hasInitialChapterPath: false))
        #expect(LocalCatalogJumpDecision.awaitsInitialTargetConfirmation(hasInitialChapter: false, isEPUB: true, hasInitialChapterPath: true))
        #expect(!LocalCatalogJumpDecision.awaitsInitialTargetConfirmation(hasInitialChapter: false, isEPUB: false, hasInitialChapterPath: false))
        #expect(!LocalCatalogJumpDecision.canPersistProgress(awaitsInitialTargetConfirmation: true, catalogWasRebuilt: false, hasActiveCatalogJump: false, hasBlockingError: false))
        #expect(!LocalCatalogJumpDecision.canPersistProgress(awaitsInitialTargetConfirmation: false, catalogWasRebuilt: false, hasActiveCatalogJump: true, hasBlockingError: false))
        #expect(!LocalCatalogJumpDecision.canPersistProgress(awaitsInitialTargetConfirmation: false, catalogWasRebuilt: false, hasActiveCatalogJump: false, hasBlockingError: true))
        #expect(LocalCatalogJumpDecision.canPersistProgress(awaitsInitialTargetConfirmation: false, catalogWasRebuilt: false, hasActiveCatalogJump: false, hasBlockingError: false))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-progress-initial-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            LastActualReadingStore.shared.clear()
        }
        LastActualReadingStore.shared.clear()

        let fileA = root.appendingPathComponent("book-a.txt")
        let chaptersText = (1...6).map { "第\($0)章\n第\($0)章正文内容足够长以供定位。" }.joined(separator: "\n")
        try Data(chaptersText.utf8).write(to: fileA)

        let libURL = root.appendingPathComponent("Library", isDirectory: true)
        let library = LocalBookLibrary(rootURL: libURL)
        await library.load()
        try await library.importFile(fileA)
        let bookA = try #require(library.books.first { $0.title == "book-a" })

        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let savedOriginal = await library.saveProgress(
            id: bookA.id,
            chapter: 1,
            progression: 0.3,
            resourcePath: nil,
            textOffset: 120,
            refreshShelf: true,
            eventTime: t1,
            readingUpdateSource: .actualReading
        )
        #expect(savedOriginal)

        let awaitsBeforeConfirm = LocalCatalogJumpDecision.awaitsInitialTargetConfirmation(
            hasInitialChapter: true,
            isEPUB: false,
            hasInitialChapterPath: false
        )
        if LocalCatalogJumpDecision.canPersistProgress(
            awaitsInitialTargetConfirmation: awaitsBeforeConfirm,
            catalogWasRebuilt: false,
            hasActiveCatalogJump: false,
            hasBlockingError: false
        ) {
            await library.saveProgress(
                id: bookA.id,
                chapter: 4,
                progression: 0.0,
                resourcePath: nil,
                textOffset: 0,
                refreshShelf: true,
                eventTime: t1.addingTimeInterval(10),
                readingUpdateSource: .actualReading
            )
        }

        let beforeConfirm = LocalBookLibrary(rootURL: libURL)
        await beforeConfirm.load()
        let preserved = try #require(beforeConfirm.books.first { $0.id == bookA.id })
        #expect(preserved.chapterIndex == 1)
        #expect(preserved.textOffset == 120)

        if LocalCatalogJumpDecision.canPersistProgress(
            awaitsInitialTargetConfirmation: false,
            catalogWasRebuilt: false,
            hasActiveCatalogJump: false,
            hasBlockingError: false
        ) {
            let savedConfirmed = await library.saveProgress(
                id: bookA.id,
                chapter: 4,
                progression: 0.25,
                resourcePath: nil,
                textOffset: 48,
                refreshShelf: true,
                eventTime: t1.addingTimeInterval(20),
                readingUpdateSource: .actualReading
            )
            #expect(savedConfirmed)
        }

        let afterConfirm = LocalBookLibrary(rootURL: libURL)
        await afterConfirm.load()
        let updated = try #require(afterConfirm.books.first { $0.id == bookA.id })
        #expect(updated.chapterIndex == 4)
        #expect(updated.textOffset == 48)
    }
}
