import Foundation

extension SQLiteSourceRepository {
    /// 与 `fetchSource(alias:)` 同一套精确优先顺序：同站多源共享 `source_url` 时，
    /// 不能让另一行的 `list_metadata` 决定当前书的书源默认类型（阅读模式分流会跟着错）。
    func fetchSourceType(alias: String) async throws -> String? {
        let rows = try await database.query("""
            SELECT list_metadata FROM sources
            WHERE alias = ? OR id = ? OR book_source_url = ? OR source_url = ?
            ORDER BY CASE WHEN alias = ? THEN 0 WHEN id = ? THEN 1 WHEN book_source_url = ? THEN 2 ELSE 3 END
            LIMIT 1;
            """, bindings: Array(repeating: .text(alias), count: 7))
        guard let row = rows.first else { return nil }
        if let metadata = try? JSONDecoder().decode(SourceSummary.Metadata.self,
            from: Data(row.string("list_metadata").utf8)) { return metadata.sourceType }
        // Legacy rows without list metadata keep their existing routing semantics.
        return try await fetchSource(alias: alias)?.normalized.sourceType
    }

    func fetchSourceCount() async throws -> Int {
        let rows = try await database.query("SELECT COUNT(*) AS total FROM sources;")
        return Int(rows.first?.integer("total") ?? 0)
    }

    func fetchSourceTypes(aliases: Set<String>) async throws -> [String: String] {
        let unique = Array(Set(aliases.filter { !$0.isEmpty }))
        guard !unique.isEmpty else { return [:] }
        // 4 个 IN 子句共享 SQLite 999 参数上限，每批 225（4 * 225 = 900）。
        let batchSize = 225
        struct CandidateRow {
            let id: String
            let alias: String
            let bookSourceURL: String
            let sourceURL: String
            let listMetadata: String
        }
        var byAlias: [String: CandidateRow] = [:]
        var byID: [String: CandidateRow] = [:]
        var byBookSourceURL: [String: CandidateRow] = [:]
        var bySourceURL: [String: CandidateRow] = [:]
        for start in stride(from: 0, to: unique.count, by: batchSize) {
            let batch = Array(unique[start..<min(start + batchSize, unique.count)])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let valueBindings = batch.map(SQLiteValue.text)
            let bindings = valueBindings + valueBindings + valueBindings + valueBindings
            let rows = try await database.query(
                """
                SELECT id, alias, book_source_url, source_url, list_metadata FROM sources
                WHERE alias IN (\(placeholders))
                   OR id IN (\(placeholders))
                   OR book_source_url IN (\(placeholders))
                   OR source_url IN (\(placeholders))
                ORDER BY custom_order ASC, weight ASC;
                """,
                bindings: bindings
            )
            for row in rows {
                let candidate = CandidateRow(
                    id: row.string("id"),
                    alias: row.string("alias"),
                    bookSourceURL: row.string("book_source_url"),
                    sourceURL: row.string("source_url"),
                    listMetadata: row.string("list_metadata")
                )
                if !candidate.alias.isEmpty, byAlias[candidate.alias] == nil { byAlias[candidate.alias] = candidate }
                if !candidate.id.isEmpty, byID[candidate.id] == nil { byID[candidate.id] = candidate }
                if !candidate.bookSourceURL.isEmpty, byBookSourceURL[candidate.bookSourceURL] == nil {
                    byBookSourceURL[candidate.bookSourceURL] = candidate
                }
                if !candidate.sourceURL.isEmpty, bySourceURL[candidate.sourceURL] == nil {
                    bySourceURL[candidate.sourceURL] = candidate
                }
            }
        }
        let decoder = JSONDecoder()
        var resolved: [String: String] = [:]
        var legacyFallbackAliases: [String] = []
        for alias in unique {
            guard let matched = byAlias[alias] ?? byID[alias] ?? byBookSourceURL[alias] ?? bySourceURL[alias] else {
                continue
            }
            if let metadata = try? decoder.decode(SourceSummary.Metadata.self, from: Data(matched.listMetadata.utf8)) {
                resolved[alias] = metadata.sourceType
            } else {
                legacyFallbackAliases.append(alias)
            }
        }
        for alias in legacyFallbackAliases {
            if let type = try await fetchSource(alias: alias)?.normalized.sourceType {
                resolved[alias] = type
            }
        }
        return resolved
    }

    func setMetadataBackfillHook(_ hook: (@Sendable () async -> Void)?) { metadataBackfillHook = hook }

    /// Only list columns are read after the one-time, bounded legacy backfill.
    /// Results are cached per `sourceGeneration` and in-flight calls coalesce.
    func fetchSummaries() async throws -> [SourceSummary] {
        if let cachedSummaries, cachedSummaries.generation == sourceGeneration {
            return cachedSummaries.summaries
        }
        try await backfillListMetadataIfNeeded()
        if let cachedSummaries, cachedSummaries.generation == sourceGeneration {
            return cachedSummaries.summaries
        }
        let generation = sourceGeneration
        let task: Task<[SourceSummary], Error>
        let taskID: UUID
        if let inFlight = inFlightFetchSummaries, inFlight.generation == generation {
            task = inFlight.task
            taskID = inFlight.id
        } else {
            taskID = UUID()
            let database = database
            task = Task {
                let rows = try await database.query("""
                    SELECT alias, source_name, source_url, source_group, enable, weight, custom_order,
                           created_at, updated_at, list_metadata
                    FROM sources ORDER BY custom_order ASC, weight ASC;
                    """)
                return await Task.detached(priority: Task.currentPriority) {
                    SQLiteSourceRepository.decodeSourceSummaries(rows)
                }.value
            }
            inFlightFetchSummaries = (generation, taskID, task)
        }
        let summaries: [SourceSummary]
        do {
            summaries = try await task.value
        } catch {
            if inFlightFetchSummaries?.id == taskID { inFlightFetchSummaries = nil }
            throw error
        }
        if inFlightFetchSummaries?.id == taskID { inFlightFetchSummaries = nil }
        if generation == sourceGeneration {
            cachedSummaries = (generation, summaries)
        }
        return summaries
    }

