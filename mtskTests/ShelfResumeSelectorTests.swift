import Foundation
import XCTest
@testable import mtsk

final class ShelfResumeSelectorTests: XCTestCase {
    private func candidate(
        online id: String,
        at timestamp: TimeInterval,
        hasPosition: Bool = true
    ) -> ShelfResumeCandidate {
        ShelfResumeCandidate(
            id: .online(id),
            bookID: id,
            date: Date(timeIntervalSince1970: timestamp),
            hasPosition: hasPosition
        )
    }

    private func candidate(
        local id: String,
        at timestamp: TimeInterval,
        hasPosition: Bool = true
    ) -> ShelfResumeCandidate {
        ShelfResumeCandidate(
            id: .local(id),
            bookID: id,
            date: Date(timeIntervalSince1970: timestamp),
            hasPosition: hasPosition
        )
    }

    func testPrefersMatchingLastActualReadingOverNewerUpdatedBook() {
        let onlineA = candidate(online: "online-a", at: 300)
        let localB = candidate(local: "local-b", at: 100)
        let record = LastActualReadingRecord(
            bookID: "local-b",
            sourceID: "",
            mediaKind: "text",
            isLocal: true,
            lastReadAt: Date(timeIntervalSince1970: 120)
        )

        XCTAssertEqual(
            ShelfResumeSelector.selectLatest(
                online: [onlineA],
                local: [localB],
                lastReading: record
            ),
            .local("local-b")
        )
    }

    func testFallsBackWhenLastActualReadingIsMissingOrOutsideCurrentGroup() {
        let onlineA = candidate(online: "online-a", at: 200)
        let localB = candidate(local: "local-b", at: 300)
        let unread = candidate(local: "unread", at: 900, hasPosition: false)
        let removedRecord = LastActualReadingRecord(
            bookID: "outside-group",
            sourceID: "src",
            mediaKind: "text",
            isLocal: false,
            lastReadAt: Date(timeIntervalSince1970: 500)
        )

        XCTAssertEqual(
            ShelfResumeSelector.selectLatest(
                online: [onlineA],
                local: [localB, unread],
                lastReading: removedRecord
            ),
            .local("local-b")
        )
        XCTAssertNil(
            ShelfResumeSelector.selectLatest(
                online: [candidate(online: "no-pos", at: 400, hasPosition: false)],
                local: [unread],
                lastReading: nil
            )
        )
    }

    func testOnlineRecordRequiresPositionAndBreaksTimestampTiesDeterministically() {
        let onlineNoPos = candidate(online: "online-a", at: 500, hasPosition: false)
        let onlineB = candidate(online: "b", at: 200)
        let localA = candidate(local: "a", at: 200)
        let record = LastActualReadingRecord(
            bookID: "online-a",
            sourceID: "src",
            mediaKind: "text",
            isLocal: false,
            lastReadAt: Date(timeIntervalSince1970: 600)
        )

        XCTAssertEqual(
            ShelfResumeSelector.selectLatest(
                online: [onlineNoPos, onlineB],
                local: [localA],
                lastReading: record
            ),
            .local("a")
        )
    }

    func testWholeLibraryCandidatesResolveGroupedBooksEvenWhenPrimaryShelfIsEmpty() {
        let groupedOnline = candidate(online: "grouped-online", at: 400)
        let groupedLocal = candidate(local: "grouped-local", at: 200)
        let onlineRecord = LastActualReadingRecord(
            bookID: "grouped-online",
            sourceID: "src",
            mediaKind: "text",
            isLocal: false,
            lastReadAt: Date(timeIntervalSince1970: 500)
        )
        let localRecord = LastActualReadingRecord(
            bookID: "grouped-local",
            sourceID: "",
            mediaKind: "text",
            isLocal: true,
            lastReadAt: Date(timeIntervalSince1970: 600)
        )

        XCTAssertEqual(
            ShelfResumeSelector.selectLatest(
                online: [groupedOnline],
                local: [groupedLocal],
                lastReading: onlineRecord
            ),
            .online("grouped-online")
        )
        XCTAssertEqual(
            ShelfResumeSelector.selectLatest(
                online: [groupedOnline],
                local: [groupedLocal],
                lastReading: localRecord
            ),
            .local("grouped-local")
        )
        XCTAssertEqual(
            ShelfResumeSelector.selectLatest(
                online: [groupedOnline],
                local: [groupedLocal],
                lastReading: nil
            ),
            .online("grouped-online")
        )
    }
}
