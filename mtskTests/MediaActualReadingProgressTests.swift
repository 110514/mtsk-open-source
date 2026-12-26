import AVFoundation
import Foundation
import XCTest
@testable import mtsk

@MainActor
final class MediaActualReadingProgressTests: XCTestCase {
    func testUnconfirmedVideoExitDoesNotPersistProgressOrPreemptShelfFallback() async throws {
        let suite = "media-actual-reading-video-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            LastActualReadingStore.shared.clear()
        }
        LastActualReadingStore.shared.clear()

        let repo = MediaProgressRepoSpy()
        let saveUseCase = SaveReadingProgressUseCase(progressRepository: repo, coverStore: CoverStore())
        let episode = ChapterItem(sourceID: "src-v", title: "第1集", url: "https://example.com/v/1", index: 0)
        let vm = makeVideoVM(
            bookID: "src-v::video-b",
            title: "视频B",
            episode: episode,
            saveUseCase: saveUseCase,
            isPersistedBookshelfEntry: false,
            defaults: defaults
        )

        await vm.saveProgress()
        vm.stop()
        try? await Task.sleep(nanoseconds: 100_000_000)

        let savedAfterUnconfirmed = await repo.savedEntries
        XCTAssertTrue(savedAfterUnconfirmed.isEmpty)
        XCTAssertNil(LastActualReadingStore.shared.latest)

