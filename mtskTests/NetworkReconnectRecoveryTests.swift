//
//  NetworkReconnectRecoveryTests.swift
//  mtskTests
//
//  覆盖断网重连恢复（N1–N2）：
//  - ReaderChapterFailureTracker 冷却到期后解除抑制，允许再次加载；
//  - 网络路径变化清理 TLS/响应活跃记录后，停滞连接策略可触发恢复且稳态慢主机仍受保护；
//  - 离线错误快速识别与 forceRefresh 绕过在飞请求合并。
//

import Foundation
import XCTest
@testable import mtsk

@MainActor
final class NetworkReconnectRecoveryTests: XCTestCase {
    func testFailureTrackerExpiresAfterCooldownAndAllowsRetry() {
        var tracker = ReaderChapterFailureTracker()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        for _ in 0..<ReaderChapterFailureTracker.maxNetworkFailuresBeforeCooldown {
            tracker.recordFailure(key: "ch-1", category: "networkFailure", now: t0)
        }
        XCTAssertTrue(tracker.shouldSuppressAutomaticLoad(key: "ch-1", now: t0.addingTimeInterval(60)))
        XCTAssertFalse(tracker.shouldSuppressAutomaticLoad(key: "ch-1", now: t0.addingTimeInterval(ReaderChapterFailureTracker.cooldownDuration + 1)))
    }

    func testStalledConnectionPolicyClearsOnNetworkPathChangeAndProtectsSlowHosts() {
        let url = URL(string: "https://example.com/ch2")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let startedAt = t0.addingTimeInterval(10)
        let checkedAt = startedAt.addingTimeInterval(LegadoStalledConnectionPolicy.stallInterval)

        // Stable path with recent response protects slow servers.
        XCTAssertFalse(LegadoStalledConnectionPolicy.shouldRetry(
            url: url, startedAt: startedAt, now: checkedAt,
            lastHandshake: nil, lastResponse: t0, timeout: 60
        ))

        // After network change clears tlsActivity, stall recovery triggers.
        let tracker = LegadoTLSActivityTracker()
        tracker.recordResponse(host: "example.com", at: t0)
        tracker.clearAll()
        XCTAssertNil(tracker.lastResponse(host: "example.com"))
        XCTAssertTrue(LegadoStalledConnectionPolicy.shouldRetry(
            url: url, startedAt: startedAt, now: checkedAt,
            lastHandshake: tracker.lastHandshake(host: "example.com"),
            lastResponse: tracker.lastResponse(host: "example.com"),
            timeout: 60
        ))

        let monitor = NetworkPathGenerationMonitor(startsSystemMonitor: false)
        var observed: [(UInt64, Bool)] = []
        let observerID = monitor.addObserver { gen, satisfied in
            observed.append((gen, satisfied))
        }
        defer { monitor.removeObserver(observerID) }
        monitor.notifyPathChangeForTesting(isSatisfied: true, interfaceMask: 1) // initial baseline
        monitor.notifyPathChangeForTesting(isSatisfied: true, interfaceMask: 1) // duplicate ignored
        monitor.notifyPathChangeForTesting(isSatisfied: false, interfaceMask: 0) // disconnect
        monitor.notifyPathChangeForTesting(isSatisfied: true, interfaceMask: 2) // reconnect on cellular
        XCTAssertEqual(monitor.currentGeneration, 2)
        XCTAssertEqual(observed.count, 2)
        XCTAssertEqual(observed[0].1, false)
        XCTAssertEqual(observed[1].1, true)
    }

    func testOfflineDetectionAndForceRefreshBypassHelpers() async {
        XCTAssertTrue(ReaderStore.isOfflineError(URLError(.notConnectedToInternet)))
        XCTAssertTrue(ReaderStore.isOfflineError(URLError(.dataNotAllowed)))
        XCTAssertFalse(ReaderStore.isOfflineError(URLError(.timedOut)))

        let descriptor = makeDescriptor(url: "https://example.com/chapter-2", cacheTime: 60, sourceConcurrencyKey: "src-bypass")
        XCTAssertFalse(ResponseLoadContext.effectiveBypassesInFlightCoalescing(for: descriptor))
        let bypassed = await ResponseLoadContext.withForceRefreshBypass(
            sourceID: "src-bypass",
            url: descriptor.url
        ) {
            ResponseLoadContext.effectiveBypassesInFlightCoalescing(for: descriptor)
        }
        XCTAssertTrue(bypassed)
        XCTAssertFalse(ResponseLoadContext.effectiveBypassesInFlightCoalescing(for: descriptor))
    }

