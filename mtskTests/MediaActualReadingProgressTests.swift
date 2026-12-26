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
        let vm = VideoPlayerViewModel(
            bookID: "src-v::video-b",
            bookTitle: "视频B",
            chapter: episode,
            chapters: [episode],
            saveReadingProgressUseCase: saveUseCase,
            isPersistedBookshelfEntry: false,
            defaults: defaults,
            playbackOwnership: PlaybackOwnership(notificationCenter: NotificationCenter())
        ) { _, _, _, _ in
            throw ReaderError.networkFailure("offline")
        }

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

    func testConfirmedVideoPlaybackFlushesFinalProgressOnStop() async throws {
        let suite = "media-actual-reading-video-confirmed-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            LastActualReadingStore.shared.clear()
        }
        LastActualReadingStore.shared.clear()

        let repo = MediaProgressRepoSpy()
        let saveUseCase = SaveReadingProgressUseCase(progressRepository: repo, coverStore: CoverStore())
        let episode = ChapterItem(sourceID: "src-v", title: "第2集", url: "https://example.com/v/2", index: 1)
        let player = AVPlayer()
        player.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: "/dev/null")))
        let vm = VideoPlayerViewModel(
            bookID: "src-v::video-confirmed",
            bookTitle: "视频C",
            chapter: episode,
            chapters: [episode],
            saveReadingProgressUseCase: saveUseCase,
            isPersistedBookshelfEntry: true,
            defaults: defaults,
            player: player,
            playbackOwnership: PlaybackOwnership(notificationCenter: NotificationCenter())
        ) { _, _, _, _ in
            throw ReaderError.storageFailure("unused")
        }

        vm.confirmActualVideoReadingIfPlaying()
        vm.stop()
        try? await Task.sleep(nanoseconds: 150_000_000)

        let saved = await repo.savedEntries
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved[0].bookID, "src-v::video-confirmed")
        XCTAssertEqual(saved[0].chapterURL, episode.url)
        XCTAssertEqual(LastActualReadingStore.shared.latest?.bookID, "src-v::video-confirmed")
    }

    func testAudioProgressWriteRequiresConfirmedSessionWhileAddToBookshelfStaysIndependent() async throws {
        let suite = "media-actual-reading-audio-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            LastActualReadingStore.shared.clear()
        }
        LastActualReadingStore.shared.clear()

        let repo = MediaProgressRepoSpy()
        let saveUseCase = SaveReadingProgressUseCase(progressRepository: repo, coverStore: CoverStore())
        let sourceRepo = MediaSourceRepoSpy()
        let cacheRepo = MediaCacheRepoSpy()
        let fetchContent = FetchChapterContentUseCase(
            environment: .current,
            sourceRepository: sourceRepo,
            cacheRepository: cacheRepo,
            runner: MediaActionRunnerStub(),
            contentCleaner: ContentCleaner()
        )
        let chapter = ChapterItem(sourceID: "src-a", title: "第1回", url: "https://example.com/a/1", index: 0)
        let vm = AudioBookPlayerViewModel(
            bookID: "src-a::audio-1",
            bookTitle: "有声A",
            chapter: chapter,
            chapters: [chapter],
            fetchChapterContentUseCase: fetchContent,
            saveReadingProgressUseCase: saveUseCase,
            progressRepository: nil,
            isPersistedBookshelfEntry: false,
            defaults: defaults,
            playbackOwnership: PlaybackOwnership(notificationCenter: NotificationCenter())
        )

        await vm.saveProgress(notifyBookshelf: true, readingUpdateSource: .actualReading)
        var saved = await repo.savedEntries
        XCTAssertTrue(saved.isEmpty)
        XCTAssertNil(LastActualReadingStore.shared.latest)

        try await vm.addToBookshelf()
        saved = await repo.savedEntries
        XCTAssertEqual(saved.count, 1)
        XCTAssertTrue(saved[0].isInBookshelf)

        vm.confirmActualAudioReadingIfPlaying()
        let wasConfirmed = vm.captureAndInvalidateForExit()
        XCTAssertTrue(wasConfirmed)
        await vm.saveProgress(notifyBookshelf: true, confirmedForExit: true)
        vm.leave()

        saved = await repo.savedEntries
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(saved[1].chapterURL, chapter.url)
        XCTAssertEqual(LastActualReadingStore.shared.latest?.bookID, "src-a::audio-1")
    }
}

private actor MediaProgressRepoSpy: ProgressRepositoryProtocol {
    private(set) var savedEntries: [ReadingProgressEntry] = []

    func fetch(bookID: String) async throws -> ReadingProgressEntry? {
        savedEntries.last { $0.bookID == bookID }
    }

    func fetchAll(limit: Int) async throws -> [ReadingProgressEntry] {
        Array(savedEntries.prefix(limit))
    }

    func save(_ entry: ReadingProgressEntry) async throws {
        savedEntries.append(entry)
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
