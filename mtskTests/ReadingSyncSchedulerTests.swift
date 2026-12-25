import XCTest
@testable import mtsk

final class ReadingSyncSchedulerTests: XCTestCase {
    @MainActor
    func testContinuousSavesDoNotPostponeFirstUpload() async throws {
        var runs = 0
        let scheduler = ReadingSyncScheduler(saveDelay: 30_000_000) { runs += 1 }
        defer { scheduler.stop() }
        for _ in 0..<12 {
            scheduler.localChange()
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThan(runs, 0)
    }

    @MainActor
    func testForegroundPullsWithoutWritesAndStopsInBackground() async throws {
        var runs = 0
        let scheduler = ReadingSyncScheduler(pollInterval: 10_000_000) { runs += 1 }
        defer { scheduler.stop() }
        scheduler.setForeground(true)
        scheduler.setForeground(true)
        try await Task.sleep(nanoseconds: 100_000_000)
        scheduler.setForeground(false)
        let previous = runs
        XCTAssertGreaterThan(previous, 0)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(runs, previous)
    }

    @MainActor
    func testFlushAndDisableCancelDelayedWork() async throws {
        var runs = 0
        let scheduler = ReadingSyncScheduler(saveDelay: 10_000_000, pollInterval: 10_000_000) { runs += 1 }
        scheduler.localChange()
        XCTAssertTrue(scheduler.hasPendingSave)
        scheduler.cancelPendingSave()
        XCTAssertFalse(scheduler.hasPendingSave)
        scheduler.setForeground(true)
        scheduler.localChange()
        scheduler.stop()
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(runs, 0)
        XCTAssertFalse(scheduler.hasPendingSave)
    }
}