    func testReconnectIsolatesInFlightAndPreventsStaleCacheOverwrite() async throws {
        defer { MockReconnectURLProtocol.reset() }
        let targetURL = "https://reconnect-test.example/chapter-1"
        let firstStarted = expectation(description: "first request entered transport")
        let secondStarted = expectation(description: "second request bypassed stale in-flight")
        let firstRelease = DispatchSemaphore(value: 0)
        MockReconnectURLProtocol.setHandler { request, callNumber in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/plain; charset=utf-8"]
            )!
            if callNumber == 1 {
                firstStarted.fulfill()
                _ = firstRelease.wait(timeout: .now() + 5)
                return (response, Data("OLD_CONTENT".utf8))
            }
            secondStarted.fulfill()
            return (response, Data("NEW_CONTENT".utf8))
        }

        let monitor = NetworkPathGenerationMonitor(startsSystemMonitor: false)
        monitor.notifyPathChangeForTesting(isSatisfied: true, interfaceMask: 1) // baseline gen 0
        let cache = ResponseRuntimeCache()
        let limiter = HTTPHostConcurrencyLimiter()
        let inFlight = ResponseInFlightLoadStore(hostLimiter: limiter)
        let config = ResponseLoader.sharedHTTPSessionConfiguration(timeout: 10)
        config.protocolClasses = [MockReconnectURLProtocol.self]
        let stubSession = URLSession(configuration: config)
        defer { stubSession.invalidateAndCancel() }
        let logger = AppLogger()
        let loader = ResponseLoader(
            environment: .current,
            logger: logger,
            webViewRunner: WebViewRunner(environment: .current, logger: logger),
            sharedHTTPSession: stubSession,
            cache: cache,
            hostConcurrencyLimiter: limiter,
            inFlightLoads: inFlight,
            pathMonitor: monitor
        )
        let descriptor = makeDescriptor(url: targetURL, cacheTime: 60, sourceConcurrencyKey: "src-reconnect")

        let staleTask = Task { try await loader.load(descriptor) }
        await fulfillment(of: [firstStarted], timeout: 3)

        // Disconnect and reconnect bumps generation past stale request A.
        monitor.notifyPathChangeForTesting(isSatisfied: false, interfaceMask: 0)
        monitor.notifyPathChangeForTesting(isSatisfied: true, interfaceMask: 2)

        let freshResponse = try await loader.load(descriptor)
        await fulfillment(of: [secondStarted], timeout: 3)
        XCTAssertEqual(freshResponse.text, "NEW_CONTENT")

        // Release stale request A after B has already stored NEW_CONTENT.
        firstRelease.signal()
        let staleResponse = try await staleTask.value
        XCTAssertEqual(staleResponse.text, "OLD_CONTENT")

        // Subsequent read hits cache and still returns NEW_CONTENT (not overwritten by A).
        let cachedAfterStale = try await loader.load(descriptor)
        XCTAssertEqual(cachedAfterStale.text, "NEW_CONTENT")
        XCTAssertEqual(MockReconnectURLProtocol.callCount, 2)

