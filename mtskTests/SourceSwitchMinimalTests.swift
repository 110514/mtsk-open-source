import Foundation
import XCTest
@testable import mtsk

final class SourceSwitchMinimalTests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testTimeoutPoliciesAndReadableTimeoutError() {
        XCTAssertEqual(
            SearchSchedulingPolicy.perSourceTimeout(requestTimeout: 60, isSingleSource: false, usesWebView: false),
            10
        )
        XCTAssertEqual(
            SearchSchedulingPolicy.perSourceTimeout(requestTimeout: 60, isSingleSource: false, usesWebView: false, latencyMs: 300),
            8
        )
        XCTAssertEqual(
            SearchSchedulingPolicy.perSourceTimeout(requestTimeout: 60, isSingleSource: false, usesWebView: true),
            20
        )
        XCTAssertEqual(
            SearchSchedulingPolicy.perSourceTimeout(requestTimeout: 60, isSingleSource: true, usesWebView: false),
            20
        )

        let error = SearchSourceTimeoutError(seconds: 15)
        XCTAssertEqual(error.localizedDescription, "搜索超时，未在 15 秒内返回结果")

        XCTAssertEqual(SwitchBookSourceUseCase.preparationTimeout(precheckContent: false), 45)
        XCTAssertEqual(SwitchBookSourceUseCase.preparationTimeout(precheckContent: true), 60)
        XCTAssertEqual(SwitchBookSourceUseCase.remainingChapterListBudget(totalBudget: 45, elapsed: 12), 33)
        XCTAssertEqual(SwitchBookSourceUseCase.remainingChapterListBudget(totalBudget: 45, elapsed: 45), 0)
        XCTAssertEqual(SwitchBookSourceUseCase.remainingChapterListBudget(totalBudget: 45, elapsed: 50), 0)
    }

    func testCanOpenOriginWebPageAndLegacyUnmatchedDecoding() throws {
        XCTAssertFalse(SourceSwitchAuthLauncher.canOpenOriginWebPage(sourceURL: "书山聚合"))
        XCTAssertTrue(SourceSwitchAuthLauncher.canOpenOriginWebPage(sourceURL: "https://example.com"))

        let legacyJSON = """
        {"sourceID":"s1","sourceName":"源1","failed":true,"isBlocked":true,"message":"HTTP 403"}
        """
        let decoded = try JSONDecoder().decode(UnmatchedSwitchSource.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.sourceID, "s1")
        XCTAssertTrue(decoded.failed)
        XCTAssertTrue(decoded.isBlocked)
        XCTAssertNil(decoded.canOpenOriginWebPage)
    }

    func testMatchCandidatesUsesNoFilterAndDetectsInvalidOriginWebURL() async throws {
        let agg = Self.makeSource(alias: "agg-1", name: "📚书山聚合", sourceURL: "书山聚合")
        let normal = Self.makeSource(alias: "plain-1", name: "常规站", sourceURL: "https://plain.example")
        let repo = MinimalSourceRepo(sources: [agg, normal])
        let gate = MinimalSearchGate()
        await gate.configure("agg-1", behavior: .failure(SearchSourceTimeoutError(seconds: 15)))
        await gate.configure("plain-1", behavior: .success(title: "测试书名（精校版）", author: "作者甲"))

        let useCase = Self.makeSwitchUseCase(repo: repo, gate: gate)
        let latestProgress = LockedBox<CandidateSearchProgress?>(nil)
        let candidates = try await useCase.matchCandidates(
            title: "测试书名",
            author: "作者甲",
            currentSourceID: "origin",
            expectedSourceType: "text",
            forceRefresh: true
        ) { progress in
            latestProgress.value = progress
        }

        let filterEnabled = await gate.observedFilterEnabled("plain-1")
        XCTAssertEqual(filterEnabled, false)
        XCTAssertEqual(candidates.map(\.sourceID), ["plain-1"])
        let unmatched = try XCTUnwrap(latestProgress.value?.unmatchedSources.first(where: { $0.sourceID == "agg-1" }))
        XCTAssertEqual(unmatched.canOpenOriginWebPage, false)
        XCTAssertTrue(unmatched.message?.contains("15 秒") == true)
    }

    @MainActor
    func testSingleSourceRetryMergesWithoutOverwritingAndCancelDiscardsResult() async throws {
        let agg = Self.makeSource(alias: "agg-1", name: "📚书山聚合", sourceURL: "书山聚合")
        let agg2 = Self.makeSource(alias: "agg-2", name: "待取消源", sourceURL: "待取消源")
        let other = Self.makeSource(alias: "plain-1", name: "常规站", sourceURL: "https://plain.example")
        let repo = MinimalSourceRepo(sources: [agg, agg2, other])
        let gate = MinimalSearchGate()
        let defaultsSuite = "minimal-retry-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }
        let cache = SourceCandidatesCache(ttl: 300, defaults: defaults)
        let useCase = Self.makeSwitchUseCase(repo: repo, gate: gate, cache: cache)

        await gate.configure("agg-1", behavior: .failure(SearchSourceTimeoutError(seconds: 30)))
        await gate.configure("agg-2", behavior: .failure(SearchSourceTimeoutError(seconds: 30)))
        await gate.configure("plain-1", behavior: .success(title: "测试书名", author: "作者甲"))

        let initial = try await useCase.matchCandidates(
            title: "测试书名",
            author: "作者甲",
            currentSourceID: "origin",
            expectedSourceType: "text",
            forceRefresh: true
        )
        XCTAssertEqual(initial.map(\.sourceID), ["plain-1"])

        let runner = AlternativeSourceSearchRunner()
        let candidatesBox = LockedBox(initial)
        let unmatchedBox = LockedBox([
            UnmatchedSwitchSource(sourceID: "agg-1", sourceName: "📚书山聚合", failed: true, message: "搜索超时", canOpenOriginWebPage: false)
        ])

        await gate.configure("agg-1", behavior: .gatedSuccess(title: "测试书名", author: "作者甲"))
        let retryTask = Task {
            await runner.retrySingleSource(
                sourceID: "agg-1",
                useCase: useCase,
                title: "测试书名",
                author: "作者甲",
                currentSourceID: "origin",
                expectedSourceType: "text",
                expectedBookKey: "book-1",
                currentBookKey: { "book-1" },
                disabledSourceIDs: { [] },
                readCurrentState: { (candidatesBox.value, unmatchedBox.value) },
                applyMergedState: { candidates, unmatched in
                    candidatesBox.value = candidates
                    unmatchedBox.value = unmatched
                },
                onRetryingChanged: { _ in }
            )
        }
        try await gate.waitUntilStarted("agg-1")
        await gate.resume("agg-1")
        let matched = await retryTask.value
        XCTAssertTrue(matched)
        XCTAssertEqual(Set(candidatesBox.value.map(\.sourceID)), Set(["plain-1", "agg-1"]))
        XCTAssertTrue(unmatchedBox.value.isEmpty)

        // 取消在途单源重试后，迟到结果不得写回列表
        unmatchedBox.value = [
            UnmatchedSwitchSource(sourceID: "agg-2", sourceName: "待取消源", failed: true, message: "超时")
        ]
        await gate.configure("agg-2", behavior: .gatedSuccess(title: "测试书名", author: "作者甲"))
        let cancelTask = Task {
            await runner.retrySingleSource(
                sourceID: "agg-2",
                useCase: useCase,
                title: "测试书名",
                author: "作者甲",
                currentSourceID: "origin",
                expectedSourceType: "text",
                expectedBookKey: "book-1",
                currentBookKey: { "book-1" },
                disabledSourceIDs: { [] },
                readCurrentState: { (candidatesBox.value, unmatchedBox.value) },
                applyMergedState: { candidates, unmatched in
                    candidatesBox.value = candidates
                    unmatchedBox.value = unmatched
                },
                onRetryingChanged: { _ in }
            )
        }
        try await gate.waitUntilStarted("agg-2")
        runner.cancel()
        await gate.resume("agg-2")
        let cancelledMatched = await cancelTask.value
        XCTAssertFalse(cancelledMatched)
        XCTAssertFalse(candidatesBox.value.contains(where: { $0.sourceID == "agg-2" }))
        XCTAssertEqual(unmatchedBox.value.map(\.sourceID), ["agg-2"])
    }

    @MainActor
    func testFullRefreshSupersedingPausedSingleSourceRetryClearsSpinnerAndDiscardsLateResult() async throws {
        let agg = Self.makeSource(alias: "agg-1", name: "📚书山聚合", sourceURL: "书山聚合")
        let other = Self.makeSource(alias: "plain-1", name: "常规站", sourceURL: "https://plain.example")
        let repo = MinimalSourceRepo(sources: [agg, other])
        let gate = MinimalSearchGate()
        let defaultsSuite = "minimal-supersede-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }
        let cache = SourceCandidatesCache(ttl: 300, defaults: defaults)
        let useCase = Self.makeSwitchUseCase(repo: repo, gate: gate, cache: cache)

        let runner = AlternativeSourceSearchRunner()
        let candidatesBox = LockedBox<[AlternativeSource]>([])
        let unmatchedBox = LockedBox<[UnmatchedSwitchSource]>([
            UnmatchedSwitchSource(sourceID: "agg-1", sourceName: "📚书山聚合", failed: true, message: "超时")
        ])
        let retryingHistory = LockedBox<[String?]>([])
        let currentRetrying = LockedBox<String?>(nil)

        // 1. 启动单源重试并停在门口，确认加载状态已点亮
        await gate.configure("agg-1", behavior: .gatedSuccess(title: "测试书名", author: "作者甲"))
        let retryTask = Task {
            await runner.retrySingleSource(
                sourceID: "agg-1",
                useCase: useCase,
                title: "测试书名",
                author: "作者甲",
                currentSourceID: "origin",
                expectedSourceType: "text",
                expectedBookKey: "book-1",
                currentBookKey: { "book-1" },
                disabledSourceIDs: { [] },
                readCurrentState: { (candidatesBox.value, unmatchedBox.value) },
                applyMergedState: { candidates, unmatched in
                    candidatesBox.value = candidates
                    unmatchedBox.value = unmatched
                },
                onRetryingChanged: { retrying in
                    currentRetrying.value = retrying
                    retryingHistory.value.append(retrying)
                }
            )
        }
        try await gate.waitUntilStarted("agg-1")
        XCTAssertEqual(currentRetrying.value, "agg-1")

        // 2. 全量刷新取代暂停的单源重试，且该源在全量刷新中仍未命中：转圈必须立即消失
        await gate.configure("agg-1", behavior: .failure(SearchSourceTimeoutError(seconds: 10)))
        await gate.configure("plain-1", behavior: .success(title: "测试书名", author: "作者甲"))
        let refreshedCandidates = try await runner.run(
            useCase: useCase,
            title: "测试书名",
            author: "作者甲",
            currentSourceID: "origin",
            expectedSourceType: "text",
            forceRefresh: true
        ) { progress in
            candidatesBox.value = progress.candidates
            unmatchedBox.value = progress.unmatchedSources
        }

        XCTAssertEqual(refreshedCandidates.map(\.sourceID), ["plain-1"])
        XCTAssertNil(currentRetrying.value)
        XCTAssertEqual(retryingHistory.value, ["agg-1", nil])
        XCTAssertEqual(unmatchedBox.value.map(\.sourceID), ["agg-1"])

        // 3. 放行被取代的迟到重试，结果不得写回、转圈保持 nil
        await gate.resume("agg-1")
        let lateMatched = await retryTask.value
        XCTAssertFalse(lateMatched)
        XCTAssertNil(currentRetrying.value)
        XCTAssertEqual(retryingHistory.value, ["agg-1", nil])
        XCTAssertEqual(candidatesBox.value.map(\.sourceID), ["plain-1"])
        XCTAssertEqual(unmatchedBox.value.map(\.sourceID), ["agg-1"])
    }

    func testPartialCatalogTimeoutDoesNotTriggerFullCatalogFallback() async throws {
        let sourceID = "target-timeout-\(UUID().uuidString)"
        let target = Self.makeSource(alias: sourceID, name: "目标源", sourceURL: "https://\(sourceID).example")
        let repo = MinimalSourceRepo(sources: [target])
        let gate = MinimalSearchGate()
        let stageStub = PrepareStageStub(chapterListSteps: [.park])
        let useCase = Self.makeSwitchUseCase(repo: repo, gate: gate, stageStub: stageStub, chapterListBudget: 0.2)
        let candidate = AlternativeSource(
            sourceID: sourceID,
            sourceName: "目标源",
            detailUrl: "https://\(sourceID).example/book",
            weight: 0,
            sourceType: "text",
            bookName: "测试书名",
            author: "作者甲"
        )
        let currentChapter = ChapterItem(sourceID: "origin", title: "第一章", url: "https://origin.example/1", index: 0)

        do {
            _ = try await useCase.prepareSwitch(
                candidate: candidate,
                currentDetail: nil,
                currentChapter: currentChapter,
                currentChapterIndex: 0,
                currentOffset: 0,
                precheckContent: true,
                expectedSourceType: "text"
            )
            XCTFail("Expected SourceSwitchError.emptyChapterList when opening catalog times out")
        } catch let error as SourceSwitchError {
            guard case .emptyChapterList(let detail) = error else {
                XCTFail("Unexpected SourceSwitchError: \(error)")
                return
            }
            XCTAssertTrue(detail.contains("超时"))
        }

        let calls = await stageStub.chapterListCalls
        XCTAssertEqual(calls, 1)
    }

    func testPartialCatalogNonTimeoutFailureFallsBackUsingRemainingBudget() async throws {
        let sourceIDA = "target-fallback-a-\(UUID().uuidString)"
        let sourceIDB = "target-fallback-b-\(UUID().uuidString)"
        let targetA = Self.makeSource(alias: sourceIDA, name: "目标源A", sourceURL: "https://\(sourceIDA).example")
        let targetB = Self.makeSource(alias: sourceIDB, name: "目标源B", sourceURL: "https://\(sourceIDB).example")
        let repo = MinimalSourceRepo(sources: [targetA, targetB])
        let gate = MinimalSearchGate()
        let candidateA = AlternativeSource(
            sourceID: sourceIDA,
            sourceName: "目标源A",
            detailUrl: "https://\(sourceIDA).example/book",
            weight: 0,
            sourceType: "text",
            bookName: "测试书名",
            author: "作者甲"
        )
        let candidateB = AlternativeSource(
            sourceID: sourceIDB,
            sourceName: "目标源B",
            detailUrl: "https://\(sourceIDB).example/book",
            weight: 0,
            sourceType: "text",
            bookName: "测试书名",
            author: "作者甲"
        )
        let currentChapter = ChapterItem(sourceID: "origin", title: "第一章", url: "https://origin.example/1", index: 0)

        // 子场景 A：局部目录 0.08s 后非超时失败，在总 0.35s 目录预算内回退完整目录成功
        let fastStub = PrepareStageStub(chapterListSteps: [
            .sleepThenFail(nanoseconds: 80_000_000, error: ReaderError.networkFailure("opening failed")),
            .succeed
        ])
        let fastUseCase = Self.makeSwitchUseCase(repo: repo, gate: gate, stageStub: fastStub, chapterListBudget: 0.35)
        let prepared = try await fastUseCase.prepareSwitch(
            candidate: candidateA,
            currentDetail: nil,
            currentChapter: currentChapter,
            currentChapterIndex: 0,
            currentOffset: 0,
            precheckContent: true,
            expectedSourceType: "text"
        )
        XCTAssertEqual(prepared.targetChapters.count, 1)
        let fastCalls = await fastStub.chapterListCalls
        XCTAssertEqual(fastCalls, 2)

        // 子场景 B：局部目录消耗 0.15s 后失败，完整目录只拿到剩余 ~0.2s 预算，挂起后在远小于 45s 内超时
        let slowFallbackStub = PrepareStageStub(chapterListSteps: [
            .sleepThenFail(nanoseconds: 150_000_000, error: ReaderError.networkFailure("opening failed")),
            .park
        ])
        let slowUseCase = Self.makeSwitchUseCase(repo: repo, gate: gate, stageStub: slowFallbackStub, chapterListBudget: 0.35)
        let start = ProcessInfo.processInfo.systemUptime
        do {
            _ = try await slowUseCase.prepareSwitch(
                candidate: candidateB,
                currentDetail: nil,
                currentChapter: currentChapter,
                currentChapterIndex: 0,
                currentOffset: 0,
                precheckContent: true,
                expectedSourceType: "text"
            )
            XCTFail("Expected SourceSwitchError.emptyChapterList when remaining budget expires")
        } catch let error as SourceSwitchError {
            guard case .emptyChapterList = error else {
                XCTFail("Unexpected SourceSwitchError: \(error)")
                return
            }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertLessThan(elapsed, 2.0)
        let slowCalls = await slowFallbackStub.chapterListCalls
        XCTAssertEqual(slowCalls, 2)
    }

    @MainActor
    func testCancelledSwitchOrContentPrecheckFailureDoesNotCommitSwitch() async throws {
        let cancelSourceID = "target-cancel-\(UUID().uuidString)"
        let failSourceID = "target-fail-\(UUID().uuidString)"
        let cancelTarget = Self.makeSource(alias: cancelSourceID, name: "取消目标源", sourceURL: "https://\(cancelSourceID).example")
        let failTarget = Self.makeSource(alias: failSourceID, name: "失败目标源", sourceURL: "https://\(failSourceID).example")
        let repo = MinimalSourceRepo(sources: [cancelTarget, failTarget])
        let gate = MinimalSearchGate()
        let cancelCandidate = AlternativeSource(
            sourceID: cancelSourceID,
            sourceName: "取消目标源",
            detailUrl: "https://\(cancelSourceID).example/book",
            weight: 0,
            sourceType: "text",
            bookName: "测试书名",
            author: "作者甲"
        )
        let failCandidate = AlternativeSource(
            sourceID: failSourceID,
            sourceName: "失败目标源",
            detailUrl: "https://\(failSourceID).example/book",
            weight: 0,
            sourceType: "text",
            bookName: "测试书名",
            author: "作者甲"
        )

        // 子场景 A：正文预检阶段取消，必须直接抛出 CancellationError 且不触发 commit
        let cancelStub = PrepareStageStub(chapterListSteps: [.succeed], contentStep: .park)
        let cancelSpy = CommitSpy()
        let cancelStore = Self.makeReaderStore(repo: repo, gate: gate, stageStub: cancelStub, commitSpy: cancelSpy)
        let switchTask = Task {
            try await cancelStore.switchToSource(cancelCandidate, preservedOffset: 0)
        }
        try await cancelStub.waitUntilContentStarted()
        switchTask.cancel()
        await cancelStub.cancelAllParked()
        do {
            _ = try await switchTask.value
            XCTFail("Expected CancellationError when source switch task is cancelled")
        } catch is CancellationError {
            // 期望透传 CancellationError，不被包装为 SourceSwitchError
        }
        let cancelCommits = await cancelSpy.callCount
        XCTAssertEqual(cancelCommits, 0)

        // 子场景 B：正文预检失败，抛出 unreadableContent 且不触发 commit
        let failStub = PrepareStageStub(
            chapterListSteps: [.succeed],
            contentStep: .fail(ReaderError.networkFailure("正文为空"))
        )
        let failSpy = CommitSpy()
        let failStore = Self.makeReaderStore(repo: repo, gate: gate, stageStub: failStub, commitSpy: failSpy)
        do {
            _ = try await failStore.switchToSource(failCandidate, preservedOffset: 0)
            XCTFail("Expected SourceSwitchError.unreadableContent when content precheck fails")
        } catch let error as SourceSwitchError {
            guard case .unreadableContent = error else {
                XCTFail("Unexpected SourceSwitchError: \(error)")
                return
            }
        }
        let failCommits = await failSpy.callCount
        XCTAssertEqual(failCommits, 0)
    }
}

