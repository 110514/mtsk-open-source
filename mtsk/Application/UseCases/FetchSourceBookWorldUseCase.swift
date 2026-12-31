//
//  FetchSourceBookWorldUseCase.swift
//  mtsk
//
//  Created by Codex on 2026/3/20.
//

import Foundation

enum BookWorldRequestPriority: Equatable, Sendable {
    case prefetch
    case interactive
}

struct FetchSourceBookWorldUseCase {
    private let sourceRepository: SourceRepositoryProtocol
    private let workflow: SourceReadingWorkflow
    private let requestCoordinator: BookWorldRequestCoordinator
    private let requestTimeout: TimeInterval
    private let maxAutomaticFallbackCandidates = 2
    private let minimumHTTPRequestTimeout: TimeInterval = 15
    private let minimumWebViewRequestTimeout: TimeInterval = 30

    init(
        sourceRepository: SourceRepositoryProtocol,
        runner: SourceActionRunning,
        requestCoordinator: BookWorldRequestCoordinator = BookWorldRequestCoordinator(),
        requestTimeout: TimeInterval = 8
    ) {
        self.sourceRepository = sourceRepository
        self.workflow = SourceReadingWorkflow(runner: runner)
        self.requestCoordinator = requestCoordinator
        self.requestTimeout = requestTimeout
    }

    func execute(
        sourceAlias: String,
        category: String,
        filterKey: String? = nil,
        filterValue: String? = nil,
        extraFilters: [String: String] = [:],
        preferredGroup: DiscoverFilterGroup? = nil,
        actionOverride: NormalizedSourceAction? = nil,
        pageIndex: Int = 1,
        allowAutoFallback: Bool = false,
        priority: BookWorldRequestPriority = .interactive
    ) async throws -> FetchSourceBookWorldOutput {
        let task = Task {
            try await executeUncoalesced(
                sourceAlias: sourceAlias,
                category: category,
                filterKey: filterKey,
                filterValue: filterValue,
                extraFilters: extraFilters,
                preferredGroup: preferredGroup,
                actionOverride: actionOverride,
                pageIndex: pageIndex,
                allowAutoFallback: allowAutoFallback,
                priority: priority
            )
        }
        return try await valuePropagatingCancellation(from: task)
    }

    private func valuePropagatingCancellation(
        from task: Task<FetchSourceBookWorldOutput, Error>
    ) async throws -> FetchSourceBookWorldOutput {
        try await withTaskCancellationHandler {
            let output = try await task.value
            try Task.checkCancellation()
            return output
        } onCancel: {
            // This task belongs to exactly one caller. Explicitly forward
            // cancellation because awaiting Task.value does not do so.
            task.cancel()
        }
    }

    private func executeUncoalesced(
        sourceAlias: String,
        category: String,
        filterKey: String? = nil,
        filterValue: String? = nil,
        extraFilters: [String: String] = [:],
        preferredGroup: DiscoverFilterGroup? = nil,
        actionOverride: NormalizedSourceAction? = nil,
        pageIndex: Int = 1,
        allowAutoFallback: Bool = false,
        priority: BookWorldRequestPriority = .interactive
    ) async throws -> FetchSourceBookWorldOutput {
        try Task.checkCancellation()
        guard let originalSource = try await sourceRepository.fetchSource(alias: sourceAlias),
              originalSource.alias == sourceAlias else {
            throw ReaderError.sourceNotFound(sourceAlias)
        }
        try Task.checkCancellation()

        let shouldSerializeSource = pageIndex == 1 && !allowAutoFallback
        if shouldSerializeSource {
            try await requestCoordinator.enterSource(originalSource.alias, priority: priority)
        }
        defer {
            if shouldSerializeSource {
                Task { await requestCoordinator.leaveSource(originalSource.alias) }
            }
        }

        try Task.checkCancellation()
        if shouldSerializeSource,
           await requestCoordinator.shouldBlockStructuralProbe(sourceAlias: originalSource.alias) {
            return blockedStructuralProbeOutput(source: originalSource, category: category, preferredGroup: preferredGroup)
        }

        var fallbackTrace: [String] = []
        var lastError: Error?

        if let primaryOutput = try await runCandidateAttempt(
            candidate: originalSource,
            originalSource: originalSource,
            category: category,
            filterKey: filterKey,
            filterValue: filterValue,
            extraFilters: extraFilters,
            preferredGroup: preferredGroup,
            actionOverride: actionOverride,
            pageIndex: pageIndex,
            fallbackTrace: &fallbackTrace,
            lastError: &lastError
        ) {
            return primaryOutput
        }

        if allowAutoFallback {
            let fallbackCandidates = try await loadAutomaticFallbackCandidates(excludingAlias: originalSource.alias)
            for candidate in fallbackCandidates {
                if let fallbackOutput = try await runCandidateAttempt(
                    candidate: candidate,
                    originalSource: originalSource,
                    category: category,
                    filterKey: filterKey,
                    filterValue: filterValue,
                    extraFilters: extraFilters,
                    preferredGroup: preferredGroup,
                    actionOverride: actionOverride,
                    pageIndex: pageIndex,
                    fallbackTrace: &fallbackTrace,
                    lastError: &lastError
                ) {
                    return fallbackOutput
                }
            }
        }

        if !allowAutoFallback, let lastError {
            throw lastError
        }
        if let lastError {
            throw ReaderError.parserFailure("自动切换后仍失败：\(lastError.localizedDescription)")
        }
        throw ReaderError.parserFailure("自动切换后仍失败：没有可用书源")
    }