        // Valid cached entry stays readable across another interface switch.
        monitor.notifyPathChangeForTesting(isSatisfied: true, interfaceMask: 1)
        let cachedAfterSwitch = try await loader.load(descriptor)
        XCTAssertEqual(cachedAfterSwitch.text, "NEW_CONTENT")
        XCTAssertEqual(MockReconnectURLProtocol.callCount, 2)
    }

    func testSameGenerationStaleResponseCannotOverwriteNewerCache() async {
        let cache = ResponseRuntimeCache()
        let url = "https://reconnect-test.example/same-gen"
        let stale = makeLoadedResponse(finalURL: url, text: "OLD")
        let fresh = makeLoadedResponse(finalURL: url, text: "NEW")

        await cache.store(fresh, key: "k", ttl: 60, version: ResponseCacheVersion(networkGeneration: 1, sequence: 2))
        await cache.store(stale, key: "k", ttl: 60, version: ResponseCacheVersion(networkGeneration: 1, sequence: 1))

        let cached = await cache.fetch(key: "k")
        XCTAssertEqual(cached?.text, "NEW")
    }

    func testHostLimiterForegroundPromotionWorksBeforeAndAfterRegistration() async throws {
        let limiter = HTTPHostConcurrencyLimiter()
        let host = "promo.example"
        let occupiedPrefetch = UUID()
        try await limiter.acquirePermit(host: host, limit: 2, mode: .prefetch, permitID: occupiedPrefetch)

        // 1) Register first, promote second: queued prefetch immediately takes the idle foreground slot.
        let queuedID = UUID()
        let queuedGranted = expectation(description: "queued prefetch promoted to foreground")
        let queuedTask = Task {
            try await limiter.acquirePermit(host: host, limit: 2, mode: .prefetch, permitID: queuedID)
            queuedGranted.fulfill()
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        await limiter.promoteWaiter(host: host, id: queuedID)
        await fulfillment(of: [queuedGranted], timeout: 2)
        try await queuedTask.value
        await limiter.releasePermit(id: queuedID)

        // 2) Promote first, register second: pending promotion upgrades acquirePermit to foreground immediately.
        let prePromotedID = UUID()
        await limiter.promoteWaiter(host: host, id: prePromotedID)
        try await limiter.acquirePermit(host: host, limit: 2, mode: .prefetch, permitID: prePromotedID)
        await limiter.releasePermit(id: prePromotedID)

        // 3) Coalescing store upgrades mode before registerHostWaiter executes.
        let store = ResponseInFlightLoadStore(hostLimiter: limiter)
        let loadID = UUID()
        let blocker = Task { () -> LoadedResponse in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            return makeLoadedResponse(finalURL: "https://\(host)/1", text: "")
        }
        defer { blocker.cancel() }
        _ = await store.task(for: "key-1", mode: .prefetch, proposedID: loadID) { blocker }
        _ = await store.task(for: "key-1", mode: .foreground) { blocker }
        let resolvedMode = await store.registerHostWaiter(
            key: "key-1",
            loadID: loadID,
            host: host,
            waiterID: UUID(),
            fallbackMode: .prefetch
        )
        XCTAssertEqual(resolvedMode, .foreground)
        await store.remove(key: "key-1", loadID: loadID)
        await limiter.releasePermit(id: occupiedPrefetch)
    }

    func testChapterEntryReconnectIsolatesInFlightAndProtectsPersistedCache() async throws {
        let sourceID = "src-entry"
        let bookURL = "https://entry-test.example/book/1"
        let chapter1 = ChapterItem(sourceID: sourceID, title: "第一章", url: "https://entry-test.example/ch/1", bookUrl: bookURL, index: 0)
        let chapter2 = ChapterItem(sourceID: sourceID, title: "第二章", url: "https://entry-test.example/ch/2", bookUrl: bookURL, index: 1)
        let monitor = NetworkPathGenerationMonitor(startsSystemMonitor: false)
        monitor.notifyPathChangeForTesting(isSatisfied: true, interfaceMask: 1) // baseline gen 0

        let cacheRepo = EntryCacheRepoStub()
        let runner = EntryChapterRunnerStub()
        let inFlightStore = SharedAsyncRequestStore<(ChapterContentModel, SourceRunReport)>(failureTTL: 0)
        let coordinator = ReaderChapterLoadCoordinator(pathMonitor: monitor)
        let useCase = FetchChapterContentUseCase(
            environment: .current,
            sourceRepository: EntrySourceRepoStub(source: makeStoredSource(alias: sourceID)),
            cacheRepository: cacheRepo,
            runner: runner,
            contentCleaner: ContentCleaner(),
            pathMonitor: monitor,
            inFlightStore: inFlightStore
        )

        let loadContent: @Sendable (ReaderChapterLoadRequest) async throws -> ChapterContentModel = { req in
            let (content, _) = try await useCase.execute(
                sourceID: req.chapter.sourceID,
                chapterURL: req.chapter.url,
                nextChapterURL: req.nextChapterURL,
                forceRefresh: req.forceRefresh,
                chapterTitle: req.chapter.title,
                bookContext: req.bookContext,
                validateReadability: false
            )
            return content
        }
        let makeRequest: (ChapterItem, String) -> ReaderChapterLoadRequest = { chapter, cacheKey in
            ReaderChapterLoadRequest(
                bookID: "\(sourceID)::\(bookURL)",
                chapter: chapter,
                chapterIndex: chapter.index,
                cacheKey: cacheKey,
                nextChapterURL: nil,
                bookContext: ["bookUrl": bookURL],
                loadMode: .foreground,
                forceRefresh: false,
                requestID: UUID()
            )
        }

        // 1) Old request A suspends on gen 0.
        let ch1Key = "ch1-key"
        let staleTask = Task { try await coordinator.load(makeRequest(chapter1, ch1Key), loader: loadContent) }
        try await runner.waitUntilStarted(callNumber: 1)

        // Disconnect & reconnect advances generation to 2.
        monitor.notifyPathChangeForTesting(isSatisfied: false, interfaceMask: 0)
        monitor.notifyPathChangeForTesting(isSatisfied: true, interfaceMask: 2)

        // 2) Normal load B bypasses stale A in both coordinator and use case.
        let freshTask = Task { try await coordinator.load(makeRequest(chapter1, ch1Key), loader: loadContent) }
        try await runner.waitUntilStarted(callNumber: 2)
        await runner.complete(callNumber: 2, sourceID: sourceID, url: chapter1.url, text: "重连后的新章节正文内容。")
        let freshContent = try await freshTask.value
        XCTAssertEqual(freshContent.cleanContent, "重连后的新章节正文内容。")

        // 3) Stale load A finishes late; memory and persisted caches keep NEW content.
        await runner.complete(callNumber: 1, sourceID: sourceID, url: chapter1.url, text: "断网前的旧章节正文内容。")
        _ = try await staleTask.value
        XCTAssertEqual(coordinator.readyContent(cacheKey: ch1Key)?.cleanContent, "重连后的新章节正文内容。")
        let persisted = try await cacheRepo.fetch(sourceID: sourceID, chapterURL: chapter1.url, bookURL: bookURL)
        XCTAssertEqual(persisted?.cleanContent, "重连后的新章节正文内容。")
        let countAfterReconnect = await runner.totalCalls
        XCTAssertEqual(countAfterReconnect, 2)

        // 4) Steady-state same-generation loads share one fetch; cancelling one preserves the other.
        let ch2Key = "ch2-key"
        let sharedTask1 = Task { try await coordinator.load(makeRequest(chapter2, ch2Key), loader: loadContent) }
        try await runner.waitUntilStarted(callNumber: 3)
        let sharedTask2 = Task { try await coordinator.load(makeRequest(chapter2, ch2Key), loader: loadContent) }
        try await Task.sleep(nanoseconds: 20_000_000)
        sharedTask1.cancel()
        await runner.complete(callNumber: 3, sourceID: sourceID, url: chapter2.url, text: "稳态共享章节正文内容。")
        let sharedResult = try await sharedTask2.value
        XCTAssertEqual(sharedResult.cleanContent, "稳态共享章节正文内容。")
        let finalCallCount = await runner.totalCalls
        XCTAssertEqual(finalCallCount, 3)
    }

    private func makeStoredSource(alias: String) -> StoredSource {
        let action = SourceAction(
            actionID: "chapterContent", parserID: "Legado", host: nil, httpHeaders: nil, validConfig: nil,
            responseFormatType: "html", responseDecryptType: nil, jsParser: nil, requestInfo: "",
            list: nil, bookName: nil, title: nil, detailUrl: nil, url: nil, author: nil, cover: nil,
            desc: nil, cat: nil, status: nil, lastChapterTitle: nil, updateTime: nil, chapterListUrl: nil,
            content: nil, nextPageUrl: nil, moreKeys: nil
        )
        let normAction = NormalizedSourceAction(
            actionID: "chapterContent", parserID: "Legado", host: "", httpHeaders: [:], validConfig: nil,
            responseFormatType: "html", responseDecryptType: nil, jsParser: nil, requestInfo: "",
            list: nil, bookName: nil, title: nil, detailUrl: nil, url: nil, author: nil, cover: nil,
            desc: nil, cat: nil, status: nil, lastChapterTitle: nil, updateTime: nil, chapterListUrl: nil,
            content: nil, nextPageUrl: nil, moreKeys: [:]
        )
        let bookSource = BookSource(
            sourceName: "入口测试源", sourceUrl: "https://entry-test.example", sourceGroup: nil, sourceType: "text",
            enable: 1, weight: "0", miniAppVersion: nil, lastModifyTime: nil, httpHeaders: nil,
            searchBook: action, bookDetail: action, chapterList: action, chapterContent: action,
            bookWorld: nil, legadoSource: nil, loginUrl: nil
        )
        let normalized = NormalizedBookSource(
            alias: alias, sourceName: "入口测试源", sourceUrl: "https://entry-test.example", sourceType: "text",
            isEnabled: true, weight: 0, miniAppVersion: nil, lastModifyTime: nil, httpHeaders: [:],
            searchBook: normAction, bookDetail: normAction, chapterList: normAction, chapterContent: normAction,
            bookWorld: [:], ruleEngine: "legado", legadoSource: nil
        )
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        return StoredSource(alias: alias, rawJSON: "{}", importedAt: now, updatedAt: now, source: bookSource, normalized: normalized)
    }

    private func makeDescriptor(url: String, cacheTime: TimeInterval, sourceConcurrencyKey: String) -> RequestDescriptor {
        RequestDescriptor(
            url: url,
            method: .get,
            headers: [:],
            queryItems: [:],
            bodyParams: [:],
            bodyData: nil,
            forbidCookie: false,
            forbidCache: false,
            cacheTime: cacheTime,
            sourceRegex: nil,
            useWebView: false,
            webViewJs: nil,
            webViewJsDelay: 0,
            webViewSkipUrls: [],
            webViewSkipUrlsUnless: [],
            webViewFinishOnCommit: false,
            sourceConcurrencyKey: sourceConcurrencyKey
        )
    }

    private func makeLoadedResponse(finalURL: String, text: String) -> LoadedResponse {
        LoadedResponse(
            finalURL: finalURL,
            statusCode: 200,
            headers: [:],
            rawData: Data(text.utf8),
            text: text,
            runtimeEngine: .http
        )
    }
}

