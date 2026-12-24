//
//  ReadingStatsReportTests.swift
//  mtskTests
//
//  Unit tests for ReadingStatsViewModel (7-day / 30-day periods, method & book
//  time distribution, percentage allocation, trend insight) and
//  SQLiteReadingStatsRepository.fetchMediaTotals full-table aggregation.
//

import Foundation
import PDFKit
import UIKit
import XCTest
@testable import mtsk

@MainActor
final class ReadingStatsReportTests: XCTestCase {
    private func makeTestCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        return calendar
    }

    private func makeDate(year: Int, month: Int, day: Int, hour: Int = 12, minute: Int = 0, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func makeTemporarySQLiteRepository() -> (repository: SQLiteReadingStatsRepository, cleanup: () -> Void) {
        let filename = "reading-stats-report-\(UUID().uuidString).sqlite"
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("mtsk", isDirectory: true)
        let database = Database(filename: filename)
        let repository = SQLiteReadingStatsRepository(database: database)
        let cleanup: () -> Void = {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(filename + suffix))
            }
        }
        return (repository, cleanup)
    }

    func testSQLiteMediaTotalsAggregatesAllBooksBeyondTopFiveLimit() async throws {
        let (repository, cleanup) = makeTemporarySQLiteRepository()
        defer { cleanup() }
        let calendar = makeTestCalendar()
        let today = makeDate(year: 2026, month: 12, day: 14, calendar: calendar)
        let todayKey = ReadingSessionTiming.dayKey(for: today, calendar: calendar)
        let prevDayKey = ReadingSessionTiming.dayKey(
            for: calendar.date(byAdding: .day, value: -2, to: today)!,
            calendar: calendar
        )
        let oldDayKey = ReadingSessionTiming.dayKey(
            for: calendar.date(byAdding: .day, value: -15, to: today)!,
            calendar: calendar
        )

        // Seed 6 distinct books in the last 7 days + 1 older book outside 7-day window.
        try await repository.addSeconds(3600, bookID: "b1", bookTitle: "山海来信", mediaType: .text, dayKey: todayKey)
        try await repository.addSeconds(1800, bookID: "b2", bookTitle: "旧城新雨", mediaType: .local, dayKey: todayKey)
        try await repository.addSeconds(1500, bookID: "b3", bookTitle: "有声纪事", mediaType: .audiobook, dayKey: prevDayKey)
        try await repository.addSeconds(1200, bookID: "b4", bookTitle: "朗读合集", mediaType: .readAloud, dayKey: prevDayKey)
        try await repository.addSeconds(900, bookID: "b5", bookTitle: "漫游手记", mediaType: .text, dayKey: prevDayKey)
        try await repository.addSeconds(600, bookID: "b6", bookTitle: "画卷奇谈", mediaType: .comic, dayKey: todayKey)
        try await repository.addSeconds(7200, bookID: "b7", bookTitle: "半月前读物", mediaType: .text, dayKey: oldDayKey)

        // Direct repository media totals query for 7-day keys includes b6 (.comic) even though b6 is rank #6!
        let media7 = try await repository.fetchMediaTotals(dayKeys: [prevDayKey, todayKey])
        XCTAssertEqual(media7[.text], 4500)
        XCTAssertEqual(media7[.local], 1800)
        XCTAssertEqual(media7[.audiobook], 1500)
        XCTAssertEqual(media7[.readAloud], 1200)
        XCTAssertEqual(media7[.comic], 600)

        let viewModel = ReadingStatsViewModel(
            repository: repository,
            nowProvider: { today },
            calendar: calendar
        )
        await viewModel.load()

        // 7-day period checks
        XCTAssertEqual(viewModel.selectedPeriod, .sevenDays)
        XCTAssertEqual(viewModel.displayedPeriod, .sevenDays)
        XCTAssertEqual(viewModel.dailyBars.count, 7)
        XCTAssertEqual(viewModel.todaySeconds, 3600 + 1800 + 600)
        XCTAssertEqual(viewModel.periodTotalSeconds, 9600)
        XCTAssertEqual(viewModel.weekSeconds, 9600)
        XCTAssertEqual(viewModel.dailyAverageSeconds, Int((9600.0 / 7.0).rounded()))
        XCTAssertEqual(viewModel.dateRangeText, "12/8 – 12/14")
        XCTAssertTrue(viewModel.trendSummaryText.contains("近 7 天读了 2 天"))

        // Method distribution merges .text (4500) + .local (1800) = 6300 into 文字阅读,
        // includes 6th-rank comic (600), and percentages sum to 100.
        XCTAssertEqual(viewModel.methodDistribution.count, 4)
        XCTAssertEqual(viewModel.methodDistribution[0].title, "文字阅读")
        XCTAssertEqual(viewModel.methodDistribution[0].seconds, 6300)
        XCTAssertEqual(viewModel.methodDistribution.last?.title, "漫画")
        XCTAssertEqual(viewModel.methodDistribution.last?.seconds, 600)
        XCTAssertEqual(viewModel.methodDistribution.reduce(0) { $0 + $1.seconds }, 9600)
        XCTAssertEqual(viewModel.methodDistribution.reduce(0) { $0 + $1.percentage }, 100)

        // Book distribution shows top 4 books + "其他书籍" remainder (b5 + b6 = 1500), summing to total & 100%,
        // with distinct colorIndex for all 5 slices (4th book = 3, 其他书籍 = 4).
        XCTAssertEqual(viewModel.bookDistribution.count, 5)
        XCTAssertEqual(viewModel.bookDistribution.last?.title, "其他书籍")
        XCTAssertEqual(viewModel.bookDistribution.last?.seconds, 1500)
        XCTAssertEqual(viewModel.bookDistribution.map(\.colorIndex), [0, 1, 2, 3, ReadingStatsViewModel.otherBooksColorIndex])
        XCTAssertNotEqual(viewModel.bookDistribution[3].colorIndex, viewModel.bookDistribution[4].colorIndex)
        XCTAssertEqual(viewModel.bookDistribution.reduce(0) { $0 + $1.seconds }, 9600)
        XCTAssertEqual(viewModel.bookDistribution.reduce(0) { $0 + $1.percentage }, 100)

        // Switch to 30-day period: includes b7 (7200s from 15 days ago), preserves weekSeconds as trailing 7 days.
        await viewModel.selectPeriod(.thirtyDays)
        XCTAssertEqual(viewModel.selectedPeriod, .thirtyDays)
        XCTAssertEqual(viewModel.displayedPeriod, .thirtyDays)
        XCTAssertEqual(viewModel.dailyBars.count, 30)
        XCTAssertEqual(viewModel.periodTotalSeconds, 9600 + 7200)
        XCTAssertEqual(viewModel.weekSeconds, 9600)
        XCTAssertEqual(viewModel.methodDistribution[0].seconds, 6300 + 7200)
        XCTAssertEqual(viewModel.methodDistribution.reduce(0) { $0 + $1.seconds }, 9600 + 7200)
        XCTAssertEqual(viewModel.methodDistribution.reduce(0) { $0 + $1.percentage }, 100)
        XCTAssertEqual(viewModel.bookDistribution.reduce(0) { $0 + $1.seconds }, 9600 + 7200)
        XCTAssertEqual(viewModel.bookDistribution.reduce(0) { $0 + $1.percentage }, 100)
    }

    func testPerBookRankingMergesMultipleMediaTypesBeforeRankingAndLimit() async throws {
        let (repository, cleanup) = makeTemporarySQLiteRepository()
        defer { cleanup() }
        let calendar = makeTestCalendar()
        let today = makeDate(year: 2026, month: 12, day: 14, calendar: calendar)
        let todayKey = ReadingSessionTiming.dayKey(for: today, calendar: calendar)
        let prevDayKey = ReadingSessionTiming.dayKey(
            for: calendar.date(byAdding: .day, value: -1, to: today)!,
            calendar: calendar
        )

        // b_multi splits across .text (1400s) and .readAloud (1600s) = 3000s total.
        // Individually both slices are below b2..b5, so unmerged GROUP BY (book_id, media_type) LIMIT 5
        // would fail to rank b_multi #1 and would split/drop it into "其他书籍".
        try await repository.addSeconds(1400, bookID: "b_multi", bookTitle: "三体（旧名）", mediaType: .text, dayKey: prevDayKey)
        try await repository.addSeconds(2200, bookID: "b2", bookTitle: "群星闪耀时", mediaType: .text, dayKey: prevDayKey)
        try await repository.addSeconds(2000, bookID: "b3", bookTitle: "本地藏书", mediaType: .local, dayKey: prevDayKey)
        try await repository.addSeconds(1800, bookID: "b4", bookTitle: "有声剧场", mediaType: .audiobook, dayKey: todayKey)
        try await repository.addSeconds(1700, bookID: "b5", bookTitle: "黑白画卷", mediaType: .comic, dayKey: todayKey)
        try await repository.addSeconds(500, bookID: "b6", bookTitle: "短篇集", mediaType: .text, dayKey: todayKey)
        // Newer write updates title for b_multi.
        try await Task.sleep(nanoseconds: 5_000_000)
        try await repository.addSeconds(1600, bookID: "b_multi", bookTitle: "三体", mediaType: .readAloud, dayKey: todayKey)

        let bookTotals = try await repository.fetchBookTotals(dayKeys: [prevDayKey, todayKey], limit: 5)
        XCTAssertEqual(bookTotals.count, 5)
        XCTAssertEqual(bookTotals[0].bookID, "b_multi")
        XCTAssertEqual(bookTotals[0].bookTitle, "三体")
        XCTAssertEqual(bookTotals[0].seconds, 3000)
        XCTAssertEqual(bookTotals[0].mediaType, .readAloud)
        XCTAssertEqual(bookTotals[0].mediaTypes, [.text, .readAloud])

        let viewModel = ReadingStatsViewModel(repository: repository, nowProvider: { today }, calendar: calendar)
        await viewModel.load()

        let expectedTotal = 3000 + 2200 + 2000 + 1800 + 1700 + 500
        XCTAssertEqual(viewModel.periodTotalSeconds, expectedTotal)

        // Book distribution merges b_multi into rank #1 once with "多种方式" subtitle.
        XCTAssertEqual(viewModel.bookDistribution.count, 5)
        XCTAssertEqual(viewModel.bookDistribution[0].id, "book.b_multi")
        XCTAssertEqual(viewModel.bookDistribution[0].title, "三体")
        XCTAssertEqual(viewModel.bookDistribution[0].subtitle, "多种方式")
        XCTAssertEqual(viewModel.bookDistribution[0].seconds, 3000)
        XCTAssertEqual(viewModel.bookDistribution.filter { $0.id == "book.b_multi" }.count, 1)

        // Remaining books (b5: 1700 + b6: 500 = 2200) land in "其他书籍" with dedicated 5th color slot.
        XCTAssertEqual(viewModel.bookDistribution[4].title, "其他书籍")
        XCTAssertEqual(viewModel.bookDistribution[4].seconds, 2200)
        XCTAssertEqual(viewModel.bookDistribution.map(\.colorIndex), [0, 1, 2, 3, ReadingStatsViewModel.otherBooksColorIndex])

        // Both distributions match periodTotalSeconds and sum to 100%.
        XCTAssertEqual(viewModel.methodDistribution.reduce(0) { $0 + $1.seconds }, expectedTotal)
        XCTAssertEqual(viewModel.methodDistribution.reduce(0) { $0 + $1.percentage }, 100)
        XCTAssertEqual(viewModel.bookDistribution.reduce(0) { $0 + $1.seconds }, expectedTotal)
        XCTAssertEqual(viewModel.bookDistribution.reduce(0) { $0 + $1.percentage }, 100)
    }

    func testBookDistributionWithMoreThanFiveBooksAndTiedDurations() async throws {
        let (repository, cleanup) = makeTemporarySQLiteRepository()
        defer { cleanup() }
        let calendar = makeTestCalendar()
        let today = makeDate(year: 2026, month: 12, day: 14, calendar: calendar)
        let todayKey = ReadingSessionTiming.dayKey(for: today, calendar: calendar)

        // 7 books: 5 tied at 1200s (one merges .text + .local, still single MethodCategory "文字阅读") + 2 tied at 600s.
        try await repository.addSeconds(600, bookID: "tie-1", bookTitle: "同分书一", mediaType: .text, dayKey: todayKey)
        try await repository.addSeconds(600, bookID: "tie-1", bookTitle: "同分书一", mediaType: .local, dayKey: todayKey)
        try await repository.addSeconds(1200, bookID: "tie-2", bookTitle: "同分书二", mediaType: .comic, dayKey: todayKey)
        try await repository.addSeconds(1200, bookID: "tie-3", bookTitle: "同分书三", mediaType: .audiobook, dayKey: todayKey)
        try await repository.addSeconds(1200, bookID: "tie-4", bookTitle: "同分书四", mediaType: .readAloud, dayKey: todayKey)
        try await repository.addSeconds(1200, bookID: "tie-5", bookTitle: "同分书五", mediaType: .text, dayKey: todayKey)
        try await repository.addSeconds(600, bookID: "tail-6", bookTitle: "尾书六", mediaType: .local, dayKey: todayKey)
        try await repository.addSeconds(600, bookID: "tail-7", bookTitle: "尾书七", mediaType: .comic, dayKey: todayKey)

        let viewModel = ReadingStatsViewModel(repository: repository, nowProvider: { today }, calendar: calendar)
        await viewModel.load()

        let expectedTotal = 5 * 1200 + 2 * 600
        XCTAssertEqual(viewModel.periodTotalSeconds, expectedTotal)
        XCTAssertEqual(viewModel.bookDistribution.count, 5)
        XCTAssertEqual(Set(viewModel.bookDistribution.map(\.id)).count, 5)
        XCTAssertEqual(viewModel.bookDistribution.last?.title, "其他书籍")
        XCTAssertEqual(viewModel.bookDistribution.last?.seconds, 1200 + 600 + 600)
        XCTAssertEqual(viewModel.bookDistribution.map(\.colorIndex), [0, 1, 2, 3, ReadingStatsViewModel.otherBooksColorIndex])

        if let tie1Slice = viewModel.bookDistribution.first(where: { $0.id == "book.tie-1" }) {
            XCTAssertEqual(tie1Slice.seconds, 1200)
            XCTAssertEqual(tie1Slice.subtitle, "文字阅读")
        }

        XCTAssertEqual(viewModel.methodDistribution.reduce(0) { $0 + $1.seconds }, expectedTotal)
        XCTAssertEqual(viewModel.methodDistribution.reduce(0) { $0 + $1.percentage }, 100)
        XCTAssertEqual(viewModel.bookDistribution.reduce(0) { $0 + $1.seconds }, expectedTotal)
        XCTAssertEqual(viewModel.bookDistribution.reduce(0) { $0 + $1.percentage }, 100)

        // Direct pure-helper defense: unmerged duplicate bookIDs still collapse before top-4 slicing.
        let directSlices = ReadingStatsViewModel.buildBookDistribution(
            bookTotals: [
                ReadingStatsBookTotal(bookID: "dup", bookTitle: "合并测试", mediaType: .text, seconds: 500),
                ReadingStatsBookTotal(bookID: "dup", bookTitle: "合并测试", mediaType: .readAloud, seconds: 700),
                ReadingStatsBookTotal(bookID: "other", bookTitle: "另一本", mediaType: .comic, seconds: 800)
            ],
            periodTotalSeconds: 2000
        )
        XCTAssertEqual(directSlices.count, 2)
        XCTAssertEqual(directSlices[0].id, "book.dup")
        XCTAssertEqual(directSlices[0].seconds, 1200)
        XCTAssertEqual(directSlices[0].subtitle, "多种方式")
        XCTAssertEqual(directSlices.reduce(0) { $0 + $1.seconds }, 2000)
        XCTAssertEqual(directSlices.reduce(0) { $0 + $1.percentage }, 100)
    }

    func testPeriodSwitchLoadFailurePreservesDisplayedPeriodAndSupportsRetry() async {
        let calendar = makeTestCalendar()
        let today = makeDate(year: 2026, month: 12, day: 14, calendar: calendar)
        let todayKey = ReadingSessionTiming.dayKey(for: today, calendar: calendar)
        let oldDayKey = ReadingSessionTiming.dayKey(
            for: calendar.date(byAdding: .day, value: -15, to: today)!,
            calendar: calendar
        )

        let repository = FailingMockReadingStatsRepository(
            dailyByKey: [todayKey: 3600, oldDayKey: 3600],
            media7: [.text: 3600],
            media30: [.text: 7200],
            books7: [ReadingStatsBookTotal(bookID: "b1", bookTitle: "七日读物", mediaType: .text, seconds: 3600)],
            books30: [ReadingStatsBookTotal(bookID: "b1", bookTitle: "三十日读物", mediaType: .text, seconds: 7200)],
            activeDays: [todayKey, oldDayKey]
        )

        let viewModel = ReadingStatsViewModel(repository: repository, nowProvider: { today }, calendar: calendar)
        await viewModel.load()

        XCTAssertEqual(viewModel.selectedPeriod, .sevenDays)
        XCTAssertEqual(viewModel.displayedPeriod, .sevenDays)
        XCTAssertEqual(viewModel.dailyBars.count, 7)
        XCTAssertEqual(viewModel.periodTotalSeconds, 3600)
        XCTAssertEqual(viewModel.dateRangeText, "12/8 – 12/14")
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertNil(viewModel.failedRetryPeriod)

        // Fail 30-day switch on streak query as well to verify atomic rollback (no partial commit!).
        await repository.setFailure(failThirtyDayQueries: false, failActiveDays: true)
        await viewModel.selectPeriod(.thirtyDays)

        // Picker selection rolls back to displayedPeriod (.sevenDays), keeping label & chart data 100% consistent.
        XCTAssertEqual(viewModel.selectedPeriod, .sevenDays)
        XCTAssertEqual(viewModel.displayedPeriod, .sevenDays)
        XCTAssertEqual(viewModel.dailyBars.count, 7)
        XCTAssertEqual(viewModel.periodTotalSeconds, 3600)
        XCTAssertEqual(viewModel.dateRangeText, "12/8 – 12/14")
        XCTAssertEqual(viewModel.bookDistribution.first?.title, "七日读物")
        XCTAssertEqual(viewModel.failedRetryPeriod, .thirtyDays)
        XCTAssertNotNil(viewModel.errorMessage)

        // Fail again on primary 30-day queries during retry: still stays consistent at .sevenDays.
        await repository.setFailure(failThirtyDayQueries: true, failActiveDays: false)
        await viewModel.retryLastLoad()
        XCTAssertEqual(viewModel.selectedPeriod, .sevenDays)
        XCTAssertEqual(viewModel.displayedPeriod, .sevenDays)
        XCTAssertEqual(viewModel.dailyBars.count, 7)
        XCTAssertEqual(viewModel.periodTotalSeconds, 3600)
        XCTAssertEqual(viewModel.failedRetryPeriod, .thirtyDays)
        XCTAssertNotNil(viewModel.errorMessage)

        // Retry after transient error clears: loads 30-day period cleanly.
        await repository.setFailure(failThirtyDayQueries: false, failActiveDays: false)
        await viewModel.retryLastLoad()

        XCTAssertEqual(viewModel.selectedPeriod, .thirtyDays)
        XCTAssertEqual(viewModel.displayedPeriod, .thirtyDays)
        XCTAssertEqual(viewModel.dailyBars.count, 30)
        XCTAssertEqual(viewModel.periodTotalSeconds, 7200)
        XCTAssertEqual(viewModel.bookDistribution.first?.title, "三十日读物")
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertNil(viewModel.failedRetryPeriod)
    }

    func testForegroundTextAndReadAloudRealTimeAccountingNoDoubleCount() async throws {
        let (repository, cleanup) = makeTemporarySQLiteRepository()
        defer { cleanup() }
        let calendar = makeTestCalendar()
        var currentTime = makeDate(year: 2026, month: 12, day: 14, hour: 10, minute: 0, calendar: calendar)
        let todayKey = ReadingSessionTiming.dayKey(for: currentTime, calendar: calendar)

        let tracker = ReadingSessionTracker(
            nowProvider: { currentTime },
            idleThreshold: ReadingSessionTiming.defaultIdleThreshold,
            tickInterval: 3600,
            calendar: calendar
        )
        tracker.configure(repository: repository)

        // 1) Foreground text reading for 2 minutes (120s).
        let textHandle = tracker.begin(bookID: "book-1", bookTitle: "三体", mediaType: .text)
        XCTAssertTrue(tracker.isEffectivelyRunning(textHandle))
        XCTAssertFalse(tracker.isSuppressed(textHandle))

        currentTime = currentTime.addingTimeInterval(60)
        await tracker.flushAllRunning()

        // 2) Start read-aloud at t=120s for 5 minutes (300s) while text reader remains open on screen.
        currentTime = currentTime.addingTimeInterval(60)
        let readAloudHandle = tracker.begin(bookID: "book-1", bookTitle: "三体", mediaType: .readAloud)
        XCTAssertTrue(tracker.isSuppressed(textHandle))
        XCTAssertFalse(tracker.isEffectivelyRunning(textHandle))
        XCTAssertTrue(tracker.isEffectivelyRunning(readAloudHandle))

        // Heartbeats during read-aloud must only count read-aloud, never suppressed text.
        currentTime = currentTime.addingTimeInterval(60) // t=180
        await tracker.flushAllRunning()
        // Even if foreground reader pauses and resumes while read-aloud is still playing, it stays suppressed.
        currentTime = currentTime.addingTimeInterval(30) // t=210
        await tracker.pause(textHandle)
        currentTime = currentTime.addingTimeInterval(30) // t=240
        await tracker.flushAllRunning()
        currentTime = currentTime.addingTimeInterval(30) // t=270
        tracker.resume(textHandle)
        XCTAssertTrue(tracker.isSuppressed(textHandle))
        currentTime = currentTime.addingTimeInterval(30) // t=300
        await tracker.flushAllRunning()
        currentTime = currentTime.addingTimeInterval(60) // t=360
        await tracker.flushAllRunning()

        // 3) Read-aloud ends at t=420s -> foreground text reader automatically resumes from t=420s!
        currentTime = currentTime.addingTimeInterval(60) // t=420
        await tracker.end(readAloudHandle)
        XCTAssertFalse(tracker.isSuppressed(textHandle))
        XCTAssertTrue(tracker.isEffectivelyRunning(textHandle))

        // 4) Continued foreground text reading for 3 minutes (180s).
        currentTime = currentTime.addingTimeInterval(60) // t=480
        await tracker.flushAllRunning()
        currentTime = currentTime.addingTimeInterval(60) // t=540
        await tracker.flushAllRunning()
        currentTime = currentTime.addingTimeInterval(60) // t=600
        await tracker.end(textHandle)
        XCTAssertEqual(tracker.sessionCount, 0)

        // Verify exact real-time accounting: 2m + 5m + 3m = 10m (600s), NOT 15m (900s)!
        let dailyTotals = try await repository.fetchDailyTotals(dayKeys: [todayKey])
        let mediaTotals = try await repository.fetchMediaTotals(dayKeys: [todayKey])
        let bookTotals = try await repository.fetchBookTotals(dayKeys: [todayKey], limit: 5)

        XCTAssertEqual(dailyTotals[todayKey], 600)
        XCTAssertEqual(mediaTotals[.text], 300)
        XCTAssertEqual(mediaTotals[.readAloud], 300)
        XCTAssertEqual(bookTotals.count, 1)
        XCTAssertEqual(bookTotals[0].bookID, "book-1")
        XCTAssertEqual(bookTotals[0].seconds, 600)
        XCTAssertEqual(bookTotals[0].mediaTypes, [.text, .readAloud])

        let viewModel = ReadingStatsViewModel(
            repository: repository,
            nowProvider: { currentTime },
            calendar: calendar
        )
        await viewModel.load()

        XCTAssertEqual(viewModel.periodTotalSeconds, 600)
        XCTAssertEqual(viewModel.methodDistribution.reduce(0) { $0 + $1.seconds }, 600)
        XCTAssertEqual(viewModel.methodDistribution.reduce(0) { $0 + $1.percentage }, 100)
        XCTAssertEqual(viewModel.bookDistribution.count, 1)
        XCTAssertEqual(viewModel.bookDistribution[0].title, "三体")
        XCTAssertEqual(viewModel.bookDistribution[0].subtitle, "多种方式")
        XCTAssertEqual(viewModel.bookDistribution[0].seconds, 600)
        XCTAssertEqual(viewModel.bookDistribution[0].percentage, 100)
    }

    func testBackgroundedForegroundSessionDoesNotAutoResumeWhenReadAloudEnds() async throws {
        let (repository, cleanup) = makeTemporarySQLiteRepository()
        defer { cleanup() }
        let calendar = makeTestCalendar()
        var currentTime = makeDate(year: 2026, month: 12, day: 14, hour: 11, minute: 0, calendar: calendar)
        let todayKey = ReadingSessionTiming.dayKey(for: currentTime, calendar: calendar)

        let tracker = ReadingSessionTracker(
            nowProvider: { currentTime },
            idleThreshold: ReadingSessionTiming.defaultIdleThreshold,
            tickInterval: 3600,
            calendar: calendar
        )
        tracker.configure(repository: repository)

        let textHandle = tracker.begin(bookID: "book-bg", bookTitle: "后台测试", mediaType: .text)
        currentTime = currentTime.addingTimeInterval(60)
        let readAloudHandle = tracker.begin(bookID: "book-bg", bookTitle: "后台测试", mediaType: .readAloud)

        // App moves to background while read-aloud continues.
        currentTime = currentTime.addingTimeInterval(30)
        await tracker.pause(textHandle)
        // Read-aloud stops from lock screen while app is still backgrounded.
        currentTime = currentTime.addingTimeInterval(90)
        await tracker.end(readAloudHandle)
        XCTAssertFalse(tracker.isEffectivelyRunning(textHandle))
        XCTAssertFalse(tracker.isSuppressed(textHandle))

        // Time passes in background; textHandle must stay paused.
        currentTime = currentTime.addingTimeInterval(120)
        await tracker.flushAllRunning()
        await tracker.end(textHandle)

        let mediaTotals = try await repository.fetchMediaTotals(dayKeys: [todayKey])
        let dailyTotals = try await repository.fetchDailyTotals(dayKeys: [todayKey])
        XCTAssertEqual(mediaTotals[.text], 60)
        XCTAssertEqual(mediaTotals[.readAloud], 120)
        XCTAssertEqual(dailyTotals[todayKey], 180)
    }

    func testLocalTextAndComicSessionsTrackCategoriesAndMergeStableLocalBookID() async throws {
        let (repository, cleanup) = makeTemporarySQLiteRepository()
        defer { cleanup() }
        let calendar = makeTestCalendar()
        var currentTime = makeDate(year: 2026, month: 12, day: 14, hour: 14, minute: 0, calendar: calendar)
        let todayKey = ReadingSessionTiming.dayKey(for: currentTime, calendar: calendar)

        let tracker = ReadingSessionTracker(
            nowProvider: { currentTime },
            idleThreshold: ReadingSessionTiming.defaultIdleThreshold,
            tickInterval: 3600,
            calendar: calendar
        )
        tracker.configure(repository: repository)

        // Local text session opened while inactive does not count until resumed.
        let localID = "local-book::epub-01"
        let localHandle = tracker.begin(bookID: localID, bookTitle: "本地小说", mediaType: .local, initiallyActive: false)
        XCTAssertFalse(tracker.isEffectivelyRunning(localHandle))
        currentTime = currentTime.addingTimeInterval(60)
        await tracker.flushAllRunning()

        // Active local reading for 90s + read-aloud of the SAME local book for 120s.
        tracker.resume(localHandle)
        currentTime = currentTime.addingTimeInterval(90)
        let aloudHandle = tracker.begin(bookID: localID, bookTitle: "本地小说", mediaType: .readAloud)
        currentTime = currentTime.addingTimeInterval(120)
        await tracker.end(aloudHandle)
        await tracker.end(localHandle)

        // Comic reading session for 150s.
        let comicHandle = tracker.begin(bookID: "comic-01", bookTitle: "海贼画册", mediaType: .comic)
        currentTime = currentTime.addingTimeInterval(150)
        await tracker.end(comicHandle)
        XCTAssertEqual(tracker.sessionCount, 0)

        let dailyTotals = try await repository.fetchDailyTotals(dayKeys: [todayKey])
        let mediaTotals = try await repository.fetchMediaTotals(dayKeys: [todayKey])
        XCTAssertEqual(dailyTotals[todayKey], 360)
        XCTAssertEqual(mediaTotals[.local], 90)
        XCTAssertEqual(mediaTotals[.readAloud], 120)
        XCTAssertEqual(mediaTotals[.comic], 150)

        let viewModel = ReadingStatsViewModel(
            repository: repository,
            nowProvider: { currentTime },
            calendar: calendar
        )
        await viewModel.load()

        XCTAssertEqual(viewModel.periodTotalSeconds, 360)
        XCTAssertEqual(viewModel.bookDistribution.count, 2)
        XCTAssertEqual(viewModel.bookDistribution[0].id, "book.\(localID)")
        XCTAssertEqual(viewModel.bookDistribution[0].seconds, 210)
        XCTAssertEqual(viewModel.bookDistribution[0].subtitle, "多种方式")
        XCTAssertEqual(viewModel.bookDistribution[1].id, "book.comic-01")
        XCTAssertEqual(viewModel.bookDistribution[1].seconds, 150)
        XCTAssertEqual(viewModel.bookDistribution[1].subtitle, "漫画")
        XCTAssertEqual(viewModel.methodDistribution.reduce(0) { $0 + $1.seconds }, 360)
        XCTAssertEqual(viewModel.methodDistribution.reduce(0) { $0 + $1.percentage }, 100)
        XCTAssertEqual(viewModel.bookDistribution.reduce(0) { $0 + $1.seconds }, 360)
        XCTAssertEqual(viewModel.bookDistribution.reduce(0) { $0 + $1.percentage }, 100)
    }

    func testPercentageAllocationGuaranteesSum100AndNonZeroTinySlice() {
        let equalThirds = ReadingStatsViewModel.allocatePercentages([100, 100, 100])
        XCTAssertEqual(equalThirds.reduce(0, +), 100)

        // Very small positive slice (1 second out of 10000) still receives at least 1%.
        let skewed = ReadingStatsViewModel.allocatePercentages([9999, 1])
        XCTAssertEqual(skewed, [99, 1])
        XCTAssertEqual(skewed.reduce(0, +), 100)

        XCTAssertEqual(ReadingStatsViewModel.allocatePercentages([]), [])
    }

    func testDurationFormattingAndHeroParts() {
        XCTAssertEqual(ReadingStatsViewModel.heroDurationParts(0), .init(hours: 0, minutes: 0))
        XCTAssertEqual(ReadingStatsViewModel.heroDurationParts(25), .init(hours: 0, minutes: 1))
        XCTAssertEqual(ReadingStatsViewModel.heroDurationParts(3600), .init(hours: 1, minutes: 0))
        XCTAssertEqual(ReadingStatsViewModel.heroDurationParts(6 * 3600 + 18 * 60), .init(hours: 6, minutes: 18))

        XCTAssertEqual(ReadingStatsViewModel.formattedCompactDuration(0), "0 分钟")
        XCTAssertEqual(ReadingStatsViewModel.formattedCompactDuration(30), "1 分钟")
        XCTAssertEqual(ReadingStatsViewModel.formattedCompactDuration(3600), "1 小时")
        XCTAssertEqual(ReadingStatsViewModel.formattedCompactDuration(4200), "1 时 10 分")
    }
}