    private static func decodeSourceSummaries(_ rows: [[String: SQLiteValue]]) -> [SourceSummary] {
        let decoder = JSONDecoder()
        return rows.compactMap { row in
            guard let metadata = try? decoder.decode(SourceSummary.Metadata.self,
                from: Data(row.string("list_metadata").utf8)) else { return nil }
            return SourceSummary(alias: row.string("alias"), name: row.string("source_name"),
                sourceURL: row.string("source_url"), group: row.optionalString("source_group"),
                isEnabled: row.integer("enable") != 0, weight: Int(row.integer("weight")),
                customOrder: Int(row.integer("custom_order")),
                importedAt: Date(timeIntervalSince1970: row.double("created_at")),
                updatedAt: Date(timeIntervalSince1970: row.double("updated_at")), metadata: metadata)
        }
    }

    /// Cookie ownership only needs the URL column, including disabled sources.
    func fetchSourceURLs() async throws -> [String] {
        try await database.query("SELECT source_url FROM sources;").map { $0.string("source_url") }
    }

    private func backfillListMetadataIfNeeded() async throws {
        // Coalesce discovery and management requests. A cancelled waiter does not
        // cancel a shared migration; each batch commits before fetching the next.
        if let task = inFlightMetadataBackfill { return try await task.value }
        let task = Task { try await self.backfillListMetadata() }
        inFlightMetadataBackfill = task
        defer { inFlightMetadataBackfill = nil }
        try await task.value
    }

    private func backfillListMetadata() async throws {
        while true {
            let rows = try await database.query("SELECT * FROM sources WHERE list_metadata IS NULL LIMIT 16;")
            guard !rows.isEmpty else { return }
            let statements = await Task.detached(priority: .utility) {
                let encoder = JSONEncoder()
                return rows.map { row -> SQLiteStatement in
                    let stored = try? Self.decodeStoredSourceRow(row)
                    let metadata = stored.flatMap { try? encoder.encode(SourceSummary.Metadata($0)) }
                    // An invalid row stays out of lists, as in fetchAll. A later
                    // upsert replaces this marker together with the repaired rules.
                    let json = metadata.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                    return SQLiteStatement("""
                        UPDATE sources SET list_metadata = ?, custom_order = ?
                        WHERE id = ? AND list_metadata IS NULL AND updated_at = ?
                          AND raw_json = ? AND normalized_json = ?;
                        """, bindings: [
                            .text(json), .integer(Int64(stored.map(Self.extractCustomOrder) ?? 0)),
                            .text(row.string("id")), .double(row.double("updated_at")),
                            .text(row.string("raw_json")), .text(row.string("normalized_json"))
                        ])
                }
            }.value
            await metadataBackfillHook?()
            diagnostics.rowDecodes += rows.count
            invalidateExecutionIndex()
            try await database.executeTransaction(statements)
            invalidateExecutionIndex()
        }
    }

    /// 针对升级前已写入 `list_metadata`、但尚未含 `supportsContent` 键的发现源，内部分批补写一次元数据。
    /// 全部批次完成后统一返回更新数，避免大书源库触发多次整表重载；补齐后持久落库，不改表结构。
    @discardableResult
    func backfillMissingSupportsContent(aliases: [String], batchSize: Int = 32) async throws -> Int {
        let unique = Array(Set(aliases))
        guard !unique.isEmpty else { return 0 }
        let strideSize = max(1, batchSize)
        var totalUpdated = 0

        for start in stride(from: 0, to: unique.count, by: strideSize) {
            if Task.isCancelled { break }
            let chunk = Array(unique[start..<min(start + strideSize, unique.count)])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let rows = try await database.query(
                "SELECT * FROM sources WHERE alias IN (\(placeholders));",
                bindings: chunk.map { .text($0) }
            )
            guard !rows.isEmpty else { continue }
            let statements = await Task.detached(priority: .utility) {
                let encoder = JSONEncoder()
                return rows.compactMap { row -> SQLiteStatement? in
                    guard let stored = try? Self.decodeStoredSourceRow(row),
                          let encoded = try? encoder.encode(SourceSummary.Metadata(stored)) else {
                        return nil
                    }
                    let json = String(decoding: encoded, as: UTF8.self)
                    return SQLiteStatement("""
                        UPDATE sources SET list_metadata = ?
                        WHERE id = ? AND updated_at = ?;
                        """, bindings: [
                            .text(json),
                            .text(row.string("id")),
                            .double(row.double("updated_at"))
                        ])
                }
            }.value
            guard !statements.isEmpty else { continue }
            invalidateExecutionIndex()
            try await database.executeTransaction(statements)
            invalidateExecutionIndex()
            totalUpdated += statements.count
        }
        return totalUpdated
    }
}