private final class MockReconnectURLProtocol: URLProtocol {
    typealias Handler = (URLRequest, Int) -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static var handler: Handler?
    private static var _callCount = 0

    static var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _callCount
    }

    static func setHandler(_ newHandler: @escaping Handler) {
        lock.lock()
        handler = newHandler
        _callCount = 0
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        handler = nil
        _callCount = 0
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self._callCount += 1
        let count = Self._callCount
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let req = request
        let protocolClient = client
        DispatchQueue.global(qos: .userInitiated).async {
            let (response, data) = currentHandler(req, count)
            protocolClient?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            protocolClient?.urlProtocol(self, didLoad: data)
            protocolClient?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

private actor EntrySourceRepoStub: SourceRepositoryProtocol {
    private let source: StoredSource
    init(source: StoredSource) { self.source = source }
    func upsert(_ storedSource: StoredSource) async throws -> Bool { true }
    func fetchAll() async throws -> [StoredSource] { [source] }
    func fetchEnabled() async throws -> [StoredSource] { [source] }
    func fetchEnabledForExecution() async throws -> [StoredSource] { [source] }
    func fetchSource(alias: String) async throws -> StoredSource? { alias == source.alias ? source : nil }
    func resolveExecutionSource(alias: String) async throws -> StoredSource? { alias == source.alias ? source : nil }
    func disableSource(_ alias: String) async throws {}
    func deleteSource(_ alias: String) async throws {}
}

private actor EntryCacheRepoStub: CacheRepositoryProtocol {
    private var entries: [String: ChapterCacheEntry] = [:]
    func fetch(sourceID: String, chapterURL: String) async throws -> ChapterCacheEntry? {
        entries["\(sourceID)::\(chapterURL)"]
    }
    func cachedChapterIDs(sourceID: String, chapterIDs: [String]) async throws -> Set<String> { [] }
    func save(_ entry: ChapterCacheEntry) async throws {
        entries["\(entry.sourceID)::\(entry.chapterURL)"] = entry
    }
    func remove(sourceID: String, chapterURL: String) async throws {
        entries.removeValue(forKey: "\(sourceID)::\(chapterURL)")
    }
    func fetchChapterList(sourceID: String, chapterListURL: String) async throws -> ChapterListCacheEntry? { nil }
    func saveChapterList(_ entry: ChapterListCacheEntry) async throws {}
}

private actor EntryChapterRunnerStub: SourceActionRunning {
    private(set) var totalCalls = 0
    private var startedWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var responseWaiters: [Int: CheckedContinuation<(ChapterContentModel, SourceRunReport), Never>] = [:]
    private var pendingResults: [Int: (ChapterContentModel, SourceRunReport)] = [:]

    func waitUntilStarted(callNumber: Int) async throws {
        if totalCalls >= callNumber { return }
        await withCheckedContinuation { startedWaiters[callNumber] = $0 }
    }

    func complete(callNumber: Int, sourceID: String, url: String, text: String) {
        let model = ChapterContentModel(
            sourceID: sourceID,
            title: nil,
            rawContent: "",
            cleanContent: text,
            nextPageUrl: nil,
            finalURL: url
        )
        let report = SourceRunReport(
            sourceID: sourceID,
            sourceName: "入口测试源",
            actionID: "chapterContent",
            success: true,
            runtimeEngine: "http",
            requestURL: url,
            message: nil,
            elapsedMs: 5
        )
        if let waiter = responseWaiters.removeValue(forKey: callNumber) {
            waiter.resume(returning: (model, report))
        } else {
            pendingResults[callNumber] = (model, report)
        }
    }

    func runSearch(source: NormalizedBookSource, keyword: String, page: Int) async throws -> ([SearchBookItem], SourceRunReport) {
        throw ReaderError.parserFailure("unused")
    }
    func runBookWorld(
        source: NormalizedBookSource, category: String, filterKey: String?, filterValue: String?,
        extraFilters: [String: String], actionOverride: NormalizedSourceAction?, pageIndex: Int
    ) async throws -> ([SearchBookItem], SourceRunReport) {
        throw ReaderError.parserFailure("unused")
    }
    func runBookDetail(source: NormalizedBookSource, inputURL: String, book: [String: String]) async throws -> (BookDetailModel, SourceRunReport) {
        throw ReaderError.parserFailure("unused")
    }
    func runChapterList(
        source: NormalizedBookSource, inputURL: String, book: [String: String], runPreUpdateJs: Bool
    ) async throws -> ([ChapterItem], SourceRunReport) {
        throw ReaderError.parserFailure("unused")
    }
    func runChapterContent(
        source: NormalizedBookSource, inputURL: String, maxPageCount: Int, nextChapterURL: String?,
        chapterTitle: String?, book: [String: String]
    ) async throws -> (ChapterContentModel, SourceRunReport) {
        totalCalls += 1
        let call = totalCalls
        if let starter = startedWaiters.removeValue(forKey: call) {
            starter.resume()
        }
        if let ready = pendingResults.removeValue(forKey: call) {
            return ready
        }
        return await withCheckedContinuation { responseWaiters[call] = $0 }
    }
}
