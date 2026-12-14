//
//  Database.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation
import SQLite3

enum SQLiteValue {
    case integer(Int64)
    case double(Double)
    case text(String)
    case blob(Data)
    case null
}

/// Thrown when a guarded immediate transaction refuses to write because the
/// target turned out to be a bookshelf record. Kept separate from ReaderError
/// so repositories map it to a typed domain conflict instead of a generic
/// storage failure.
enum DatabaseTransientGuardViolation: Error {
    case targetBlockedByBookshelf(String)
}

struct SQLiteStatement {
    let sql: String
    let bindings: [SQLiteValue]

    init(_ sql: String, bindings: [SQLiteValue] = []) {
        self.sql = sql
        self.bindings = bindings
    }
}

actor Database {
    // Source invalidation and cache file writes must share one gate per database.
    nonisolated let chapterCacheOperationGate = ChapterCacheOperationGate()
    private static let initialSchemaMigrationID = "001_initial_schema"
    private static let readingProgressInBookshelfMigrationID = "002_reading_progress_in_bookshelf"
    private static let sourceCheckJobsMigrationID = "003_source_check_jobs"
    private static let sourceCheckJobAutoDisableMigrationID = "004_source_check_job_auto_disable"
    private static let readAloudProgressMigrationID = "005_read_aloud_progress"
    private static let comicManifestMigrationID = "006_comic_manifest"
    private static let comicReadingProgressMigrationID = "007_comic_reading_progress"
    private static let chapterListScopeMigrationID = "008_chapter_list_context_scope"
    private static let readAloudAnchorMigrationID = "009_read_aloud_anchor_text"
    private static let bookshelfCatalogSummaryMigrationID = "010_bookshelf_catalog_summary"
    private static let bookAnnotationsMigrationID = "015_book_annotations"
    private static let bookmarkAnchorMigrationID = "017_bookmark_content_anchor"
    /// 阅读统计 PR2：只加新表，记每天每本书每种媒介的阅读秒数。
    private static let readingDailyStatsMigrationID = "016_reading_daily_stats"

    private let dbPointer: OpaquePointer?
    private let unavailableMessage: String?

    init(filename: String = "mtsk.sqlite") {
        let url = Self.databaseURL(filename: filename)
        var pointer: OpaquePointer?
        if sqlite3_open(url.path, &pointer) != SQLITE_OK {
            let message = pointer.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown sqlite open error"
            sqlite3_close(pointer)
            self.dbPointer = nil
            self.unavailableMessage = "database open failed: \(message)"
        } else {
            guard let pointer else {
                self.dbPointer = nil
                self.unavailableMessage = "database open failed: sqlite returned no handle"
                return
            }
            do {
                sqlite3_exec(pointer, "PRAGMA foreign_keys = ON;", nil, nil, nil)
                sqlite3_exec(pointer, "PRAGMA journal_mode = WAL;", nil, nil, nil)
                try Self.runMigrations(dbPointer: pointer)
                try Self.repairLegacySourceMetadata(dbPointer: pointer)
                try Self.repairLegacyVideoSourceTypes(dbPointer: pointer)
                Self.ensureSourceLookupIndexes(dbPointer: pointer)
                self.dbPointer = pointer
                self.unavailableMessage = nil
            } catch {
                sqlite3_close(pointer)
                self.dbPointer = nil
                self.unavailableMessage = "database setup failed: \(error.localizedDescription)"
            }
        }
    }

    deinit {
        sqlite3_close(dbPointer)
    }

    func execute(_ sql: String, bindings: [SQLiteValue] = []) throws {
        guard let dbPointer else {
            throw ReaderError.storageFailure(unavailableMessage ?? "database unavailable")
        }

        try execute(SQLiteStatement(sql, bindings: bindings), dbPointer: dbPointer)
    }

    func executeTransaction(_ statements: [SQLiteStatement]) throws {
        guard let dbPointer else {
            throw ReaderError.storageFailure(unavailableMessage ?? "database unavailable")
        }
        guard !statements.isEmpty else { return }

        try Self.withTransaction(dbPointer: dbPointer) {
            for statement in statements {
                try execute(statement, dbPointer: dbPointer)
            }
        }
    }

    /// No await is allowed inside the closure: reads and writes share the same transaction.
    func withTransaction<T: Sendable>(_ body: @Sendable (isolated Database) throws -> T) throws -> T {
        guard let dbPointer else {
            throw ReaderError.storageFailure(unavailableMessage ?? "database unavailable")
        }
        return try Self.withTransaction(dbPointer: dbPointer) { try body(self) }
    }

    func query(_ sql: String, bindings: [SQLiteValue] = []) throws -> [[String: SQLiteValue]] {
        guard let dbPointer else {
            throw ReaderError.storageFailure(unavailableMessage ?? "database unavailable")
        }

        let statement = try Self.prepare(sql, dbPointer: dbPointer)
        defer { sqlite3_finalize(statement) }
        try Self.bind(bindings, to: statement)

        var rows: [[String: SQLiteValue]] = []
        var stepResult = sqlite3_step(statement)
        while stepResult == SQLITE_ROW {
            var row: [String: SQLiteValue] = [:]
            for index in 0 ..< sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, index))
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER:
                    row[name] = .integer(sqlite3_column_int64(statement, index))
                case SQLITE_FLOAT:
                    row[name] = .double(sqlite3_column_double(statement, index))
                case SQLITE_TEXT:
                    if let text = sqlite3_column_text(statement, index) {
                        row[name] = .text(String(cString: text))
                    } else {
                        row[name] = .null
                    }
                case SQLITE_BLOB:
                    let bytes = sqlite3_column_blob(statement, index)
                    let count = Int(sqlite3_column_bytes(statement, index))
                    row[name] = .blob(bytes.map { Data(bytes: $0, count: count) } ?? Data())
                default:
                    row[name] = .null
                }
            }
            rows.append(row)
            stepResult = sqlite3_step(statement)
        }
        guard stepResult == SQLITE_DONE else {
            throw ReaderError.storageFailure(lastErrorMessage(dbPointer))
        }
        return rows
    }

    /// Guarded immediate transaction for transient source-switch replacement.
    ///
    /// The bookshelf guard (bookshelf progress row or any book_extra row),
    /// the transient-target cleanup, the target insert, and the transient
    /// previous cleanup all run inside a single BEGIN IMMEDIATE transaction, so
    /// a concurrent book_extra/progress write cannot slip between the check and
    /// the write. Guarded deletes never touch bookshelf rows. A guard refusal
    /// throws DatabaseTransientGuardViolation; anything else throws ReaderError.
    ///
    /// When `overwriteTarget` is true (explicit user-confirmed overwrite), the
    /// guard is skipped and the target rows (progress and extra) are removed
    /// unconditionally inside the same transaction; the previous cleanup stays
    /// guarded so a bookshelf previous record is still preserved.
    func executeGuardedTransientReplacement(
        targetBookID: String,
        previousBookID: String?,
        insertTarget: SQLiteStatement,
        overwriteTarget: Bool = false
    ) throws {
        guard let dbPointer else {
            throw ReaderError.storageFailure(unavailableMessage ?? "database unavailable")
        }

        try Self.withTransaction(dbPointer: dbPointer) {
            if !overwriteTarget {
                let status = try Self.transientTargetStatus(
                    targetBookID: targetBookID,
                    dbPointer: dbPointer
                )
                if status == .blockedByBookshelf {
                    throw DatabaseTransientGuardViolation.targetBlockedByBookshelf(targetBookID)
                }
                try Self.execute(
                    SQLiteStatement(
                        "DELETE FROM reading_progress WHERE (id = ? OR book_id = ?) AND in_bookshelf == 0;",
                        bindings: [.text(targetBookID), .text(targetBookID)]
                    ),
                    dbPointer: dbPointer
                )
            } else {
                try Self.execute(
                    SQLiteStatement(
                        "DELETE FROM reading_progress WHERE id = ? OR book_id = ?;",
                        bindings: [.text(targetBookID), .text(targetBookID)]
                    ),
                    dbPointer: dbPointer
                )
                try Self.execute(
                    SQLiteStatement(
                        "DELETE FROM book_extra WHERE book_id = ?;",
                        bindings: [.text(targetBookID)]
                    ),
                    dbPointer: dbPointer
                )
            }
            try Self.execute(insertTarget, dbPointer: dbPointer)
            if let previousBookID, !previousBookID.isEmpty, previousBookID != targetBookID {
                try Self.execute(
                    SQLiteStatement(
                        "DELETE FROM reading_progress WHERE (id = ? OR book_id = ?) AND in_bookshelf == 0;",
                        bindings: [.text(previousBookID), .text(previousBookID)]
                    ),
                    dbPointer: dbPointer
                )
            }
        }
    }

    /// Guarded immediate transaction for bookshelf-entry replacement.
    ///
    /// When `requireTargetNotBookshelf` is true (automatic overwrite of an
    /// observed transient target, or a plain commit), the in-transaction guard
    /// rechecks the target: a concurrently promoted bookshelf row (progress or
    /// extra) aborts with DatabaseTransientGuardViolation before any delete
    /// runs. Explicit user-confirmed overwrites pass false and delete
    /// unconditionally. Plain inserts still fail on UNIQUE conflicts, which
    /// callers map to the typed conflict error.
    func executeGuardedReplaceMigration(
        targetBookID: String,
        requireTargetNotBookshelf: Bool,
        statements: [SQLiteStatement]
    ) throws {
        guard let dbPointer else {
            throw ReaderError.storageFailure(unavailableMessage ?? "database unavailable")
        }

        try Self.withTransaction(dbPointer: dbPointer) {
            if requireTargetNotBookshelf {
                let status = try Self.transientTargetStatus(
                    targetBookID: targetBookID,
                    dbPointer: dbPointer
                )
                if status == .blockedByBookshelf {
                    throw DatabaseTransientGuardViolation.targetBlockedByBookshelf(targetBookID)
                }
            }
            for statement in statements {
                try Self.execute(statement, dbPointer: dbPointer)
            }
        }
    }

    /// 漫画进度与书架进度的原子双写。
    ///
    /// **更新规则（已确认的产品语义）**：漫画自身的续读位置与书架展示的「最近阅读位置」
    /// **分别判定，不要求同进同退**。
    /// - 漫画表：只受它自己的 `updated_at` 条件保护（本次写入不早于漫画行已有时间戳）；
    /// - 书架表：只有本次写入不早于书架行已有时间戳时才更新，否则保留更晚的阅读位置。
    ///
    /// 因此两表允许指向不同章节，这是设计意图而非缺陷：用户在漫画里确实读到了新位置，
    /// 不能因为书架行被另一种阅读模式写得更晚，就把这次续读位置整体丢弃。
    /// 此前的「任一表较新即两表全跳过」会静默丢失漫画续读位置。
    ///
    /// 事务只保证「要么都提交、要么都不提交」，不承担版本协同。
    ///
    /// - Returns: 两条语句中是否有任意一条实际改动了行（供调用方决定是否广播书架变更）。
    @discardableResult
    func executeAtomicComicProgress(
        comicStatement: SQLiteStatement,
        generalStatement: SQLiteStatement?
    ) throws -> Bool {
        guard let dbPointer else {
            throw ReaderError.storageFailure(unavailableMessage ?? "database unavailable")
        }

        var changed = false
        try Self.withTransaction(dbPointer: dbPointer) {
            try Self.execute(comicStatement, dbPointer: dbPointer)
            if sqlite3_changes(dbPointer) > 0 { changed = true }
            if let generalStatement {
                try Self.execute(generalStatement, dbPointer: dbPointer)
                if sqlite3_changes(dbPointer) > 0 { changed = true }
            }
        }
        return changed
    }

    /// Aggregate target status read used both by the public status check and by
    /// the in-transaction guard, so both paths classify identically.
    private enum GuardedTargetStatus {
        case none
        case transient
        case blockedByBookshelf
    }

    private static func transientTargetStatus(
        targetBookID: String,
        dbPointer: OpaquePointer
    ) throws -> GuardedTargetStatus {
        let progressRows = try queryRows(
            SQLiteStatement(
                """
                SELECT COUNT(*) AS progress_count,
                       MAX(CASE WHEN in_bookshelf != 0 THEN 1 ELSE 0 END) AS has_bookshelf
                FROM reading_progress WHERE id = ? OR book_id = ?;
                """,
                bindings: [.text(targetBookID), .text(targetBookID)]
            ),
            dbPointer: dbPointer
        )
        let extraRows = try queryRows(
            SQLiteStatement(
                "SELECT COUNT(*) AS extra_count FROM book_extra WHERE book_id = ?;",
                bindings: [.text(targetBookID)]
            ),
            dbPointer: dbPointer
        )
        let progressCount = progressRows.first?.integer("progress_count") ?? 0
        let hasBookshelfProgress = (progressRows.first?.integer("has_bookshelf") ?? 0) != 0
        let hasExtra = (extraRows.first?.integer("extra_count") ?? 0) > 0
        if hasBookshelfProgress || hasExtra {
            return .blockedByBookshelf
        }
        return progressCount > 0 ? .transient : .none
    }

    private static func queryRows(
        _ command: SQLiteStatement,
        dbPointer: OpaquePointer
    ) throws -> [[String: SQLiteValue]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(dbPointer, command.sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw ReaderError.storageFailure(String(cString: sqlite3_errmsg(dbPointer)))
        }
        defer { sqlite3_finalize(statement) }
        try bind(command.bindings, to: statement)

        var rows: [[String: SQLiteValue]] = []
        var stepResult = sqlite3_step(statement)
        while stepResult == SQLITE_ROW {
            var row: [String: SQLiteValue] = [:]
            for index in 0 ..< sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, index))
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER:
                    row[name] = .integer(sqlite3_column_int64(statement, index))
                case SQLITE_FLOAT:
                    row[name] = .double(sqlite3_column_double(statement, index))
                case SQLITE_TEXT:
                    if let text = sqlite3_column_text(statement, index) {
                        row[name] = .text(String(cString: text))
                    } else {
                        row[name] = .null
                    }
                case SQLITE_BLOB:
                    let bytes = sqlite3_column_blob(statement, index)
                    let count = Int(sqlite3_column_bytes(statement, index))
                    row[name] = .blob(bytes.map { Data(bytes: $0, count: count) } ?? Data())
                default:
                    row[name] = .null
                }
            }
            rows.append(row)
            stepResult = sqlite3_step(statement)
        }
        guard stepResult == SQLITE_DONE else {
            throw ReaderError.storageFailure(String(cString: sqlite3_errmsg(dbPointer)))
        }
        return rows
    }

    private static func runMigrations(dbPointer: OpaquePointer) throws {
        try withTransaction(dbPointer: dbPointer) {
            try execute(
                """
                CREATE TABLE IF NOT EXISTS schema_migrations (
                    id TEXT PRIMARY KEY,
                    applied_at REAL NOT NULL
                );
                """,
                dbPointer: dbPointer
            )
            if try migrationApplied(initialSchemaMigrationID, dbPointer: dbPointer) == false {
                try createTables(dbPointer: dbPointer)
                try execute(
                    "INSERT INTO schema_migrations (id, applied_at) VALUES ('\(initialSchemaMigrationID)', \(Date().timeIntervalSince1970));",
                    dbPointer: dbPointer
                )
            }

            if try migrationApplied(readingProgressInBookshelfMigrationID, dbPointer: dbPointer) == false {
                try ensureColumnExists(
                    dbPointer: dbPointer,
                    table: "reading_progress",
                    column: "in_bookshelf",
                    definition: "INTEGER NOT NULL DEFAULT 1"
                )
                try execute(
                    "INSERT INTO schema_migrations (id, applied_at) VALUES ('\(readingProgressInBookshelfMigrationID)', \(Date().timeIntervalSince1970));",
                    dbPointer: dbPointer
                )
            }

            if try migrationApplied(sourceCheckJobsMigrationID, dbPointer: dbPointer) == false {
                try execute(
                    """
                    CREATE TABLE IF NOT EXISTS source_check_jobs (
                        id TEXT PRIMARY KEY,
                        created_at REAL NOT NULL,
                        keyword TEXT NOT NULL DEFAULT '',
                        mode TEXT NOT NULL DEFAULT 'full',
                        status TEXT NOT NULL,
                        total_count INTEGER NOT NULL DEFAULT 0,
                        finished_at REAL
                    );
                    """,
                    dbPointer: dbPointer
                )
                try execute(
                    """
                    CREATE TABLE IF NOT EXISTS source_check_items (
                        job_id TEXT NOT NULL,
                        source_alias TEXT NOT NULL,
                        source_name TEXT NOT NULL DEFAULT '',
                        source_revision REAL NOT NULL DEFAULT 0,
                        status TEXT NOT NULL,
                        outcome TEXT,
                        failure_group TEXT,
                        stages_json TEXT,
                        started_at REAL,
                        finished_at REAL,
                        note TEXT,
                        PRIMARY KEY (job_id, source_alias)
                    );
                    """,
                    dbPointer: dbPointer
                )
                try execute(
                    "INSERT INTO schema_migrations (id, applied_at) VALUES ('\(sourceCheckJobsMigrationID)', \(Date().timeIntervalSince1970));",
                    dbPointer: dbPointer
                )
            }

            if try migrationApplied(sourceCheckJobAutoDisableMigrationID, dbPointer: dbPointer) == false {
                try ensureColumnExists(
                    dbPointer: dbPointer,
                    table: "source_check_jobs",
                    column: "auto_disable",
                    definition: "INTEGER NOT NULL DEFAULT 0"
                )
                try execute(
                    "INSERT INTO schema_migrations (id, applied_at) VALUES ('\(sourceCheckJobAutoDisableMigrationID)', \(Date().timeIntervalSince1970));",
                    dbPointer: dbPointer
                )
            }

            // speech-resume：老用户库 001 已执行，不会再走 createTables，
            // 听书进度表与墓碑表必须经独立迁移补建（新库走 createTables + 本迁移，幂等）。
            if try migrationApplied(readAloudProgressMigrationID, dbPointer: dbPointer) == false {
                try createReadAloudProgressTables(dbPointer: dbPointer)
                try execute(
                    "INSERT INTO schema_migrations (id, applied_at) VALUES ('\(readAloudProgressMigrationID)', \(Date().timeIntervalSince1970));",
                    dbPointer: dbPointer
                )
            }

            // manga PR-2：漫画清单缓存表独立迁移（新库走 createTables + 本迁移，幂等）。
            if try migrationApplied(comicManifestMigrationID, dbPointer: dbPointer) == false {
                try createComicManifestTables(dbPointer: dbPointer)
                try execute(
                    "INSERT INTO schema_migrations (id, applied_at) VALUES ('\(comicManifestMigrationID)', \(Date().timeIntervalSince1970));",
                    dbPointer: dbPointer
                )
            }

            // manga PR-5：漫画阅读位置表独立迁移（页序号独立存放，不复用文字 locator 列）。
            if try migrationApplied(comicReadingProgressMigrationID, dbPointer: dbPointer) == false {
                try createComicReadingProgressTables(dbPointer: dbPointer)
                try execute(
                    "INSERT INTO schema_migrations (id, applied_at) VALUES ('\(comicReadingProgressMigrationID)', \(Date().timeIntervalSince1970));",
                    dbPointer: dbPointer
                )
            }

            if try migrationApplied(chapterListScopeMigrationID, dbPointer: dbPointer) == false {
                try ensureColumnExists(
                    dbPointer: dbPointer,
                    table: "chapter_list_cache",
                    column: "context_scope",
                    definition: "TEXT NOT NULL DEFAULT ''"
                )
                try execute(
                    """
                    INSERT INTO schema_migrations (id, applied_at)
                    VALUES ('\(chapterListScopeMigrationID)', \(Date().timeIntervalSince1970));
                    """,
                    dbPointer: dbPointer
                )
            }

            // 听书进度的文字锚点：文本变化（繁简/过滤/书源改版）后按它重新定位。
            if try migrationApplied(readAloudAnchorMigrationID, dbPointer: dbPointer) == false {
                try ensureColumnExists(
                    dbPointer: dbPointer,
                    table: "read_aloud_progress",
                    column: "anchor_text",
                    definition: "TEXT"
                )
                try ensureColumnExists(dbPointer: dbPointer, table: "read_aloud_progress", column: "anchor_prefix", definition: "TEXT")
                try ensureColumnExists(dbPointer: dbPointer, table: "read_aloud_progress", column: "chapter_length", definition: "INTEGER")
                try execute(
                    """
                    INSERT INTO schema_migrations (id, applied_at)
                    VALUES ('\(readAloudAnchorMigrationID)', \(Date().timeIntervalSince1970));
                    """,
                    dbPointer: dbPointer
                )
            }

            // 书架目录摘要（P2a）：只加新表，不改已有表；新装与升级都走这里。缺行时书架按原路径现算。
            if try migrationApplied(bookshelfCatalogSummaryMigrationID, dbPointer: dbPointer) == false {
                try execute(
                    """
                    CREATE TABLE IF NOT EXISTS bookshelf_catalog_summary (
                        book_id TEXT PRIMARY KEY,
                        source_id TEXT NOT NULL,
                        cache_chapter_list_url TEXT NOT NULL,
                        cache_fetched_at REAL NOT NULL,
                        chapter_count INTEGER NOT NULL,
                        latest_chapter_title TEXT,
                        catalog_url TEXT
                    );
                    """,
                    dbPointer: dbPointer
                )
                try execute(
                    """
                    INSERT INTO schema_migrations (id, applied_at)
                    VALUES ('\(bookshelfCatalogSummaryMigrationID)', \(Date().timeIntervalSince1970));
                    """,
                    dbPointer: dbPointer
                )
            }
            // Add only the column at launch. Old rules are projected in bounded
            // batches when a source list is first opened, not during startup.
            if try migrationApplied("011_source_list_metadata", dbPointer: dbPointer) == false {
                try ensureColumnExists(dbPointer: dbPointer, table: "sources",
                                       column: "list_metadata", definition: "TEXT")
                try execute("INSERT INTO schema_migrations (id, applied_at) VALUES ('011_source_list_metadata', \(Date().timeIntervalSince1970));",
                            dbPointer: dbPointer)
            }
            if try migrationApplied("014_chapter_cache_identity", dbPointer: dbPointer) == false {
                // Old scoped IDs remain intact. Their book URL is recovered lazily
                // on read, so startup does not decode or rewrite chapter payloads.
                try ensureColumnExists(dbPointer: dbPointer, table: "chapter_cache",
                                       column: "book_url", definition: "TEXT")
                try execute("CREATE INDEX IF NOT EXISTS idx_chapter_cache_file_path ON chapter_cache(file_path);",
                            dbPointer: dbPointer)
                try execute("INSERT INTO schema_migrations (id, applied_at) VALUES ('014_chapter_cache_identity', \(Date().timeIntervalSince1970));",
                            dbPointer: dbPointer)
            }
            // Existing installations already applied 001 and never re-enter createTables.
            if try migrationApplied(bookAnnotationsMigrationID, dbPointer: dbPointer) == false {
                try createBookAnnotationsTable(dbPointer: dbPointer)
                try execute(
                    "INSERT INTO schema_migrations (id, applied_at) VALUES ('\(bookAnnotationsMigrationID)', \(Date().timeIntervalSince1970));",
                    dbPointer: dbPointer
                )
            }

            // 阅读统计 PR2：只加新表，老库和新库都走这里（幂等）。
            if try migrationApplied(readingDailyStatsMigrationID, dbPointer: dbPointer) == false {
                try execute(
                    """
                    CREATE TABLE IF NOT EXISTS reading_daily_stats (
                        day_key TEXT NOT NULL,
                        book_id TEXT NOT NULL,
                        media_type TEXT NOT NULL,
                        book_title TEXT NOT NULL DEFAULT '',
                        seconds INTEGER NOT NULL DEFAULT 0,
                        updated_at REAL NOT NULL,
                        PRIMARY KEY (day_key, book_id, media_type)
                    );
                    """,
                    dbPointer: dbPointer
                )
                try execute(
                    "CREATE INDEX IF NOT EXISTS idx_reading_daily_stats_day ON reading_daily_stats(day_key);",
                    dbPointer: dbPointer
                )
                try execute(
                    """
                    INSERT INTO schema_migrations (id, applied_at)
                    VALUES ('\(readingDailyStatsMigrationID)', \(Date().timeIntervalSince1970));
                    """,
                    dbPointer: dbPointer
                )
            }

            // 新装和升级共用外层事务。旧书签保留 -1，首次打开时回填内容坐标。
            if try migrationApplied(bookmarkAnchorMigrationID, dbPointer: dbPointer) == false {
                try ensureColumnExists(
                    dbPointer: dbPointer,
                    table: "bookmarks",
                    column: "utf16_offset",
                    definition: "INTEGER NOT NULL DEFAULT -1"
                )
                try ensureColumnExists(
                    dbPointer: dbPointer,
                    table: "bookmarks",
                    column: "anchor_quote",
                    definition: "TEXT NOT NULL DEFAULT ''"
                )
                try ensureColumnExists(
                    dbPointer: dbPointer,
                    table: "bookmarks",
                    column: "anchor_prefix",
                    definition: "TEXT NOT NULL DEFAULT ''"
                )
                try ensureColumnExists(
                    dbPointer: dbPointer,
                    table: "bookmarks",
                    column: "anchor_suffix",
                    definition: "TEXT NOT NULL DEFAULT ''"
                )
                // 已锚定的书签按 (book, chapter, offset) 唯一；未锚定的旧记录不参与该约束。
                try execute(
                    """
                    CREATE UNIQUE INDEX IF NOT EXISTS idx_bookmarks_anchor
                    ON bookmarks(book_id, chapter_url, utf16_offset)
                    WHERE utf16_offset >= 0;
                    """,
                    dbPointer: dbPointer
                )
                try execute(
                    """
                    CREATE INDEX IF NOT EXISTS idx_bookmarks_chapter_page
                    ON bookmarks(book_id, chapter_url, page_index);
                    """,
                    dbPointer: dbPointer
                )
                try execute(
                    "INSERT INTO schema_migrations (id, applied_at) VALUES ('\(bookmarkAnchorMigrationID)', \(Date().timeIntervalSince1970));",
                    dbPointer: dbPointer
                )
            }
        }
    }

    /// speech-resume 表组：听书进度 + 删除墓碑。
    /// 墓碑表让“删除后迟到保存”在存储层即可判定丢弃，不依赖调用方时序。
    private static func createReadAloudProgressTables(dbPointer: OpaquePointer) throws {
        try execute(
            """
            CREATE TABLE IF NOT EXISTS read_aloud_progress (
                book_id TEXT PRIMARY KEY,
                source_id TEXT NOT NULL DEFAULT '',
                chapter_id TEXT NOT NULL DEFAULT '',
                chapter_url TEXT NOT NULL DEFAULT '',
                chapter_title TEXT NOT NULL DEFAULT '',
                chapter_index INTEGER NOT NULL DEFAULT 0,
                text_offset INTEGER NOT NULL DEFAULT 0,
                cue_id TEXT,
                anchor_text TEXT,
                anchor_prefix TEXT,
                chapter_length INTEGER,
                updated_at REAL NOT NULL
            );
            """,
            dbPointer: dbPointer
        )
        // 表可能是更早版本建的（没有 anchor_text）：补列，幂等。
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "read_aloud_progress",
            column: "anchor_text",
            definition: "TEXT"
        )
        try ensureColumnExists(dbPointer: dbPointer, table: "read_aloud_progress", column: "anchor_prefix", definition: "TEXT")
        try ensureColumnExists(dbPointer: dbPointer, table: "read_aloud_progress", column: "chapter_length", definition: "INTEGER")
        try execute(
            """
            CREATE TABLE IF NOT EXISTS read_aloud_tombstones (
                book_id TEXT PRIMARY KEY,
                created_at REAL NOT NULL
            );
            """,
            dbPointer: dbPointer
        )
    }

    /// manga PR-2 清单缓存：结构化清单 JSON + 内容版本，原文变化即失效。
    /// 章节键沿用 chapter_cache 语义（source_id + 归一化 chapter_url，可选 book 作用域）。
    private static func createComicManifestTables(dbPointer: OpaquePointer) throws {        try execute(
            """
            CREATE TABLE IF NOT EXISTS comic_chapter_manifest (
                id TEXT PRIMARY KEY,
                book_id TEXT NOT NULL DEFAULT '',
                source_id TEXT NOT NULL DEFAULT '',
                chapter_url TEXT NOT NULL DEFAULT '',
                revision TEXT NOT NULL DEFAULT '',
                manifest_json TEXT NOT NULL DEFAULT '',
                fetched_at REAL NOT NULL
            );
            """,
            dbPointer: dbPointer
        )
        try execute(
            """
            CREATE INDEX IF NOT EXISTS idx_comic_manifest_book
            ON comic_chapter_manifest(book_id, fetched_at DESC);
            """,
            dbPointer: dbPointer
        )
    }

    /// manga PR-5 阅读位置：页序号独立存放，不复用 paragraphIndex/textOffset。
    private static func createComicReadingProgressTables(dbPointer: OpaquePointer) throws {
        try execute(
            """
            CREATE TABLE IF NOT EXISTS comic_reading_progress (
                book_id TEXT PRIMARY KEY,
                source_id TEXT NOT NULL DEFAULT '',
                chapter_id TEXT NOT NULL DEFAULT '',
                chapter_url TEXT NOT NULL DEFAULT '',
                chapter_title TEXT NOT NULL DEFAULT '',
                chapter_index INTEGER NOT NULL DEFAULT 0,
                page_index INTEGER NOT NULL DEFAULT 0,
                page_count INTEGER NOT NULL DEFAULT 0,
                progress_in_page REAL NOT NULL DEFAULT 0,
                mode TEXT NOT NULL DEFAULT 'scroll',
                updated_at REAL NOT NULL
            );
            """,
            dbPointer: dbPointer
        )
    }

    private static func createBookAnnotationsTable(dbPointer: OpaquePointer) throws {
        try execute(
            """
            CREATE TABLE IF NOT EXISTS book_annotations (
                id TEXT PRIMARY KEY,
                book_id TEXT NOT NULL,
                source_id TEXT NOT NULL DEFAULT '',
                chapter_id TEXT NOT NULL DEFAULT '',
                chapter_url TEXT NOT NULL DEFAULT '',
                chapter_title TEXT NOT NULL DEFAULT '',
                chapter_index INTEGER NOT NULL DEFAULT 0,
                utf16_location INTEGER NOT NULL DEFAULT 0,
                utf16_length INTEGER NOT NULL DEFAULT 0,
                quote_text TEXT NOT NULL DEFAULT '',
                prefix_context TEXT NOT NULL DEFAULT '',
                suffix_context TEXT NOT NULL DEFAULT '',
                style TEXT NOT NULL DEFAULT 'wave',
                color TEXT NOT NULL DEFAULT 'terracotta',
                note_text TEXT,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );
            """,
            dbPointer: dbPointer
        )
        try execute(
            """
            CREATE INDEX IF NOT EXISTS idx_book_annotations_book_updated
            ON book_annotations(book_id, chapter_index ASC, utf16_location ASC, updated_at DESC);
            """,
            dbPointer: dbPointer
        )
    }

    private static func createTables(dbPointer: OpaquePointer?) throws {
        guard let dbPointer else {
            throw ReaderError.storageFailure("database unavailable")
        }
        try execute(
            """
            CREATE TABLE IF NOT EXISTS sources (
                id TEXT PRIMARY KEY,
                alias TEXT NOT NULL,
                book_source_url TEXT NOT NULL DEFAULT '',
                source_group TEXT,
                source_name TEXT NOT NULL,
                source_url TEXT NOT NULL,
                enable INTEGER NOT NULL,
                weight INTEGER NOT NULL,
                raw_json TEXT NOT NULL,
                normalized_json TEXT NOT NULL,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );
            """,
            dbPointer: dbPointer
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "sources",
            column: "book_source_url",
            definition: "TEXT NOT NULL DEFAULT ''"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "sources",
            column: "source_group",
            definition: "TEXT"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "sources",
            column: "custom_order",
            definition: "INTEGER NOT NULL DEFAULT 0"
        )
        try execute(
            """
            UPDATE sources
            SET book_source_url = TRIM(json_extract(raw_json, '$.bookSourceUrl'))
            WHERE (book_source_url = '' OR book_source_url IS NULL)
              AND json_valid(raw_json) = 1
              AND json_extract(raw_json, '$.bookSourceUrl') IS NOT NULL
              AND TRIM(json_extract(raw_json, '$.bookSourceUrl')) <> '';
            """,
            dbPointer: dbPointer
        )
        try execute(
            """
            UPDATE sources
            SET book_source_url = TRIM(json_extract(raw_json, '$.legadoSource.bookSourceUrl'))
            WHERE (book_source_url = '' OR book_source_url IS NULL)
              AND json_valid(raw_json) = 1
              AND json_extract(raw_json, '$.legadoSource.bookSourceUrl') IS NOT NULL
              AND TRIM(json_extract(raw_json, '$.legadoSource.bookSourceUrl')) <> '';
            """,
            dbPointer: dbPointer
        )
        try execute(
            """
            UPDATE sources
            SET book_source_url = source_url
            WHERE book_source_url = '' OR book_source_url IS NULL;
            """,
            dbPointer: dbPointer
        )
        try execute(
            """
            DELETE FROM sources
            WHERE book_source_url <> ''
              AND rowid NOT IN (
                SELECT MAX(rowid)
                FROM sources
                WHERE book_source_url <> ''
                GROUP BY book_source_url
              );
            """,
            dbPointer: dbPointer
        )
        try execute(
            """
            CREATE UNIQUE INDEX IF NOT EXISTS idx_sources_book_source_url
            ON sources(book_source_url)
            WHERE book_source_url <> '';
            """,
            dbPointer: dbPointer
        )
        try execute(
            """
            UPDATE sources
            SET source_group = TRIM(json_extract(raw_json, '$.bookSourceGroup'))
            WHERE (source_group = '' OR source_group IS NULL)
              AND json_valid(raw_json) = 1
              AND json_extract(raw_json, '$.bookSourceGroup') IS NOT NULL
              AND TRIM(json_extract(raw_json, '$.bookSourceGroup')) <> '';
            """,
            dbPointer: dbPointer
        )
        try execute(
            """
            UPDATE sources
            SET source_group = TRIM(json_extract(raw_json, '$.legadoSource.bookSourceGroup'))
            WHERE (source_group = '' OR source_group IS NULL)
              AND json_valid(raw_json) = 1
              AND json_extract(raw_json, '$.legadoSource.bookSourceGroup') IS NOT NULL
              AND TRIM(json_extract(raw_json, '$.legadoSource.bookSourceGroup')) <> '';
            """,
            dbPointer: dbPointer
        )
        try execute(
            """
            UPDATE sources
            SET source_group = TRIM(json_extract(raw_json, '$.sourceGroup'))
            WHERE (source_group = '' OR source_group IS NULL)
              AND json_valid(raw_json) = 1
              AND json_extract(raw_json, '$.sourceGroup') IS NOT NULL
              AND TRIM(json_extract(raw_json, '$.sourceGroup')) <> '';
            """,
            dbPointer: dbPointer
        )

        try execute(
            """
            CREATE TABLE IF NOT EXISTS chapter_cache (
                id TEXT PRIMARY KEY,
                source_id TEXT NOT NULL,
                chapter_url TEXT NOT NULL,
                title TEXT,
                raw_content TEXT NOT NULL,
                clean_content TEXT NOT NULL,
                fetched_at REAL NOT NULL,
                file_path TEXT NOT NULL DEFAULT '',
                fingerprint TEXT NOT NULL DEFAULT '',
                byte_count INTEGER NOT NULL DEFAULT 0,
                last_access_at REAL NOT NULL DEFAULT 0,
                schema_version INTEGER NOT NULL DEFAULT 1
            );
            """,
            dbPointer: dbPointer
        )

        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "chapter_cache",
            column: "file_path",
            definition: "TEXT NOT NULL DEFAULT ''"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "chapter_cache",
            column: "fingerprint",
            definition: "TEXT NOT NULL DEFAULT ''"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "chapter_cache",
            column: "byte_count",
            definition: "INTEGER NOT NULL DEFAULT 0"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "chapter_cache",
            column: "last_access_at",
            definition: "REAL NOT NULL DEFAULT 0"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "chapter_cache",
            column: "schema_version",
            definition: "INTEGER NOT NULL DEFAULT 1"
        )

        try execute(
            """
            CREATE TABLE IF NOT EXISTS chapter_list_cache (
                id TEXT PRIMARY KEY,
                source_id TEXT NOT NULL,
                chapter_list_url TEXT NOT NULL,
                chapters_json TEXT NOT NULL,
                fetched_at REAL NOT NULL,
                toc_html TEXT,
                context_scope TEXT NOT NULL DEFAULT ''
            );
            """,
            dbPointer: dbPointer
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "chapter_list_cache",
            column: "toc_html",
            definition: "TEXT"
        )

        try execute(
            """
            CREATE TABLE IF NOT EXISTS reading_progress (
                id TEXT PRIMARY KEY,
                book_id TEXT NOT NULL,
                book_title TEXT NOT NULL DEFAULT '',
                author TEXT NOT NULL DEFAULT '',
                cover_url TEXT NOT NULL DEFAULT '',
                cover_local_path TEXT NOT NULL DEFAULT '',
                chapter_url TEXT NOT NULL,
                chapter_title TEXT NOT NULL,
                offset REAL NOT NULL,
                in_bookshelf INTEGER NOT NULL DEFAULT 1,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );
            """,
            dbPointer: dbPointer
        )

        try createReadAloudProgressTables(dbPointer: dbPointer)
        try createComicManifestTables(dbPointer: dbPointer)
        try createComicReadingProgressTables(dbPointer: dbPointer)

        try execute(
            """
            CREATE TABLE IF NOT EXISTS book_extra (
                book_id TEXT PRIMARY KEY,
                custom_cover TEXT,
                custom_intro TEXT,
                group_id TEXT,
                stop_update INTEGER NOT NULL DEFAULT 0,
                total_chapter_num INTEGER NOT NULL DEFAULT 0,
                last_check_time REAL NOT NULL DEFAULT 0,
                custom_tag TEXT,
                extra_json TEXT
            );
            """,
            dbPointer: dbPointer
        )
        try execute(
            """
            CREATE INDEX IF NOT EXISTS idx_book_extra_group
            ON book_extra(group_id);
            """,
            dbPointer: dbPointer
        )

        try execute(
            """
            CREATE TABLE IF NOT EXISTS bookmarks (
                id TEXT PRIMARY KEY,
                book_id TEXT NOT NULL,
                book_title TEXT NOT NULL DEFAULT '',
                chapter_url TEXT NOT NULL,
                chapter_title TEXT NOT NULL DEFAULT '',
                page_index INTEGER NOT NULL DEFAULT 0,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );
            """,
            dbPointer: dbPointer
        )
        try execute(
            """
            CREATE INDEX IF NOT EXISTS idx_bookmarks_book_id_updated
            ON bookmarks(book_id, updated_at DESC);
            """,
            dbPointer: dbPointer
        )

        try createBookAnnotationsTable(dbPointer: dbPointer)

        // Lightweight migration for existing local databases (idempotent).
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "book_title",
            definition: "TEXT NOT NULL DEFAULT ''"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "author",
            definition: "TEXT NOT NULL DEFAULT ''"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "cover_url",
            definition: "TEXT NOT NULL DEFAULT ''"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "cover_local_path",
            definition: "TEXT NOT NULL DEFAULT ''"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "created_at",
            definition: "REAL NOT NULL DEFAULT 0"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "source_id",
            definition: "TEXT NOT NULL DEFAULT ''"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "chapter_id",
            definition: "TEXT NOT NULL DEFAULT ''"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "chapter_index",
            definition: "INTEGER NOT NULL DEFAULT 0"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "paragraph_index",
            definition: "INTEGER NOT NULL DEFAULT 0"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "text_offset",
            definition: "INTEGER NOT NULL DEFAULT 0"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "scroll_offset",
            definition: "REAL NOT NULL DEFAULT 0"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "page_index",
            definition: "INTEGER NOT NULL DEFAULT 0"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "total_pages",
            definition: "INTEGER NOT NULL DEFAULT 1"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "progress_percent",
            definition: "REAL NOT NULL DEFAULT 0"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "reading_mode",
            definition: "TEXT NOT NULL DEFAULT 'paged'"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "font_size",
            definition: "REAL NOT NULL DEFAULT 0"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "line_height",
            definition: "REAL NOT NULL DEFAULT 0"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "screen_width",
            definition: "REAL NOT NULL DEFAULT 0"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "screen_height",
            definition: "REAL NOT NULL DEFAULT 0"
        )
        try ensureColumnExists(
            dbPointer: dbPointer,
            table: "reading_progress",
            column: "in_bookshelf",
            definition: "INTEGER NOT NULL DEFAULT 1"
        )
    }

    private static func prepare(_ sql: String, dbPointer: OpaquePointer) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(dbPointer, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ReaderError.storageFailure(String(cString: sqlite3_errmsg(dbPointer)))
        }
        return statement
    }

    private func bind(_ bindings: [SQLiteValue], to statement: OpaquePointer) throws {
        try Self.bind(bindings, to: statement)
    }

    private static func bind(_ bindings: [SQLiteValue], to statement: OpaquePointer) throws {
        for (offset, value) in bindings.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .integer(let value):
                result = sqlite3_bind_int64(statement, index, value)
            case .double(let value):
                result = sqlite3_bind_double(statement, index, value)
            case .text(let value):
                result = sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
            case .blob(let value):
                result = value.withUnsafeBytes { rawBuffer in
                    sqlite3_bind_blob(statement, index, rawBuffer.baseAddress, Int32(value.count), SQLITE_TRANSIENT)
                }
            case .null:
                result = sqlite3_bind_null(statement, index)
            }

            guard result == SQLITE_OK else {
                throw ReaderError.storageFailure("sqlite bind failed at index \(index)")
            }
        }
    }

    private func lastErrorMessage(_ dbPointer: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(dbPointer))
    }

    private func execute(_ command: SQLiteStatement, dbPointer: OpaquePointer) throws {
        try Self.execute(command, dbPointer: dbPointer)
    }

    private static func execute(_ command: SQLiteStatement, dbPointer: OpaquePointer) throws {
        let statement = try prepare(command.sql, dbPointer: dbPointer)
        defer { sqlite3_finalize(statement) }
        try bind(command.bindings, to: statement)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw ReaderError.storageFailure(String(cString: sqlite3_errmsg(dbPointer)))
        }
    }

    private static func databaseURL(filename: String) -> URL {
        let baseURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let directory = baseURL.appendingPathComponent("mtsk", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(filename)
    }

    private static func execute(_ sql: String, dbPointer: OpaquePointer) throws {
        guard sqlite3_exec(dbPointer, sql, nil, nil, nil) == SQLITE_OK else {
            throw ReaderError.storageFailure(String(cString: sqlite3_errmsg(dbPointer)))
        }
    }

    private static func withTransaction<T>(
        dbPointer: OpaquePointer,
        operation: () throws -> T
    ) throws -> T {
        try execute("BEGIN IMMEDIATE TRANSACTION;", dbPointer: dbPointer)
        do {
            let result = try operation()
            try execute("COMMIT TRANSACTION;", dbPointer: dbPointer)
            return result
        } catch {
            sqlite3_exec(dbPointer, "ROLLBACK TRANSACTION;", nil, nil, nil)
            throw error
        }
    }

    private static func migrationApplied(_ id: String, dbPointer: OpaquePointer) throws -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            dbPointer,
            "SELECT 1 FROM schema_migrations WHERE id = ? LIMIT 1;",
            -1,
            &statement,
            nil
        ) == SQLITE_OK,
        let statement else {
            throw ReaderError.storageFailure(String(cString: sqlite3_errmsg(dbPointer)))
        }
        defer { sqlite3_finalize(statement) }

        guard sqlite3_bind_text(statement, 1, id, -1, SQLITE_TRANSIENT) == SQLITE_OK else {
            throw ReaderError.storageFailure(String(cString: sqlite3_errmsg(dbPointer)))
        }
        let result = sqlite3_step(statement)
        if result == SQLITE_ROW {
            return true
        }
        guard result == SQLITE_DONE else {
            throw ReaderError.storageFailure(String(cString: sqlite3_errmsg(dbPointer)))
        }
        return false
    }

    /// `sources` 的定位与查重查询是 `alias = ? OR id = ? OR book_source_url = ? OR source_url = ?`
    /// （以及只含其中两列的变体）。四列都能走索引时 SQLite 用 MULTI-INDEX OR，只要有一列不能，
    /// 整条查询就退化成整表扫描：导入 1000 条书源时，库里已有 3000 条，预览与确认各要扫 2000 次以上。
    ///
    /// `id` 是主键；`alias`、`source_url` 原先没有索引；已有的 `idx_sources_book_source_url`
    /// 是部分唯一索引（`WHERE book_source_url <> ''`），带参数的等值查询无法证明条件成立，用不上它，
    /// 所以另建一份普通索引。
    ///
    /// 纯性能索引：每次启动执行、幂等，老库升级后第一次启动会补建；建失败只是回到旧的慢路径，不影响库可用。
    private static func ensureSourceLookupIndexes(dbPointer: OpaquePointer) {
        let statements = [
            "CREATE INDEX IF NOT EXISTS idx_sources_alias ON sources(alias);",
            "CREATE INDEX IF NOT EXISTS idx_sources_source_url ON sources(source_url);",
            "CREATE INDEX IF NOT EXISTS idx_sources_book_source_url_lookup ON sources(book_source_url);"
        ]
        for sql in statements {
            try? execute(sql, dbPointer: dbPointer)
        }
    }

    /// Older imports retained the Legado type but normalized unknown type 4 to text.
    /// Repair persisted projections together so existing libraries need no reimport.
    private static func repairLegacyVideoSourceTypes(dbPointer: OpaquePointer) throws {
        try withTransaction(dbPointer: dbPointer) {
            let migrationID = "013_legado_video_type"
            guard try !migrationApplied(migrationID, dbPointer: dbPointer) else { return }
            try execute(
                """
                UPDATE sources
                SET raw_json = CASE
                      WHEN json_type(raw_json, '$.legadoSource') = 'object'
                      THEN json_set(raw_json, '$.sourceType', 'video') ELSE raw_json END,
                    normalized_json = json_set(normalized_json, '$.sourceType', 'video'),
                    list_metadata = NULL
                WHERE CASE WHEN json_valid(raw_json) AND json_valid(normalized_json) THEN
                    (json_extract(raw_json, '$.bookSourceType') IN (4, '4')
                     OR json_extract(raw_json, '$.legadoSource.bookSourceType') IN (4, '4')
                     OR json_extract(normalized_json, '$.legadoSource.bookSourceType') IN (4, '4'))
                    ELSE 0 END;
                """,
                dbPointer: dbPointer
            )
            try execute("INSERT INTO schema_migrations (id, applied_at) VALUES ('\(migrationID)', \(Date().timeIntervalSince1970));",
                        dbPointer: dbPointer)
        }
    }

    private static func repairLegacySourceMetadata(dbPointer: OpaquePointer) throws {
        try withTransaction(dbPointer: dbPointer) {
            let migrationID = "012_source_metadata_repair_once"
            guard try !migrationApplied(migrationID, dbPointer: dbPointer) else { return }
            try execute(
                """
                UPDATE OR IGNORE sources
                SET book_source_url = TRIM(json_extract(raw_json, '$.bookSourceUrl'))
                WHERE (book_source_url = '' OR book_source_url IS NULL)
                  AND json_valid(raw_json) = 1
                  AND json_extract(raw_json, '$.bookSourceUrl') IS NOT NULL
                  AND TRIM(json_extract(raw_json, '$.bookSourceUrl')) <> '';
                """,
                dbPointer: dbPointer
            )
            try execute(
                """
                UPDATE OR IGNORE sources
                SET book_source_url = TRIM(json_extract(raw_json, '$.legadoSource.bookSourceUrl'))
                WHERE (book_source_url = '' OR book_source_url IS NULL)
                  AND json_valid(raw_json) = 1
                  AND json_extract(raw_json, '$.legadoSource.bookSourceUrl') IS NOT NULL
                  AND TRIM(json_extract(raw_json, '$.legadoSource.bookSourceUrl')) <> '';
                """,
                dbPointer: dbPointer
            )
            // 原生香色源的 book_source_url 故意留空（同站多源共用网址，见 SQLiteSourceRepository.upsertLocked），
            // 每次启动的修复不能把网址填回去，否则其中一行又会被按网址认成「已有书源」。
            try execute(
                """
                UPDATE OR IGNORE sources
                SET book_source_url = source_url
                WHERE (book_source_url = '' OR book_source_url IS NULL)
                  AND NOT (json_valid(normalized_json) = 1
                           AND json_extract(normalized_json, '$.ruleEngine') = 'xiangse-adapter');
                """,
                dbPointer: dbPointer
            )
            try execute(
                """
                UPDATE sources
                SET source_group = COALESCE(
                    NULLIF(TRIM(json_extract(raw_json, '$.bookSourceGroup')), ''),
                    NULLIF(TRIM(json_extract(raw_json, '$.legadoSource.bookSourceGroup')), ''),
                    NULLIF(TRIM(json_extract(raw_json, '$.sourceGroup')), '')
                )
                WHERE (source_group = '' OR source_group IS NULL)
                  AND json_valid(raw_json) = 1;
                """,
                dbPointer: dbPointer
            )
            try execute("INSERT INTO schema_migrations (id, applied_at) VALUES ('\(migrationID)', \(Date().timeIntervalSince1970));",
                        dbPointer: dbPointer)
        }
    }

    private static func ensureColumnExists(
        dbPointer: OpaquePointer,
        table: String,
        column: String,
        definition: String
    ) throws {
        if try columnExists(dbPointer: dbPointer, table: table, column: column) {
            return
        }
        do {
            try execute(
                "ALTER TABLE \(table) ADD COLUMN \(column) \(definition);",
                dbPointer: dbPointer
            )
        } catch {
            // Multi-open race or legacy migration rerun: ignore if DB already has the column.
            if let error = error as? ReaderError,
               case .storageFailure(let message) = error,
               message.localizedCaseInsensitiveContains("duplicate column name"),
               message.localizedCaseInsensitiveContains(column) {
                return
            }
            throw error
        }
    }

    private static func columnExists(dbPointer: OpaquePointer, table: String, column: String) throws -> Bool {
        let sql = "PRAGMA table_info(\(table));"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(dbPointer, sql, -1, &statement, nil) == SQLITE_OK else {
            throw ReaderError.storageFailure(String(cString: sqlite3_errmsg(dbPointer)))
        }
        defer { sqlite3_finalize(statement) }

        var stepResult = sqlite3_step(statement)
        while stepResult == SQLITE_ROW {
            if let nameC = sqlite3_column_text(statement, 1) {
                let name = String(cString: nameC)
                if name == column {
                    return true
                }
            }
            stepResult = sqlite3_step(statement)
        }
        guard stepResult == SQLITE_DONE else {
            throw ReaderError.storageFailure(String(cString: sqlite3_errmsg(dbPointer)))
        }
        return false
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
