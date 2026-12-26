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

        let descriptor = RequestDescriptor(
            url: "https://example.com/chapter-2",
            method: .get,
            headers: [:],
            queryItems: [:],
            bodyParams: [:],
            bodyData: nil,
            forbidCookie: false,
            forbidCache: false,
            cacheTime: 60,
            sourceRegex: nil,
            useWebView: false,
            webViewJs: nil,
            webViewJsDelay: 0,
            webViewSkipUrls: [],
            webViewSkipUrlsUnless: [],
            webViewFinishOnCommit: false,
            sourceConcurrencyKey: "src-bypass"
        )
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
}
