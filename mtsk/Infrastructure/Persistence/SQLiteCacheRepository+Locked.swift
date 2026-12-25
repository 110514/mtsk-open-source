//
//  SQLiteCacheRepository+Locked.swift
//  mtsk
//
//  PR-13（2026-09-23 结构债清偿）：自 SQLiteCacheRepository.swift 迁出的 extension 成员。
//  迁移为纯搬移 + lint 整形（private → internal 以跨文件可达），语义零改动。
//

import Foundation
extension SQLiteCacheRepository {
    func fetchLocked(sourceID: String, chapterURL: String, bookURL: String? = nil) async throws -> ChapterCacheEntry? {
        if let bookURL, !bookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let scopedID = ChapterCacheEntry.id(sourceID: sourceID, chapterURL: chapterURL, bookURL: bookURL)
            let scopedRows = try await database.query(
                "SELECT * FROM chapter_cache WHERE id = ? LIMIT 1;",
                bindings: [.text(scopedID)]
            )
            if let row = scopedRows.first {
                return try await decodeChapterCacheLocked(row)
            }
            // IF bookURL is explicitly present, do NOT fall back to unscoped legacy cache.
            // Returning nil forces a clean network fetch and prevents cross-book cache bleed.
            return nil
        }

        let normalizedID = ChapterCacheEntry.id(sourceID: sourceID, chapterURL: chapterURL)
        let rows = try await database.query(
            "SELECT * FROM chapter_cache WHERE id = ? LIMIT 1;",
            bindings: [.text(normalizedID)]
        )
        if let row = rows.first {
            return try await decodeChapterCacheLocked(row)
        }