private actor FailingMockReadingStatsRepository: ReadingStatsRepositoryProtocol {
    struct SimulatedError: LocalizedError {
        var errorDescription: String? { "模拟数据库读取失败" }
    }

    private let dailyByKey: [String: Int]
    private let media7: [ReadingMediaType: Int]
    private let media30: [ReadingMediaType: Int]
    private let books7: [ReadingStatsBookTotal]
    private let books30: [ReadingStatsBookTotal]
    private let activeDays: Set<String>

    private var failThirtyDayQueries = false
    private var failActiveDays = false

    init(
        dailyByKey: [String: Int],
        media7: [ReadingMediaType: Int],
        media30: [ReadingMediaType: Int],
        books7: [ReadingStatsBookTotal],
        books30: [ReadingStatsBookTotal],
        activeDays: Set<String>
    ) {
        self.dailyByKey = dailyByKey
        self.media7 = media7
        self.media30 = media30
        self.books7 = books7
        self.books30 = books30
        self.activeDays = activeDays
    }

    func setFailure(failThirtyDayQueries: Bool, failActiveDays: Bool) {
        self.failThirtyDayQueries = failThirtyDayQueries
        self.failActiveDays = failActiveDays
    }

    func addSeconds(_ seconds: Int, bookID: String, bookTitle: String, mediaType: ReadingMediaType, dayKey: String) async throws {}

    func fetchDailyTotals(dayKeys: [String]) async throws -> [String: Int] {
        if dayKeys.count == 30 && failThirtyDayQueries {
            throw SimulatedError()
        }
        return dailyByKey.filter { dayKeys.contains($0.key) }
    }

    func fetchBookTotals(dayKeys: [String], limit: Int) async throws -> [ReadingStatsBookTotal] {
        if dayKeys.count == 30 {
            if failThirtyDayQueries {
                throw SimulatedError()
            }
            return Array(books30.prefix(limit))
        }
        return Array(books7.prefix(limit))
    }

    func fetchMediaTotals(dayKeys: [String]) async throws -> [ReadingMediaType: Int] {
        if dayKeys.count == 30 {
            if failThirtyDayQueries {
                throw SimulatedError()
            }
            return media30
        }
        return media7
    }

    func fetchActiveDayKeys(sinceDayKey: String) async throws -> Set<String> {
        if failActiveDays {
            throw SimulatedError()
        }
        return activeDays
    }
}