    private func runCandidateAttempt(
        candidate: StoredSource,
        originalSource: StoredSource,
        category: String,
        filterKey: String?,
        filterValue: String?,
        extraFilters: [String: String],
        preferredGroup: DiscoverFilterGroup?,
        actionOverride: NormalizedSourceAction?,
        pageIndex: Int,
        fallbackTrace: inout [String],
        lastError: inout Error?
    ) async throws -> FetchSourceBookWorldOutput? {
        try Task.checkCancellation()
        let entry: DiscoverFilterEntry
        if candidate.alias == originalSource.alias {
            let primaryFilters = extraFilters.isEmpty
                ? [String: String]()
                : extraFilters
            entry = DiscoverFilterEntry(
                id: "\(candidate.alias)|\(category)|\(filterKey ?? "cat")|\(filterValue ?? "")",
                label: category,
                actionKey: category,
                filterKey: filterKey,
                filterValue: filterValue,
                group: preferredGroup ?? .category,
                additionalFilters: primaryFilters
            )
        } else {
            guard let fallbackEntry = DiscoverFilterParser.pickDefaultEntry(
                in: candidate.normalized,
                preferredGroup: preferredGroup
            ) else {
                fallbackTrace.append("\(candidate.alias):无可用分类")
                return nil
            }
            entry = fallbackEntry
        }

        let candidateActionOverride = candidate.alias == originalSource.alias ? actionOverride : nil
        guard candidateActionOverride != nil || candidate.normalized.bookWorld[entry.actionKey] != nil else {
            fallbackTrace.append("\(candidate.alias):缺少 action[\(entry.actionKey)]")
            return nil
        }

        do {
            let timeout = requestTimeout(for: candidate, action: candidateActionOverride ?? candidate.normalized.bookWorld[entry.actionKey])
            let (items, report) = try await withBookWorldRequestTimeout(seconds: timeout) {
                try await workflow.discovery(
                    source: candidate.normalized,
                    category: entry.actionKey,
                    filterKey: entry.filterKey,
                    filterValue: entry.filterValue,
                    extraFilters: entry.additionalFilters,
                    actionOverride: candidateActionOverride,
                    pageIndex: pageIndex
                )
            }
            try Task.checkCancellation()
            if pageIndex == 1, !items.isEmpty {
                SourceTaxonomyStore.shared.recordRuntimeOutputs(
                    alias: candidate.alias,
                    entries: items.prefix(20).map {
                        (category: $0.category, desc: $0.desc, sourceType: $0.sourceType)
                    }
                )
            }

            let output = FetchSourceBookWorldOutput(
                items: items,
                report: report,
                activeSourceAlias: candidate.alias,
                fallbackTrace: fallbackTrace,
                sourceResolution: DiscoverSourceResolution(
                    originalSource: originalSource.alias,
                    activeSource: candidate.alias,
                    fallbackApplied: candidate.alias != originalSource.alias
                ),
                bookWorldParseDiagnostics: report.bookWorldParseDiagnostics
            )
            await requestCoordinator.record(output)
            return output
        } catch {
            try Task.checkCancellation()
            fallbackTrace.append("\(candidate.alias):\(error.localizedDescription)")
            lastError = error
            return nil
        }
    }

