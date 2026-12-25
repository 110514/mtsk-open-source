//
//  SQLiteBookRepositories.swift
//  mtsk
//
//  PR-13（2026-09-23 结构债清偿）：自 Repositories.swift 按顶层声明切分。
//  行内容逐字节搬移（除注明的 lint 整形），豁免注释已随原文件移除。
//

import Foundation
actor SQLiteBookExtraRepository: BookExtraRepositoryProtocol {
    private let database: Database

    init(database: Database) {
        self.database = database
    }

    func fetch(bookID: String) async throws -> BookExtraEntry? {
        let rows = try await database.query(
            "SELECT * FROM book_extra WHERE book_id = ? LIMIT 1;",
            bindings: [.text(bookID)]
        )
        guard let row = rows.first else {
            return nil
        }
        return Self.makeBookExtraEntry(from: row)
    }

    func fetchAll() async throws -> [BookExtraEntry] {
        let rows = try await database.query("SELECT * FROM book_extra;")
        return rows.map(Self.makeBookExtraEntry(from:))
    }

    func save(_ entry: BookExtraEntry) async throws {
        let statement = Self.saveStatement(entry)
        try await database.execute(statement.sql, bindings: statement.bindings)
    }

    @discardableResult
    func update(bookID: String, _ mutation: @Sendable (inout BookExtraEntry) throws -> Void) async throws -> BookExtraEntry {
        try await database.withTransaction { db in
            let row = try db.query("SELECT * FROM book_extra WHERE book_id = ? LIMIT 1;", bindings: [.text(bookID)]).first
            var entry = row.map(Self.makeBookExtraEntry(from:)) ?? BookExtraEntry(bookID: bookID)
            try mutation(&entry)
            let statement = Self.saveStatement(entry)
            try db.execute(statement.sql, bindings: statement.bindings)
            return entry
        }
    }

    nonisolated static func saveStatement(_ entry: BookExtraEntry, insertOnly: Bool = false) -> SQLiteStatement {
        let insert = """
            INSERT INTO book_extra (
                book_id, custom_cover, custom_intro, group_id, stop_update,
                total_chapter_num, last_check_time, custom_tag, extra_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        let sql = insertOnly ? insert : """
            \(insert)
            ON CONFLICT(book_id) DO UPDATE SET
                custom_cover = excluded.custom_cover,
                custom_intro = excluded.custom_intro,
                group_id = excluded.group_id,
                stop_update = excluded.stop_update,
                total_chapter_num = excluded.total_chapter_num,
                last_check_time = excluded.last_check_time,
                custom_tag = excluded.custom_tag,
                extra_json = excluded.extra_json;
            """
        return SQLiteStatement(
            sql,
            bindings: [
                .text(entry.bookID),
                optionalText(entry.customCover),
                entry.customIntro.map { SQLiteValue.text($0) } ?? SQLiteValue.null,
                optionalText(entry.groupID),
                .integer(entry.stopUpdate ? 1 : 0),
                .integer(Int64(max(entry.totalChapterNum, 0))),
                .double(entry.lastCheckTime.timeIntervalSince1970),
                optionalText(entry.customTag),
                optionalText(entry.extraJSON)
            ]
        )
    }

    func setGroupID(_ groupID: String?, bookID: String) async throws {
        let statement = Self.setGroupStatement(groupID, bookID: bookID)
        try await database.execute(statement.sql, bindings: statement.bindings)
    }

    func setGroupID(_ groupID: String?, shelfBookIDs: [String]) async throws -> Set<String> {
        try await database.withTransaction { db in
            var moved: Set<String> = []
            for bookID in Set(shelfBookIDs) {
                let rows = try db.query("SELECT id FROM reading_progress WHERE id = ? AND in_bookshelf != 0;",
                    bindings: [.text(bookID)])
                guard !rows.isEmpty else { continue }
                let statement = Self.setGroupStatement(groupID, bookID: bookID)
                try db.execute(statement.sql, bindings: statement.bindings)
                moved.insert(bookID)
            }
            return moved
        }
    }

    nonisolated static func setGroupStatement(_ groupID: String?, bookID: String) -> SQLiteStatement {
        SQLiteStatement(
            """
            INSERT INTO book_extra (book_id, group_id) VALUES (?, ?)
            ON CONFLICT(book_id) DO UPDATE SET group_id = excluded.group_id;
            """,
            bindings: [.text(bookID), optionalText(groupID)]
        )
    }

    func clearGroupID(_ groupID: String) async throws {
        try await database.execute(
            "UPDATE book_extra SET group_id = NULL WHERE group_id = ?;",
            bindings: [.text(groupID)]
        )
    }

    func remove(bookID: String) async throws {
        try await database.execute(
            "DELETE FROM book_extra WHERE book_id = ?;",
            bindings: [.text(bookID)]
        )
    }

    func isCustomCoverReferenced(_ fileName: String) async throws -> Bool {
        let rows = try await database.query(
            "SELECT 1 AS hit FROM book_extra WHERE custom_cover = ? LIMIT 1;",
            bindings: [.text(fileName)]
        )
        return !rows.isEmpty
    }

    private nonisolated static func makeBookExtraEntry(from row: [String: SQLiteValue]) -> BookExtraEntry {
        BookExtraEntry(
            bookID: row.string("book_id"),
            customCover: row.optionalString("custom_cover"),
            customIntro: row.optionalRawText("custom_intro"),
            groupID: row.optionalString("group_id"),
            stopUpdate: row.integer("stop_update") != 0,
            totalChapterNum: Int(row.integer("total_chapter_num")),
            lastCheckTime: Date(timeIntervalSince1970: row.double("last_check_time")),
            customTag: row.optionalString("custom_tag"),
            extraJSON: row.optionalString("extra_json")
        )
    }

    private nonisolated static func optionalText(_ value: String?) -> SQLiteValue {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return .null
        }
        return .text(trimmed)
    }
}

actor SQLiteBookshelfRemovalRepository: BookshelfRemovalRepositoryProtocol {
    private let database: Database

    init(database: Database) {
        self.database = database
    }

    func remove(bookID: String) async throws {
        // speech-resume P1-3：删除书架记录前先隔离 Session 旧会话写入
        // （取消 debounce、排空在途保存、同书停播），再在同一事务内删行 + 立墓碑。
        // 调用方时序：abandon 返回后已无该书在途写入；事务提交后迟到保存被墓碑丢弃。
        await ReadAloudSessionStore.shared.abandonResume(for: bookID)
        try await database.executeTransaction([
            SQLiteStatement(
                "DELETE FROM bookmarks WHERE book_id = ?;",
                bindings: [.text(bookID)]
            ),
            SQLiteStatement(
                "DELETE FROM book_annotations WHERE book_id = ?;",
                bindings: [.text(bookID)]
            ),
            SQLiteStatement(
                "DELETE FROM book_extra WHERE book_id = ?;",
                bindings: [.text(bookID)]
            ),
            SQLiteStatement(
                "DELETE FROM bookshelf_catalog_summary WHERE book_id = ?;",
                bindings: [.text(bookID)]
            ),
            SQLiteStatement(
                "DELETE FROM read_aloud_progress WHERE book_id = ?;",
                bindings: [.text(bookID)]
            ),
            SQLiteStatement(
                // manga PR-5：漫画进度与清单按书键控，不存在跨书共享，随书架删除。
                // （章节正文缓存仍按原策略保留：同源响应可能被他书复用。）
                "DELETE FROM comic_reading_progress WHERE book_id = ?;",
                bindings: [.text(bookID)]
            ),
            SQLiteStatement(
                "DELETE FROM comic_chapter_manifest WHERE book_id = ?;",
                bindings: [.text(bookID)]
            ),
            SQLiteStatement(
                """
                INSERT OR REPLACE INTO read_aloud_tombstones (book_id, created_at)
                VALUES (?, ?);
                """,
                bindings: [.text(bookID), .double(Date().timeIntervalSince1970)]
            ),
            SQLiteStatement(
                "DELETE FROM reading_progress WHERE id = ? OR book_id = ?;",
                bindings: [.text(bookID), .text(bookID)]
            )
        ])
    }
}

actor SQLiteBookmarkRepository: BookmarkRepositoryProtocol {
    private let database: Database

    init(database: Database) {
        self.database = database
    }

    func fetch(bookID: String) async throws -> [BookmarkEntry] {
        let rows = try await database.query(
            """
            SELECT * FROM bookmarks
            WHERE book_id = ?
            ORDER BY updated_at DESC;
            """,
            bindings: [.text(bookID)]
        )
        return rows.map(makeBookmarkEntry(from:))
    }

    func fetchAll() async throws -> [BookmarkEntry] {
        let rows = try await database.query(
            """
            SELECT * FROM bookmarks
            ORDER BY updated_at DESC;
            """
        )
        return rows.map(makeBookmarkEntry(from:))
    }

    func removeBook(bookID: String) async throws {
        try await database.execute(
            "DELETE FROM bookmarks WHERE book_id = ?;",
            bindings: [.text(bookID)]
        )
    }

    func exists(bookID: String, chapterURL: String) async throws -> Bool {
        let rows = try await database.query(
            "SELECT 1 AS exists_flag FROM bookmarks WHERE book_id = ? AND chapter_url = ? LIMIT 1;",
            bindings: [.text(bookID), .text(chapterURL)]
        )
        return rows.isEmpty == false
    }

    func save(_ entry: BookmarkEntry) async throws {
        try await database.execute(
            """
            INSERT INTO bookmarks (
                id, book_id, book_title, chapter_url, chapter_title,
                page_index, created_at, updated_at,
                utf16_offset, anchor_quote, anchor_prefix, anchor_suffix
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                book_title = excluded.book_title,
                chapter_title = excluded.chapter_title,
                page_index = excluded.page_index,
                updated_at = excluded.updated_at,
                utf16_offset = excluded.utf16_offset,
                anchor_quote = excluded.anchor_quote,
                anchor_prefix = excluded.anchor_prefix,
                anchor_suffix = excluded.anchor_suffix;
            """,
            bindings: [
                .text(entry.id),
                .text(entry.bookID),
                .text(entry.bookTitle),
                .text(entry.chapterURL),
                .text(entry.chapterTitle),
                .integer(Int64(max(entry.pageIndex, 0))),
                .double(entry.createdAt.timeIntervalSince1970),
                .double(entry.updatedAt.timeIntervalSince1970),
                .integer(Int64(entry.anchor.utf16Offset)),
                .text(entry.anchor.quote),
                .text(entry.anchor.prefix),
                .text(entry.anchor.suffix)
            ]
        )
    }

    func remove(bookID: String, chapterURL: String) async throws {
        try await database.execute(
            "DELETE FROM bookmarks WHERE book_id = ? AND chapter_url = ?;",
            bindings: [.text(bookID), .text(chapterURL)]
        )
    }

    func exists(bookID: String, chapterURL: String, pageIndex: Int) async throws -> Bool {
        let rows = try await database.query(
            "SELECT 1 AS exists_flag FROM bookmarks WHERE book_id = ? AND chapter_url = ? AND page_index = ? LIMIT 1;",
            bindings: [
                .text(bookID), .text(chapterURL),
                .integer(Int64(max(pageIndex, 0)))
            ]
        )
        return rows.isEmpty == false
    }

    /// 只删除这一页上的书签。同一章其他页（偏移落在别的页）的书签保留。
    func remove(bookID: String, chapterURL: String, pageIndex: Int, utf16Offset: Int) async throws {
        if utf16Offset >= 0 {
            try await remove(bookID: bookID, chapterURL: chapterURL, utf16Offset: utf16Offset)
            return
        }
        try await database.execute(
            "DELETE FROM bookmarks WHERE book_id = ? AND chapter_url = ? AND page_index = ? AND utf16_offset = ?;",
            bindings: [
                .text(bookID),
                .text(chapterURL),
                .integer(Int64(max(pageIndex, 0))),
                .integer(Int64(utf16Offset))
            ]
        )
    }

    func remove(bookID: String, chapterURL: String, utf16Offset: Int) async throws {
        try await database.execute(
            "DELETE FROM bookmarks WHERE id = ?;",
            bindings: [.text(BookmarkEntry.id(bookID: bookID, chapterURL: chapterURL, utf16Offset: utf16Offset))]
        )
    }

    private func makeBookmarkEntry(from row: [String: SQLiteValue]) -> BookmarkEntry {
        let updatedAt = Date(timeIntervalSince1970: row.double("updated_at"))
        return BookmarkEntry(
            bookID: row.string("book_id"),
            bookTitle: row.optionalString("book_title") ?? "",
            chapterURL: row.string("chapter_url"),
            chapterTitle: row.optionalString("chapter_title") ?? "",
            pageIndex: Int(row.optionalInteger("page_index") ?? 0),
            createdAt: row.optionalDouble("created_at").map(Date.init(timeIntervalSince1970:)) ?? updatedAt,
            updatedAt: updatedAt,
            anchor: BookmarkContentAnchor(
                utf16Offset: Int(row.optionalInteger("utf16_offset") ?? Int64(BookmarkContentAnchor.unresolved)),
                quote: row.optionalString("anchor_quote") ?? "",
                prefix: row.optionalString("anchor_prefix") ?? "",
                suffix: row.optionalString("anchor_suffix") ?? ""
            )
        )
    }
}

actor SQLiteBookAnnotationRepository: BookAnnotationRepositoryProtocol {
    private let database: Database
    private let didSave: (@MainActor @Sendable () -> Void)?

    init(database: Database, didSave: (@MainActor @Sendable () -> Void)? = nil) {
        self.database = database
        self.didSave = didSave
    }

    func fetch(bookID: String) async throws -> [BookAnnotationEntry] {
        let rows = try await database.query(
            """
            SELECT * FROM book_annotations
            WHERE book_id = ?
            ORDER BY chapter_index ASC, utf16_location ASC, updated_at DESC;
            """,
            bindings: [.text(bookID)]
        )
        return rows.map(Self.makeEntry(from:))
    }

    func fetchAll() async throws -> [BookAnnotationEntry] {
        let rows = try await database.query(
            """
            SELECT * FROM book_annotations
            ORDER BY book_id ASC, chapter_index ASC, utf16_location ASC, updated_at DESC;
            """
        )
        return rows.map(Self.makeEntry(from:))
    }

    func fetch(bookID: String, chapterURL: String, chapterID: String) async throws -> [BookAnnotationEntry] {
        let normalizedURL = normalizedChapterURLMatchText(chapterURL)
        let rows = try await database.query(
            """
            SELECT * FROM book_annotations
            WHERE book_id = ?
            ORDER BY utf16_location ASC, updated_at DESC;
            """,
            bindings: [.text(bookID)]
        )
        return rows.map(Self.makeEntry(from:)).filter { entry in
            if !chapterID.isEmpty && !entry.chapterID.isEmpty && entry.chapterID == chapterID {
                return true
            }
            let entryURL = normalizedChapterURLMatchText(entry.chapterURL)
            return !normalizedURL.isEmpty && !entryURL.isEmpty && entryURL == normalizedURL
        }
    }

    func save(_ entry: BookAnnotationEntry) async throws {
        let statement = Self.insertStatement(entry)
        try await database.execute(statement.sql, bindings: statement.bindings)
        await didSave?()
    }

    static func insertStatement(_ entry: BookAnnotationEntry, onlyIfNewer: Bool = false) -> SQLiteStatement {
        SQLiteStatement(
            """
            INSERT INTO book_annotations (
                id, book_id, source_id, chapter_id, chapter_url, chapter_title,
                chapter_index, utf16_location, utf16_length, quote_text,
                prefix_context, suffix_context, style, color, note_text,
                created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                source_id = excluded.source_id,
                chapter_id = excluded.chapter_id,
                chapter_url = excluded.chapter_url,
                chapter_title = excluded.chapter_title,
                chapter_index = excluded.chapter_index,
                utf16_location = excluded.utf16_location,
                utf16_length = excluded.utf16_length,
                quote_text = excluded.quote_text,
                prefix_context = excluded.prefix_context,
                suffix_context = excluded.suffix_context,
                style = excluded.style,
                color = excluded.color,
                note_text = excluded.note_text,
                updated_at = excluded.updated_at
            \(onlyIfNewer ? "WHERE excluded.updated_at > book_annotations.updated_at" : "");
            """,
            bindings: [
                .text(entry.id),
                .text(entry.bookID),
                .text(entry.sourceID),
                .text(entry.chapterID),
                .text(entry.chapterURL),
                .text(entry.chapterTitle),
                .integer(Int64(max(0, entry.chapterIndex))),
                .integer(Int64(max(0, entry.utf16Location))),
                .integer(Int64(max(0, entry.utf16Length))),
                .text(entry.quoteText),
                .text(entry.prefixContext),
                .text(entry.suffixContext),
                .text(entry.style.rawValue),
                .text(entry.color.rawValue),
                entry.trimmedNote.map(SQLiteValue.text) ?? .null,
                .double(entry.createdAt.timeIntervalSince1970),
                .double(entry.updatedAt.timeIntervalSince1970)
            ]
        )
    }

    func remove(id: String) async throws {
        try await database.execute(
            "DELETE FROM book_annotations WHERE id = ?;",
            bindings: [.text(id)]
        )
    }

    func removeBook(bookID: String) async throws {
        try await database.execute(
            "DELETE FROM book_annotations WHERE book_id = ?;",
            bindings: [.text(bookID)]
        )
    }

    nonisolated static func makeEntry(from row: [String: SQLiteValue]) -> BookAnnotationEntry {
        let updatedAt = Date(timeIntervalSince1970: row.double("updated_at"))
        let createdAt = row.optionalDouble("created_at").map(Date.init(timeIntervalSince1970:)) ?? updatedAt
        let style = BookHighlightStyle(rawValue: row.optionalString("style") ?? "") ?? .wave
        let color = BookHighlightColor(rawValue: row.optionalString("color") ?? "") ?? .terracotta
        return BookAnnotationEntry(
            id: row.string("id"),
            bookID: row.string("book_id"),
            sourceID: row.optionalString("source_id") ?? "",
            chapterID: row.optionalString("chapter_id") ?? "",
            chapterURL: row.optionalString("chapter_url") ?? "",
            chapterTitle: row.optionalString("chapter_title") ?? "",
            chapterIndex: Int(row.optionalInteger("chapter_index") ?? 0),
            utf16Location: Int(row.optionalInteger("utf16_location") ?? 0),
            utf16Length: Int(row.optionalInteger("utf16_length") ?? 0),
            quoteText: row.optionalString("quote_text") ?? "",
            prefixContext: row.optionalString("prefix_context") ?? "",
            suffixContext: row.optionalString("suffix_context") ?? "",
            style: style,
            color: color,
            noteText: row.optionalString("note_text"),
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }
}
