//
//  SQLiteReadingStatsRepository.swift
//  mtsk
//
//  阅读统计 PR2：reading_daily_stats 表的读写。主键是 (day_key, book_id, media_type)，
//  同一天同一本书同一媒介只有一行，心跳用 ON CONFLICT DO UPDATE 把秒数累加上去。
//

import Foundation

struct SQLiteReadingStatsRepository: ReadingStatsRepositoryProtocol {
    private let database: Database

    init(database: Database) {
        self.database = database
    }

    func addSeconds(_ seconds: Int, bookID: String, bookTitle: String, mediaType: ReadingMediaType, dayKey: String) async throws {
        guard seconds > 0 else { return }
        try await database.execute(
            """
            INSERT INTO reading_daily_stats (day_key, book_id, media_type, book_title, seconds, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(day_key, book_id, media_type) DO UPDATE SET
                seconds = seconds + excluded.seconds,
                book_title = excluded.book_title,
                updated_at = excluded.updated_at;
            """,
            bindings: [
                .text(dayKey), .text(bookID), .text(mediaType.rawValue), .text(bookTitle),
                .integer(Int64(seconds)), .double(Date().timeIntervalSince1970)
            ]
        )
    }

    func fetchDailyTotals(dayKeys: [String]) async throws -> [String: Int] {
        guard !dayKeys.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: dayKeys.count).joined(separator: ",")
        let rows = try await database.query(
            "SELECT day_key, SUM(seconds) AS total FROM reading_daily_stats WHERE day_key IN (\(placeholders)) GROUP BY day_key;",
            bindings: dayKeys.map(SQLiteValue.text)
        )
        var totals: [String: Int] = [:]
        for row in rows {
            totals[row.string("day_key")] = Int(row.integer("total"))
        }
        return totals
    }

    func fetchBookTotals(dayKeys: [String], limit: Int) async throws -> [ReadingStatsBookTotal] {
        guard !dayKeys.isEmpty, limit > 0 else { return [] }
        let placeholders = Array(repeating: "?", count: dayKeys.count).joined(separator: ",")
        let rows = try await database.query(
            """
            SELECT book_id, media_type, book_title, seconds, updated_at, day_key
            FROM reading_daily_stats
            WHERE day_key IN (\(placeholders)) AND seconds > 0
            ORDER BY rowid ASC;
            """,
            bindings: dayKeys.map(SQLiteValue.text)
        )

        struct BookAccumulator {
            var totalSeconds = 0
            var mediaSeconds: [ReadingMediaType: Int] = [:]
            var latestTitle = ""
            var hasNonEmptyTitle = false
            var latestTitleUpdatedAt = -Double.infinity
            var latestTitleDayKey = ""
            var latestUpdatedAt = -Double.infinity
        }

        var accumulators: [String: BookAccumulator] = [:]
        for row in rows {
            let seconds = Int(row.integer("seconds"))
            guard seconds > 0,
                  let mediaType = ReadingMediaType(rawValue: row.string("media_type")) else {
                continue
            }
            let bookID = row.string("book_id")
            let title = row.string("book_title")
            let updatedAt = row.double("updated_at")
            let dayKey = row.string("day_key")

            var acc = accumulators[bookID] ?? BookAccumulator()
            acc.totalSeconds += seconds
            acc.mediaSeconds[mediaType, default: 0] += seconds
            if updatedAt > acc.latestUpdatedAt {
                acc.latestUpdatedAt = updatedAt
            }

            let isNonEmpty = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let shouldReplaceTitle: Bool
            if isNonEmpty != acc.hasNonEmptyTitle {
                shouldReplaceTitle = isNonEmpty
            } else if updatedAt != acc.latestTitleUpdatedAt {
                shouldReplaceTitle = updatedAt > acc.latestTitleUpdatedAt
            } else {
                shouldReplaceTitle = dayKey >= acc.latestTitleDayKey
            }
            if shouldReplaceTitle {
                acc.latestTitle = title
                acc.hasNonEmptyTitle = isNonEmpty
                acc.latestTitleUpdatedAt = updatedAt
                acc.latestTitleDayKey = dayKey
            }

            accumulators[bookID] = acc
        }

        let mediaOrder = Dictionary(uniqueKeysWithValues: ReadingMediaType.allCases.enumerated().map { ($1, $0) })
        let merged: [(total: ReadingStatsBookTotal, latestUpdatedAt: Double)] = accumulators.compactMap { bookID, acc in
            guard acc.totalSeconds > 0,
                  let dominant = acc.mediaSeconds.max(by: { lhs, rhs in
                      if lhs.value != rhs.value { return lhs.value < rhs.value }
                      return (mediaOrder[lhs.key] ?? Int.max) > (mediaOrder[rhs.key] ?? Int.max)
                  })?.key else {
                return nil
            }
            let entry = ReadingStatsBookTotal(
                bookID: bookID,
                bookTitle: acc.latestTitle,
                mediaType: dominant,
                mediaTypes: Set(acc.mediaSeconds.keys),
                seconds: acc.totalSeconds
            )
            return (entry, acc.latestUpdatedAt)
        }
        .sorted { lhs, rhs in
            if lhs.total.seconds != rhs.total.seconds {
                return lhs.total.seconds > rhs.total.seconds
            }
            if lhs.latestUpdatedAt != rhs.latestUpdatedAt {
                return lhs.latestUpdatedAt > rhs.latestUpdatedAt
            }
            return lhs.total.bookID < rhs.total.bookID
        }

        return Array(merged.prefix(limit).map { $0.total })
    }

    func fetchMediaTotals(dayKeys: [String]) async throws -> [ReadingMediaType: Int] {
        guard !dayKeys.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: dayKeys.count).joined(separator: ",")
        let rows = try await database.query(
            """
            SELECT media_type, SUM(seconds) AS total
            FROM reading_daily_stats
            WHERE day_key IN (\(placeholders))
            GROUP BY media_type;
            """,
            bindings: dayKeys.map(SQLiteValue.text)
        )
        var totals: [ReadingMediaType: Int] = [:]
        for row in rows {
            guard let mediaType = ReadingMediaType(rawValue: row.string("media_type")) else { continue }
            let seconds = Int(row.integer("total"))
            if seconds > 0 {
                totals[mediaType, default: 0] += seconds
            }
        }
        return totals
    }

    func fetchActiveDayKeys(sinceDayKey: String) async throws -> Set<String> {
        let rows = try await database.query(
            "SELECT DISTINCT day_key FROM reading_daily_stats WHERE day_key >= ? AND seconds > 0;",
            bindings: [.text(sinceDayKey)]
        )
        return Set(rows.map { $0.string("day_key") })
    }

    func fetchSourceDurationTotals(dayKeys: [String]) async throws -> [String: SourceDurationTotal] {
        guard !dayKeys.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: dayKeys.count).joined(separator: ",")
        let rows = try await database.query(
            """
            SELECT p.source_id AS source_id,
                   SUM(s.seconds) AS total_seconds,
                   MAX(s.day_key) AS latest_day_key,
                   MAX(s.updated_at) AS latest_updated_at
            FROM reading_daily_stats s
            INNER JOIN reading_progress p ON p.id = s.book_id
            WHERE s.day_key IN (\(placeholders))
              AND s.seconds > 0
              AND p.source_id <> ''
            GROUP BY p.source_id;
            """,
            bindings: dayKeys.map(SQLiteValue.text)
        )
        var result: [String: SourceDurationTotal] = [:]
        result.reserveCapacity(rows.count)
        for row in rows {
            let sourceID = row.string("source_id")
            let totalSeconds = Int(row.integer("total_seconds"))
            guard !sourceID.isEmpty, totalSeconds > 0 else { continue }
            result[sourceID] = SourceDurationTotal(
                sourceID: sourceID,
                totalSeconds: totalSeconds,
                latestDayKey: row.string("latest_day_key"),
                latestUpdatedAt: Date(timeIntervalSince1970: row.double("latest_updated_at"))
            )
        }
        return result
    }
}