    /// 仅在主源失败且允许自动切换时，从轻摘要挑选同站最优候选并按需逐个解码，避免全库解码。
    private func loadAutomaticFallbackCandidates(excludingAlias: String) async throws -> [StoredSource] {
        let summaries = try await sourceRepository.fetchSummaries()
        try Task.checkCancellation()
        let eligible = summaries.filter {
            $0.isDiscoverEligible && $0.alias != excludingAlias && $0.discoverRequiresWebView != true
        }
        guard !eligible.isEmpty else { return [] }

        let ranked = eligible.sorted { Self.isPreferredFallbackSummary($0, over: $1) }
        var resolved: [StoredSource] = []
        var usedGroups = Set<String>()
        resolved.reserveCapacity(maxAutomaticFallbackCandidates)
        for summary in ranked {
            try Task.checkCancellation()
            let groupKey = SourceExecutionGrouping.groupKey(
                alias: summary.alias,
                sourceName: summary.name,
                sourceUrl: summary.sourceURL
            )
            guard !usedGroups.contains(groupKey) else { continue }
            guard let stored = try await sourceRepository.fetchSource(alias: summary.alias),
                  stored.normalized.isEnabled,
                  !stored.normalized.bookWorld.isEmpty,
                  !Self.requiresWebViewForBookWorld(stored) else {
                continue
            }
            usedGroups.insert(groupKey)
            resolved.append(stored)
            if resolved.count >= maxAutomaticFallbackCandidates {
                break
            }
        }
        return resolved
    }

    private static func isPreferredFallbackSummary(_ lhs: SourceSummary, over rhs: SourceSummary) -> Bool {
        if lhs.weight != rhs.weight {
            return lhs.weight > rhs.weight
        }
        if lhs.updatedAt != rhs.updatedAt {
            return lhs.updatedAt > rhs.updatedAt
        }
        return lhs.alias.localizedStandardCompare(rhs.alias) == .orderedAscending
    }

    /// 清除某书源的结构熔断计数（用户主动操作时调用）。
    func resetStructuralFuse(sourceAlias: String) async {
        await requestCoordinator.resetStructuralFailures(sourceAlias: sourceAlias)
    }

    private func blockedStructuralProbeOutput(
        source: StoredSource,
        category: String,
        preferredGroup: DiscoverFilterGroup?
    ) -> FetchSourceBookWorldOutput {
        let diagnostics = BookWorldParseDiagnostics(
            parseFailureKind: .unsupportedRule,
            nodes: 0,
            parsedNameCount: 0,
            parsedDetailURLCount: 0,
            fallbackDetailURLCount: 0,
            droppedNodeCount: 0,
            items: 0,
            ruleSource: "sourceStructuralFuse"
        )
        let report = SourceRunReport(
            sourceID: source.alias,
            sourceName: source.source.sourceName,
            actionID: "bookWorld",
            success: true,
            runtimeEngine: "local",
            requestURL: nil,
            executedRequestURL: nil,
            finalResponseURL: nil,
            attemptedRequestURLs: nil,
            resolvedSourceAlias: source.alias,
            message: "legado.bookWorld category=\(category), parseFailureKind=unsupportedRule, blockedBySourceStructuralFuse=true",
            elapsedMs: 0,
            bookWorldParseDiagnostics: diagnostics
        )
        return FetchSourceBookWorldOutput(
            items: [],
            report: report,
            activeSourceAlias: source.alias,
            fallbackTrace: [],
            sourceResolution: DiscoverSourceResolution(
                originalSource: source.alias,
                activeSource: source.alias,
                fallbackApplied: false
            ),
            bookWorldParseDiagnostics: diagnostics
        )
    }

    private func requestTimeout(for source: StoredSource, action: NormalizedSourceAction?) -> TimeInterval {
        let needsWebView = action.map(Self.actionRequiresWebView) ?? Self.requiresWebViewForBookWorld(source)
        let minimum = needsWebView ? minimumWebViewRequestTimeout : minimumHTTPRequestTimeout
        return max(requestTimeout, minimum)
    }

