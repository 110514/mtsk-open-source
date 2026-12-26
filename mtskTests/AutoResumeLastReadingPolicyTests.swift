import Foundation
import XCTest
@testable import mtsk

final class AutoResumeLastReadingPolicyTests: XCTestCase {
    func testShouldResumeRequiresEnabledAndCleanLaunch() {
        XCTAssertTrue(AutoResumeLastReadingPolicy.shouldResume(
            isEnabled: true,
            isUITesting: false,
            hasPendingExternalNavigation: false,
            hasActiveRoute: false
        ))
        XCTAssertFalse(AutoResumeLastReadingPolicy.shouldResume(
            isEnabled: false,
            isUITesting: false,
            hasPendingExternalNavigation: false,
            hasActiveRoute: false
        ))
        XCTAssertFalse(AutoResumeLastReadingPolicy.shouldResume(
            isEnabled: true,
            isUITesting: true,
            hasPendingExternalNavigation: false,
            hasActiveRoute: false
        ))
        XCTAssertTrue(AutoResumeLastReadingPolicy.shouldResume(
            isEnabled: true,
            isUITesting: true,
            allowInUITesting: true,
            hasPendingExternalNavigation: false,
            hasActiveRoute: false
        ))
        XCTAssertFalse(AutoResumeLastReadingPolicy.shouldResume(
            isEnabled: true,
            isUITesting: false,
            hasPendingExternalNavigation: true,
            hasActiveRoute: false
        ))
        XCTAssertFalse(AutoResumeLastReadingPolicy.shouldResume(
            isEnabled: true,
            isUITesting: false,
            hasPendingExternalNavigation: false,
            hasActiveRoute: true
        ))
    }

    @MainActor
    func testLastActualReadingStoreOnlyAcceptsActualReadingEvents() throws {
        let suiteName = "last-actual-reading-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = LastActualReadingStore(defaults: defaults)
        XCTAssertNil(store.latest)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let disallowedSources: [LastActualReadingUpdateSource] = [
            .addToBookshelf,
            .builtinSampleInstall,
            .refreshBookMetadata,
            .backupImportOrRestore,
            .backgroundChapterUpdate,
            .editBookInfo
        ]
        for source in disallowedSources {
            let recorded = store.record(
                bookID: "src::unread-book",
                sourceID: "src",
                mediaKind: "text",
                isLocal: false,
                lastReadAt: t0,
                source: source
            )
            XCTAssertFalse(recorded)
            XCTAssertNil(store.latest)
        }

        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        XCTAssertTrue(
            store.record(
                bookID: "src::real-book",
                sourceID: "src",
                mediaKind: "comic",
                isLocal: false,
                lastReadAt: t1,
                source: .actualReading
            )
        )
        XCTAssertEqual(
            store.latest,
            LastActualReadingRecord(
                bookID: "src::real-book",
                sourceID: "src",
                mediaKind: "comic",
                isLocal: false,
                lastReadAt: t1
            )
        )

        // 即使时间戳更新，非实际阅读事件也不得覆盖已记录的实际阅读书籍
        let t2 = Date(timeIntervalSince1970: 1_700_000_500)
        for source in disallowedSources {
            XCTAssertFalse(
                store.record(
                    bookID: "src::sample-book",
                    sourceID: "src",
                    mediaKind: "text",
                    isLocal: false,
                    lastReadAt: t2,
                    source: source
                )
            )
        }
        XCTAssertEqual(store.latest?.bookID, "src::real-book")

        // 更旧时间戳的延迟落盘不得覆盖更新的阅读记录
        XCTAssertFalse(
            store.record(
                bookID: "src::stale-book",
                sourceID: "src",
                mediaKind: "text",
                isLocal: false,
                lastReadAt: t0,
                source: .actualReading
            )
        )
        XCTAssertEqual(store.latest?.bookID, "src::real-book")

        // 模拟重启 App 后仍可读取持久化记录
        let restarted = LastActualReadingStore(defaults: defaults)
        XCTAssertEqual(restarted.latest?.bookID, "src::real-book")
        XCTAssertEqual(restarted.latest?.mediaKind, "comic")

        // 删除匹配书籍时清除记录；不匹配的删除不误清
        restarted.clearIfMatches(bookID: "src::other-book", isLocal: false)
        XCTAssertNotNil(restarted.latest)
        restarted.clearIfMatches(bookID: "src::real-book", isLocal: true)
        XCTAssertNotNil(restarted.latest)
        restarted.clearIfMatches(bookID: "src::real-book", isLocal: false)
        XCTAssertNil(restarted.latest)
    }