// MARK: - Helpers & Doubles

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ initial: Value) { storage = initial }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); defer { lock.unlock() }; storage = newValue }
    }
}

private struct MinimalGateTimeoutError: Error {}

private actor MinimalSearchGate {
    enum Behavior: Sendable {
        case success(title: String, author: String?)
        case failure(Error)
        case gatedSuccess(title: String, author: String?)
    }

    private var behaviors: [String: Behavior] = [:]
    private var filterFlags: [String: Bool] = [:]
    private var startedWaiters: [String: (UUID, CheckedContinuation<Void, Error>)] = [:]
    private var startedSources: Set<String> = []
    private var parked: [String: (CheckedContinuation<Behavior, Never>, Behavior)] = [:]

    func configure(_ sourceID: String, behavior: Behavior) {
        behaviors[sourceID] = behavior
    }

    func observedFilterEnabled(_ sourceID: String) -> Bool? {
        filterFlags[sourceID]
    }

    func waitUntilStarted(_ sourceID: String) async throws {
        if startedSources.remove(sourceID) != nil { return }
        let token = UUID()
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            await self?.timeoutWaiter(sourceID: sourceID, token: token)
        }
        defer { timeoutTask.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            startedWaiters[sourceID] = (token, continuation)
        }
    }

    private func timeoutWaiter(sourceID: String, token: UUID) {
        guard let (entryToken, continuation) = startedWaiters[sourceID], entryToken == token else { return }
        startedWaiters.removeValue(forKey: sourceID)
        continuation.resume(throwing: MinimalGateTimeoutError())
    }

    func resume(_ sourceID: String) {
        if let (continuation, behavior) = parked.removeValue(forKey: sourceID) {
            continuation.resume(returning: behavior)
        }
    }

    func execute(source: NormalizedBookSource) async throws -> ([SearchBookItem], SourceRunReport) {
        filterFlags[source.alias] = XBSSearchKeywordFilter.isEnabled
        let behavior = behaviors[source.alias] ?? .failure(ReaderError.networkFailure("unconfigured"))
        switch behavior {
        case .success(let title, let author):
            return Self.makeResult(source: source, title: title, author: author)
        case .failure(let error):
            throw error
        case .gatedSuccess:
            let resolved = await withCheckedContinuation { continuation in
                parked[source.alias] = (continuation, behavior)
                if let (_, waiter) = startedWaiters.removeValue(forKey: source.alias) {
                    waiter.resume()
                } else {
                    startedSources.insert(source.alias)
                }
            }
            try Task.checkCancellation()
            if case .gatedSuccess(let title, let author) = resolved {
                return Self.makeResult(source: source, title: title, author: author)
            }
            throw ReaderError.storageFailure("unexpected")
        }
    }

    private static func makeResult(source: NormalizedBookSource, title: String, author: String?) -> ([SearchBookItem], SourceRunReport) {
        let item = SearchBookItem(
            sourceID: source.alias,
            sourceName: source.sourceName,
            sourceType: "text",
            weight: 0,
            bookName: title,
            author: author,
            detailUrl: "https://\(source.alias).example/book",
            url: "https://\(source.alias).example/book",
            cover: nil,
            desc: nil,
            category: nil,
            status: nil,
            lastChapterTitle: "最新章",
            wordCount: nil
        )
        let report = SourceRunReport(
            sourceID: source.alias,
            sourceName: source.sourceName,
            actionID: "searchBook",
            success: true,
            runtimeEngine: "legado",
            requestURL: nil,
            message: nil,
            elapsedMs: 10
        )
        return ([item], report)
    }
}

