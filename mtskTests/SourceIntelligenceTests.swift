import Foundation
import XCTest
@testable import mtsk

final class SourceIntelligenceTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "SourceIntelligenceTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testFakeHighWeightDoesNotOverrideHealthyFastSource() {
        let fakeHeavy = SourceIntelligenceScorer.CredInput(
            alias: "heavy",
            rawWeight: 9_999,
            searchSuccessCount: 2,
            searchFailureCount: 2,
            contentSuccess: 0,
            contentFailure: 4,
            latencyMs: 6_500
        )
        let cleanFast = SourceIntelligenceScorer.CredInput(
            alias: "clean",
            rawWeight: 0,
            searchSuccessCount: 6,
            searchFailureCount: 0,
            contentSuccess: 5,
            contentFailure: 0,
            latencyMs: 500
        )
        let heavyScore = SourceIntelligenceScorer.effectiveScore(credInput: fakeHeavy)
        let cleanScore = SourceIntelligenceScorer.effectiveScore(credInput: cleanFast)
        XCTAssertTrue(SourceIntelligenceScorer.isPreferred(cleanScore, over: heavyScore))
        XCTAssertLessThanOrEqual(SourceIntelligenceScorer.normalizedWeightTieBreaker(9_999), 1.0)
    }

    func testAffinityDisabledZerosUserAffinity() {
        let cred = SourceIntelligenceScorer.CredInput(alias: "used", rawWeight: 0)
        let affinity = SourceIntelligenceScorer.AffinityInput(
            durationSeconds90d: 7_200,
            daysSinceLastRead: 1,
            bookshelfCount: 5,
            usageCount: 20,
            isPinnedTop: true
        )
        let enabled = SourceIntelligenceScorer.effectiveScore(credInput: cred, affinityInput: affinity, affinityEnabled: true)
        let disabled = SourceIntelligenceScorer.effectiveScore(credInput: cred, affinityInput: affinity, affinityEnabled: false)
        XCTAssertGreaterThan(enabled.userAffinity, 0)
        XCTAssertEqual(enabled.priorityTier, 2)
        XCTAssertEqual(disabled.userAffinity, 0)
        XCTAssertEqual(disabled.priorityTier, 0)
    }

    func testMirrorFoldingKeepsHighestCredRepresentativeAtFullScore() {
        let multipliers = SourceIntelligenceScorer.mirrorMultipliers(
            credByAlias: ["a": 62, "b": 85, "c": 40],
            mirrorGroups: [["a", "b", "c"]]
        )
        XCTAssertNil(multipliers["b"])
        XCTAssertEqual(multipliers["a"], SourceIntelligenceScorer.mirrorFoldMultiplier)
        XCTAssertEqual(multipliers["c"], SourceIntelligenceScorer.mirrorFoldMultiplier)
    }

    func testExecutionSignalsStoreFiltersNonFailureMessagesAndDedupesSwitches() {
        let store = SourceExecutionSignalsStore(defaults: defaults)
        store.recordStageOutcome(alias: "s1", stage: .content, succeeded: false, message: "[blocked] login required")
        store.recordStageOutcome(alias: "s1", stage: .content, succeeded: false, message: "[empty] no body")
        store.recordStageOutcome(alias: "s1", stage: .content, succeeded: false, message: "[cached] hit")
        XCTAssertEqual(store.signals(for: "s1").contentFailure, 0)

        store.recordStageOutcome(alias: "s1", stage: .content, succeeded: false, message: "timeout")
        XCTAssertEqual(store.signals(for: "s1").contentFailure, 1)

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        store.recordSourceSwitch(bookKey: "斗破|天蚕土豆", fromAlias: "bad", toAlias: "good", now: now)
        store.recordSourceSwitch(bookKey: "斗破|天蚕土豆", fromAlias: "bad", toAlias: "good", now: now.addingTimeInterval(3600))
        XCTAssertEqual(store.signals(for: "good").switchWins, 1)
        XCTAssertEqual(store.signals(for: "bad").switchLosses, 1)

        store.recordSourceSwitch(bookKey: "斗破|天蚕土豆", fromAlias: "bad", toAlias: "good", now: now.addingTimeInterval(25 * 3600))
        XCTAssertEqual(store.signals(for: "good").switchWins, 2)
        XCTAssertEqual(store.signals(for: "bad").switchLosses, 2)

        store.reset(aliases: ["good"])
        XCTAssertEqual(store.signals(for: "good").switchWins, 0)
        XCTAssertEqual(store.signals(for: "bad").switchLosses, 2)
    }

    func testManualOrderConfirmationStoreLifecycle() {
        let store = SourceManualOrderConfirmationStore(defaults: defaults)
        XCTAssertTrue(store.confirmedAliases().isEmpty)
        store.markConfirmed(aliases: ["a", "b"])
        XCTAssertEqual(store.confirmedAliases(), ["a", "b"])
        store.remove(aliases: ["a"])
        XCTAssertEqual(store.confirmedAliases(), ["b"])
        store.clear()
        XCTAssertTrue(store.confirmedAliases().isEmpty)
    }

    func testLegacySourceSummaryMetadataDecodesWithoutNewFields() throws {
        let json = """
        {"sourceType":"text","format":"legado","hasCopyrightNotice":false,"supportsDiscover":true}
        """
        let decoded = try JSONDecoder().decode(SourceSummary.Metadata.self, from: Data(json.utf8))
        XCTAssertTrue(decoded.supportsDiscover)
        XCTAssertNil(decoded.discoverRequiresWebView)
        XCTAssertNil(decoded.hasCoverRule)
        XCTAssertNil(decoded.hasIntroRule)
        XCTAssertNil(decoded.hasCategoryRule)
        XCTAssertNil(decoded.supportsParagraphReviews)
        XCTAssertNil(decoded.hasDiscoverData)
        XCTAssertNil(decoded.supportsContent)
    }

    func testJSSourceWithGetContentIsNotFlaggedDiscoverOnly() {
        let emptyAction = SourceAction(
            actionID: "chapterContent", parserID: "Legado", host: nil, httpHeaders: nil, validConfig: nil,
            responseFormatType: "json", responseDecryptType: nil, jsParser: nil, requestInfo: "",
            list: nil, bookName: nil, title: nil, detailUrl: nil, url: nil, author: nil, cover: nil,
            desc: nil, cat: nil, status: nil, lastChapterTitle: nil, updateTime: nil, chapterListUrl: nil,
            content: nil, nextPageUrl: nil, moreKeys: nil
        )
        let normalizedAction = NormalizedSourceAction(
            actionID: "chapterContent", parserID: "Legado", host: "", httpHeaders: [:], validConfig: nil,
            responseFormatType: "json", responseDecryptType: nil, jsParser: nil, requestInfo: "",
            list: nil, bookName: nil, title: nil, detailUrl: nil, url: nil, author: nil, cover: nil,
            desc: nil, cat: nil, status: nil, lastChapterTitle: nil, updateTime: nil, chapterListUrl: nil,
            content: nil, nextPageUrl: nil, moreKeys: [:]
        )
        let readableJS = LegadoBookSource(
            bookSourceUrl: "https://example.com/js",
            bookSourceName: "JS源",
            enabled: .bool(true),
            enabledExplore: .bool(true),
            exploreUrl: "榜单::https://example.com/top",
            mainJs: "function getContent(book, chapter) { return 'ok'; }"
        )
        let bookSource = BookSource(
            sourceName: "JS源", sourceUrl: "https://example.com/js", sourceGroup: nil,
            sourceType: "text", enable: 1, weight: "0", miniAppVersion: nil,
            lastModifyTime: nil, httpHeaders: nil, searchBook: emptyAction, bookDetail: emptyAction,
            chapterList: emptyAction, chapterContent: emptyAction, bookWorld: nil,
            legadoSource: readableJS, loginUrl: nil
        )
        let normalized = NormalizedBookSource(
            alias: "js1", sourceName: "JS源", sourceUrl: "https://example.com/js",
            sourceType: "text", isEnabled: true, weight: 0, miniAppVersion: nil,
            lastModifyTime: nil, httpHeaders: [:], searchBook: normalizedAction,
            bookDetail: normalizedAction, chapterList: normalizedAction,
            chapterContent: normalizedAction, bookWorld: [:], ruleEngine: "legado", legadoSource: readableJS
        )
        let stored = StoredSource(
            alias: "js1", rawJSON: "{}", importedAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: 0), source: bookSource, normalized: normalized
        )
        let summary = SourceSummary(stored)
        XCTAssertEqual(summary.metadata.supportsContent, true)
        XCTAssertFalse(summary.isDiscoverOnly)
    }

    func testSourceHealthScoreMatchesIntelligenceScorer() {
        let a = SourceHealthScore.score(consecutiveFailures: 2, successRate: 0.7, sampleCount: 8, latencyMs: 900)
        let b = SourceIntelligenceScorer.healthScore01(consecutiveFailures: 2, successRate: 0.7, sampleCount: 8, latencyMs: 900)
        XCTAssertEqual(a, b, accuracy: 0.0001)
    }

    func testStoresAvoidDeadlockUnderUserDefaultsNotificationObserver() {
        let signalsStore = SourceExecutionSignalsStore(defaults: defaults)
        let manualStore = SourceManualOrderConfirmationStore(defaults: defaults)
        let peerManualStore = SourceManualOrderConfirmationStore(defaults: defaults)

        // 模拟 SwiftUI @AppStorage 观察者：在通知回调里同步读取同一 store，验证不会与写路径互锁。
        let observerLock = NSLock()
        let token = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { _ in
            observerLock.lock()
            _ = signalsStore.allSignals()
            _ = manualStore.confirmedAliases()
            observerLock.unlock()
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let group = DispatchGroup()
        let queue = DispatchQueue(label: "SourceIntelligenceTests.lockOrder", attributes: .concurrent)
        for i in 0..<25 {
            group.enter()
            queue.async {
                signalsStore.recordStageOutcome(alias: "s\(i % 4)", stage: .content, succeeded: i % 2 == 0)
                manualStore.markConfirmed(aliases: ["s\(i % 4)"])
                group.leave()
            }
            group.enter()
            queue.async {
                observerLock.lock()
                _ = signalsStore.allSignals()
                _ = manualStore.confirmedAliases()
                observerLock.unlock()
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(peerManualStore.confirmedAliases(), Set(["s0", "s1", "s2", "s3"]))

        signalsStore.clearAll()
        manualStore.clear()
        XCTAssertTrue(signalsStore.allSignals().isEmpty)
        XCTAssertTrue(peerManualStore.confirmedAliases().isEmpty)
    }
}
