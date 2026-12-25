//
//  SQLiteSourceRepository+ExecutionIndex.swift
//  mtsk
//
//  `resolveExecutionSource` used to decode every enabled row (two JSON documents
//  each) and recompute the sibling grouping keys with regular expressions on
//  every call. The index below keeps only what the selection needs, so a call
//  decodes at most the rows it returns. It is rebuilt lazily after any write to
//  the `sources` table; see `SQLiteSourceRepository.invalidateExecutionIndex()`.
//

import Foundation

/// Resident, lightweight view of one enabled `sources` row. It deliberately holds
/// no decoded rule models, so the index stays small however large the rules are.
struct ExecutionSourceIndexEntry: Sendable {
    let rowID: String
    let aliasNameKey: String
    let sourceNameKey: String
    let groupKey: String

    init(rowID: String, alias: String, sourceName: String, sourceUrl: String) {
        self.rowID = rowID
        aliasNameKey = SQLiteSourceRepository.normalizedExecutionName(alias)
        sourceNameKey = SQLiteSourceRepository.normalizedExecutionName(sourceName)
        groupKey = SQLiteSourceRepository.executionGroupKey(alias: alias, sourceName: sourceName, sourceUrl: sourceUrl)
    }
}

struct ExecutionSourceIndex: Sendable {
    let entries: [ExecutionSourceIndexEntry]
    private let byGroup: [String: [ExecutionSourceIndexEntry]]

    init(entries: [ExecutionSourceIndexEntry]) {
        self.entries = entries
        byGroup = Dictionary(grouping: entries, by: \.groupKey)
    }

    func entries(inGroup groupKey: String) -> [ExecutionSourceIndexEntry] {
        byGroup[groupKey] ?? []
    }

    func fallbackEntries(forAliasKey aliasKey: String) -> [ExecutionSourceIndexEntry] {
        entries.filter { $0.aliasNameKey == aliasKey || $0.sourceNameKey == aliasKey }
    }
}

/// Insertion-ordered cache with a hard entry limit. Entries are only valid for the
/// repository generation they were computed in, so the owner clears it on writes.
struct ExecutionBoundedCache<Key: Hashable, Value> {
    private var storage: [Key: Value] = [:]
    private var order: [Key] = []
    let capacity: Int

    init(capacity: Int) {
        self.capacity = capacity
    }

    func value(for key: Key) -> Value? {
        storage[key]
    }

    mutating func insert(_ value: Value, for key: Key) {
        if storage.updateValue(value, forKey: key) != nil { return }
        order.append(key)
        while order.count > capacity {
            storage.removeValue(forKey: order.removeFirst())
        }
    }

    mutating func removeAll() {
        storage.removeAll()
        order.removeAll()
    }
}

/// Counters that let tests assert how much work `resolveExecutionSource` does.
struct SourceExecutionDiagnostics: Equatable, Sendable {
    /// Times the index was rebuilt from the table.
    var indexBuilds = 0
    /// Rows decoded into a full `StoredSource`, from any code path.
    var rowDecodes = 0
}

struct ExecutionSourceLookup: Hashable {
    let alias: String
    let prefersExactMatch: Bool
}

extension SQLiteSourceRepository {
    func executionDiagnostics() -> SourceExecutionDiagnostics {
        diagnostics
    }

    func setIndexBuildHook(_ hook: (@Sendable () async -> Void)?) {
        indexBuildHook = hook
    }

    /// Every writer of the `sources` table calls this before it returns, whether it
    /// succeeded or not. Bumping the generation makes in-flight builds and lookups
    /// that started earlier unable to publish their (possibly stale) results.
    func invalidateExecutionIndex() {
        sourceGeneration &+= 1
        executionIndex = nil
        resolvedByAlias.removeAll()
        decodedByRowID.removeAll()
        rowIDByAlias.removeAll()
        rowIDByBookSourceURL.removeAll()
        cachedSummaries = nil
        cachedAll = nil
    }