private struct MinimalRunner: SourceActionRunning {
    let gate: MinimalSearchGate
    let stageStub: PrepareStageStub?

    func runSearch(source: NormalizedBookSource, keyword: String, page: Int) async throws -> ([SearchBookItem], SourceRunReport) {
        try await gate.execute(source: source)
    }

    func runBookWorld(source: NormalizedBookSource, category: String, filterKey: String?, filterValue: String?, extraFilters: [String: String], actionOverride: NormalizedSourceAction?, pageIndex: Int) async throws -> ([SearchBookItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runBookDetail(source: NormalizedBookSource, inputURL: String, book: [String: String]) async throws -> (BookDetailModel, SourceRunReport) {
        guard let stageStub else { throw ReaderError.storageFailure("unused") }
        return try await stageStub.runDetail(source: source)
    }

    func runChapterList(source: NormalizedBookSource, inputURL: String, book: [String: String], runPreUpdateJs: Bool) async throws -> ([ChapterItem], SourceRunReport) {
        guard let stageStub else { throw ReaderError.storageFailure("unused") }
        return try await stageStub.runChapterList(source: source)
    }

    func runChapterContent(source: NormalizedBookSource, inputURL: String, maxPageCount: Int, nextChapterURL: String?, chapterTitle: String?, book: [String: String]) async throws -> (ChapterContentModel, SourceRunReport) {
        guard let stageStub else { throw ReaderError.storageFailure("unused") }
        return try await stageStub.runChapterContent(source: source)
    }

    func runChapterReviews(source: NormalizedBookSource, chapterURL: String, title: String?, nextChapterURL: String?) async throws -> ([LegadoChapterReviewItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }
}

private actor PrepareStageStub {
    enum Step: Sendable {
        case succeed
        case fail(Error)
        case sleepThenFail(nanoseconds: UInt64, error: Error)
        case park
    }

    private let chapterListSteps: [Step]
    private let contentStep: Step
    private(set) var chapterListCalls = 0
    private var parked: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var contentStarted = false
    private var contentStartedWaiters: [(UUID, CheckedContinuation<Void, Error>)] = []

    init(chapterListSteps: [Step], contentStep: Step = .succeed) {
        self.chapterListSteps = chapterListSteps
        self.contentStep = contentStep
    }

    func runDetail(source: NormalizedBookSource) async throws -> (BookDetailModel, SourceRunReport) {
        let detail = BookDetailModel(
            sourceID: source.alias,
            sourceName: source.sourceName,
            title: "测试书名",
            bookName: "测试书名",
            author: "作者甲",
            chapterListUrl: "https://\(source.alias).example/toc",
            url: "https://\(source.alias).example/book"
        )
        let report = SourceRunReport(
            sourceID: source.alias, sourceName: source.sourceName, actionID: "bookDetail",
            success: true, runtimeEngine: "legado", requestURL: nil, message: nil, elapsedMs: 5
        )
        return (detail, report)
    }

    func runChapterList(source: NormalizedBookSource) async throws -> ([ChapterItem], SourceRunReport) {
        let idx = chapterListCalls
        chapterListCalls += 1
        let step = idx < chapterListSteps.count ? chapterListSteps[idx] : .succeed
        switch step {
        case .succeed:
            let chapters = [
                ChapterItem(sourceID: source.alias, title: "第一章", url: "https://\(source.alias).example/ch1", index: 0)
            ]
            let report = SourceRunReport(
                sourceID: source.alias, sourceName: source.sourceName, actionID: "chapterList",
                success: true, runtimeEngine: "legado", requestURL: nil, message: nil, elapsedMs: 5
            )
            return (chapters, report)
        case .fail(let error):
            throw error
        case .sleepThenFail(let nanoseconds, let error):
            try await Task.sleep(nanoseconds: nanoseconds)
            throw error
        case .park:
            try await parkUntilCancelled()
            throw CancellationError()
        }
    }

    func runChapterContent(source: NormalizedBookSource) async throws -> (ChapterContentModel, SourceRunReport) {
        contentStarted = true
        for (_, waiter) in contentStartedWaiters {
            waiter.resume()
        }
        contentStartedWaiters.removeAll()

        switch contentStep {
        case .succeed:
            let body = "清晨的薄雾还未散去，远处的钟楼敲响了第一声报时，石板路上泛着微微的湿意与淡淡的青草气息，行人与车马渐渐开始穿梭在街巷之间，一切都显得格外宁静而真实。\n\n少年站在巷口的旧书摊前翻开那本泛黄的笔记本，纸页间记录着昨晚尚未解开的线索与去向。他将笔记本仔细收进外套内袋，沿着长街缓步走向城东的车站，准备在天亮之前赶上第一班列车。"
            let content = ChapterContentModel(
                sourceID: source.alias, title: "第一章", rawContent: body,
                cleanContent: body, nextPageUrl: nil, finalURL: nil
            )
            let report = SourceRunReport(
                sourceID: source.alias, sourceName: source.sourceName, actionID: "chapterContent",
                success: true, runtimeEngine: "legado", requestURL: nil, message: nil, elapsedMs: 5
            )
            return (content, report)
        case .fail(let error):
            throw error
        case .sleepThenFail(let nanoseconds, let error):
            try await Task.sleep(nanoseconds: nanoseconds)
            throw error
        case .park:
            try await parkUntilCancelled()
            throw CancellationError()
        }
    }

    func waitUntilContentStarted() async throws {
        if contentStarted { return }
        let token = UUID()
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            await self?.timeoutContentWaiter(token: token)
        }
        defer { timeoutTask.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            contentStartedWaiters.append((token, continuation))
        }
    }

    private func timeoutContentWaiter(token: UUID) {
        if let idx = contentStartedWaiters.firstIndex(where: { $0.0 == token }) {
            let entry = contentStartedWaiters.remove(at: idx)
            entry.1.resume(throwing: MinimalGateTimeoutError())
        }
    }

    func cancelAllParked() {
        for (_, continuation) in parked {
            continuation.resume(throwing: CancellationError())
        }
        parked.removeAll()
    }

    private func resumeParked(id: UUID) {
        if let continuation = parked.removeValue(forKey: id) {
            continuation.resume(throwing: CancellationError())
        }
    }

    private func parkUntilCancelled() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    parked[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.resumeParked(id: id) }
        }
    }
}