        // 手动加入书架作为独立操作，即使未起播仍允许写入。
        try await vm.addToBookshelf()
        let savedAfterShelf = await repo.savedEntries
        XCTAssertEqual(savedAfterShelf.count, 1)
        XCTAssertTrue(savedAfterShelf[0].isInBookshelf)
    }

    func testConfirmedVideoPlaybackFlushesFinalProgressOnStopWithFrozenTimestamp() async throws {
        let suite = "media-actual-reading-video-confirmed-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            LastActualReadingStore.shared.clear()
        }
        LastActualReadingStore.shared.clear()

        let tConfirm = Date(timeIntervalSince1970: 1_700_001_000)
        let tExit = Date(timeIntervalSince1970: 1_700_001_042)
        let repo = MediaProgressRepoSpy()
        let didSave = expectation(description: "video exit save finished")
        await repo.onSaveCompleted(for: "src-v::video-confirmed") { didSave.fulfill() }

        let saveUseCase = SaveReadingProgressUseCase(progressRepository: repo, coverStore: CoverStore())
        let episode = ChapterItem(sourceID: "src-v", title: "第2集", url: "https://example.com/v/2", index: 1)
        let player = AVPlayer()
        player.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: "/dev/null")))
        let vm = makeVideoVM(
            bookID: "src-v::video-confirmed",
            title: "视频C",
            episode: episode,
            saveUseCase: saveUseCase,
            isPersistedBookshelfEntry: true,
            defaults: defaults,
            player: player
        )

        vm.confirmActualVideoReadingIfPlaying(eventTime: tConfirm)
        vm.seek(to: 42)
        vm.stop(eventTime: tExit)
        await fulfillment(of: [didSave], timeout: 2.0)

        let saved = await repo.savedEntries
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved[0].bookID, "src-v::video-confirmed")
        XCTAssertEqual(saved[0].chapterURL, episode.url)
        XCTAssertEqual(saved[0].offset, 42)
        XCTAssertEqual(saved[0].updatedAt, tExit)
        XCTAssertEqual(saved[0].locator?.updatedAt, tExit)
        // 退场保存只落盘最终位置，不再以退出时间推进 LastActualReadingStore。
        XCTAssertEqual(LastActualReadingStore.shared.latest?.bookID, "src-v::video-confirmed")
        XCTAssertEqual(LastActualReadingStore.shared.latest?.lastReadAt, tConfirm)
    }

    func testLateVideoExitFlushPreservesBookATimestampAndDoesNotPreemptBookB() async throws {
        let suite = "media-actual-reading-video-interleaved-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            LastActualReadingStore.shared.clear()
        }
        LastActualReadingStore.shared.clear()

        let bookA = "src-v::video-a"
        let bookB = "src-v::video-b"
        let t1 = Date(timeIntervalSince1970: 1_700_002_100)
        let t2 = Date(timeIntervalSince1970: 1_700_002_200)
        let repo = MediaProgressRepoSpy()
        let parkedA = expectation(description: "video A exit save parked")
        let finishedA = expectation(description: "video A exit save finished")
        await repo.armPark(for: bookA, onParked: { parkedA.fulfill() })
        await repo.onSaveCompleted(for: bookA) { finishedA.fulfill() }

        let saveUseCase = SaveReadingProgressUseCase(progressRepository: repo, coverStore: CoverStore())
        let episodeA = ChapterItem(sourceID: "src-v", title: "甲第1集", url: "https://example.com/va/1", index: 0)
        let playerA = AVPlayer()
        playerA.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: "/dev/null")))
        let videoA = makeVideoVM(
            bookID: bookA,
            title: "视频A",
            episode: episodeA,
            saveUseCase: saveUseCase,
            isPersistedBookshelfEntry: true,
            defaults: defaults,
            player: playerA
        )

        videoA.confirmActualVideoReadingIfPlaying(eventTime: t1)
        videoA.seek(to: 42)
        videoA.stop(eventTime: t1)
        await fulfillment(of: [parkedA], timeout: 2.0)

        let episodeB = ChapterItem(sourceID: "src-v", title: "乙第1集", url: "https://example.com/vb/1", index: 0)
        let playerB = AVPlayer()
        playerB.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: "/dev/null")))
        let videoB = makeVideoVM(
            bookID: bookB,
            title: "视频B",
            episode: episodeB,
            saveUseCase: saveUseCase,
            isPersistedBookshelfEntry: true,
            defaults: defaults,
            player: playerB
        )
        videoB.confirmActualVideoReadingIfPlaying(eventTime: t2)
        let locatorB = ReaderLocator.legacy(
            bookID: bookB,
            sourceID: episodeB.sourceID,
            chapterID: episodeB.id,
            chapterURL: episodeB.url,
            chapterTitle: episodeB.title,
            chapterIndex: episodeB.index,
            offset: 10,
            updatedAt: t2
        )
        await videoB.saveProgress(exitLocator: locatorB)
        XCTAssertEqual(LastActualReadingStore.shared.latest?.bookID, bookB)
        XCTAssertEqual(LastActualReadingStore.shared.latest?.lastReadAt, t2)

        await repo.resumeParked(for: bookA)
        await fulfillment(of: [finishedA], timeout: 2.0)

        XCTAssertEqual(LastActualReadingStore.shared.latest?.bookID, bookB)
        XCTAssertEqual(LastActualReadingStore.shared.latest?.lastReadAt, t2)

        let entryA = await repo.fetch(bookID: bookA)
        let entryB = await repo.fetch(bookID: bookB)
        XCTAssertEqual(entryA?.chapterURL, episodeA.url)
        XCTAssertEqual(entryA?.offset, 42)
        XCTAssertEqual(entryA?.updatedAt, t1)
        XCTAssertEqual(entryA?.locator?.updatedAt, t1)
        XCTAssertEqual(entryB?.updatedAt, t2)

        let fallbackChosen = ShelfResumeSelector.selectLatest(
            online: [
                ShelfResumeCandidate(id: .online(bookA), bookID: bookA, date: entryA?.updatedAt ?? .distantPast, hasPosition: true),
                ShelfResumeCandidate(id: .online(bookB), bookID: bookB, date: entryB?.updatedAt ?? .distantPast, hasPosition: true)
            ],
            local: [],
            lastReading: nil
        )
        XCTAssertEqual(fallbackChosen, .online(bookB))
    }

    func testAudioProgressWriteRequiresConfirmedSessionWhileAddToBookshelfStaysIndependent() async throws {
        let suite = "media-actual-reading-audio-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            LastActualReadingStore.shared.clear()
        }
        LastActualReadingStore.shared.clear()

        let tConfirm = Date(timeIntervalSince1970: 1_700_003_000)
        let tExit = Date(timeIntervalSince1970: 1_700_003_030)
        let repo = MediaProgressRepoSpy()
        let saveUseCase = SaveReadingProgressUseCase(progressRepository: repo, coverStore: CoverStore())
        let chapter = ChapterItem(sourceID: "src-a", title: "第1回", url: "https://example.com/a/1", index: 0)
        let vm = makeAudioVM(
            bookID: "src-a::audio-1",
            title: "有声A",
            chapter: chapter,
            saveUseCase: saveUseCase,
            isPersistedBookshelfEntry: false,
            defaults: defaults
        )

        await vm.saveProgress(notifyBookshelf: true, readingUpdateSource: .actualReading)
        var saved = await repo.savedEntries
        XCTAssertTrue(saved.isEmpty)
        XCTAssertNil(LastActualReadingStore.shared.latest)

        try await vm.addToBookshelf()
        saved = await repo.savedEntries
        XCTAssertEqual(saved.count, 1)
        XCTAssertTrue(saved[0].isInBookshelf)

        vm.confirmActualAudioReadingIfPlaying(eventTime: tConfirm)
        let exitLocator = try XCTUnwrap(vm.captureExitProgressLocator(at: tExit))
        vm.leave()
        await vm.saveProgress(notifyBookshelf: true, exitLocator: exitLocator)

        saved = await repo.savedEntries
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(saved[1].chapterURL, chapter.url)
        XCTAssertEqual(saved[1].updatedAt, tExit)
        XCTAssertEqual(saved[1].locator?.updatedAt, tExit)
        // 退场保存不重新写入 LastActualReadingStore。
        XCTAssertEqual(LastActualReadingStore.shared.latest?.bookID, "src-a::audio-1")
        XCTAssertEqual(LastActualReadingStore.shared.latest?.lastReadAt, tConfirm)
    }

    func testLateAudioExitFlushPreservesBookATimestampAndDoesNotPreemptBookB() async throws {
        let suite = "media-actual-reading-audio-interleaved-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            LastActualReadingStore.shared.clear()
        }
        LastActualReadingStore.shared.clear()

        let bookA = "src-a::audio-a"
        let bookB = "src-a::audio-b"
        let t1 = Date(timeIntervalSince1970: 1_700_004_100)
        let t2 = Date(timeIntervalSince1970: 1_700_004_200)
        let repo = MediaProgressRepoSpy()
        let parkedA = expectation(description: "audio A exit save parked")
        let finishedA = expectation(description: "audio A exit save finished")
        await repo.armPark(for: bookA, onParked: { parkedA.fulfill() })
        await repo.onSaveCompleted(for: bookA) { finishedA.fulfill() }

        let saveUseCase = SaveReadingProgressUseCase(progressRepository: repo, coverStore: CoverStore())
        let chapterA = ChapterItem(sourceID: "src-a", title: "甲第1回", url: "https://example.com/aa/1", index: 0)
        let audioA = makeAudioVM(
            bookID: bookA,
            title: "有声A",
            chapter: chapterA,
            saveUseCase: saveUseCase,
            isPersistedBookshelfEntry: true,
            defaults: defaults
        )
        let chapterB = ChapterItem(sourceID: "src-a", title: "乙第1回", url: "https://example.com/ab/1", index: 0)
        let audioB = makeAudioVM(
            bookID: bookB,
            title: "有声B",
            chapter: chapterB,
            saveUseCase: saveUseCase,
            isPersistedBookshelfEntry: true,
            defaults: defaults
        )

        audioA.confirmActualAudioReadingIfPlaying(eventTime: t1)
        let exitA = try XCTUnwrap(audioA.captureExitProgressLocator(at: t1))
        audioA.leave()
        let lateSaveTask = Task {
            await audioA.saveProgress(notifyBookshelf: true, exitLocator: exitA)
        }
        await fulfillment(of: [parkedA], timeout: 2.0)

        audioB.confirmActualAudioReadingIfPlaying(eventTime: t2)
        let locatorB = ReaderLocator.legacy(
            bookID: bookB,
            sourceID: chapterB.sourceID,
            chapterID: chapterB.id,
            chapterURL: chapterB.url,
            chapterTitle: chapterB.title,
            chapterIndex: chapterB.index,
            offset: 15,
            updatedAt: t2
        )
        await audioB.saveProgress(notifyBookshelf: true, exitLocator: locatorB)
        XCTAssertEqual(LastActualReadingStore.shared.latest?.bookID, bookB)
        XCTAssertEqual(LastActualReadingStore.shared.latest?.lastReadAt, t2)

        await repo.resumeParked(for: bookA)
        await fulfillment(of: [finishedA], timeout: 2.0)
        await lateSaveTask.value

        XCTAssertEqual(LastActualReadingStore.shared.latest?.bookID, bookB)
        XCTAssertEqual(LastActualReadingStore.shared.latest?.lastReadAt, t2)

        let entryA = await repo.fetch(bookID: bookA)
        let entryB = await repo.fetch(bookID: bookB)
        XCTAssertEqual(entryA?.chapterURL, chapterA.url)
        XCTAssertEqual(entryA?.updatedAt, t1)
        XCTAssertEqual(entryA?.locator?.updatedAt, t1)
        XCTAssertEqual(entryB?.updatedAt, t2)

        let fallbackChosen = ShelfResumeSelector.selectLatest(
            online: [
                ShelfResumeCandidate(id: .online(bookA), bookID: bookA, date: entryA?.updatedAt ?? .distantPast, hasPosition: true),
                ShelfResumeCandidate(id: .online(bookB), bookID: bookB, date: entryB?.updatedAt ?? .distantPast, hasPosition: true)
            ],
            local: [],
            lastReading: nil
        )
        XCTAssertEqual(fallbackChosen, .online(bookB))
    }

    private func makeVideoVM(
        bookID: String,
        title: String,
        episode: ChapterItem,
        saveUseCase: SaveReadingProgressUseCase,
        isPersistedBookshelfEntry: Bool,
        defaults: UserDefaults,
        player: AVPlayer = AVPlayer()
    ) -> VideoPlayerViewModel {
        VideoPlayerViewModel(
            bookID: bookID,
            bookTitle: title,
            chapter: episode,
            chapters: [episode],
            saveReadingProgressUseCase: saveUseCase,
            isPersistedBookshelfEntry: isPersistedBookshelfEntry,
            defaults: defaults,
            player: player,
            playbackOwnership: PlaybackOwnership(notificationCenter: NotificationCenter())
        ) { _, _, _, _ in
            throw ReaderError.networkFailure("offline")
        }
    }

    private func makeAudioVM(
        bookID: String,
        title: String,
        chapter: ChapterItem,
        saveUseCase: SaveReadingProgressUseCase,
        isPersistedBookshelfEntry: Bool,
        defaults: UserDefaults
    ) -> AudioBookPlayerViewModel {
        let fetchContent = FetchChapterContentUseCase(
            environment: .current,
            sourceRepository: MediaSourceRepoSpy(),
            cacheRepository: MediaCacheRepoSpy(),
            runner: MediaActionRunnerStub(),
            contentCleaner: ContentCleaner()
        )
        return AudioBookPlayerViewModel(
            bookID: bookID,
            bookTitle: title,
            chapter: chapter,
            chapters: [chapter],
            fetchChapterContentUseCase: fetchContent,
            saveReadingProgressUseCase: saveUseCase,
            progressRepository: nil,
            isPersistedBookshelfEntry: isPersistedBookshelfEntry,
            defaults: defaults,
            playbackOwnership: PlaybackOwnership(notificationCenter: NotificationCenter())
        )
    }
}