extension ReadingStatsReportTests {
    func testLocalBookReadingSessionDoesNotAccumulateOnUnreadablePDFAndTracksValidPDF() async throws {
        let (repository, cleanup) = makeTemporarySQLiteRepository()
        defer { cleanup() }
        let calendar = makeTestCalendar()
        var currentTime = makeDate(year: 2026, month: 12, day: 15, hour: 9, minute: 0, calendar: calendar)
        let todayKey = ReadingSessionTiming.dayKey(for: currentTime, calendar: calendar)

        let tracker = ReadingSessionTracker(
            nowProvider: { currentTime },
            idleThreshold: ReadingSessionTiming.defaultIdleThreshold,
            tickInterval: 3600,
            calendar: calendar
        )
        tracker.configure(repository: repository)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-pdf-stats-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let corruptPDFURL = tempDir.appendingPathComponent("corrupt.pdf")
        try Data("not-a-pdf".utf8).write(to: corruptPDFURL)
        XCTAssertNil(PDFDocument(url: corruptPDFURL))

        var coordinator = ReadingSessionCoordinator(mediaType: .local)

        // 1) Corrupt / unreadable PDF stays on loadingError view for 120s -> must record 0s.
        let corruptCanTrack = ReadingSessionPolicy.canTrack(
            isSceneActive: true,
            isViewVisible: true,
            isClosing: false,
            hasBlockingError: true,
            hasReadableContent: false
        )
        XCTAssertFalse(corruptCanTrack)
        coordinator.sync(
            bookID: "local-book::corrupt-pdf",
            bookTitle: "损坏的 PDF",
            canTrack: corruptCanTrack,
            tracker: tracker
        )
        currentTime = currentTime.addingTimeInterval(120)
        await tracker.flushAllRunning()
        await coordinator.endAndWait(tracker: tracker)

        let dailyAfterCorrupt = try await repository.fetchDailyTotals(dayKeys: [todayKey])
        let booksAfterCorrupt = try await repository.fetchBookTotals(dayKeys: [todayKey], limit: 10)
        XCTAssertEqual(dailyAfterCorrupt[todayKey] ?? 0, 0)
        XCTAssertTrue(booksAfterCorrupt.isEmpty)

        // 2) Valid readable PDF accumulates normally, pauses when an error hits, and resumes after retry.
        let validPDFURL = tempDir.appendingPathComponent("valid.pdf")
        let pdfData = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 320, height: 480)).pdfData { context in
            context.beginPage()
        }
        try pdfData.write(to: validPDFURL)
        let validDoc = try XCTUnwrap(PDFDocument(url: validPDFURL))
        XCTAssertEqual(validDoc.pageCount, 1)

        // Initial load starts actively tracking for 90s.
        let validCanTrack = ReadingSessionPolicy.canTrack(
            isSceneActive: true,
            isViewVisible: true,
            isClosing: false,
            hasBlockingError: false,
            hasReadableContent: validDoc.pageCount > 0
        )
        XCTAssertTrue(validCanTrack)
        coordinator.sync(
            bookID: "local-book::valid-pdf",
            bookTitle: "正常 PDF",
            canTrack: validCanTrack,
            tracker: tracker
        )
        currentTime = currentTime.addingTimeInterval(90)
        await tracker.flushAllRunning()

        // Mid-session error pauses immediately for 60s -> 0 added while error is shown.
        coordinator.sync(
            bookID: "local-book::valid-pdf",
            bookTitle: "正常 PDF",
            canTrack: ReadingSessionPolicy.canTrack(
                isSceneActive: true,
                isViewVisible: true,
                isClosing: false,
                hasBlockingError: true,
                hasReadableContent: true
            ),
            tracker: tracker
        )
        currentTime = currentTime.addingTimeInterval(60)
        await tracker.flushAllRunning()

        // Retry succeeds -> resumes for 30s (total 120s).
        coordinator.sync(
            bookID: "local-book::valid-pdf",
            bookTitle: "正常 PDF",
            canTrack: validCanTrack,
            tracker: tracker
        )
        currentTime = currentTime.addingTimeInterval(30)
        await coordinator.endAndWait(tracker: tracker)

        let dailyAfterValid = try await repository.fetchDailyTotals(dayKeys: [todayKey])
        let booksAfterValid = try await repository.fetchBookTotals(dayKeys: [todayKey], limit: 10)
        XCTAssertEqual(dailyAfterValid[todayKey], 120)
        XCTAssertEqual(booksAfterValid.count, 1)
        XCTAssertEqual(booksAfterValid.first?.bookID, "local-book::valid-pdf")
        XCTAssertEqual(booksAfterValid.first?.seconds, 120)
    }

    func testReadingSessionCoordinatorOnlineAndComicLifecycle() async throws {
        let (repository, cleanup) = makeTemporarySQLiteRepository()
        defer { cleanup() }
        let calendar = makeTestCalendar()
        var currentTime = makeDate(year: 2026, month: 12, day: 16, hour: 10, minute: 0, calendar: calendar)
        let todayKey = ReadingSessionTiming.dayKey(for: currentTime, calendar: calendar)

        let tracker = ReadingSessionTracker(
            nowProvider: { currentTime },
            idleThreshold: ReadingSessionTiming.defaultIdleThreshold,
            tickInterval: 3600,
            calendar: calendar
        )
        tracker.configure(repository: repository)

        // 1) 在线文字：未就绪不计、阻塞/排版/后台暂停、朗读压制去重、换书自动收尾。
        var online = ReadingSessionCoordinator(mediaType: .text)
        online.sync(
            bookID: "online::book-a",
            bookTitle: "书 A",
            canTrack: ReadingSessionPolicy.canTrack(isSceneActive: true, isViewVisible: true, hasReadableContent: false),
            tracker: tracker
        )
        currentTime = currentTime.addingTimeInterval(60)
        await tracker.flushAllRunning()
        XCTAssertEqual(tracker.sessionCount, 0)

        online.sync(bookID: "online::book-a", bookTitle: "书 A", canTrack: true, tracker: tracker)
        currentTime = currentTime.addingTimeInterval(50)
        await tracker.flushAllRunning()

        for canTrack in [
            ReadingSessionPolicy.canTrack(isSceneActive: true, isViewVisible: true, hasBlockingError: true, hasReadableContent: true),
            ReadingSessionPolicy.canTrack(isSceneActive: true, isViewVisible: false, hasReadableContent: true),
            ReadingSessionPolicy.canTrack(isSceneActive: false, isViewVisible: true, hasReadableContent: true),
        ] {
            online.sync(bookID: "online::book-a", bookTitle: "书 A", canTrack: canTrack, tracker: tracker)
            currentTime = currentTime.addingTimeInterval(20)
            await tracker.flushAllRunning()
        }

        online.sync(bookID: "online::book-a", bookTitle: "书 A", canTrack: true, tracker: tracker)
        currentTime = currentTime.addingTimeInterval(40)
        let speechHandle = tracker.begin(bookID: "online::book-a", bookTitle: "书 A", mediaType: .readAloud)
        if let textHandle = online.handle {
            XCTAssertTrue(tracker.isSuppressed(textHandle))
        }
        currentTime = currentTime.addingTimeInterval(30)
        await tracker.flushAllRunning()

        online.pause(tracker: tracker)
        currentTime = currentTime.addingTimeInterval(20)
        await tracker.end(speechHandle)

        online.sync(bookID: "online::book-b", bookTitle: "书 B", canTrack: true, tracker: tracker)
        currentTime = currentTime.addingTimeInterval(25)
        await online.endAndWait(tracker: tracker)

        // 2) 漫画：换源冻结暂停、空页面立即 end 清零、空白 bookID 不建会话、换书切分。
        var comic = ReadingSessionCoordinator(mediaType: .comic)
        comic.sync(bookID: "comic::a", bookTitle: "漫画 A", canTrack: true, tracker: tracker)
        currentTime = currentTime.addingTimeInterval(40)
        comic.pause(tracker: tracker)
        currentTime = currentTime.addingTimeInterval(30)
        comic.end(tracker: tracker)
        XCTAssertEqual(tracker.sessionCount, 0)

        comic.sync(bookID: "   ", bookTitle: "空", canTrack: true, tracker: tracker)
        XCTAssertEqual(tracker.sessionCount, 0)
        comic.sync(bookID: "comic::b", bookTitle: "漫画 B", canTrack: true, tracker: tracker)
        currentTime = currentTime.addingTimeInterval(20)
        await comic.endAndWait(tracker: tracker)

        let dailyTotals = try await repository.fetchDailyTotals(dayKeys: [todayKey])
        let bookTotals = try await repository.fetchBookTotals(dayKeys: [todayKey], limit: 10)
        let secondsByBook = Dictionary(uniqueKeysWithValues: bookTotals.map { ($0.bookID, $0.seconds) })
        // 书 A：50 + 40 (视觉) + 30 + 20 (朗读) = 140；书 B：25；漫画 A：40；漫画 B：20；总计 225。
        XCTAssertEqual(secondsByBook["online::book-a"], 140)
        XCTAssertEqual(secondsByBook["online::book-b"], 25)
        XCTAssertEqual(secondsByBook["comic::a"], 40)
        XCTAssertEqual(secondsByBook["comic::b"], 20)
        XCTAssertEqual(dailyTotals[todayKey], 225)
    }
}
