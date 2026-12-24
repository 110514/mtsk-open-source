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

    func setMetadataBackfillHook(_ hook: (@Sendable () async -> Void)?) { metadataBackfillHook = hook }

    /// Only list columns are read after the one-time, bounded legacy backfill.
    /// This is deliberately invoked by list consumers, never by cold startup.
    func fetchSummaries() async throws -> [SourceSummary] {
        try await backfillListMetadataIfNeeded()
        let rows = try await database.query("""
            SELECT alias, source_name, source_url, source_group, enable, weight,
                   created_at, updated_at, list_metadata
            FROM sources ORDER BY custom_order ASC, weight ASC;
            """)
        let decoder = JSONDecoder()
        return rows.compactMap { row in
            guard let metadata = try? decoder.decode(SourceSummary.Metadata.self,
                from: Data(row.string("list_metadata").utf8)) else { return nil }
            return SourceSummary(alias: row.string("alias"), name: row.string("source_name"),
                sourceURL: row.string("source_url"), group: row.optionalString("source_group"),
                isEnabled: row.integer("enable") != 0, weight: Int(row.integer("weight")),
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
            try await database.executeTransaction(statements)
            invalidateExecutionIndex()
        }
    }
}
