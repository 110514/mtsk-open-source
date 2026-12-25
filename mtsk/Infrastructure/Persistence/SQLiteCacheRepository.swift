//
//  SQLiteCacheRepository.swift
//  mtsk
//
//  PR-13（2026-09-23 结构债清偿）：自 Repositories.swift 按顶层声明切分。
//  行内容逐字节搬移（除注明的 lint 整形），豁免注释已随原文件移除。
//

import Foundation

/// Optional diagnostics hook; production scans do not suspend at these observation points.
enum ChapterCacheMarkScanEvent: Sendable, Equatable {
    case willReadPayload
    case didReadPayload
    case finishedBatch(Int)
}

actor SQLiteCacheRepository: CacheMaintenanceRepositoryProtocol {
    static let chapterContentDidChange = Notification.Name("mtsk.chapterContentDidChange")
    let database: Database
    let decoder = JSONDecoder()
    let encoder = JSONEncoder()
    let fileStore: ChapterContentFileStore
    private let operationGate: ChapterCacheOperationGate
    let markScanObserver: (@Sendable (ChapterCacheMarkScanEvent) async throws -> Void)?
    static let markScanBatchSize = 128
    /// `last_access_at` 写入最小间隔（1 小时）：避免每次翻页命中都把纯读放大成 SQLite 写锁。
    static let lastAccessTouchInterval: TimeInterval = 3600
    /// 是否可能仍存在旧版绝对路径行；一旦确认库内为空后续删缓存不再全表扫描 `GLOB '/*'`。
    var mayContainLegacyAbsoluteFilePaths = true

    init(
        database: Database,
        fileStore: ChapterContentFileStore = ChapterContentFileStore(),
        operationGate: ChapterCacheOperationGate? = nil,
        markScanObserver: (@Sendable (ChapterCacheMarkScanEvent) async throws -> Void)? = nil
    ) {
        self.database = database
        self.fileStore = fileStore
        self.operationGate = operationGate ?? database.chapterCacheOperationGate
        self.markScanObserver = markScanObserver
    }

    private func withExclusiveCacheAccess<T>(
        _ operation: () async throws -> T
    ) async throws -> T {
        try await operationGate.acquire()
        do {
            try Task.checkCancellation()
            let result = try await operation()
            await operationGate.release()
            return result
        } catch {
            await operationGate.release()
            throw error
        }
    }

    func fetch(sourceID: String, chapterURL: String) async throws -> ChapterCacheEntry? {
        try await fetch(sourceID: sourceID, chapterURL: chapterURL, bookURL: nil)
    }

    func fetch(sourceID: String, chapterURL: String, bookURL: String?) async throws -> ChapterCacheEntry? {
        try await withExclusiveCacheAccess {
            try await fetchLocked(sourceID: sourceID, chapterURL: chapterURL, bookURL: bookURL)
        }
    }

    func cachedChapterIDs(sourceID: String, chapterIDs: [String]) async throws -> Set<String> {
        // Key preparation can also be large; keep it outside the cache gate and
        // off this actor so a catalog scan cannot delay a foreground chapter read.
        let lookup = try await Self.makeChapterMarkLookup(sourceID: sourceID, chapterIDs: chapterIDs)
        return try await cachedChapterIDs(sourceID: sourceID, lookup: lookup)
    }

    /// Map verified disk keys back to the original catalog row IDs. They have different formats.
    func cachedChapterIDs(sourceID: String, chapters: [ChapterItem], fallbackBookURL: String?) async throws -> Set<String> {
        let lookup = try await Self.catalogMarkLookup(sourceID: sourceID, chapters: chapters, fallbackBookURL: fallbackBookURL)
        return try await cachedChapterIDs(sourceID: sourceID, lookup: lookup)
    }

    private func cachedChapterIDs(sourceID: String, lookup: ChapterMarkLookup) async throws -> Set<String> {
        var cachedIDs = Set<String>()
        var start = 0
        var batchNumber = 0
        while start < lookup.queryIDs.count {
            try Task.checkCancellation()
            let end = min(start + Self.markScanBatchSize, lookup.queryIDs.count)
            let keys = Array(lookup.queryIDs[start..<end])
            // 仅在独占门内读取数据库元数据行，立即释放门后再做磁盘 stat，避免阻塞前台读/写。
            let candidates = try await withExclusiveCacheAccess {
                try await fetchMarkScanRowsLocked(sourceID: sourceID, queryIDs: keys)
            }
            var staleIDs = Set<String>()
            for candidate in candidates {
                try Task.checkCancellation()
                let hasPayload: Bool
                if candidate.filePath.isEmpty {
                    hasPayload = candidate.hasInlineContent
                } else {
                    try await markScanObserver?(.willReadPayload)
                    try Task.checkCancellation()
                    hasPayload = fileStore.hasNonEmptyPayload(filePath: candidate.filePath)
                    try Task.checkCancellation()
                    try await markScanObserver?(.didReadPayload)
                    try Task.checkCancellation()
                }
                if hasPayload {
                    cachedIDs.formUnion(lookup.requestedByQueryID[candidate.id] ?? [])
                } else {
                    staleIDs.insert(candidate.id)
                }
            }
            if !staleIDs.isEmpty {
                try Task.checkCancellation()
                // 重新进门核验后仅删除依然缺失载荷的陈旧行，避免误删并发写入的新缓存。
                let recovered = try await withExclusiveCacheAccess {
                    try await removeConfirmedStaleRowsLocked(
                        ids: Array(staleIDs),
                        requestedByQueryID: lookup.requestedByQueryID
                    )
                }
                cachedIDs.formUnion(recovered)
            }
            start = end
            batchNumber += 1
            try Task.checkCancellation()
            try await markScanObserver?(.finishedBatch(batchNumber))
            await Task.yield()
        }
        try Task.checkCancellation()
        return cachedIDs
    }

    private struct ChapterMarkLookup: Sendable {
        var queryIDs: [String] = []
        var requestedByQueryID: [String: Set<String>] = [:]

        mutating func add(_ key: String, requestedID: String) {
            if requestedByQueryID[key] == nil { queryIDs.append(key) }
            requestedByQueryID[key, default: []].insert(requestedID)
        }
    }

    nonisolated private static func catalogMarkLookup(
        sourceID: String, chapters: [ChapterItem], fallbackBookURL: String?
    ) async throws -> ChapterMarkLookup {
        var result = ChapterMarkLookup()
        let normalizer = URLNormalizer()
        var prefixes: [String: String] = [:]
        for chapter in chapters {
            try Task.checkCancellation()
            guard chapter.sourceID == sourceID, !chapter.isVolume,
                  let rawURL = trimmedNonEmptyString(chapter.url),
                  let bookURL = chapter.contentCacheBookURL(fallback: fallbackBookURL) else { continue }
            let prefix: String
            if let cached = prefixes[bookURL] {
                prefix = cached
            } else {
                prefix = ChapterCacheEntry.keyPrefix(sourceID: sourceID, bookURL: bookURL)
                prefixes[bookURL] = prefix
            }
            let rowID = chapter.id
            result.add(prefix + normalizedChapterURLMatchText(rawURL), requestedID: rowID)
            let repaired = normalizer.repairOverEscapedPercentEncoding(rawURL)
            if repaired != rawURL {
                result.add(prefix + normalizedChapterURLMatchText(repaired), requestedID: rowID)
            }
        }
        return result
    }

    func notifyChapterContentChange(sourceID: String? = nil) {
        let info = sourceID.map { ["sourceID": $0] }
        NotificationCenter.default.post(name: Self.chapterContentDidChange, object: self, userInfo: info)
    }

    nonisolated private static func makeChapterMarkLookup(sourceID: String, chapterIDs: [String]) async throws -> ChapterMarkLookup {
        try Task.checkCancellation()
        var result = ChapterMarkLookup()
        var seen = Set<String>()
        let prefix = sourceID + "::"
        for (index, requestedID) in chapterIDs.enumerated() {
            try Task.checkCancellation()
            guard !requestedID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(requestedID).inserted else { continue }
            result.add(requestedID, requestedID: requestedID)
            if requestedID.hasPrefix(prefix) {
                let chapterURL = String(requestedID.dropFirst(prefix.count))
                result.add(sourceID + "::" + normalizedChapterURLMatchText(chapterURL), requestedID: requestedID)
            }
            if index % 64 == 63 { await Task.yield() }
        }
        return result
    }

    func fetchAll(limit: Int) async throws -> [ChapterCacheEntry] {
        try await withExclusiveCacheAccess {
            try await fetchAllLocked(limit: limit)
        }
    }

    func save(_ entry: ChapterCacheEntry) async throws {
        try await withExclusiveCacheAccess {
            try await saveLocked(entry)
        }
    }

    func remove(sourceID: String, chapterURL: String) async throws {
        try await remove(sourceID: sourceID, chapterURL: chapterURL, bookURL: nil)
    }

    func remove(sourceID: String, chapterURL: String, bookURL: String?) async throws {
        try await withExclusiveCacheAccess {
            if let bookURL, !bookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let scopedID = ChapterCacheEntry.id(sourceID: sourceID, chapterURL: chapterURL, bookURL: bookURL)
                try await removeLocked(ids: [scopedID])
            } else {
                let normalizedID = ChapterCacheEntry.id(sourceID: sourceID, chapterURL: chapterURL)
                let legacyID = "\(sourceID)::\(chapterURL)"
                let ids = normalizedID == legacyID ? [normalizedID] : [normalizedID, legacyID]
                try await removeLocked(ids: ids)
            }
        }
    }

    func fetchChapterList(sourceID: String, chapterListURL: String) async throws -> ChapterListCacheEntry? {
        try await withExclusiveCacheAccess {
            try await fetchChapterListLocked(sourceID: sourceID, chapterListURL: chapterListURL)
        }
    }

    func fetchChapterListContaining(sourceID: String, chapterURL: String) async throws -> ChapterListCacheEntry? {
        try await withExclusiveCacheAccess {
            let targetKey = normalizedChapterURLMatchText(chapterURL)
            guard !sourceID.isEmpty, !targetKey.isEmpty else { return nil }
            // 原始 JSON 里含目标地址片段的行排在前面：通常第一行就命中，不必把同源每份目录都解码
            //（书山一份约 2 MB）。只改顺序不做过滤，匹配仍按下面的归一化比较，结果与原来一致。
            let rows = try await database.query(
                """
                SELECT * FROM chapter_list_cache
                WHERE source_id = ?
                ORDER BY (instr(chapters_json, ?) > 0) DESC, fetched_at DESC
                LIMIT 100;
                """,
                bindings: [.text(sourceID), .text(Self.rawJSONProbe(for: chapterURL))]
            )
            for row in rows {
                let entry = try decodeChapterListCache(row)
                if entry.chapters.contains(where: {
                    normalizedChapterURLMatchText($0.url) == targetKey
                }) {
                    return entry
                }
            }
            return nil
        }
    }

    /// 地址里最长的一段不含 `/`、引号、反斜杠的片段：JSONEncoder 会把 `/` 转义成 `\/`，
    /// 整串地址在原始 JSON 里找不到。片段太短（< 8）时返回空串，排序退化为原来的按时间。
    static func rawJSONProbe(for url: String) -> String {
        let longest = url.components(separatedBy: CharacterSet(charactersIn: "/\"\\"))
            .max(by: { $0.count < $1.count }) ?? ""
        return longest.count >= 8 ? longest : ""
    }

    func fetchBookshelfCatalogSummary(bookID: String) async throws -> BookshelfCatalogSummary? {
        let rows = try await database.query(
            "SELECT * FROM bookshelf_catalog_summary WHERE book_id = ? LIMIT 1;",
            bindings: [.text(bookID)]
        )
        guard let row = rows.first else { return nil }
        return BookshelfCatalogSummary(
            bookID: row.string("book_id"),
            sourceID: row.string("source_id"),
            cacheChapterListURL: row.string("cache_chapter_list_url"),
            cacheFetchedAt: row.double("cache_fetched_at"),
            chapterCount: Int(row.integer("chapter_count")),
            latestChapterTitle: row.optionalString("latest_chapter_title"),
            catalogURL: row.optionalString("catalog_url")
        )
    }

    func saveBookshelfCatalogSummary(_ summary: BookshelfCatalogSummary) async throws {
        try await database.execute(
            """
            INSERT OR REPLACE INTO bookshelf_catalog_summary (
                book_id, source_id, cache_chapter_list_url, cache_fetched_at,
                chapter_count, latest_chapter_title, catalog_url
            ) VALUES (?, ?, ?, ?, ?, ?, ?);
            """,
            bindings: [
                .text(summary.bookID),
                .text(summary.sourceID),
                .text(summary.cacheChapterListURL),
                .double(summary.cacheFetchedAt),
                .integer(Int64(summary.chapterCount)),
                summary.latestChapterTitle.map(SQLiteValue.text) ?? .null,
                summary.catalogURL.map(SQLiteValue.text) ?? .null
            ]
        )
    }

    func chapterListFetchedAt(sourceID: String, chapterListURL: String) async throws -> [Double] {
        // 与 fetchChapterListLocked 同一套行键：规范 id 优先，旧 id 兜底。
        let normalizedID = "\(sourceID)::\(normalizedChapterURLMatchText(chapterListURL))"
        let legacyID = "\(sourceID)::\(chapterListURL)"
        let rows = try await database.query(
            "SELECT fetched_at FROM chapter_list_cache WHERE id IN (?, ?);",
            bindings: [.text(normalizedID), .text(legacyID)]
        )
        return rows.map { $0.double("fetched_at") }
    }

    func chapterListFetchedAtBatch(_ keys: [ChapterListTimestampKey]) async throws -> [ChapterListTimestampKey: [Double]] {
        let uniqueKeys = Array(Set(keys))
        guard !uniqueKeys.isEmpty else { return [:] }
        var rowIDsByKey: [ChapterListTimestampKey: [String]] = [:]
        var allRowIDs = Set<String>()
        for key in uniqueKeys {
            let normalizedID = "\(key.sourceID)::\(normalizedChapterURLMatchText(key.chapterListURL))"
            let legacyID = "\(key.sourceID)::\(key.chapterListURL)"
            let ids = normalizedID == legacyID ? [normalizedID] : [normalizedID, legacyID]
            rowIDsByKey[key] = ids
            allRowIDs.formUnion(ids)
        }
        let sortedRowIDs = Array(allRowIDs)
        var fetchedAtByRowID: [String: Double] = [:]
        // SQLite 默认绑定参数上限 999，分批取 900。
        let chunkSize = 900
        for start in stride(from: 0, to: sortedRowIDs.count, by: chunkSize) {
            let chunk = Array(sortedRowIDs[start..<min(start + chunkSize, sortedRowIDs.count)])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let rows = try await database.query(
                "SELECT id, fetched_at FROM chapter_list_cache WHERE id IN (\(placeholders));",
                bindings: chunk.map(SQLiteValue.text)
            )
            for row in rows {
                fetchedAtByRowID[row.string("id")] = row.double("fetched_at")
            }
        }
        var result: [ChapterListTimestampKey: [Double]] = [:]
        result.reserveCapacity(uniqueKeys.count)
        for key in uniqueKeys {
            let ids = rowIDsByKey[key] ?? []
            result[key] = ids.compactMap { fetchedAtByRowID[$0] }
        }
        return result
    }

    func chapterListTocHtml(sourceID: String, chapterListURL: String) async throws -> String? {
        // 与 fetchChapterListLocked 同一套选行规则：有规范 id 的行就用它（即便它没存 HTML），没有才看旧 id。
        let normalizedID = "\(sourceID)::\(normalizedChapterURLMatchText(chapterListURL))"
        let legacyID = "\(sourceID)::\(chapterListURL)"
        let rows = try await database.query(
            "SELECT id, toc_html FROM chapter_list_cache WHERE id IN (?, ?);",
            bindings: [.text(normalizedID), .text(legacyID)]
        )
        let row = rows.first { $0.string("id") == normalizedID } ?? rows.first { $0.string("id") == legacyID }
        return row?.optionalString("toc_html")
    }

    func saveChapterList(_ entry: ChapterListCacheEntry) async throws {
        try await saveChapterList(entry, expectingRawJSON: nil)
    }

    func saveChapterList(_ entry: ChapterListCacheEntry, expectingRawJSON: String?) async throws {
        try await withExclusiveCacheAccess {
            try await saveChapterListLocked(entry, expectingRawJSON: expectingRawJSON)
        }
    }

    func remove(ids: [String]) async throws {
        try await withExclusiveCacheAccess {
            try await removeLocked(ids: ids)
        }
    }

    func pruneChapterContentCache(maxBytes: Int, keeping protectedIDs: Set<String> = []) async throws {
        try await withExclusiveCacheAccess {
            try await pruneChapterContentCacheLocked(maxBytes: maxBytes, keeping: protectedIDs)
        }
    }

    /// PR-16/F2: 孤儿正文文件回收 —— 枚举根目录对照 chapter_cache.file_path
    /// 引用集合, 删除无行引用的文件。独占锁内快照(写路径同锁), 幂等可重试;
    /// 失效清理失败的残留与历史累积孤儿都由它兜底。返回本次删除数。
    func sweepOrphanContentFiles() async throws -> Int {
        try await withExclusiveCacheAccess {
            let rows = try await database.query("SELECT file_path FROM chapter_cache;")
            let referenced = Set(rows.map { fileStore.canonicalKey($0.string("file_path")) }.filter { !$0.isEmpty })
            var removed = 0
            for filePath in fileStore.listPayloadFilePaths() where !referenced.contains(filePath) {
                try fileStore.remove(filePath: filePath)
                removed += 1
            }
            return removed
        }
    }

    /// 正文缓存文件总字节数（「缓存管理」显示用；按写入时记下的 byte_count 汇总）。
    func contentBytes() async throws -> Int64 {
        try await withExclusiveCacheAccess {
            let rows = try await database.query("SELECT COALESCE(SUM(byte_count), 0) AS total FROM chapter_cache;")
            return rows.first?.integer("total") ?? 0
        }
    }

    func count() async throws -> Int {
        try await withExclusiveCacheAccess {
            let contentRows = try await database.query("SELECT COUNT(*) AS total FROM chapter_cache;")
            let listRows = try await database.query("SELECT COUNT(*) AS total FROM chapter_list_cache;")
            return Int(contentRows.first?.integer("total") ?? 0)
                + Int(listRows.first?.integer("total") ?? 0)
        }
    }

    func clear() async throws {
        try await withExclusiveCacheAccess {
            try await database.executeTransaction([
                SQLiteStatement("DELETE FROM chapter_cache;"),
                SQLiteStatement("DELETE FROM chapter_list_cache;"),
                SQLiteStatement("DELETE FROM bookshelf_catalog_summary;")
            ])
            mayContainLegacyAbsoluteFilePaths = false
            notifyChapterContentChange()
            try fileStore.clear()
        }
    }
}
