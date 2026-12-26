//
//  ActualReadingConfirmationTests.swift
//  mtskTests
//
//  验证 R09「实际阅读」确认门禁（纯 Foundation）：
//  - 四类确认触发器（正文可见 / 漫画出图 / 音频开播 / 视频开播）；
//  - 未确认前拒绝记录进度保存；确认后仅允许 `.actualReading`；
//  - 会话失效后拒绝后续确认与进度保存；reset 清空状态；
//  - 与 LastActualReadingStore 联动时遵守时间戳单调不回退与来源过滤。
//

import Foundation
import XCTest
@testable import mtsk

final class ActualReadingConfirmationTests: XCTestCase {
    func testGateRejectsProgressSaveBeforeConfirmationAndForNonActualSources() {
        var gate = ActualReadingSessionGate()
        XCTAssertTrue(gate.isActive)
        XCTAssertFalse(gate.hasConfirmedActualReading)
        XCTAssertNil(gate.confirmedAt)
        XCTAssertFalse(gate.canRecordProgressSave(source: .actualReading))
        XCTAssertFalse(gate.canRecordProgressSave(source: .inactiveSessionFlush))

        _ = gate.confirmActualReading(trigger: .textBodyVisible, eventTime: Date(timeIntervalSince1970: 100))
        XCTAssertTrue(gate.hasConfirmedActualReading)
        XCTAssertTrue(gate.canRecordProgressSave(source: .actualReading))

        let blockedSources: [LastActualReadingUpdateSource] = [
            .addToBookshelf,
            .builtinSampleInstall,
            .refreshBookMetadata,
            .backupImportOrRestore,
            .backgroundChapterUpdate,
            .editBookInfo,
            .inactiveSessionFlush
        ]
        for source in blockedSources {
            XCTAssertFalse(gate.canRecordProgressSave(source: source), "Source \(source) must not record actual reading")
        }
    }

    func testAllConfirmationTriggersUnlockActualReadingAndTrackLatestTimestamp() {
        let triggers: [ActualReadingConfirmationTrigger] = [
            .textBodyVisible,
            .comicImageDisplayed,
            .audioPlaybackStarted,
            .videoPlaybackStarted
        ]
        for trigger in triggers {
            var gate = ActualReadingSessionGate()
            let t1 = Date(timeIntervalSince1970: 200)
            let t0 = Date(timeIntervalSince1970: 150)
            let t2 = Date(timeIntervalSince1970: 260)

            XCTAssertEqual(gate.confirmActualReading(trigger: trigger, eventTime: t1), t1)
            XCTAssertEqual(gate.confirmedAt, t1)
            XCTAssertTrue(gate.canRecordProgressSave(source: .actualReading))

            XCTAssertEqual(gate.confirmActualReading(trigger: trigger, eventTime: t0), t0)
            XCTAssertEqual(gate.confirmedAt, t1)

            XCTAssertEqual(gate.confirmActualReading(trigger: trigger, eventTime: t2), t2)
            XCTAssertEqual(gate.confirmedAt, t2)
        }
    }

    func testInvalidatedGateRejectsNewConfirmationAndProgressSaves() {
        var gate = ActualReadingSessionGate()
        let t1 = Date(timeIntervalSince1970: 300)
        XCTAssertEqual(gate.confirmActualReading(trigger: .audioPlaybackStarted, eventTime: t1), t1)

        gate.invalidate()
        XCTAssertFalse(gate.isActive)
        XCTAssertFalse(gate.canRecordProgressSave(source: .actualReading))
        XCTAssertNil(gate.confirmActualReading(trigger: .videoPlaybackStarted, eventTime: t1.addingTimeInterval(10)))
        XCTAssertEqual(gate.confirmedAt, t1)
    }

    func testResetClearsConfirmationAndAppliesActiveState() {
        var gate = ActualReadingSessionGate()
        let t1 = Date(timeIntervalSince1970: 400)
        _ = gate.confirmActualReading(trigger: .comicImageDisplayed, eventTime: t1)
        gate.invalidate()

        gate.reset(active: true)
        XCTAssertTrue(gate.isActive)
        XCTAssertFalse(gate.hasConfirmedActualReading)
        XCTAssertNil(gate.confirmedAt)
        XCTAssertFalse(gate.canRecordProgressSave(source: .actualReading))

        gate.reset(active: false)
        XCTAssertFalse(gate.isActive)
        XCTAssertNil(gate.confirmActualReading(trigger: .textBodyVisible, eventTime: t1.addingTimeInterval(5)))
    }

    @MainActor
    func testStoreIntegrationRespectsGateOrderAndUpdateSource() {
        let suiteName = "mtsk.tests.actualReadingConfirmation.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = LastActualReadingStore(defaults: defaults)
        var gate = ActualReadingSessionGate()

        XCTAssertFalse(gate.canRecordProgressSave(source: .actualReading))
        XCTAssertNil(store.latest)

        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 1_020)
        let tOlder = Date(timeIntervalSince1970: 1_010)

        if let confirmed = gate.confirmActualReading(trigger: .textBodyVisible, eventTime: t1) {
            XCTAssertTrue(store.record(
                bookID: "book-a",
                sourceID: "src-a",
                mediaKind: "text",
                isLocal: false,
                lastReadAt: confirmed,
                source: .actualReading
            ))
        }
        XCTAssertEqual(store.latest?.bookID, "book-a")
        XCTAssertEqual(store.latest?.lastReadAt, t1)

        XCTAssertFalse(store.record(
            bookID: "book-b",
            sourceID: "src-b",
            mediaKind: "comic",
            isLocal: false,
            lastReadAt: t2,
            source: .inactiveSessionFlush
        ))
        XCTAssertEqual(store.latest?.bookID, "book-a")

        XCTAssertTrue(store.record(
            bookID: "book-b",
            sourceID: "src-b",
            mediaKind: "comic",
            isLocal: false,
            lastReadAt: t2,
            source: .actualReading
        ))
        XCTAssertFalse(store.record(
            bookID: "book-a",
            sourceID: "src-a",
            mediaKind: "text",
            isLocal: false,
            lastReadAt: tOlder,
            source: .actualReading
        ))
        XCTAssertEqual(store.latest?.bookID, "book-b")
        XCTAssertEqual(store.latest?.lastReadAt, t2)
    }
}
