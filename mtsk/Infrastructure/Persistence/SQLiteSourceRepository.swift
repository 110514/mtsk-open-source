//
//  SQLiteSourceRepository.swift
//  mtsk
//
//  PR-13（2026-09-23 结构债清偿）：自 Repositories.swift 按顶层声明切分。
//  行内容逐字节搬移（除注明的 lint 整形），豁免注释已随原文件移除。
//

import Foundation
actor SQLiteSourceRepository: SourceRepositoryProtocol {
    // internal (not private): the execution index lives in
    // SQLiteSourceRepository+ExecutionIndex.swift and needs to reach these.
    let database: Database
    private let fileStore: ChapterContentFileStore
    private let operationGate: ChapterCacheOperationGate
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    /// Bumped by every write to `sources`; results computed under an older value
    /// are never published. See `invalidateExecutionIndex()`.
    var sourceGeneration: UInt64 = 0
    var executionIndex: ExecutionSourceIndex?
    var inFlightIndexBuild: (generation: UInt64, task: Task<ExecutionSourceIndex, Error>)?
    var resolvedByAlias = ExecutionBoundedCache<ExecutionSourceLookup, ResolvedExecutionSource>(capacity: 64)
    var decodedByRowID = ExecutionBoundedCache<String, StoredSource>(capacity: 64)
    /// `fetchSource(alias:)` 的代次内定位缓存（含未命中），命中后直接复用 `decodedByRowID`。
    var rowIDByAlias = ExecutionBoundedCache<String, CachedRowIDLookup>(capacity: 128)
    /// `fetchSource(bookSourceUrl:)` 的代次内定位缓存（含未命中），与 `fetchSource(alias:)` 共用 `decodedByRowID`。
    var rowIDByBookSourceURL = ExecutionBoundedCache<String, CachedRowIDLookup>(capacity: 128)
    var cachedSummaries: (generation: UInt64, summaries: [SourceSummary])?
    var inFlightFetchSummaries: (generation: UInt64, id: UUID, task: Task<[SourceSummary], Error>)?
    var inFlightMetadataBackfill: Task<Void, Error>?
    var metadataBackfillHook: (@Sendable () async -> Void)?
    var inFlightFetchAll: (generation: UInt64, id: UUID, task: Task<[StoredSource], Error>)?
    /// `fetchAll()` 的解码结果，同一代内复用。列表读摘要、搜索读候选并逐源按需解码，都不填它；
    /// 只有发现页自动换源、备份导出这类真要全部规则的操作才解码一次（SE 上要数秒）。
    /// 系统内存告急时清掉（见 `dropDecodedSourceList`）。
    var cachedAll: (generation: UInt64, sources: [StoredSource])?
    var diagnostics = SourceExecutionDiagnostics()
    /// 测试用：在索引构建读完行、交回发起方之前挂起，让测试把一次写入插进“构建—安装”之间。
    var indexBuildHook: (@Sendable () async -> Void)?

    init(database: Database, fileStore: ChapterContentFileStore = ChapterContentFileStore()) {
        self.database = database
        self.fileStore = fileStore
        self.operationGate = database.chapterCacheOperationGate
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    }

    func upsert(_ storedSource: StoredSource) async throws -> Bool {
        // Runs after the transaction and the gate release below, on success or failure.
        defer { invalidateExecutionIndex() }
        try await operationGate.acquire()
        do {
            try Task.checkCancellation()
            let inserted = try await upsertLocked(storedSource)
            await operationGate.release()
            return inserted
        } catch {
            await operationGate.release()
            throw error
        }
    }

    func commitSourceCheck(source: StoredSource, group: String?, disable: Bool) async throws -> Bool {
        try await operationGate.acquire()
        do {
            let committed = try await commitSourceCheckLocked(source: source, group: group, disable: disable)
            await operationGate.release()
            return committed
        } catch {
            await operationGate.release()
            throw error
        }
    }

    private func commitSourceCheckLocked(source: StoredSource, group: String?, disable: Bool) async throws -> Bool {
        try Task.checkCancellation()
        let groupChanged = (group ?? "") != (source.source.sourceGroup ?? "")
        var rawJSON = source.rawJSON
        if groupChanged {
            // Preserve unknown source fields and the original import format.
            // Only metadata changes; rules and normalized_json stay untouched.
            var object = (try? JSONSerialization.jsonObject(with: Data(rawJSON.utf8))) as? [String: Any]
                ?? [:]
            func regroup(_ value: inout [String: Any]) {
                if value["bookSourceUrl"] != nil, value["sourceName"] == nil {
                    value["bookSourceGroup"] = group ?? ""
                } else {
                    value["sourceGroup"] = group ?? ""
                }
            }
            let envelopeKey = object[source.alias] is [String: Any] ? source.alias : object.keys.sorted().first { key in
                guard let nested = object[key] as? [String: Any] else { return false }
                return (nested["sourceUrl"] as? String ?? nested["bookSourceUrl"] as? String) == source.source.sourceUrl
            }
            if let envelopeKey, var nested = object[envelopeKey] as? [String: Any],
               object["sourceName"] == nil, object["bookSourceUrl"] == nil {
                regroup(&nested)
                object[envelopeKey] = nested
            } else {
                regroup(&object)
            }
            rawJSON = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        }
        let changed = groupChanged || (disable && source.source.enable != 0)
        // 写库 await 之前先清缓存，避免挂起期间 actor 重入读到旧代次缓存。
        invalidateExecutionIndex()
        let rows = try await database.query(
            """
            UPDATE sources SET source_group = ?, raw_json = ?,
                enable = CASE WHEN ? THEN 0 ELSE enable END, updated_at = ?
            WHERE alias = ? AND updated_at = ? AND raw_json = ?
            RETURNING id;
            """,
            bindings: [
                .text(group ?? ""), .text(rawJSON), .integer(disable ? 1 : 0),
                .double((changed ? Date() : source.updatedAt).timeIntervalSince1970),
                .text(source.alias), .double(source.updatedAt.timeIntervalSince1970), .text(source.rawJSON)
            ]
        )
        if !rows.isEmpty { invalidateExecutionIndex() }
        return !rows.isEmpty
    }

    private func upsertLocked(_ storedSource: StoredSource) async throws -> Bool {
        // 香色以 sourceName 为主键（白皮书 §3.1），同一站点的多个香色源共用 sourceUrl 是常态：
        // 不按网址找已有行，`book_source_url` 也留空，避开按网址的唯一索引（`WHERE book_source_url <> ''`）。
        // 网址照样存在 `source_url`，按网址查找仍然可用。
        let isNativeXBS = SourceRuntimeEngine.isNativeXiangse(storedSource.normalized.ruleEngine)
        let bookSourceURL = isNativeXBS ? "" : storedSource.source.sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let existing: StoredSource?
        // 按网址查找会同时命中 `source_url`，同网址的香色行不能被当成这条 Legado 源的旧版本。
        if !isNativeXBS, let source = try await fetchSource(bookSourceUrl: bookSourceURL),
           !SourceRuntimeEngine.isNativeXiangse(source.normalized.ruleEngine) {
            existing = source
        } else {
            existing = try await fetchSource(alias: storedSource.alias)
        }
        let normalizedData = try encoder.encode(storedSource.normalized)
        let listMetadata = try encoder.encode(SourceSummary.Metadata(storedSource))
        // rawJSON 已有时（导入、重存）不再把 source 编码一遍再丢弃。
        let finalRawJSON: String
        if storedSource.rawJSON.isEmpty {
            finalRawJSON = String(bytes: try encoder.encode(storedSource.source), encoding: .utf8) ?? ""
        } else {
            finalRawJSON = storedSource.rawJSON
        }
        // PR-3（审计 F3）：规则载荷真实变化时失效该源的目录/正文缓存，
        // 让“改完规则重进目录”直走重抓；分组/顺序等非规则重存不清缓存。
        // 与 FetchChapterListUseCase 的落库指纹守卫互补：这里清旧行，
        // 守卫阻止旧规则任务在失效后写回新行。
        var statements: [SQLiteStatement] = []
        var invalidatedAliases: [String] = []
        if let existing, finalRawJSON != existing.rawJSON {
            invalidatedAliases = [existing.alias, storedSource.alias]
            statements += invalidateSourceCacheStatements(aliases: invalidatedAliases)
        }
        // The database `enable` column is authoritative. A re-save (group
        // change, re-import, restore) must not resurrect a disabled source
        // from a stale in-memory/JSON flag. Fresh rows honor the file flag;
        // explicit flips go through setSourceEnabled/disableSource.
        let enableValue: Int64
        if let existing {
            enableValue = existing.source.enable == 0 ? 0 : 1
        } else {
            enableValue = storedSource.source.enable == 0 ? 0 : 1
        }

        statements.append(SQLiteStatement(
            """
            INSERT OR REPLACE INTO sources (
                id, alias, book_source_url, source_group, source_name, source_url, enable, weight,
                custom_order, raw_json, normalized_json, created_at, updated_at, list_metadata
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            bindings: [
                .text(storedSource.id),
                .text(storedSource.alias),
                .text(bookSourceURL),
                .text(storedSource.source.sourceGroup?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""),
                .text(storedSource.source.sourceName),
                .text(storedSource.source.sourceUrl),
                .integer(enableValue),
                .integer(Int64(storedSource.normalized.weight)),
                .integer(Int64(Self.extractCustomOrder(from: storedSource))),
                .text(finalRawJSON),
                .text(String(bytes: normalizedData, encoding: .utf8) ?? ""),
                .double(existing?.importedAt.timeIntervalSince1970 ?? storedSource.importedAt.timeIntervalSince1970),
                .double(Date().timeIntervalSince1970),
                .text(String(decoding: listMetadata, as: UTF8.self))
            ]
        ))
        // PR-16/F1: 失效(两张缓存表) + 换规则(sources) 合并单事务 —— 对条件写
        // 只有「事务前」或「事务后」两种可见状态, 中间态不存在。
        // PR-16/F2: 删行前按 source_id 收集正文文件路径(事务前快照), 事务后清理。
        let invalidatedFilePaths = try await contentFilePaths(aliases: invalidatedAliases)
        // 事务提交前先清缓存，防止 executeTransaction / operationGate.release 挂起期间重入读到旧值；
        // upsert 外层 defer 会在释放锁后再次递增代次，阻断写前在途读回填。
        invalidateExecutionIndex()
        try await database.executeTransaction(statements)
        removeInvalidatedContentFiles(invalidatedFilePaths)
        return existing == nil
    }

    /// PR-16/F2: 按 source_id 收集待失效源的正文文件路径(事务前快照)。
    private func contentFilePaths(aliases: [String]) async throws -> [String] {
        let unique = Array(Set(aliases.filter { !$0.isEmpty }))
        guard !unique.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: unique.count).joined(separator: ",")
        let rows = try await database.query(
            "SELECT file_path FROM chapter_cache WHERE source_id IN (\(placeholders));",
            bindings: unique.map(SQLiteValue.text)
        )
        return rows.map { $0.string("file_path") }.filter { !$0.isEmpty }
    }

    /// PR-16/F2: 事务成功后按快照清理; 单文件失败不回滚已提交的书源更新
    /// (raw_json 已换新, 重试 upsert 不会重触发失效), 残留由 sweepOrphanContentFiles
    /// 这一可重试孤儿回收机制兜底。
    private func removeInvalidatedContentFiles(_ filePaths: [String]) {
        for filePath in filePaths {
            try? fileStore.remove(filePath: filePath)
        }
    }

    /// Bulk operations share an in-flight decode and reuse it within a generation.
    /// List consumers use fetchSummaries instead, so startup never decodes the library.
    func fetchAll() async throws -> [StoredSource] {
        if let cachedAll, cachedAll.generation == sourceGeneration { return cachedAll.sources }
        let generation = sourceGeneration
        let task: Task<[StoredSource], Error>
        let taskID: UUID
        if let inFlight = inFlightFetchAll, inFlight.generation == generation {
            task = inFlight.task
            taskID = inFlight.id
        } else {
            taskID = UUID()
            let database = database
            task = Task {
                let rows = try await database.query("SELECT * FROM sources ORDER BY custom_order ASC, weight ASC;")
                // 解码放在仓库 actor 外面：九百多个书源要解几十 MB 的 JSON（SE 上要好几秒），
                // 期间开书时的书源查找和写入不必排在它后面。同一代数据的并发调用共用这一次解码。
                let sources = await Task.detached(priority: Task.currentPriority) {
                    await SQLiteSourceRepository.decodeStoredSourceRows(rows)
                }.value
                self.diagnostics.rowDecodes += rows.count
                return sources
            }
            inFlightFetchAll = (generation, taskID, task)
        }
        let sources: [StoredSource]
        do {
            sources = try await task.value
        } catch {
            if inFlightFetchAll?.id == taskID { inFlightFetchAll = nil }
            throw error
        }
        if inFlightFetchAll?.id == taskID { inFlightFetchAll = nil }
        if generation == sourceGeneration { cachedAll = (generation, sources) }
        return sources
    }

    /// 按处理器核数分几段同时解码，结果保持行顺序；跳过解不出来的行，与逐行解码相同。
    /// SE 只有两个核，原来只用一个：九百多个书源在 SE 上要解八秒左右。
    static func decodeStoredSourceRows(_ rows: [[String: SQLiteValue]]) async -> [StoredSource] {
        let workers = min(max(ProcessInfo.processInfo.activeProcessorCount, 1), 4)
        guard workers > 1, rows.count >= 64 else {
            return rows.compactMap { try? decodeStoredSourceRow($0) }
        }
        let chunkSize = (rows.count + workers - 1) / workers
        let chunks = stride(from: 0, to: rows.count, by: chunkSize).map { Array(rows[$0..<min($0 + chunkSize, rows.count)]) }
        return await withTaskGroup(of: (Int, [StoredSource]).self) { group in
            for (index, chunk) in chunks.enumerated() {
                group.addTask { (index, chunk.compactMap { try? decodeStoredSourceRow($0) }) }
            }
            var parts = Array(repeating: [StoredSource](), count: chunks.count)
            for await (index, part) in group { parts[index] = part }
            return parts.flatMap { $0 }
        }
    }

    /// 内存告急或退后台时丢掉可重建的书源内存缓存；下次访问再按需解码。
    func dropDecodedSourceList() {
        cachedAll = nil
        cachedSummaries = nil
        decodedByRowID.removeAll()
        rowIDByAlias.removeAll()
        rowIDByBookSourceURL.removeAll()
        resolvedByAlias.removeAll()
    }

    /// Bulk execution API; callers own the returned values for their operation.
    func fetchEnabled() async throws -> [StoredSource] {
        try await fetchAll().filter(\.normalized.isEnabled)
    }

    /// 首次启动时回填 custom_order：对 legacy 行从 raw_json 提取值
    func backfillCustomOrderIfNeeded() async throws {
        invalidateExecutionIndex()
        defer { invalidateExecutionIndex() }
        try await database.execute(
            """
            UPDATE sources
            SET custom_order = COALESCE(
                CAST(json_extract(raw_json, '$.customOrder') AS INTEGER),
                CAST(json_extract(raw_json, '$.legadoSource.customOrder') AS INTEGER),
                0
            )
            WHERE custom_order = 0
              AND (
                json_extract(raw_json, '$.customOrder') IS NOT NULL
                OR json_extract(raw_json, '$.legadoSource.customOrder') IS NOT NULL
              );
            """
        )
    }

    func fetchEnabledForExecution() async throws -> [StoredSource] {
        let enabled = try await fetchEnabled()
        return Self.prioritizeExecutionSources(enabled)
    }

    // MARK: - 书源管理（对标 Android menu_disable_source / menu_delete_source）

    /// Legado 使用独立的网址索引。不能回退到 source_url，同站的香色源也会命中。
    func sourceIDForLegadoAction(_ key: String) async throws -> String {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw ReaderError.invalidSource("缺少书源标识。") }
        let rows = try await database.query(
            "SELECT id FROM sources WHERE book_source_url <> '' AND (book_source_url = ? OR id = ?) LIMIT 2;",
            bindings: [.text(value), .text(value)]
        )
        guard rows.count == 1, let first = rows.first else {
            throw ReaderError.invalidSource("无法唯一确定书源，请在书源管理中操作。")
        }
        return first.string("id")
    }

    func disableSource(_ alias: String) async throws {
        try await setSourceEnabled(alias, enabled: false)
    }

    func disableSourceByID(_ id: String) async throws {
        try await setSourceEnabled(id, enabled: false)
    }

    /// Explicit enable/disable flip. This is the only writer of the `enable`
    /// column besides `upsert` for fresh rows; `upsert` never changes the
    /// flag of an existing row.
    func setSourceEnabled(_ alias: String, enabled: Bool) async throws {
        guard !alias.isEmpty else { return }
        invalidateExecutionIndex()
        defer { invalidateExecutionIndex() }
        try await database.execute(
            "UPDATE sources SET enable = ?, updated_at = ? WHERE id = ?;",
            bindings: [.integer(enabled ? 1 : 0), .double(Date().timeIntervalSince1970), .text(alias)]
        )
    }

    func deleteSource(_ alias: String) async throws {
        try await deleteSourceByID(alias)
    }

    /// 仅按唯一主键 id 删除单个书源，避免同 source_url 的其他别名书源被连带删除。
    func deleteSourceByID(_ id: String) async throws {
        guard !id.isEmpty else { return }
        invalidateExecutionIndex()
        defer { invalidateExecutionIndex() }
        try await database.execute(
            "DELETE FROM sources WHERE id = ?;",
            bindings: [.text(id)]
        )
    }

    /// 批量按唯一主键 `id` 删除，避免同一 `source_url` 的其他别名书源被连带删除。
    func deleteSources(_ aliases: [String]) async throws {
        let unique = Array(Set(aliases.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }))
        guard !unique.isEmpty else { return }
        invalidateExecutionIndex()
        defer { invalidateExecutionIndex() }
        // SQLite 默认变量上限 999，这里每批绑定一次 id，安全取 900。
        let chunkSize = 900
        var statements: [SQLiteStatement] = []
        var start = 0
        while start < unique.count {
            let chunk = Array(unique[start..<min(start + chunkSize, unique.count)])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let bindings = chunk.map(SQLiteValue.text)
            statements.append(SQLiteStatement(
                "DELETE FROM sources WHERE id IN (\(placeholders));",
                bindings: bindings
            ))
            start += chunkSize
        }
        try await database.executeTransaction(statements)
    }

    func fetchSourceByID(_ id: String) async throws -> StoredSource? {
        if let cached = decodedByRowID.value(for: id) {
            return cached
        }
        let generation = sourceGeneration
        let rows = try await database.query("SELECT * FROM sources WHERE id = ?;", bindings: [.text(id)])
        guard let row = rows.first else { return nil }
        let stored = try decodeStoredSource(row: row)
        if generation == sourceGeneration {
            decodedByRowID.insert(stored, for: id)
        }
        return stored
    }

    /// `fetchSource(alias:)` / `fetchSourceStamp(alias:)` 共用查找：同站多源命中多行时必须优先精确 alias / id，
    /// 其次 book_source_url，最后才是同网址的 source_url，否则按 alias 的写操作会落到另一行。
    private func sourceLookupQuery(columns: String = "*") -> String {
        "SELECT \(columns) FROM sources WHERE alias = ? OR id = ? OR book_source_url = ? OR source_url = ? "
            + "ORDER BY CASE WHEN alias = ? THEN 0 WHEN id = ? THEN 1 WHEN book_source_url = ? THEN 2 ELSE 3 END LIMIT 1;"
    }

    private func sourceLookupBindings(_ alias: String) -> [SQLiteValue] {
        Array(repeating: .text(alias), count: 7)
    }

    func fetchSource(alias: String) async throws -> StoredSource? {
        if let memo = rowIDByAlias.value(for: alias) {
            guard let rowID = memo.rowID else { return nil }
            return try await decodedSource(rowID: rowID)
        }
        let generation = sourceGeneration
        let rows = try await database.query(sourceLookupQuery(), bindings: sourceLookupBindings(alias))
        guard let row = rows.first else {
            if generation == sourceGeneration {
                rowIDByAlias.insert(CachedRowIDLookup(rowID: nil), for: alias)
            }
            return nil
        }
        let rowID = row.string("id")
        if let cached = decodedByRowID.value(for: rowID) {
            if generation == sourceGeneration {
                rowIDByAlias.insert(CachedRowIDLookup(rowID: rowID), for: alias)
            }
            return cached
        }
        guard let stored = try? decodeStoredSource(row: row) else {
            return nil
        }
        if generation == sourceGeneration {
            rowIDByAlias.insert(CachedRowIDLookup(rowID: rowID), for: alias)
            decodedByRowID.insert(stored, for: rowID)
        }
        return stored
    }

    func fetchEnabledNativeXBSSources(matchingHost host: String) async throws -> [StoredSource] {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmedHost.isEmpty else { return [] }
        let rows = try await database.query(
            """
            SELECT id FROM sources
            WHERE enable != 0
              AND json_valid(normalized_json)
              AND json_extract(normalized_json, '$.ruleEngine') IN ('xiangse-adapter', 'legacy-xiangse')
              AND instr(lower(source_url), ?) > 0
            ORDER BY custom_order ASC, weight ASC;
            """,
            bindings: [.text(trimmedHost)]
        )
        var results: [StoredSource] = []
        results.reserveCapacity(rows.count)
        for row in rows {
            try Task.checkCancellation()
            if let decoded = try await decodedSource(rowID: row.string("id")) {
                results.append(decoded)
            }
        }
        return results
    }

    /// 香色内核的分流每次都要确认书源有没有改过；只读版本戳与规则引擎，不解码整行
    /// （`decodeStoredSource` 要解两份 JSON，实测每条约 1 ms）。查找条件与 `fetchSource(alias:)` 相同。
    func fetchSourceStamp(alias: String) async throws -> (updatedAt: Date, ruleEngine: String?)? {
        let rows = try await database.query(
            sourceLookupQuery(columns: "updated_at, json_extract(normalized_json, '$.ruleEngine') AS rule_engine"),
            bindings: sourceLookupBindings(alias)
        )
        guard let row = rows.first else { return nil }
        let engine = row.string("rule_engine")
        return (Date(timeIntervalSince1970: row.double("updated_at")), engine.isEmpty ? nil : engine)
    }

    func fetchSource(bookSourceUrl: String) async throws -> StoredSource? {
        let trimmed = bookSourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        if let memo = rowIDByBookSourceURL.value(for: trimmed) {
            guard let rowID = memo.rowID else { return nil }
            return try await decodedSource(rowID: rowID)
        }
        let generation = sourceGeneration
        let rows = try await database.query(
            "SELECT * FROM sources WHERE book_source_url = ? OR source_url = ? LIMIT 1;",
            bindings: [.text(trimmed), .text(trimmed)]
        )
        guard let row = rows.first else {
            if generation == sourceGeneration {
                rowIDByBookSourceURL.insert(CachedRowIDLookup(rowID: nil), for: trimmed)
            }
            return nil
        }
        let rowID = row.string("id")
        if let cached = decodedByRowID.value(for: rowID) {
            if generation == sourceGeneration {
                rowIDByBookSourceURL.insert(CachedRowIDLookup(rowID: rowID), for: trimmed)
            }
            return cached
        }
        guard let stored = try? decodeStoredSource(row: row) else {
            return nil
        }
        if generation == sourceGeneration {
            rowIDByBookSourceURL.insert(CachedRowIDLookup(rowID: rowID), for: trimmed)
            decodedByRowID.insert(stored, for: rowID)
        }
        return stored
    }

    func resolveExecutionSource(alias: String) async throws -> StoredSource? {
        try await resolveSource(ExecutionSourceLookup(alias: alias, prefersExactMatch: false))
    }

    func resolveBookSource(alias: String) async throws -> StoredSource? {
        try await resolveSource(ExecutionSourceLookup(alias: alias, prefersExactMatch: true))
    }

    /// Memoize each lookup until the next write to `sources`.
    private func resolveSource(_ lookup: ExecutionSourceLookup) async throws -> StoredSource? {
        if let memo = resolvedByAlias.value(for: lookup) {
            return memo.source
        }
        let generation = sourceGeneration
        let resolved = try await computeExecutionSource(lookup)
        // A write that landed meanwhile bumped the generation: the answer is still
        // fine for this caller (it overlapped the write) but must not be reused.
        if generation == sourceGeneration {
            resolvedByAlias.insert(ResolvedExecutionSource(source: resolved), for: lookup)
        }
        return resolved
    }

    func decodeStoredSource(row: [String: SQLiteValue]) throws -> StoredSource {
        diagnostics.rowDecodes += 1
        return try Self.decodeStoredSourceRow(row)
    }

    /// 解一行书源，不碰仓库状态，可以在 actor 外面跑（见 `fetchAll`）。
    static func decodeStoredSourceRow(_ row: [String: SQLiteValue]) throws -> StoredSource {
        let decoder = JSONDecoder()
        let raw = row.string("raw_json")
        let normalized = row.string("normalized_json")
        let rawData = Data(raw.utf8)
        let source: BookSource
        if let decoded = try? decoder.decode(BookSource.self, from: rawData) {
            source = decoded
        } else if let legado = try? LegadoSourceAdapter.decodeBookSource(fromRawJSON: raw) {
            source = legado
        } else {
            let envelope = try decoder.decode([String: BookSource].self, from: rawData)
            let identity = SourceEnvelopeIdentity(alias: row.string("alias"), name: row.string("source_name"), url: row.string("source_url"))
            guard let fallback = identity.select(from: envelope, name: \.sourceName, url: \.sourceUrl) else {
                throw ReaderError.storageFailure("raw_json 无法解析为书源对象")
            }
            source = fallback
        }
        // Use stored normalized JSON directly - no need to re-normalize
        // Normalization is done once at import time and stored
        let decodedNormalizedSource = try decoder.decode(NormalizedBookSource.self, from: Data(normalized.utf8))
        // The database `enable` column is the single authority for the enabled
        // state. Raw/normalized JSON may predate the last enable change
        // (disable, re-enable), so overlay the column on every decode.
        // Without this, disabling a source has no effect on fetchEnabled,
        // the list, or search execution.
        let enabled = row.integer("enable") != 0
        return StoredSource(
            alias: row.string("alias"),
            rawJSON: raw,
            importedAt: Date(timeIntervalSince1970: row.double("created_at")),
            updatedAt: Date(timeIntervalSince1970: row.double("updated_at")),
            source: source.withEnabled(enabled),
            normalized: decodedNormalizedSource.withEnabled(enabled)
        )
    }

}

/// 旧库存储的是「别名 → 原始书源」时，完整解码、搜索调度与香色内核使用相同的匹配顺序。
struct SourceEnvelopeIdentity {
    let alias: String
    let name: String
    let url: String

    func select<Value>(from envelope: [String: Value], name nameKey: KeyPath<Value, String>, url urlKey: KeyPath<Value, String>) -> Value? {
        if let exact = envelope[alias] {
            return exact
        }
        if let baseAlias = alias.split(
            separator: "#", maxSplits: 1, omittingEmptySubsequences: true
        ).first.map(String.init),
           let matchedByBaseAlias = envelope[baseAlias] {
            return matchedByBaseAlias
        }

        let sourceName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let nameMatches = envelope.values.filter {
            !sourceName.isEmpty && $0[keyPath: nameKey].trimmingCharacters(in: .whitespacesAndNewlines) == sourceName
        }
        if nameMatches.count == 1 { return nameMatches.first }
        let sourceURL = normalizedURLString(url)
        if !sourceURL.isEmpty {
            let candidates = nameMatches.isEmpty ? Array(envelope.values) : nameMatches
            let urlMatches = candidates.filter { normalizedURLString($0[keyPath: urlKey]) == sourceURL }
            if urlMatches.count == 1 { return urlMatches.first }
        }
        return envelope.count == 1 ? envelope.values.first : nil
    }

    private func normalizedURLString(_ url: String) -> String {
        url
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

/// 审计 F3：按源失效目录/正文缓存（两张表都按 `source_id` 命中）。
/// 置于顶层而非 actor 体内，同时避免把 `SQLiteSourceRepository` 的
/// type_body_length 再推高（存量已越线，见文件头豁免说明）。
/// PR-16/F1: 失效语句改为纯构造 —— 由 upsert 与 INSERT OR REPLACE 合并进
/// 同一个 executeTransaction, 消除「删完旧行、还没换新规则」的可写入间隙
/// (审计 P1: 该间隙内条件写会按旧 raw_json 判定通过并回写 stale 目录)。
private func invalidateSourceCacheStatements(aliases: [String]) -> [SQLiteStatement] {
    var statements: [SQLiteStatement] = []
    for alias in Set(aliases) where !alias.isEmpty {
        statements.append(
            SQLiteStatement(
                "DELETE FROM chapter_list_cache WHERE source_id = ?;",
                bindings: [.text(alias)]
            )
        )
        statements.append(
            SQLiteStatement(
                "DELETE FROM chapter_cache WHERE source_id = ?;",
                bindings: [.text(alias)]
            )
        )
        statements.append(
            SQLiteStatement(
                "DELETE FROM bookshelf_catalog_summary WHERE source_id = ?;",
                bindings: [.text(alias)]
            )
        )
    }
    return statements
}