        let legacyID = "\(sourceID)::\(chapterURL)"
        guard legacyID != normalizedID else {
            return nil
        }
        let legacyRows = try await database.query(
            "SELECT * FROM chapter_cache WHERE id = ? LIMIT 1;",
            bindings: [.text(legacyID)]
        )
        guard let row = legacyRows.first else {
            return nil
        }
        return try await decodeChapterCacheLocked(row)
    }

    struct MarkScanRowCandidate: Sendable {
        let id: String
        let filePath: String
        let hasInlineContent: Bool
    }

    /// 独占门内仅读取索引与内联状态，不在门内执行磁盘读或 JSON 解码。
    func fetchMarkScanRowsLocked(
        sourceID: String, queryIDs: [String]
    ) async throws -> [MarkScanRowCandidate] {
        try Task.checkCancellation()
        guard !queryIDs.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: queryIDs.count).joined(separator: ",")
        let rows = try await database.query(
            "SELECT id, file_path, raw_content, clean_content FROM chapter_cache " +
                "WHERE source_id = ? AND id IN (\(placeholders));",
            bindings: [.text(sourceID)] + queryIDs.map(SQLiteValue.text)
        )
        return rows.map { row in
            MarkScanRowCandidate(
                id: row.string("id"),
                filePath: row.string("file_path"),
                hasInlineContent: !row.string("raw_content").isEmpty || !row.string("clean_content").isEmpty
            )
        }
    }

    /// 门内二次核验待删陈旧行：若期间并发写入了有效载荷则保留并补回命中集合。
    func removeConfirmedStaleRowsLocked(
        ids: [String], requestedByQueryID: [String: Set<String>]
    ) async throws -> Set<String> {
        try Task.checkCancellation()
        let uniqueIDs = Array(Set(ids.filter { !$0.isEmpty }))
        guard !uniqueIDs.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: uniqueIDs.count).joined(separator: ",")
        let rows = try await database.query(
            "SELECT id, file_path, raw_content, clean_content FROM chapter_cache WHERE id IN (\(placeholders));",
            bindings: uniqueIDs.map(SQLiteValue.text)
        )
        var confirmedStale: [String] = []
        var recoveredIDs = Set<String>()
        for row in rows {
            let cacheID = row.string("id")
            let filePath = row.string("file_path")
            let hasPayload = filePath.isEmpty
                ? (!row.string("raw_content").isEmpty || !row.string("clean_content").isEmpty)
                : fileStore.hasNonEmptyPayload(filePath: filePath)
            if hasPayload {
                recoveredIDs.formUnion(requestedByQueryID[cacheID] ?? [])
            } else {
                confirmedStale.append(cacheID)
            }
        }
        if !confirmedStale.isEmpty {
            try await removeLocked(ids: confirmedStale)
        }
        return recoveredIDs
    }

    func decodeChapterCacheLocked(_ row: [String: SQLiteValue]) async throws -> ChapterCacheEntry? {
        let id = row.string("id")
        let sourceID = row.string("source_id")
        let chapterURL = row.string("chapter_url")
        let storedBookURL = row.optionalString("book_url")
        let bookURL = storedBookURL
            ?? Self.legacyBookURL(cacheID: id, sourceID: sourceID, chapterURL: chapterURL)
        let fetchedAt = Date(timeIntervalSince1970: row.double("fetched_at"))
        let lastAccessAt = row.double("last_access_at")
        let title = row.optionalString("title")
        let filePath = row.string("file_path")

        if !filePath.isEmpty {
            let payload: (rawContent: String, cleanContent: String, preservesSourceParagraphs: Bool?)?
            do {
                payload = try fileStore.read(filePath: filePath)
            } catch is DecodingError {
                // A damaged disposable payload must not prevent a fresh network fetch.
                try await removeLocked(ids: [id])
                return nil
            }
            guard let payload else {
                try await removeLocked(ids: [id])
                return nil
            }
            let canonicalPath = fileStore.canonicalKey(filePath)
            let now = Date().timeIntervalSince1970
            let needsMetadataRepair = (storedBookURL == nil && bookURL != nil) || canonicalPath != filePath
            let needsAccessTouch = (now - lastAccessAt) >= Self.lastAccessTouchInterval
            if needsMetadataRepair || needsAccessTouch {
                try await database.execute(
                    "UPDATE chapter_cache SET last_access_at = ?, book_url = ?, file_path = ? WHERE id = ?;",
                    bindings: [.double(now), bookURL.map(SQLiteValue.text) ?? .null,
                               .text(canonicalPath), .text(id)]
                )
            }
            return ChapterCacheEntry(
                sourceID: sourceID,
                chapterURL: chapterURL,
                bookURL: bookURL,
                title: title,
                rawContent: payload.rawContent,
                cleanContent: payload.cleanContent,
                fetchedAt: fetchedAt,
                preservesSourceParagraphs: payload.preservesSourceParagraphs,
                persistedID: id
            )
        }

        let entry = ChapterCacheEntry(
            sourceID: sourceID,
            chapterURL: chapterURL,
            bookURL: bookURL,
            title: title,
            rawContent: row.string("raw_content"),
            cleanContent: row.string("clean_content"),
            fetchedAt: fetchedAt,
            persistedID: id
        )
        if !entry.rawContent.isEmpty || !entry.cleanContent.isEmpty {
            try await saveLocked(entry)
        }
        return entry
    }

    /// Split using known source and chapter boundaries, not every "::": both
    /// aliases and URLs can contain that delimiter. Never infer scope for a legacy unscoped ID.
    private static func legacyBookURL(cacheID: String, sourceID: String, chapterURL: String) -> String? {
        guard cacheID != ChapterCacheEntry.id(sourceID: sourceID, chapterURL: chapterURL),
              cacheID != "\(sourceID)::\(chapterURL)" else { return nil }
        let prefix = "\(sourceID)::"
        let suffix = "::\(normalizedChapterURLMatchText(chapterURL))"
        guard cacheID.hasPrefix(prefix), cacheID.hasSuffix(suffix),
              cacheID.count > prefix.count + suffix.count else { return nil }
        let bookURL = String(cacheID.dropFirst(prefix.count).dropLast(suffix.count))
        guard ChapterCacheEntry.id(sourceID: sourceID, chapterURL: chapterURL, bookURL: bookURL) == cacheID else { return nil }
        return bookURL
    }

    func fetchAllLocked(limit: Int) async throws -> [ChapterCacheEntry] {
        let safeLimit = max(1, limit)
        let rows = try await database.query(
            "SELECT * FROM chapter_cache ORDER BY fetched_at DESC LIMIT ?;",
            bindings: [.integer(Int64(safeLimit))]
        )
        var entries: [ChapterCacheEntry] = []
        for row in rows {
            if let entry = try await decodeChapterCacheLocked(row) {
                entries.append(entry)
            }
        }
        return entries
    }

    func saveLocked(_ entry: ChapterCacheEntry) async throws {
        let normalizedID = entry.id
        let legacyID = "\(entry.sourceID)::\(entry.chapterURL)"
        let candidateIDs = normalizedID == legacyID ? [normalizedID] : [normalizedID, legacyID]
        let placeholders = Array(repeating: "?", count: candidateIDs.count).joined(separator: ",")
        let previousRows = try await database.query(
            "SELECT file_path FROM chapter_cache WHERE id IN (\(placeholders));",
            bindings: candidateIDs.map(SQLiteValue.text)
        )
        // 旧行可能还是绝对路径：按同一种形式比较，否则会把刚写入的同一文件当旧文件删掉。
        let previousFilePaths = Set(
            previousRows.map { fileStore.canonicalKey($0.string("file_path")) }.filter { !$0.isEmpty }
        )
        let fileRecord = try fileStore.write(entry)
        let now = Date().timeIntervalSince1970
        let statements = makeSaveStatements(for: entry, fileRecord: fileRecord, now: now)
        do {
            try await database.executeTransaction(statements)
        } catch {
            if !previousFilePaths.contains(fileRecord.filePath) {
                try? await removeUnreferencedPayloadsLocked([fileRecord.filePath])
            }
            throw error
        }

        notifyChapterContentChange(sourceID: entry.sourceID)
        try await removeUnreferencedPayloadsLocked(previousFilePaths.subtracting([fileRecord.filePath]))
    }

    private func makeSaveStatements(
        for entry: ChapterCacheEntry,
        fileRecord: ChapterContentFileRecord,
        now: TimeInterval
    ) -> [SQLiteStatement] {
        let normalizedID = entry.id
        let legacyID = "\(entry.sourceID)::\(entry.chapterURL)"
        var statements = [
            SQLiteStatement(
                """
                INSERT OR REPLACE INTO chapter_cache (
                    id, source_id, chapter_url, title, raw_content, clean_content, fetched_at,
                    file_path, fingerprint, byte_count, last_access_at, schema_version, book_url
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                bindings: [
                    .text(normalizedID),
                    .text(entry.sourceID),
                    .text(entry.chapterURL),
                    entry.title.map(SQLiteValue.text) ?? .null,
                    .text(""),
                    .text(""),
                    .double(entry.fetchedAt.timeIntervalSince1970),
                    .text(fileRecord.filePath),
                    .text(fileRecord.fingerprint),
                    .integer(Int64(fileRecord.byteCount)),
                    .double(now),
                    .integer(2),
                    entry.bookURL.map(SQLiteValue.text) ?? .null
                ]
            )
        ]
        if legacyID != normalizedID {
            statements.append(
                SQLiteStatement(
                    "DELETE FROM chapter_cache WHERE id = ?;",
                    bindings: [.text(legacyID)]
                )
            )
        }
        return statements
    }

    func fetchChapterListLocked(sourceID: String, chapterListURL: String) async throws -> ChapterListCacheEntry? {
        let normalizedID = "\(sourceID)::\(normalizedChapterURLMatchText(chapterListURL))"
        let rows = try await database.query(
            "SELECT * FROM chapter_list_cache WHERE id = ? LIMIT 1;",
            bindings: [.text(normalizedID)]
        )
        if let row = rows.first {
            return try decodeChapterListCache(row)
        }

        let legacyID = "\(sourceID)::\(chapterListURL)"
        guard legacyID != normalizedID else {
            return nil
        }
        let legacyRows = try await database.query(
            "SELECT * FROM chapter_list_cache WHERE id = ? LIMIT 1;",
            bindings: [.text(legacyID)]
        )
        guard let row = legacyRows.first else {
            return nil
        }
        return try decodeChapterListCache(row)
    }

    func decodeChapterListCache(_ row: [String: SQLiteValue]) throws -> ChapterListCacheEntry {
        let data = Data(row.string("chapters_json").utf8)
        let chapters = ChapterItem.withNativeStrings(try decoder.decode([ChapterItem].self, from: data))
        return ChapterListCacheEntry(
            sourceID: row.string("source_id"),
            chapterListURL: row.string("chapter_list_url"),
            chapters: chapters,
            fetchedAt: Date(timeIntervalSince1970: row.double("fetched_at")),
            tocHtml: row.optionalString("toc_html"),
            contextScope: row.optionalString("context_scope") ?? ""
        )
    }

    func saveChapterListLocked(_ entry: ChapterListCacheEntry, expectingRawJSON: String? = nil) async throws {
        let data = try encoder.encode(entry.chapters)
        let normalizedID = entry.id
        let legacyID = "\(entry.sourceID)::\(entry.chapterListURL)"
        // PR-16/F1: 单语句条件写 —— EXISTS 子查询把「期望规则载荷仍在
        // sources.raw_json」合进 INSERT 本身; SQLite 串行化保证检查与写入
        // 之间不可插入书源更新(审计 P1: 指纹检查通过后、落库前插入 upsert
        // 会按旧 raw_json 判定通过并回写 stale 目录)。
        let insert: SQLiteStatement
        if let expecting = expectingRawJSON {
            insert = SQLiteStatement(
                """
                INSERT OR REPLACE INTO chapter_list_cache (
                    id, source_id, chapter_list_url, chapters_json, fetched_at, toc_html, context_scope
                )
                SELECT ?, ?, ?, ?, ?, ?, ?
                WHERE EXISTS (SELECT 1 FROM sources WHERE raw_json = ?);
                """,
                bindings: [
                    .text(normalizedID),
                    .text(entry.sourceID),
                    .text(entry.chapterListURL),
                    .text(String(bytes: data, encoding: .utf8) ?? ""),
                    .double(entry.fetchedAt.timeIntervalSince1970),
                    entry.tocHtml.map(SQLiteValue.text) ?? .null,
                    .text(entry.contextScope),
                    .text(expecting)
                ]
            )
        } else {
            insert = SQLiteStatement(
                """
                INSERT OR REPLACE INTO chapter_list_cache (
                    id, source_id, chapter_list_url, chapters_json, fetched_at, toc_html, context_scope
                ) VALUES (?, ?, ?, ?, ?, ?, ?);
                """,
                bindings: [
                    .text(normalizedID),
                    .text(entry.sourceID),
                    .text(entry.chapterListURL),
                    .text(String(bytes: data, encoding: .utf8) ?? ""),
                    .double(entry.fetchedAt.timeIntervalSince1970),
                    entry.tocHtml.map(SQLiteValue.text) ?? .null,
                    .text(entry.contextScope)
                ]
            )
        }
        var statements = [insert]
        if legacyID != normalizedID {
            var legacyBindings: [SQLiteValue] = [.text(legacyID)]
            if let expecting = expectingRawJSON {
                // 条件写路径: legacy 删除与 INSERT 同一事务、同一 EXISTS 条件 ——
                // 条件失败 → 整事务不写不删(与 INSERT 同快照判定)。
                legacyBindings.append(.text(expecting))
                statements.append(
                    SQLiteStatement(
                        "DELETE FROM chapter_list_cache WHERE id = ? AND EXISTS (SELECT 1 FROM sources WHERE raw_json = ?);",
                        bindings: legacyBindings
                    )
                )
            } else {
                statements.append(
                    SQLiteStatement(
                        "DELETE FROM chapter_list_cache WHERE id = ?;",
                        bindings: legacyBindings
                    )
                )
            }
        }
        try await database.executeTransaction(statements)
        // 摘要只是加速：失效失败不影响目录落库，书架下次按原路径重算。
        try? await invalidateBookshelfSummariesLocked(supersededBy: entry)
    }

    /// 新目录存在另一个地址下时，原逻辑会按当前章节找到这份更新的目录；摘要却还绑在旧地址那一行上。
    /// 同源、摘要取自别的地址、且新目录包含该书当前章节的，删掉摘要，书架下次按原路径重算。
    /// 同一地址重新落库不必处理：抓取时间变了，摘要自然失效。
    func invalidateBookshelfSummariesLocked(supersededBy entry: ChapterListCacheEntry) async throws {
        let rows = try await database.query(
            """
            SELECT s.book_id AS book_id, s.cache_chapter_list_url AS cache_url, p.chapter_url AS chapter_url
            FROM bookshelf_catalog_summary s
            JOIN reading_progress p ON p.book_id = s.book_id
            WHERE s.source_id = ?;
            """,
            bindings: [.text(entry.sourceID)]
        )
        let savedKey = normalizedChapterURLMatchText(entry.chapterListURL)
        let candidates = rows.filter { normalizedChapterURLMatchText($0.string("cache_url")) != savedKey }
        guard !candidates.isEmpty else { return }
        let chapterKeys = Set(entry.chapters.map { normalizedChapterURLMatchText($0.url) })
        let superseded = candidates
            .filter { chapterKeys.contains(normalizedChapterURLMatchText($0.string("chapter_url"))) }
            .map { $0.string("book_id") }
        for bookID in Set(superseded) {
            try await database.execute("DELETE FROM bookshelf_catalog_summary WHERE book_id = ?;", bindings: [.text(bookID)])
        }
    }

    func removeLocked(ids: [String]) async throws {
        let uniqueIDs = Array(Set(ids.filter { !$0.isEmpty }))
        guard !uniqueIDs.isEmpty else { return }

        // SQLite 绑定参数上限 999，分块取 500 并在单事务内批量删除。
        let chunkSize = 500
        var existingRowCount = 0
        var filePaths = Set<String>()
        var statements: [SQLiteStatement] = []
        for start in stride(from: 0, to: uniqueIDs.count, by: chunkSize) {
            let batch = Array(uniqueIDs[start..<min(start + chunkSize, uniqueIDs.count)])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let bindings = batch.map(SQLiteValue.text)
            let rows = try await database.query(
                "SELECT file_path FROM chapter_cache WHERE id IN (\(placeholders));",
                bindings: bindings
            )
            existingRowCount += rows.count
            for row in rows {
                filePaths.insert(row.string("file_path"))
            }
            statements.append(
                SQLiteStatement(
                    "DELETE FROM chapter_cache WHERE id IN (\(placeholders));",
                    bindings: bindings
                )
            )
        }
        try await database.executeTransaction(statements)

        if existingRowCount > 0 { notifyChapterContentChange() }
        try await removeUnreferencedPayloadsLocked(filePaths)
    }

    /// Called under the shared cache gate, after the SQL mutation. Payloads are
    /// content-addressed and may belong to multiple book-scoped rows.
    private func removeUnreferencedPayloadsLocked(_ paths: Set<String>) async throws {
        let candidates = Set(paths.map(fileStore.canonicalKey).filter { !$0.isEmpty })
        guard !candidates.isEmpty else { return }
        // Both queries use the file_path index. Canonicalize only legacy absolute
        // paths, including paths from an older iOS container, rather than scanning all rows.
        // Once confirmed absent, skip the GLOB '/*' scan on subsequent deletions.
        var referenced: Set<String> = []
        if mayContainLegacyAbsoluteFilePaths {
            let absoluteRows = try await database.query("SELECT DISTINCT file_path FROM chapter_cache WHERE file_path GLOB '/*';")
            if absoluteRows.isEmpty {
                mayContainLegacyAbsoluteFilePaths = false
            } else {
                referenced = Set(absoluteRows.map { fileStore.canonicalKey($0.string("file_path")) })
            }
        }
        let keys = Array(candidates.subtracting(referenced))
        for start in stride(from: 0, to: keys.count, by: 256) {
            let batch = Array(keys[start..<min(start + 256, keys.count)])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let rows = try await database.query(
                "SELECT DISTINCT file_path FROM chapter_cache WHERE file_path IN (\(placeholders));",
                bindings: batch.map(SQLiteValue.text)
            )
            referenced.formUnion(rows.map { $0.string("file_path") })
        }
        var firstRemovalError: Error?
        for filePath in candidates.subtracting(referenced) {
            do {
                try fileStore.remove(filePath: filePath)
            } catch {
                firstRemovalError = firstRemovalError ?? error
            }
        }
        if let firstRemovalError {
            throw firstRemovalError
        }
    }

    func pruneChapterContentCacheLocked(maxBytes: Int, keeping protectedIDs: Set<String>) async throws {
        let rows = try await database.query(
            """
            SELECT id, file_path, byte_count, last_access_at, fetched_at
            FROM chapter_cache
            ORDER BY last_access_at ASC, fetched_at ASC;
            """
        )
        var totalBytes = rows.reduce(0) { $0 + Int($1.integer("byte_count")) }
        let limit = max(maxBytes, 0)
        guard totalBytes > limit else { return }

        var idsToRemove: [String] = []
        for row in rows {
            let id = row.string("id")
            guard !protectedIDs.contains(id) else { continue }
            idsToRemove.append(id)
            totalBytes -= Int(row.integer("byte_count"))
            if totalBytes <= limit {
                break
            }
        }
        guard !idsToRemove.isEmpty else { return }
        try await removeLocked(ids: idsToRemove)
    }
}