    @MainActor
    func testInactiveAudioSessionFlushDoesNotReplaceNewlyOpenedBook() throws {
        let suiteName = "audio-resume-order-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = LastActualReadingStore(defaults: defaults)
        let previousActivity = Date(timeIntervalSince1970: 1_700_000_000)
        let openedAt = previousActivity.addingTimeInterval(1)
        XCTAssertTrue(store.record(
            bookID: "second", sourceID: "source", mediaKind: "audio", isLocal: false, lastReadAt: openedAt
        ))
        XCTAssertFalse(store.record(
            bookID: "first", sourceID: "source", mediaKind: "audio", isLocal: false, lastReadAt: previousActivity
        ))
        XCTAssertFalse(store.record(
            bookID: "first", sourceID: "source", mediaKind: "audio", isLocal: false,
            lastReadAt: openedAt.addingTimeInterval(1), source: .inactiveSessionFlush
        ))
        XCTAssertEqual(LastActualReadingStore(defaults: defaults).latest?.bookID, "second")
    }

    @MainActor
    func testLateLocalEventTimeSaveDoesNotOverwriteNewerOpenedBook() throws {
        let suiteName = "local-resume-late-save-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = LastActualReadingStore(defaults: defaults)
        let bookAEvent = Date(timeIntervalSince1970: 1_700_000_100)
        let bookBOpened = bookAEvent.addingTimeInterval(5)
        XCTAssertTrue(store.record(
            bookID: "local-b", sourceID: "", mediaKind: "text", isLocal: true, lastReadAt: bookBOpened
        ))
        XCTAssertFalse(store.record(
            bookID: "local-a", sourceID: "", mediaKind: "text", isLocal: true, lastReadAt: bookAEvent
        ))
        XCTAssertEqual(store.latest?.bookID, "local-b")
    }

    func testSelectTargetFromLastActualReadingIgnoresUnreadAndRemovedBooks() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let unreadOnline = Self.makeOnlineEntry(bookID: "src::unread", updatedAt: now)

        // 没有实际阅读记录时，即使书架/本地库里有书也返回 nil（停留在书架）
        XCTAssertNil(
            AutoResumeLastReadingPolicy.selectTarget(
                lastActualReading: nil,
                onlineEntry: unreadOnline,
                availableLocalBookIDs: ["local-1"]
            )
        )

        // 实际阅读了在线书且该书仍在库中：恢复该书
        let onlineRecord = LastActualReadingRecord(
            bookID: "src::read-book",
            sourceID: "src",
            mediaKind: "text",
            isLocal: false,
            lastReadAt: now
        )
        let matchingOnline = Self.makeOnlineEntry(bookID: "src::read-book", updatedAt: now)
        XCTAssertEqual(
            AutoResumeLastReadingPolicy.selectTarget(
                lastActualReading: onlineRecord,
                onlineEntry: matchingOnline,
                availableLocalBookIDs: ["local-1"]
            ),
            .online(matchingOnline)
        )

        // 记录对应的在线书已被移除：静默返回 nil，不误打开其他未读过的书
        XCTAssertNil(
            AutoResumeLastReadingPolicy.selectTarget(
                lastActualReading: onlineRecord,
                onlineEntry: nil,
                availableLocalBookIDs: ["local-1"]
            )
        )
        XCTAssertNil(
            AutoResumeLastReadingPolicy.selectTarget(
                lastActualReading: onlineRecord,
                onlineEntry: unreadOnline,
                availableLocalBookIDs: ["local-1"]
            )
        )

        // 实际阅读了本地书且该书仍存在：恢复该本地书
        let localRecord = LastActualReadingRecord(
            bookID: "local-read",
            sourceID: "",
            mediaKind: "text",
            isLocal: true,
            lastReadAt: now
        )
        XCTAssertEqual(
            AutoResumeLastReadingPolicy.selectTarget(
                lastActualReading: localRecord,
                onlineEntry: unreadOnline,
                availableLocalBookIDs: ["local-read", "local-other"]
            ),
            .local(bookID: "local-read")
        )

        // 记录对应的本地书已被移除：静默返回 nil
        XCTAssertNil(
            AutoResumeLastReadingPolicy.selectTarget(
                lastActualReading: localRecord,
                onlineEntry: unreadOnline,
                availableLocalBookIDs: ["local-other"]
            )
        )
    }

    private static func makeOnlineEntry(
        bookID: String,
        chapterURL: String = "https://example.com/ch1",
        updatedAt: Date
    ) -> ReadingProgressEntry {
        ReadingProgressEntry(
            bookID: bookID,
            bookTitle: "示例书",
            author: "作者",
            coverURL: "",
            coverLocalPath: "",
            chapterURL: chapterURL,
            chapterTitle: "第一章",
            offset: 0,
            createdAt: updatedAt,
            updatedAt: updatedAt,
            locator: nil,
            isInBookshelf: true
        )
    }
}