private actor MediaProgressRepoSpy: ProgressRepositoryProtocol {
    private(set) var savedEntries: [ReadingProgressEntry] = []
    private var parkHandlers: [String: @Sendable () -> Void] = [:]
    private var parkedContinuations: [String: CheckedContinuation<Void, Never>] = [:]
    private var completionHandlers: [String: @Sendable () -> Void] = [:]

    func armPark(for bookID: String, onParked: @escaping @Sendable () -> Void) {
        parkHandlers[bookID] = onParked
    }

    func onSaveCompleted(for bookID: String, handler: @escaping @Sendable () -> Void) {
        completionHandlers[bookID] = handler
    }

    func resumeParked(for bookID: String) {
        parkedContinuations.removeValue(forKey: bookID)?.resume()
    }

    func fetch(bookID: String) async throws -> ReadingProgressEntry? {
        savedEntries.last { $0.bookID == bookID }
    }

    func fetchAll(limit: Int) async throws -> [ReadingProgressEntry] {
        Array(savedEntries.prefix(limit))
    }

    func save(_ entry: ReadingProgressEntry) async throws {
        if let onParked = parkHandlers.removeValue(forKey: entry.bookID) {
            await withCheckedContinuation { continuation in
                parkedContinuations[entry.bookID] = continuation
                onParked()
            }
        }
        savedEntries.append(entry)
        completionHandlers.removeValue(forKey: entry.bookID)?()
    }

    func remove(bookID: String) async throws {
        savedEntries.removeAll { $0.bookID == bookID }
    }

    func count() async throws -> Int {
        savedEntries.count
    }
}