    func currentExecutionIndex() async throws -> ExecutionSourceIndex {
        if let executionIndex { return executionIndex }
        let generation = sourceGeneration
        let task: Task<ExecutionSourceIndex, Error>
        if let inFlight = inFlightIndexBuild, inFlight.generation == generation {
            task = inFlight.task
        } else {
            task = Task { try await self.buildExecutionIndex() }
            inFlightIndexBuild = (generation, task)
        }
        let built: ExecutionSourceIndex
        do {
            built = try await task.value
        } catch {
            if inFlightIndexBuild?.generation == generation { inFlightIndexBuild = nil }
            throw error
        }
        // A write that landed while the rows were being read makes this snapshot
        // unsafe to keep. The caller overlapped that write, so using it once is fine.
        if generation == sourceGeneration {
            executionIndex = built
            if inFlightIndexBuild?.generation == generation { inFlightIndexBuild = nil }
        }
        return built
    }

    private func buildExecutionIndex() async throws -> ExecutionSourceIndex {
        let perfStart = ProcessInfo.processInfo.systemUptime
        // Build only name/host groups. Rule quality is evaluated lazily for the
        // matching candidates, so opening one book never parses every source JSON.
        let rows = try await database.query("""
            SELECT id, alias, source_name, source_url
            FROM sources WHERE enable != 0 ORDER BY custom_order ASC, weight ASC;
            """)
        diagnostics.indexBuilds += 1
        let entries = rows.map { row in
            ExecutionSourceIndexEntry(rowID: row.string("id"), alias: row.string("alias"),
                sourceName: row.string("source_name"), sourceUrl: row.string("source_url"))
        }
        let index = ExecutionSourceIndex(entries: entries)
        PerfTrace.mark("sources.executionIndex", "ms=\(PerfTrace.elapsedMs(since: perfStart)) entries=\(entries.count) fromCache=false")
        await indexBuildHook?()
        return index
    }

    /// Decodes a single row by primary key, through a small bounded cache.
    func decodedSource(rowID: String) async throws -> StoredSource? {
        if let cached = decodedByRowID.value(for: rowID) { return cached }
        let generation = sourceGeneration
        let rows = try await database.query(
            "SELECT * FROM sources WHERE id = ? LIMIT 1;",
            bindings: [.text(rowID)]
        )
        guard let row = rows.first, let stored = try? decodeStoredSource(row: row) else { return nil }
        if generation == sourceGeneration { decodedByRowID.insert(stored, for: rowID) }
        return stored
    }

    /// A book's explicit source takes precedence. Group ranking is still available
    /// for automatic selection and for legacy IDs without a stored source.
    func computeExecutionSource(_ lookup: ExecutionSourceLookup) async throws -> StoredSource? {
        let alias = lookup.alias
        if lookup.prefersExactMatch, let exact = try await fetchSource(alias: alias) {
            return exact
        }
        let index = try await currentExecutionIndex()
        let source: StoredSource
        if !lookup.prefersExactMatch, let exact = try await fetchSource(alias: alias) {
            source = exact
        } else {
            let aliasKey = Self.normalizedExecutionName(alias)
            guard !aliasKey.isEmpty,
                  let fallback = try await bestDecodedSource(in: index.fallbackEntries(forAliasKey: aliasKey)) else {
                return nil
            }
            source = fallback
        }
        guard !index.entries.isEmpty else { return source }
        return try await bestDecodedSource(in: index.entries(inGroup: Self.executionGroupKey(for: source))) ?? source
    }

    /// Preserve quality/weight/date/name ranking using the actual decoded models.
    /// Only a matching name/host group is read, and invalid candidates are skipped.
    private func bestDecodedSource(in candidates: [ExecutionSourceIndexEntry]) async throws -> StoredSource? {
        var best: StoredSource?
        for candidate in candidates {
            try Task.checkCancellation()
            guard let decoded = try await decodedSource(rowID: candidate.rowID) else { continue }
            if let current = best {
                if Self.isPreferredExecutionSource(decoded, over: current) { best = decoded }
            } else {
                best = decoded
            }
        }
        return best
    }

}

/// Wraps an optional so "no such source" can be cached as well.
struct ResolvedExecutionSource {
    let source: StoredSource?
}

/// Wraps an optional row ID so alias lookup misses can be memoized within a generation.
struct CachedRowIDLookup {
    let rowID: String?
}