private actor CommitSpy: CommitPreparedSourceSwitchUseCaseProtocol {
    private(set) var callCount = 0

    func execute(request: SourceSwitchCommitRequest) async throws -> SourceSwitchCommitResult {
        callCount += 1
        throw ReaderError.storageFailure("unused in spy")
    }
}

private actor MinimalProgressRepo: ProgressRepositoryProtocol {
    func fetch(bookID: String) async throws -> ReadingProgressEntry? { nil }
    func fetchAll(limit: Int) async throws -> [ReadingProgressEntry] { [] }
    func save(_ entry: ReadingProgressEntry) async throws {}
    func remove(bookID: String) async throws {}
    func count() async throws -> Int { 0 }
}

private actor MinimalExtraRepo: BookExtraRepositoryProtocol {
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

private actor MinimalSourceRepo: SourceRepositoryProtocol {
    private let sources: [StoredSource]
    init(sources: [StoredSource]) { self.sources = sources }
    func upsert(_ storedSource: StoredSource) async throws -> Bool { true }
    func fetchAll() async throws -> [StoredSource] { sources }
    func fetchEnabled() async throws -> [StoredSource] { sources.filter(\.normalized.isEnabled) }
    func fetchEnabledForExecution() async throws -> [StoredSource] { sources.filter(\.normalized.isEnabled) }
    func fetchSource(alias: String) async throws -> StoredSource? { sources.first { $0.alias == alias } }
    func resolveExecutionSource(alias: String) async throws -> StoredSource? { sources.first { $0.alias == alias } }
    func disableSource(_ alias: String) async throws {}
    func deleteSource(_ alias: String) async throws {}
}

private actor MinimalCacheRepo: CacheRepositoryProtocol {
    func fetch(sourceID: String, chapterURL: String) async throws -> ChapterCacheEntry? { nil }
    func cachedChapterIDs(sourceID: String, chapterIDs: [String]) async throws -> Set<String> { [] }
    func save(_ entry: ChapterCacheEntry) async throws {}
    func remove(sourceID: String, chapterURL: String) async throws {}
    func fetchChapterList(sourceID: String, chapterListURL: String) async throws -> ChapterListCacheEntry? { nil }
    func saveChapterList(_ entry: ChapterListCacheEntry) async throws {}
    func saveChapterList(_ entry: ChapterListCacheEntry, expectingRawJSON: String?) async throws {}
}

private extension SourceSwitchMinimalTests {
    static func makeSource(alias: String, name: String, sourceURL: String) -> StoredSource {
        let searchAction = SourceAction(
            actionID: "searchBook", parserID: "Legado", host: nil, httpHeaders: nil, validConfig: nil,
            responseFormatType: "json", responseDecryptType: nil, jsParser: nil, requestInfo: "",
            list: nil, bookName: nil, title: nil, detailUrl: nil, url: nil, author: nil, cover: nil,
            desc: nil, cat: nil, status: nil, lastChapterTitle: nil, updateTime: nil, chapterListUrl: nil,
            content: nil, nextPageUrl: nil, moreKeys: nil
        )
        let normSearch = NormalizedSourceAction(
            actionID: "searchBook", parserID: "Legado", host: "", httpHeaders: [:], validConfig: nil,
            responseFormatType: "json", responseDecryptType: nil, jsParser: nil, requestInfo: "",
            list: nil, bookName: nil, title: nil, detailUrl: nil, url: nil, author: nil, cover: nil,
            desc: nil, cat: nil, status: nil, lastChapterTitle: nil, updateTime: nil, chapterListUrl: nil,
            content: nil, nextPageUrl: nil, moreKeys: [:]
        )
        let bookSource = BookSource(
            sourceName: name, sourceUrl: sourceURL, sourceGroup: nil, sourceType: "text",
            enable: 1, weight: "0", miniAppVersion: nil, lastModifyTime: nil, httpHeaders: nil,
            searchBook: searchAction, bookDetail: searchAction, chapterList: searchAction,
            chapterContent: searchAction, bookWorld: nil, legadoSource: nil, loginUrl: nil
        )
        let normalized = NormalizedBookSource(
            alias: alias, sourceName: name, sourceUrl: sourceURL, sourceType: "text",
            isEnabled: true, weight: 0, miniAppVersion: nil, lastModifyTime: nil, httpHeaders: [:],
            searchBook: normSearch, bookDetail: normSearch, chapterList: normSearch,
            chapterContent: normSearch, bookWorld: [:], ruleEngine: "legado", legadoSource: nil
        )
        return StoredSource(
            alias: alias, rawJSON: "{}", importedAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000), source: bookSource, normalized: normalized
        )
    }

    static func makeSwitchUseCase(
        repo: MinimalSourceRepo,
        gate: MinimalSearchGate,
        cache: SourceCandidatesCache? = nil,
        stageStub: PrepareStageStub? = nil,
        chapterListBudget: TimeInterval = SourceSwitchStageTimeout.chapterList
    ) -> SwitchBookSourceUseCase {
        let runner = MinimalRunner(gate: gate, stageStub: stageStub)
        let cacheRepo = MinimalCacheRepo()
        return SwitchBookSourceUseCase(
            fetchBookDetailUseCase: FetchBookDetailUseCase(sourceRepository: repo, runner: runner),
            fetchChapterListUseCase: FetchChapterListUseCase(sourceRepository: repo, cacheRepository: cacheRepo, runner: runner),
            fetchChapterContentUseCase: FetchChapterContentUseCase(
                environment: .current, sourceRepository: repo, cacheRepository: cacheRepo,
                runner: runner, contentCleaner: ContentCleaner()
            ),
            searchBooksUseCase: SearchBooksUseCase(
                environment: .current, sourceRepository: repo, runner: runner, deduplicator: SearchResultDeduplicator()
            ),
            sourceRepository: repo,
            candidatesCache: cache,
            chapterListBudget: chapterListBudget
        )
    }

    @MainActor
    static func makeReaderStore(
        repo: MinimalSourceRepo,
        gate: MinimalSearchGate,
        stageStub: PrepareStageStub,
        commitSpy: CommitSpy
    ) -> ReaderStore {
        let runner = MinimalRunner(gate: gate, stageStub: stageStub)
        let cacheRepo = MinimalCacheRepo()
        let progressRepo = MinimalProgressRepo()
        let extraRepo = MinimalExtraRepo()
        let switchUC = makeSwitchUseCase(repo: repo, gate: gate, stageStub: stageStub)
        let chapter = ChapterItem(sourceID: "origin", title: "第一章", url: "https://origin.example/1", index: 0)
        return ReaderStore(
            bookID: "book-1",
            bookTitle: "测试书名",
            bookAuthor: "作者甲",
            sourceType: "text",
            chapter: chapter,
            chapters: [chapter],
            searchBooksUseCase: SearchBooksUseCase(
                environment: .current, sourceRepository: repo, runner: runner, deduplicator: SearchResultDeduplicator()
            ),
            fetchBookDetailUseCase: FetchBookDetailUseCase(sourceRepository: repo, runner: runner),
            fetchChapterListUseCase: FetchChapterListUseCase(sourceRepository: repo, cacheRepository: cacheRepo, runner: runner),
            fetchChapterContentUseCase: FetchChapterContentUseCase(
                environment: .current, sourceRepository: repo, cacheRepository: cacheRepo,
                runner: runner, contentCleaner: ContentCleaner()
            ),
            saveReadingProgressUseCase: SaveReadingProgressUseCase(progressRepository: progressRepo, coverStore: CoverStore()),
            progressRepository: progressRepo,
            bookExtraRepository: extraRepo,
            restoreSavedProgress: false,
            switchBookSourceUseCase: switchUC,
            commitPreparedSourceSwitchUseCase: commitSpy
        )
    }

    func testChapterURLIdentityRetainsRequestOptions() {
        // Strict identity keeps request-semantic options: same path with
        // different POST bodies is a different chapter/catalog page.
        XCTAssertFalse(chapterURLMatches(
            "https://example.com/book/1.html,{\"method\":\"POST\",\"body\":\"page=1\"}",
            "https://example.com/book/1.html,{\"method\":\"POST\",\"body\":\"page=2\"}"
        ))
        XCTAssertFalse(chapterURLMatches(
            "https://example.com/book/1.html,{\"type\":\"qdreader\"}",
            "https://example.com/book/1.html"
        ))
        XCTAssertTrue(chapterURLMatches(
            "https://example.com/book/1.html,{\"method\":\"POST\",\"body\":\"page=1\"}",
            "https://example.com/book/1.html,{\"method\":\"POST\",\"body\":\"page=1\"}"
        ))
        // A comma inside the URL itself is not an options suffix.
        XCTAssertFalse(chapterURLMatches(
            "https://example.com/book/1,2.html",
            "https://example.com/book/1.html"
        ))
    }

    func testLegacyProgressFallbackRequiresUnambiguousChapter() {
        let only = ChapterItem(
            sourceID: "origin", title: "第一章",
            url: "https://example.com/book/1.html,{\"type\":\"qdreader\"}", index: 0)
        let snapshot = ChapterCatalogSnapshot(chapters: [only])
        // Legacy progress lost the suffix: unambiguous, so it relocates.
        XCTAssertEqual(
            snapshot.firstProgressMatch(url: "https://example.com/book/1.html", title: "", includingEmptyURL: false)?.url,
            only.url
        )
        XCTAssertEqual(snapshot.legacyProgressURLMatch("https://example.com/book/1.html")?.url, only.url)

        // Same path distinguished only by POST body: stripped identity is
        // ambiguous, legacy fallback must not guess.
        let page1 = ChapterItem(
            sourceID: "origin", title: "目录一",
            url: "https://example.com/catalog,{\"method\":\"POST\",\"body\":\"page=1\"}", index: 0)
        let page2 = ChapterItem(
            sourceID: "origin", title: "目录二",
            url: "https://example.com/catalog,{\"method\":\"POST\",\"body\":\"page=2\"}", index: 1)
        let ambiguous = ChapterCatalogSnapshot(chapters: [page1, page2])
        XCTAssertNil(ambiguous.legacyProgressURLMatch("https://example.com/catalog"))
        XCTAssertNil(ambiguous.firstProgressMatch(url: "https://example.com/catalog", title: "", includingEmptyURL: false))
        // Catalog pagination: page=2 on the same path is not a known
        // chapter just because page=1 was seen.
        let next = ChapterListPaginationResolver.nextURL(
            from: [page2.url],
            currentURL: page1.url,
            visited: [ChapterListPaginationResolver.visitedKey(for: page1.url)],
            knownChapterURLs: [normalizedChapterURLMatchText(page1.url)]
        )
        XCTAssertEqual(next, page2.url)
        // Strict progress still matches its own page exactly.
        XCTAssertEqual(
            ambiguous.firstProgressMatch(url: page2.url, title: "", includingEmptyURL: false)?.url,
            page2.url
        )
    }

    func testLegacyProgressFallbackRejectsRetainedDifferentOptions() {
        // Saved progress retains complete options for page=1, but the
        // refreshed catalog only has the same path with page=2. The
        // stripped key is unique here, yet this is a different request,
        // not legacy progress that lost its suffix: no fallback match,
        // so ReaderStore keeps the current reading position.
        let page2 = ChapterItem(
            sourceID: "origin", title: "目录二",
            url: "https://example.com/catalog,{\"method\":\"POST\",\"body\":\"page=2\"}", index: 0)
        let snapshot = ChapterCatalogSnapshot(chapters: [page2])
        let savedPage1 = "https://example.com/catalog,{\"method\":\"POST\",\"body\":\"page=1\"}"
        XCTAssertNil(snapshot.legacyProgressURLMatch(savedPage1))
        XCTAssertNil(snapshot.firstProgressMatch(url: savedPage1, title: "", includingEmptyURL: false))
        // Same for a retained type-only suffix that no longer matches.
        let typed = ChapterItem(
            sourceID: "origin", title: "第一章",
            url: "https://example.com/book/1.html,{\"type\":\"other\"}", index: 0)
        let typedSnapshot = ChapterCatalogSnapshot(chapters: [typed])
        XCTAssertNil(typedSnapshot.legacyProgressURLMatch(
            "https://example.com/book/1.html,{\"type\":\"qdreader\"}"))
        // Progress that really lost the suffix still relocates.
        XCTAssertEqual(
            snapshot.legacyProgressURLMatch("https://example.com/catalog")?.url,
            page2.url
        )
    }

}