private actor MediaSourceRepoSpy: SourceRepositoryProtocol {
    func upsert(_ storedSource: StoredSource) async throws -> Bool { true }
    func fetchAll() async throws -> [StoredSource] { [] }
    func fetchEnabled() async throws -> [StoredSource] { [] }
    func fetchEnabledForExecution() async throws -> [StoredSource] { [] }
    func fetchSource(alias: String) async throws -> StoredSource? { nil }
    func resolveExecutionSource(alias: String) async throws -> StoredSource? { nil }
    func disableSource(_ alias: String) async throws {}
    func deleteSource(_ alias: String) async throws {}
}

private actor MediaCacheRepoSpy: CacheRepositoryProtocol {
    func fetch(sourceID: String, chapterURL: String) async throws -> ChapterCacheEntry? { nil }
    func cachedChapterIDs(sourceID: String, chapterIDs: [String]) async throws -> Set<String> { [] }
    func save(_ entry: ChapterCacheEntry) async throws {}
    func remove(sourceID: String, chapterURL: String) async throws {}
    func fetchChapterList(sourceID: String, chapterListURL: String) async throws -> ChapterListCacheEntry? { nil }
    func saveChapterList(_ entry: ChapterListCacheEntry) async throws {}
    func saveChapterList(_ entry: ChapterListCacheEntry, expectingRawJSON: String?) async throws {}
}

private struct MediaActionRunnerStub: SourceActionRunning {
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
        throw ReaderError.storageFailure("unused")
    }
    func runChapterContent(source: NormalizedBookSource, inputURL: String, maxPageCount: Int, nextChapterURL: String?, chapterTitle: String?, book: [String: String]) async throws -> (ChapterContentModel, SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }
    func runChapterReviews(source: NormalizedBookSource, chapterURL: String, title: String?, nextChapterURL: String?) async throws -> ([LegadoChapterReviewItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }
}
