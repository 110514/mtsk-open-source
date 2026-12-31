//
//  SQLiteProgressRepositories.swift
//  mtsk
//
//  PR-13（2026-09-23 结构债清偿）：自 Repositories.swift 按顶层声明切分。
//  行内容逐字节搬移（除注明的 lint 整形），豁免注释已随原文件移除。
//

import Foundation

enum ReadingProgressWritePolicy {
    case local, restore, cloud, insertOnly
}

/// 版本条件写入的结果。`.saved` 携带事务内实际落库的记录，调用方据此计算新版本；
/// `.conflict` 表示库内当前记录已不匹配调用方持有的版本，且未写入任何内容。
enum ProgressConditionalSaveResult: Sendable, Equatable {
    case saved(ReadingProgressEntry)
    case conflict
    case missing
}

private func readingProgressInsertSQL(_ policy: ReadingProgressWritePolicy) -> String {
    let insert = """
        INSERT INTO reading_progress (
            id, book_id, book_title, author, cover_url, cover_local_path,
            chapter_url, chapter_title, offset, in_bookshelf, created_at, updated_at,
            source_id, chapter_id, chapter_index, paragraph_index, text_offset,
            scroll_offset, page_index, total_pages, progress_percent, reading_mode,
            font_size, line_height, screen_width, screen_height
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
    let condition: String
    switch policy {
    case .insertOnly: return insert
    case .local: condition = "WHERE excluded.updated_at >= reading_progress.updated_at"
    case .restore: condition = ""
    case .cloud: condition = "WHERE excluded.updated_at > reading_progress.updated_at"
    }
    let coverPath = policy == .cloud
        ? "CASE WHEN excluded.cover_url = reading_progress.cover_url THEN reading_progress.cover_local_path ELSE '' END"
        : "excluded.cover_local_path"
    return """
        \(insert)
        ON CONFLICT(id) DO UPDATE SET
            book_id = excluded.book_id,
            book_title = excluded.book_title,
            author = excluded.author,
            cover_url = excluded.cover_url,
            cover_local_path = \(coverPath),
            chapter_url = excluded.chapter_url,
            chapter_title = excluded.chapter_title,
            offset = excluded.offset,
            in_bookshelf = MAX(reading_progress.in_bookshelf, excluded.in_bookshelf),
            created_at = excluded.created_at,
            updated_at = excluded.updated_at,
            source_id = excluded.source_id,
            chapter_id = excluded.chapter_id,
            chapter_index = excluded.chapter_index,
            paragraph_index = excluded.paragraph_index,
            text_offset = excluded.text_offset,
            scroll_offset = excluded.scroll_offset,
            page_index = excluded.page_index,
            total_pages = excluded.total_pages,
            progress_percent = excluded.progress_percent,
            reading_mode = excluded.reading_mode,
            font_size = excluded.font_size,
            line_height = excluded.line_height,
            screen_width = excluded.screen_width,
            screen_height = excluded.screen_height
        \(condition);
        """
}

private func makeProgressInsertBindings(from entry: ReadingProgressEntry) -> [SQLiteValue] {
    [
            .text(entry.bookID),
            .text(entry.bookID),
            .text(entry.bookTitle),
            .text(entry.author),
            .text(entry.coverURL),
            .text(entry.coverLocalPath),
            .text(entry.chapterURL),
            .text(entry.chapterTitle),
            .double(entry.offset),
            .integer(entry.isInBookshelf ? 1 : 0),
            .double(entry.createdAt.timeIntervalSince1970),
            .double(entry.updatedAt.timeIntervalSince1970),
            .text(entry.locator?.sourceID ?? ""),
            .text(entry.locator?.chapterID ?? ""),
            .integer(Int64(entry.locator?.chapterIndex ?? 0)),
            .integer(Int64(entry.locator?.paragraphIndex ?? 0)),
            .integer(Int64(entry.locator?.textOffset ?? 0)),
            .double(entry.locator?.scrollOffset ?? entry.offset),
            .integer(Int64(entry.locator?.pageIndex ?? Int(entry.offset.rounded()))),
            .integer(Int64(max(entry.locator?.totalPages ?? 1, 1))),
            .double(entry.locator?.progressPercent ?? 0),
            .text(entry.locator?.readingMode.rawValue ?? ReaderReadingMode.paged.rawValue),
            .double(entry.locator?.fontSize ?? 0),
            .double(entry.locator?.lineHeight ?? 0),
            .double(entry.locator?.screenSize.width ?? 0),
            .double(entry.locator?.screenSize.height ?? 0)
    ]
}

func makeProgressInsertStatement(from entry: ReadingProgressEntry, policy: ReadingProgressWritePolicy = .local) -> SQLiteStatement {
    SQLiteStatement(
        readingProgressInsertSQL(policy),
        bindings: makeProgressInsertBindings(from: entry)
    )
}

actor SQLiteProgressRepository: ReadingHistoryRepositoryProtocol {
    private let database: Database
    private let didSave: (@MainActor @Sendable () -> Void)?
    private let didRemove: (@MainActor @Sendable () -> Void)?

    init(database: Database, didSave: (@MainActor @Sendable () -> Void)? = nil,
         didRemove: (@MainActor @Sendable () -> Void)? = nil) {
        self.database = database
        self.didSave = didSave
        self.didRemove = didRemove
    }

    func fetch(bookID: String) async throws -> ReadingProgressEntry? {
        let rows = try await database.query(
            "SELECT * FROM reading_progress WHERE id = ? LIMIT 1;",
            bindings: [.text(bookID)]
        )
        guard let row = rows.first else {
            return nil
        }
        return Self.makeProgressEntry(from: row)
    }

    func latestResumable() async throws -> ReadingProgressEntry? {
        let rows = try await database.query("""
            SELECT * FROM reading_progress WHERE chapter_url != '' AND book_id != ''
            ORDER BY updated_at DESC, id LIMIT 1;
            """)
        return rows.first.map(Self.makeProgressEntry(from:))
    }

    /// The public URL contains a digest, so source URLs and their query strings stay in the app.
    func widgetEntry(token: String) async throws -> ReadingProgressEntry? {
        if let latest = try await latestResumable(), ReadingWidgetLink.digest(latest.bookID) == token { return latest }
        let keys = try await database.query("SELECT id FROM reading_progress WHERE chapter_url != '' ORDER BY updated_at DESC;")
        guard let id = keys.lazy.map({ $0.string("id") }).first(where: { ReadingWidgetLink.digest($0) == token }) else { return nil }
        return try await fetch(bookID: id)
    }

    func fetchAll(limit: Int) async throws -> [ReadingProgressEntry] {
        let safeLimit = max(1, limit)
        let rows = try await database.query(
            "SELECT * FROM reading_progress ORDER BY updated_at DESC LIMIT ?;",
            bindings: [.integer(Int64(safeLimit))]
        )

        return rows.map(Self.makeProgressEntry(from:))
    }

    func fetchRecentSourceUsage(limit: Int = 2_000) async throws -> [String: RecentSourceUsage] {
        let safeLimit = max(1, limit)
        let rows = try await database.query(
            """
            SELECT source_id,
                   COUNT(*) AS usage_count,
                   SUM(CASE WHEN in_bookshelf != 0 THEN 1 ELSE 0 END) AS bookshelf_count,
                   MAX(updated_at) AS last_read_at
            FROM (
                SELECT source_id, in_bookshelf, updated_at
                FROM reading_progress
                ORDER BY updated_at DESC
                LIMIT ?
            )
            WHERE source_id <> ''
            GROUP BY source_id;
            """,
            bindings: [.integer(Int64(safeLimit))]
        )
        var result: [String: RecentSourceUsage] = [:]
        result.reserveCapacity(rows.count)
        for row in rows {
            let sourceID = row.string("source_id")
            guard !sourceID.isEmpty else { continue }
            result[sourceID] = RecentSourceUsage(
                sourceID: sourceID,
                usageCount: Int(row.integer("usage_count")),
                bookshelfCount: Int(row.integer("bookshelf_count")),
                lastReadAt: Date(timeIntervalSince1970: row.double("last_read_at"))
            )
        }
        return result
    }

    func fetchBookshelf(limit: Int) async throws -> [ReadingProgressEntry] {
        let safeLimit = max(1, limit)
        let rows = try await database.query(
            "SELECT * FROM reading_progress WHERE in_bookshelf != 0 ORDER BY updated_at DESC LIMIT ?;",
            bindings: [.integer(Int64(safeLimit))]
        )

        return rows.map(Self.makeProgressEntry(from:))
    }

    func progressCounts() async throws -> (bookshelf: Int, history: Int) {
        let row = try await database.query("""
            SELECT COUNT(*) AS total, COUNT(CASE WHEN in_bookshelf != 0 THEN 1 END) AS shelf
            FROM reading_progress;
            """).first
        let bookshelf = Int(row?.integer("shelf") ?? 0)
        return (bookshelf, Int(row?.integer("total") ?? 0) - bookshelf)
    }

    /// 只对待导出的分类检查容量，避免历史记录挤掉较早加入书架的书。
    func fetchBackupProgress(inBookshelf: Bool, maximumCount: Int) async throws -> [ReadingProgressEntry] {
        let predicate = inBookshelf ? "in_bookshelf != 0" : "in_bookshelf = 0"
        return try await database.withTransaction { db in
            let total = try db.query("SELECT COUNT(*) AS total FROM reading_progress WHERE \(predicate);")
            guard let count = total.first?.integer("total"), count <= maximumCount else {
                throw ReaderError.storageFailure(String(localized: "备份包含过多阅读记录（上限 \(maximumCount)）"))
            }
            let rows = try db.query("SELECT * FROM reading_progress WHERE \(predicate) ORDER BY updated_at DESC;")
            return rows.map(Self.makeProgressEntry(from:))
        }
    }

    func progressUpdateDates(bookIDs: [String]) async throws -> [String: Date] {
        var dates: [String: Date] = [:]
        for start in stride(from: 0, to: bookIDs.count, by: 500) {
            let ids = bookIDs[start..<min(start + 500, bookIDs.count)]
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
            let rows = try await database.query(
                "SELECT id, updated_at FROM reading_progress WHERE id IN (\(placeholders));",
                bindings: ids.map(SQLiteValue.text)
            )
            for row in rows {
                dates[row.string("id")] = Date(timeIntervalSince1970: row.double("updated_at"))
            }
        }
        return dates
    }

    func fetchAllProgress(limit: Int) async throws -> [BookshelfProgressSnapshot] {
        try await fetchProgressSnapshots(bookshelfOnly: false, limit: limit)
    }

    func fetchBookshelfProgress(limit: Int) async throws -> [BookshelfProgressSnapshot] {
        try await fetchProgressSnapshots(bookshelfOnly: true, limit: limit)
    }

    func fetchBookshelfProgress(bookID: String) async throws -> BookshelfProgressSnapshot? {
        let rows = try await database.query(
            """
            SELECT \(Self.bookshelfProgressSnapshotColumns)
            FROM reading_progress p
            LEFT JOIN comic_reading_progress c ON c.book_id = p.book_id
            LEFT JOIN book_extra e ON e.book_id = p.book_id
            LEFT JOIN bookshelf_catalog_summary s ON s.book_id = p.book_id
            WHERE p.id = ? AND p.in_bookshelf != 0
            LIMIT 1;
            """,
            bindings: [.text(bookID)]
        )
        return rows.first.map { Self.makeProgressSnapshot(from: $0, hasJoinedCatalogSummary: true) }
    }

    func fetchBookshelfIdentityRecords() async throws -> [BookshelfIdentityRecord] {
        let rows = try await database.query(
            """
            SELECT p.book_id, p.book_title, p.author, e.extra_json
            FROM reading_progress p
            LEFT JOIN book_extra e ON e.book_id = p.book_id
            WHERE p.in_bookshelf != 0;
            """
        )
        return rows.map { row in
            let bookID = row.string("book_id")
            let rawTitle = row.optionalString("book_title") ?? ""
            let fallbackTitle = rawTitle.isEmpty ? "未命名书籍" : rawTitle
            let customTitle = BookExtraEntry(bookID: bookID, extraJSON: row.optionalString("extra_json")).customTitle
            let rawAuthor = row.optionalString("author") ?? ""
            return BookshelfIdentityRecord(
                bookID: bookID,
                title: customTitle ?? fallbackTitle,
                originalTitle: rawTitle,
                author: rawAuthor.isEmpty ? "未知作者" : rawAuthor
            )
        }
    }

    private static let baseProgressSnapshotColumns = """
        p.*, c.chapter_index AS comic_chapter_index, c.chapter_url AS comic_chapter_url,
        c.page_index AS comic_page_index, c.page_count AS comic_page_count,
        c.progress_in_page AS comic_progress_in_page, c.mode AS comic_mode,
        c.updated_at AS comic_updated_at, e.group_id AS shelf_group_id,
        e.custom_cover, e.stop_update, e.total_chapter_num, e.extra_json
        """

    private static let bookshelfProgressSnapshotColumns = """
        \(baseProgressSnapshotColumns),
        s.source_id AS summary_source_id, s.cache_chapter_list_url AS summary_cache_url,
        s.cache_fetched_at AS summary_cache_fetched_at, s.chapter_count AS summary_chapter_count,
        s.latest_chapter_title AS summary_latest_chapter_title, s.catalog_url AS summary_catalog_url
        """

    private func fetchProgressSnapshots(bookshelfOnly: Bool, limit: Int) async throws -> [BookshelfProgressSnapshot] {
        // 仅书架视图需要目录摘要：足迹页走三表联查，避免无谓 JOIN bookshelf_catalog_summary。
        let columns = bookshelfOnly ? Self.bookshelfProgressSnapshotColumns : Self.baseProgressSnapshotColumns
        let summaryJoin = bookshelfOnly ? "LEFT JOIN bookshelf_catalog_summary s ON s.book_id = p.book_id\n            " : ""
        let whereClause = bookshelfOnly ? "WHERE p.in_bookshelf != 0 " : ""
        let rows = try await database.query(
            """
            SELECT \(columns)
            FROM reading_progress p
            LEFT JOIN comic_reading_progress c ON c.book_id = p.book_id
            LEFT JOIN book_extra e ON e.book_id = p.book_id
            \(summaryJoin)\(whereClause)ORDER BY p.updated_at DESC LIMIT ?;
            """,
            bindings: [.integer(Int64(max(1, limit)))]
        )
        return rows.map { Self.makeProgressSnapshot(from: $0, hasJoinedCatalogSummary: bookshelfOnly) }
    }

    private static func makeProgressSnapshot(
        from row: [String: SQLiteValue],
        hasJoinedCatalogSummary: Bool
    ) -> BookshelfProgressSnapshot {
        let comic = row.optionalDouble("comic_updated_at").map { updatedAt in
            BookshelfProgressSnapshot.ComicPosition(
                chapterIndex: Int(row.integer("comic_chapter_index")),
                chapterURL: row.string("comic_chapter_url"),
                pageIndex: Int(row.integer("comic_page_index")),
                pageCount: Int(row.integer("comic_page_count")),
                progressInPage: row.double("comic_progress_in_page"),
                mode: row.string("comic_mode"),
                updatedAt: Date(timeIntervalSince1970: updatedAt)
            )
        }
        let entry = Self.makeProgressEntry(from: row)
        let display = BookExtraEntry(
            bookID: entry.bookID,
            customCover: row.optionalString("custom_cover"),
            groupID: row.optionalString("shelf_group_id"),
            stopUpdate: row.integer("stop_update") != 0,
            totalChapterNum: Int(row.integer("total_chapter_num")),
            extraJSON: row.optionalString("extra_json")
        )
        let summary: BookshelfCatalogSummary? = hasJoinedCatalogSummary
            ? row.optionalString("summary_source_id").map { sourceID in
                BookshelfCatalogSummary(
                    bookID: entry.bookID,
                    sourceID: sourceID,
                    cacheChapterListURL: row.string("summary_cache_url"),
                    cacheFetchedAt: row.double("summary_cache_fetched_at"),
                    chapterCount: Int(row.integer("summary_chapter_count")),
                    latestChapterTitle: row.optionalString("summary_latest_chapter_title"),
                    catalogURL: row.optionalString("summary_catalog_url")
                )
            }
            : nil
        return BookshelfProgressSnapshot(
            entry: entry,
            comic: comic,
            extra: display,
            catalogSummary: summary,
            hasJoinedCatalogSummary: hasJoinedCatalogSummary
        )
    }

    func saveToBookshelf(_ entry: ReadingProgressEntry, groupID: String?) async throws {
        let progress = makeProgressInsertStatement(from: entry)
        let group = SQLiteBookExtraRepository.setGroupStatement(groupID, bookID: entry.bookID)
        try await database.withTransaction { db in
            try db.execute(progress.sql, bindings: progress.bindings)
            try db.execute(group.sql, bindings: group.bindings)
        }
        await didSave?()
    }

    func save(_ entry: ReadingProgressEntry) async throws {
        let activeGroupID = entry.isInBookshelf ? BookshelfCustomGroups.activeCustomGroupID() : nil
        let shouldAssignActiveGroup: Bool
        if activeGroupID != nil {
            let existing = try await database.query(
                "SELECT in_bookshelf FROM reading_progress WHERE id = ? LIMIT 1;",
                bindings: [.text(entry.bookID)]
            )
            shouldAssignActiveGroup = (existing.first?.optionalInteger("in_bookshelf") ?? 0) == 0
        } else {
            shouldAssignActiveGroup = false
        }
        let stmt = makeProgressInsertStatement(from: entry)
        try await database.execute(stmt.sql, bindings: stmt.bindings)
        if shouldAssignActiveGroup, let groupID = activeGroupID {
            let group = Self.assignMissingGroup(groupID, bookID: entry.bookID)
            try await database.execute(group.sql, bindings: group.bindings)
        }
        await didSave?()
    }

    private static func assignMissingGroup(_ groupID: String, bookID: String) -> SQLiteStatement {
        SQLiteStatement(
            """
            INSERT INTO book_extra (book_id, group_id) VALUES (?, ?)
            ON CONFLICT(book_id) DO UPDATE SET group_id = COALESCE(book_extra.group_id, excluded.group_id);
            """,
            bindings: [.text(bookID), .text(groupID)]
        )
    }

    /// 本地优先和保留较新都以确认写入时的记录为准，跳过时不改分组或附属资料。
    func saveFromBackup(_ entry: ReadingProgressEntry, keepingExisting: Bool) async throws -> Bool {
        let activeGroupID = entry.isInBookshelf ? BookshelfCustomGroups.activeCustomGroupID() : nil
        let saved = try await database.withTransaction { db in
            let existing = try db.query(
                "SELECT updated_at, in_bookshelf FROM reading_progress WHERE id = ?;",
                bindings: [.text(entry.bookID)]
            ).first
            if let existing, keepingExisting || existing.double("updated_at") > entry.updatedAt.timeIntervalSince1970 {
                return false
            }
            let statement = makeProgressInsertStatement(from: entry, policy: .restore)
            try db.execute(statement.sql, bindings: statement.bindings)
            if let activeGroupID, (existing?.integer("in_bookshelf") ?? 0) == 0 {
                let group = Self.assignMissingGroup(activeGroupID, bookID: entry.bookID)
                try db.execute(group.sql, bindings: group.bindings)
            }
            return true
        }
        if saved { await didSave?() }
        return saved
    }

    /// 版本条件写入（CAS）：在同一个 `BEGIN IMMEDIATE` 事务里读取当前记录、比较版本并条件提交，
    /// 返回实际落库的记录（由事务内回读得到）。
    ///
    /// 普通阅读器保存与网页保存都经由同一 `Database` actor 串行进入事务，因此校验与写入之间
    /// 没有可插入其他保存的窗口；这里也不套用 `save(_:)` 的按时间覆盖规则作为冲突判定。
    /// 库内记录缺失返回 `.missing`，版本不匹配返回 `.conflict` 且不写入。
    func save(
        bookID: String,
        ifRevisionMatches expectedRevision: String,
        revision: @escaping @Sendable (ReadingProgressEntry) -> String,
        replacingWith makeEntry: @escaping @Sendable (ReadingProgressEntry) -> ReadingProgressEntry
    ) async throws -> ProgressConditionalSaveResult {
        let activeGroupID = BookshelfCustomGroups.activeCustomGroupID()
        let result = try await database.withTransaction { db -> ProgressConditionalSaveResult in
            let rows = try db.query(
                "SELECT * FROM reading_progress WHERE id = ? LIMIT 1;",
                bindings: [.text(bookID)]
            )
            guard let row = rows.first else { return .missing }
            let current = Self.makeProgressEntry(from: row)
            guard revision(current) == expectedRevision else { return .conflict }
            let next = makeEntry(current)
            // 版本已在本事务内校验；这里直接无条件覆盖，不套用 .local 的按时间守卫。
            let stmt = makeProgressInsertStatement(from: next, policy: .restore)
            try db.execute(stmt.sql, bindings: stmt.bindings)
            if next.isInBookshelf, let activeGroupID, !current.isInBookshelf {
                let group = SQLiteBookExtraRepository.setGroupStatement(activeGroupID, bookID: next.bookID)
                try db.execute(group.sql, bindings: group.bindings)
            }
            let storedRows = try db.query(
                "SELECT * FROM reading_progress WHERE id = ? LIMIT 1;",
                bindings: [.text(next.bookID)]
            )
            guard let storedRow = storedRows.first else {
                throw ReaderError.storageFailure("conditional progress save did not persist")
            }
            return .saved(Self.makeProgressEntry(from: storedRow))
        }
        if case .saved = result {
            await didSave?()
        }
        return result
    }

    /// 恢复备份选了「云端/备份优先」时用：不受「只接受不更旧的进度」这条守卫限制。
    func saveReplacingNewer(_ entry: ReadingProgressEntry) async throws {
        let stmt = makeProgressInsertStatement(from: entry, policy: .restore)
        try await database.execute(stmt.sql, bindings: stmt.bindings)
        await didSave?()
    }

    func fetchAllBookIDs() async throws -> Set<String> {
        let rows = try await database.query("SELECT id FROM reading_progress;")
        return Set(rows.map { $0.string("id") })
    }

    func remove(bookID: String) async throws {
        try await database.execute(
            "DELETE FROM reading_progress WHERE id = ?;",
            bindings: [.text(bookID)]
        )
        await didRemove?()
    }

    func removeTrialFootprints(bookIDs: [String]) async throws -> Int {
        guard !bookIDs.isEmpty else { return 0 }
        let count = try await database.withTransaction { db in
            var removed = 0
            for start in stride(from: 0, to: bookIDs.count, by: 500) {
                let ids = bookIDs[start..<min(start + 500, bookIDs.count)]
                let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                try db.execute(
                    "DELETE FROM reading_progress WHERE in_bookshelf = 0 AND id IN (\(placeholders));",
                    bindings: ids.map(SQLiteValue.text)
                )
                removed += Int(try db.query("SELECT changes() AS n;").first?.integer("n") ?? 0)
            }
            return removed
        }
        if count > 0 { await didRemove?() }
        return count
    }

    func count() async throws -> Int {
        let rows = try await database.query("SELECT COUNT(*) AS total FROM reading_progress;")
        return Int(rows.first?.integer("total") ?? 0)
    }

    func countBookshelf() async throws -> Int {
        let rows = try await database.query("SELECT COUNT(*) AS total FROM reading_progress WHERE in_bookshelf != 0;")
        return Int(rows.first?.integer("total") ?? 0)
    }

    static func makeProgressEntry(from row: [String: SQLiteValue]) -> ReadingProgressEntry {
        let bookID = row.string("book_id")
        let chapterURL = row.string("chapter_url")
        let chapterTitle = row.string("chapter_title")
        let offset = row.double("offset")
        let updatedAt = Date(timeIntervalSince1970: row.double("updated_at"))
        let locator = makeProgressLocator(from: row)
        return ReadingProgressEntry(
            bookID: bookID,
            bookTitle: row.optionalString("book_title") ?? "",
            author: row.optionalString("author") ?? "",
            coverURL: row.optionalString("cover_url") ?? "",
            coverLocalPath: row.optionalString("cover_local_path") ?? "",
            chapterURL: chapterURL,
            chapterTitle: chapterTitle,
            offset: offset,
            createdAt: row.optionalDouble("created_at").map(Date.init(timeIntervalSince1970:)) ?? updatedAt,
            updatedAt: updatedAt,
            locator: locator,
            isInBookshelf: (row.optionalInteger("in_bookshelf") ?? 1) != 0
        )
    }

    private static func makeProgressLocator(from row: [String: SQLiteValue]) -> ReaderLocator? {
        let bookID = row.string("book_id")
        let chapterURL = row.string("chapter_url")
        let chapterTitle = row.string("chapter_title")
        let offset = row.double("offset")
        let updatedAt = Date(timeIntervalSince1970: row.double("updated_at"))
        let sourceID = row.optionalString("source_id") ?? ""
        let chapterID = row.optionalString("chapter_id") ?? ""
        let chapterIndex = Int(row.optionalInteger("chapter_index") ?? 0)
        let pageIndex = Int(row.optionalInteger("page_index") ?? Int64(max(Int(offset.rounded()), 0)))
        let totalPages = max(Int(row.optionalInteger("total_pages") ?? 1), 1)
        let readingMode = ReaderReadingMode(rawValue: row.optionalString("reading_mode") ?? "") ?? .paged
        guard !sourceID.isEmpty || !chapterID.isEmpty || row.optionalInteger("text_offset") != nil else {
            return nil
        }
        return ReaderLocator(
            bookID: bookID,
            sourceID: sourceID,
            chapterID: chapterID,
            chapterURL: chapterURL,
            chapterTitle: chapterTitle,
            chapterIndex: chapterIndex,
            paragraphIndex: Int(row.optionalInteger("paragraph_index") ?? 0),
            textOffset: Int(row.optionalInteger("text_offset") ?? 0),
            scrollOffset: row.optionalDouble("scroll_offset") ?? offset,
            pageIndex: pageIndex,
            totalPages: totalPages,
            progressPercent: row.optionalDouble("progress_percent") ?? ReaderProgressUpdate.progressPercent(
                pageIndex: pageIndex,
                totalPages: totalPages
            ),
            fontSize: row.optionalDouble("font_size") ?? 0,
            lineHeight: row.optionalDouble("line_height") ?? 0,
            screenSize: ReaderScreenSize(
                width: row.optionalDouble("screen_width") ?? 0,
                height: row.optionalDouble("screen_height") ?? 0
            ),
            readingMode: readingMode,
            updatedAt: updatedAt
        )
    }
}