    private static func requiresWebViewForBookWorld(_ source: StoredSource) -> Bool {
        source.normalized.bookWorld.values.contains(where: actionRequiresWebView)
    }

    private static func actionRequiresWebView(_ action: NormalizedSourceAction) -> Bool {
        SourceSummary.Metadata.bookWorldActionRequiresWebView(action)
    }
}

private struct BookWorldRequestTimeoutError: LocalizedError, Sendable {
    let seconds: TimeInterval

    var errorDescription: String? {
        let formattedSeconds = seconds >= 1
            ? "\(Int(seconds))"
            : String(format: "%.1f", seconds)
        return "发现请求超时（\(formattedSeconds)s），已停止等待这个书源。"
    }
}

private func withBookWorldRequestTimeout<T: Sendable>(
    seconds: TimeInterval,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask {
            try await operation()
        }
        group.addTask {
            let nanoseconds = UInt64(max(0.1, seconds) * 1_000_000_000)
            try await Task.sleep(nanoseconds: nanoseconds)
            throw BookWorldRequestTimeoutError(seconds: seconds)
        }
        guard let result = try await group.next() else {
            throw BookWorldRequestTimeoutError(seconds: seconds)
        }
        group.cancelAll()
        return result
    }
}

actor BookWorldRequestCoordinator {
    private struct Waiter {
        let id: UUID
        let priority: BookWorldRequestPriority
        let continuation: CheckedContinuation<Void, any Error>
    }

    private var activeSources = Set<String>()
    private var sourceWaiters: [String: [Waiter]] = [:]
    private var structuralFailureCountsBySource: [String: Int] = [:]
    private let structuralFailureLimit = 2

    func queuedRequestCount(for sourceAlias: String) -> Int {
        sourceWaiters[sourceAlias]?.count ?? 0
    }

    func enterSource(_ sourceAlias: String, priority: BookWorldRequestPriority) async throws {
        try Task.checkCancellation()
        if activeSources.insert(sourceAlias).inserted { return }

        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let waiter = Waiter(id: id, priority: priority, continuation: continuation)
                if priority == .interactive,
                   let firstPrefetch = sourceWaiters[sourceAlias]?.firstIndex(where: { $0.priority == .prefetch }) {
                    sourceWaiters[sourceAlias, default: []].insert(waiter, at: firstPrefetch)
                } else {
                    sourceWaiters[sourceAlias, default: []].append(waiter)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id, sourceAlias: sourceAlias) }
        }
    }

    private func cancelWaiter(_ id: UUID, sourceAlias: String) {
        guard var waiters = sourceWaiters[sourceAlias],
              let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        sourceWaiters[sourceAlias] = waiters.isEmpty ? nil : waiters
        waiter.continuation.resume(throwing: CancellationError())
    }

    func leaveSource(_ sourceAlias: String) {
        guard var waiters = sourceWaiters[sourceAlias],
              !waiters.isEmpty else {
            activeSources.remove(sourceAlias)
            sourceWaiters[sourceAlias] = nil
            return
        }
        let next = waiters.removeFirst()
        sourceWaiters[sourceAlias] = waiters.isEmpty ? nil : waiters
        next.continuation.resume()
    }

    /// 用户主动重试 / 点分类 / 登录后刷新时调用：熔断只该挡自动探测，不该永久挡住用户的显式操作。
    /// 否则登录前失败两次后，即使登录成功也要重启 App 才能恢复。
    func resetStructuralFailures(sourceAlias: String) {
        structuralFailureCountsBySource[sourceAlias] = nil
    }

    func shouldBlockStructuralProbe(sourceAlias: String) -> Bool {
        (structuralFailureCountsBySource[sourceAlias] ?? 0) >= structuralFailureLimit
    }

    func record(_ output: FetchSourceBookWorldOutput) {
        guard output.sourceResolution.fallbackApplied == false else { return }
        if output.bookWorldParseDiagnostics?.isStructuralFailure == true {
            structuralFailureCountsBySource[output.activeSourceAlias, default: 0] += 1
            return
        }
        if !output.items.isEmpty {
            structuralFailureCountsBySource[output.activeSourceAlias] = 0
        }
    }
}
