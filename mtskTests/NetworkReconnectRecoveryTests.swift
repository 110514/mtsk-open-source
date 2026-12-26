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
