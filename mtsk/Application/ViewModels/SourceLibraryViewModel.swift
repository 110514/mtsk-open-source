//
//  SourceLibraryViewModel.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Combine
import Foundation

struct SourceCheckBatchSummary: Equatable, Sendable {
    let totalCount: Int
    let passedCount: Int
    let failedCount: Int
    let disabledCount: Int
    /// Determinate failures only (excludes timeout/skipped/cancelled).
    let timeoutCount: Int
    let skippedCount: Int
    let cancelledCount: Int

    private static let customGroupsDefaultsKey = "site_manager_custom_group_names"

    init(
        totalCount: Int,
        passedCount: Int,
        failedCount: Int,
        disabledCount: Int,
        timeoutCount: Int = 0,
        skippedCount: Int = 0,
        cancelledCount: Int = 0
    ) {
        self.totalCount = totalCount
        self.passedCount = passedCount
        self.failedCount = failedCount
        self.disabledCount = disabledCount
        self.timeoutCount = timeoutCount
        self.skippedCount = skippedCount
        self.cancelledCount = cancelledCount
    }

    var message: String {
        guard totalCount > 0 else {
            return "没有需要检测的书源"
        }

        let base: String
        if totalCount == 1 {
            base = failedCount == 0 ? "检测通过" : "检测失败"
        } else {
            var segments = ["检测完成 \(totalCount) 个书源", "通过 \(passedCount)", "失败 \(failedCount)"]
            if timeoutCount > 0 {
                segments.append("超时 \(timeoutCount)")
            }
            if skippedCount > 0 {
                segments.append("跳过 \(skippedCount)")
            }
            if cancelledCount > 0 {
                segments.append("取消 \(cancelledCount)")
            }
            base = segments.joined(separator: "，")
        }

        guard disabledCount > 0 else {
            return base
        }
        return "\(base)，已自动禁用 \(disabledCount) 个无效书源"
    }

    /// Builds a classified summary from finished results. Unfinished and
    /// unknown-outcome rows are never counted as failed.
    static func classified(
        totalCount: Int,
        results: [SourceCheckResult],
        disabledCount: Int
    ) -> SourceCheckBatchSummary {
        var passed = 0
        var failed = 0
        var timeout = 0
        var skipped = 0
        var cancelled = 0
        for result in results {
            switch result.outcome {
            case .success where result.failureGroup == nil:
                passed += 1
            case .fail where result.failureGroup == "校验超时":
                timeout += 1
            case .fail:
                failed += 1
            case .skipped:
                skipped += 1
            case .cancelled:
                cancelled += 1
            case .blocked, .success:
                failed += 1
            }
        }
        return SourceCheckBatchSummary(
            totalCount: totalCount,
            passedCount: passed,
            failedCount: failed,
            disabledCount: disabledCount,
            timeoutCount: timeout,
            skippedCount: skipped,
            cancelledCount: cancelled
        )
    }
}

struct SourceCheckProgress: Equatable, Sendable {
    let totalCount: Int
    let completedCount: Int
    let passedCount: Int
    let failedCount: Int
    let disabledCount: Int
    let currentSourceName: String?
    let status: SourceCheckJobStatus

    var isFinished: Bool { status == .done || status == .cancelled }

    var fraction: Double {
        guard totalCount > 0 else { return 0 }
        return min(1, max(0, Double(completedCount) / Double(totalCount)))
    }

    var message: String {
        guard totalCount > 0 else {
            return "没有需要检测的书源"
        }
        if status == .cancelled {
            return String(localized: "检测已取消，已处理 \(completedCount) 个书源，通过 \(passedCount)，失败 \(failedCount)，禁用 \(disabledCount)")
        }
        if status == .done {
            return "检测完成 \(completedCount) 个书源，通过 \(passedCount)，失败 \(failedCount)，禁用 \(disabledCount)"
        }
        let sourceName = currentSourceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix: String
        if let sourceName, !sourceName.isEmpty {
            suffix = "：\(sourceName)"
        } else {
            suffix = ""
        }
        return "后台检测 \(min(completedCount + 1, totalCount))/\(totalCount)\(suffix)"
    }
}

@MainActor
final class SourceLibraryViewModel: ObservableObject {
    @Published private(set) var sources: [SourceSummary] = [] {
        didSet { sourcesRevision &+= 1 }
    }
    private(set) var sourcesRevision = 0
    private var enableWrites: [String: Task<Void, Error>] = [:]
    private var pendingEnabled: [String: (id: UUID, enabled: Bool)] = [:]
    /// 手动排序落库在途时的顺序快照：期间的 loadSources 先套用它，
    /// 不让旧库顺序把刚拖好的列表冲回去（与 pendingEnabled 同理）。
    private var pendingManualOrders: [String: Int]?
    private var manualOrderWrite: Task<Void, Error>?
    @Published private(set) var importReport: SourceImportReport?
    @Published private(set) var importPreview: SourceImportPreview?
    /// 从别的 App 打开的书源文件、`mtsk://import` 链接解析出预览后置为 true：站点管理页据此弹出确认，
    /// 弹出后清掉。预览在站点管理页出现之前或之后完成都能接住（见 `SiteManagerReplicaView`）。
    @Published var isExternalImportPreviewPending = false
    @Published private(set) var notice: AppNotice?
    @Published private(set) var errorMessage: String?
    @Published private(set) var isImporting = false
    @Published private(set) var replayReport: SourceWorkflowReplayReport?
    @Published private(set) var replayErrorMessage: String?
    @Published private(set) var isReplaying = false
    @Published private(set) var ruleTraceEvents: [SourceRuleDebugTraceEvent] = []
    @Published private(set) var ruleTraceReport: SourceWorkflowReplayReport?
    @Published private(set) var pausedRuleTraceEvent: SourceRuleDebugTraceEvent?
    @Published private(set) var isTracingRules = false
    @Published private(set) var sourceCheckResults: [String: SourceCheckResult] = [:]
    @Published private(set) var isCheckingSources = false
    @Published private(set) var isCheckPaused = false
    @Published private(set) var sourceCheckProgress: SourceCheckProgress?
    @Published private(set) var resumableCheckLine: String?
    /// Single authority for check bottom UI. Views render one container from
    /// this; progress/results props below only feed its content.
    @Published private(set) var checkDisplay: SourceCheckDisplayState = .idle
    @Published var checkMode: SourceCheckMode = .quick
    /// 日常搜索里连续失败达到阈值的书源（见 `SourceSearchHealthStore`）。每次 `loadSources` 刷新。
    @Published private(set) var searchFailingAliases: Set<String> = []
    /// 搜索结果完全一样的书源分组（同一个站换了域名），见 `SourceMirrorStore`。
    @Published private(set) var mirrorAliasGroups: [[String]] = []
    /// 书源真实质量分快照（异步计算发布，避免在 SwiftUI `body` 中同步加锁读盘）。
    @Published private(set) var sourceQualityScores: [String: SourceIntelligenceScorer.EffectiveSourceScore] = [:]
    /// 任一智能派生快照（失败标红 / 镜像组 / 质量分）变化时递增，供视图投影缓存 O(1) 判定命中。
    @Published private(set) var intelligenceRevision = 0
    /// 用户在「管理分组」里主动新建的空分组名（持久化于本机，删除分组或全量重置时一并清除）。
    @Published private(set) var customEmptyGroups: [String] = []
    /// When on, sources with a determinate failure verdict are disabled
    /// after a batch. Timeouts, logins, cancels and skips never qualify.
    /// Off by default: one flaky network must not nuke good sources.
    @Published var autoDisableOnFail = false {
        didSet {
            UserDefaults.standard.set(autoDisableOnFail, forKey: Self.autoDisableDefaultsKey)
        }
    }
    private(set) var isLoaded = false

    private let importSourcesUseCase: ImportSourcesUseCase
    private let sourceRepository: SQLiteSourceRepository
    private let logger: AppLogger
    private let fetchSourceBookWorldUseCase: FetchSourceBookWorldUseCase
    private let replaySourceWorkflowUseCase: ReplaySourceWorkflowUseCase
    private let discoverEntryResolver: DiscoverEntryResolver
    private let sourceCheckService: SourceCheckService
    private let checkCoordinator: SourceCheckCoordinator
    private let healthStore: SourceSearchHealthStore
    private let mirrorStore: SourceMirrorStore
    private let onInvalidateXBSResponseCache: (([SourceSummary]) -> Void)?
    private var cancellables = Set<AnyCancellable>()
    private var pendingImportPayloads: [PendingImportPayload] = []
    private var activeRuleTraceRecorder: SourceRuleDebugTraceRecorder?

    private var previewTask: Task<PreparedImportPreview, Error>?
    private var taxonomyRefreshTask: Task<Void, Never>?

    private struct PendingImportPayload: Sendable {
        let rawData: Data
        let fileExtension: String?
    }

    /// 待确认的导入预览：单文件只有一份 payload；多文件合并预览时按文件顺序与合并条目里的 `payloadIndex` 一一对应。
    private struct PreparedImportPreview: Sendable {
        let payloads: [PendingImportPayload]
        let preview: SourceImportPreview
    }

    private static let customGroupsDefaultsKey = "site_manager_custom_group_names"

    init(
        importSourcesUseCase: ImportSourcesUseCase,
        sourceRepository: SQLiteSourceRepository,
        logger: AppLogger,
        fetchSourceBookWorldUseCase: FetchSourceBookWorldUseCase,
        replaySourceWorkflowUseCase: ReplaySourceWorkflowUseCase,
        discoverEntryResolver: DiscoverEntryResolver,
        sourceCheckService: SourceCheckService,
        checkCoordinator: SourceCheckCoordinator,
        healthStore: SourceSearchHealthStore = .shared,
        mirrorStore: SourceMirrorStore = .shared,
        onInvalidateXBSResponseCache: (([SourceSummary]) -> Void)? = nil
    ) {
        self.importSourcesUseCase = importSourcesUseCase
        self.sourceRepository = sourceRepository
        self.logger = logger
        self.fetchSourceBookWorldUseCase = fetchSourceBookWorldUseCase
        self.replaySourceWorkflowUseCase = replaySourceWorkflowUseCase
        self.discoverEntryResolver = discoverEntryResolver
        self.sourceCheckService = sourceCheckService
        self.checkCoordinator = checkCoordinator
        self.healthStore = healthStore
        self.mirrorStore = mirrorStore
        self.onInvalidateXBSResponseCache = onInvalidateXBSResponseCache
        self.autoDisableOnFail = UserDefaults.standard.bool(forKey: Self.autoDisableDefaultsKey)
        self.customEmptyGroups = UserDefaults.standard.stringArray(forKey: Self.customGroupsDefaultsKey) ?? []
        checkCoordinator.$results
            .receive(on: DispatchQueue.main)
            .sink { [weak self] results in
                self?.sourceCheckResults.merge(results) { _, new in new }
            }
            .store(in: &cancellables)
        checkCoordinator.$progress
            .receive(on: DispatchQueue.main)
            .assign(to: &$sourceCheckProgress)
        checkCoordinator.$activeJob
            .receive(on: DispatchQueue.main)
            .map { $0?.status == .running || $0?.status == .paused }
            .assign(to: &$isCheckingSources)
        checkCoordinator.$isPaused
            .receive(on: DispatchQueue.main)
            .assign(to: &$isCheckPaused)
        checkCoordinator.$display
            .receive(on: DispatchQueue.main)
            .assign(to: &$checkDisplay)
        Publishers.CombineLatest(checkCoordinator.$resumableJob, checkCoordinator.$resumablePendingCount)
            .receive(on: DispatchQueue.main)
            .map { job, pending -> String? in
                guard let job, pending > 0 else { return nil }
                let date = Self.resumableDateFormatter.string(from: job.createdAt)
                return "上次检测未完成（剩余 \(pending) 个，\(date)开始），可继续"
            }
            .assign(to: &$resumableCheckLine)
    }

    private static let resumableDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()

    private static let autoDisableDefaultsKey = "sourcecheck.autoDisableOnFail"

    func loadSources() async {
        do {
            var loadedSources = try await sourceRepository.fetchSummaries().map { source in
                guard let pending = pendingEnabled[source.alias] else { return source }
                return Self.source(source, enabled: pending.enabled)
            }
            if let pendingManualOrders {
                loadedSources = loadedSources.map { source in
                    guard let order = pendingManualOrders[source.alias] else { return source }
                    var updated = source
                    updated.customOrder = order
                    return updated
                }.sorted { lhs, rhs in
                    let left = pendingManualOrders[lhs.alias] ?? Int.max
                    let right = pendingManualOrders[rhs.alias] ?? Int.max
                    if left != right { return left < right }
                    return lhs.customOrder < rhs.customOrder
                }
            }
            if sources != loadedSources {
                sources = loadedSources
            }
            if !isLoaded {
                isLoaded = true
            }
            if errorMessage?.hasPrefix("书源读取失败：") == true {
                errorMessage = nil
                notice = nil
            }
            await refreshIntelligenceSnapshot(for: loadedSources)
            await checkCoordinator.refreshResumable()
            if !loadedSources.isEmpty {
                refreshTaxonomyInBackground()
            }
        } catch {
            if !sources.isEmpty {
                sources = []
            }
            isLoaded = true
            let message = "书源读取失败：\(error.localizedDescription)"
            presentFailure(message)
        }
    }

    var sourceGroups: [String] {
        var names = Set(sources.flatMap { Self.sourceGroupNames($0.group) })
        names.formUnion(customEmptyGroups)
        return SourceGroupTags.sortedForDisplay(Array(names))
    }

    /// 各分组下的书源数量（含成员数为 0 的用户自建分组）。
    var sourceGroupCounts: [String: Int] {
        var counts: [String: Int] = Dictionary(uniqueKeysWithValues: customEmptyGroups.map { ($0, 0) })
        for source in sources {
            for tag in Set(Self.sourceGroupNames(source.group)) {
                counts[tag, default: 0] += 1
            }
        }
        return counts
    }

    /// 是否还有未带任何分组标签的书源；筛「未分组」清空后据此收回筛选。
    var hasUngroupedSources: Bool {
        sources.contains { SourceGroupTags.parse($0.group).isEmpty }
    }

    /// Resolve immediately before an action so a summary can never be saved as a rule.
    func loadSource(_ summary: SourceSummary) async -> StoredSource? {
        do {
            guard let source = try await sourceRepository.fetchSource(alias: summary.alias) else {
                throw ReaderError.storageFailure("书源已删除：\(summary.name)")
            }
            return source
        } catch {
            presentFailure("书源读取失败：\(error.localizedDescription)")
            return nil
        }
    }

    func loadSourcesForAction(_ summaries: [SourceSummary]) async throws -> [StoredSource] {
        var result: [StoredSource] = []
        for summary in summaries {
            try Task.checkCancellation()
            guard let source = try await sourceRepository.fetchSource(alias: summary.alias) else {
                throw ReaderError.storageFailure("书源已删除：\(summary.name)")
            }
            result.append(source)
        }
        return result
    }

    @discardableResult
    func checkSource(_ source: SourceSummary, autoDisableInvalid: Bool = false) async -> SourceCheckBatchSummary {
        await checkSources([source], autoDisableInvalid: autoDisableInvalid)
    }

    @discardableResult
    func checkSources(_ summaries: [SourceSummary], autoDisableInvalid: Bool = false) async -> SourceCheckBatchSummary {
        do {
            return await checkSources(try await loadSourcesForAction(summaries), autoDisableInvalid: autoDisableInvalid)
        } catch {
            presentFailure("书源读取失败：\(error.localizedDescription)")
            return SourceCheckBatchSummary(totalCount: 0, passedCount: 0, failedCount: 0, disabledCount: 0)
        }
    }

    func deleteSource(_ source: StoredSource) async { await deleteSource(SourceSummary(source)) }
    func deleteSources(_ sources: [StoredSource]) async { await deleteSources(sources.map(SourceSummary.init)) }
    func setSourcesEnabled(_ sources: [StoredSource], enabled: Bool) async {
        await setSourcesEnabled(sources.map(SourceSummary.init), enabled: enabled)
    }

    @discardableResult
    func checkSource(_ source: StoredSource, autoDisableInvalid: Bool = false) async -> SourceCheckBatchSummary {
        await checkSources([source], autoDisableInvalid: autoDisableInvalid)
    }

    @discardableResult
    func checkSources(_ targets: [StoredSource], autoDisableInvalid: Bool = false) async -> SourceCheckBatchSummary {
        guard !targets.isEmpty else {
            return SourceCheckBatchSummary(totalCount: 0, passedCount: 0, failedCount: 0, disabledCount: 0)
        }
        // The coordinator owns the run: concurrent callers share the active
        // job, leaving the page never cancels it, returning re-subscribes.
        // The job runs in the VM-selected mode (quick by default). Verdicts
        // that qualify disable their source immediately inside the run, so
        // cancelling or killing the app cannot lose them.
        let jobID = await checkCoordinator.startJob(
            targets: targets,
            mode: checkMode,
            autoDisable: autoDisableInvalid || autoDisableOnFail
        )
        syncCheckMirror()
        await checkCoordinator.waitForCompletion(jobID: jobID)
        syncCheckMirror()
        await loadSources()
        let scoped = targets.compactMap { sourceCheckResults[$0.alias] }
        let summary = SourceCheckBatchSummary.classified(
            totalCount: targets.count,
            results: scoped,
            disabledCount: checkCoordinator.summary().disabledCount
        )
        logger.log(
            "source health summary total=\(summary.totalCount) passed=\(summary.passedCount) failed=\(summary.failedCount) disabled=\(summary.disabledCount)",
            category: "source"
        )
        return summary
    }

    /// Dismisses the current terminal check card. Never affects a running job.
    func dismissCheckDisplay() {
        checkCoordinator.dismissDisplay()
    }

    func pauseCheck() {
        logger.log("source check pause tapped", category: "source")
        checkCoordinator.pause()
    }

    func resumeCheck() {
        logger.log("source check resume tapped", category: "source")
        checkCoordinator.resume()
    }

    func cancelCheck() {
        logger.log("source check cancel tapped", category: "source")
        checkCoordinator.cancel()
    }

    /// Continues the last unfinished job, if any. Finished sources are kept.
    func resumePendingCheck() async {
        await checkCoordinator.refreshResumable()
        guard let job = checkCoordinator.resumableJob,
              let id = UUID(uuidString: job.jobID) else {
            // Stale resumable card with nothing behind it: dismiss the card
            // first so the warning toast is the only bottom UI, never a pair
            // of contradictory banners ("resume 53 left" + "nothing to resume").
            checkCoordinator.dismissDisplay()
            syncCheckMirror()
            presentWarning("没有可继续的检测任务")
            return
        }
        logger.log("source check resume-last tapped id=\(job.jobID)", category: "source")
        let resumed = await checkCoordinator.resumeJob(id: id)
        guard resumed else {
            checkCoordinator.dismissDisplay()
            syncCheckMirror()
            presentWarning("没有可继续的检测任务")
            return
        }
        syncCheckMirror()
        await checkCoordinator.waitForCompletion(jobID: id)
        syncCheckMirror()
        await loadSources()
    }

    func resultsForFinishedCheck(jobID: String?) -> [String: SourceCheckResult] {
        guard let jobID, !checkCoordinator.isJobActive else { return [:] }
        switch checkCoordinator.display {
        case .completed, .cancelled:
            return checkCoordinator.display.jobID == jobID ? checkCoordinator.results : [:]
        default:
            return [:]
        }
    }

    private func syncCheckMirror() {
        for (alias, result) in checkCoordinator.results {
            sourceCheckResults[alias] = result
        }
        sourceCheckProgress = checkCoordinator.progress
        isCheckingSources = checkCoordinator.isJobActive
        isCheckPaused = checkCoordinator.isPaused
    }

    func deleteSource(_ source: SourceSummary) async {
        await deleteSources([source])
    }

    func deleteSources(_ targets: [SourceSummary]) async {
        guard !targets.isEmpty else { return }
        // 先从界面上拿掉：删除落库在后台一个事务里完成，列表不必等它。
        let removedAliases = Set(targets.map(\.alias))
        let removedIDs = Set(targets.map(\.id))
        sources.removeAll { removedIDs.contains($0.id) || removedAliases.contains($0.alias) }
        for alias in removedAliases {
            sourceCheckResults[alias] = nil
            sourceQualityScores[alias] = nil
        }
        healthStore.reset(aliases: removedAliases)
        SourceExecutionSignalsStore.shared.reset(aliases: removedAliases)
        SourceManualOrderConfirmationStore.shared.remove(aliases: removedAliases)
        SourceTaxonomyStore.shared.reset(aliases: removedAliases)
        searchFailingAliases.subtract(removedAliases)
        mirrorStore.reset(aliases: removedAliases)
        mirrorAliasGroups = mirrorAliasGroups
            .map { $0.filter { !removedAliases.contains($0) } }
            .filter { $0.count >= 2 }
        intelligenceRevision &+= 1
        do {
            try await sourceRepository.deleteSources(targets.map(\.alias))
            onInvalidateXBSResponseCache?(targets)
            presentSuccess(targets.count == 1
                ? "已删除书源：\(targets[0].name)"
                : "已删除 \(targets.count) 个书源")
            logger.log(
                "delete sources ok: count=\(targets.count) aliases=\(targets.map(\.alias).joined(separator: ","))",
                category: .source
            )
            Task { await checkCoordinator.refreshResumable() }
        } catch {
            logger.log("delete sources failed: \(error.localizedDescription)", category: "source")
            presentFailure("删除书源失败：\(error.localizedDescription)")
            // 乐观更新失败：以数据库为准恢复列表。
            await loadSources()
        }
    }

    /// Explicit enable/disable flip (row menu, re-enabling auto-disabled
    /// sources). Goes through the dedicated column writer so a later group
    /// upsert can never silently revert it.
    func setSourcesEnabled(_ targets: [SourceSummary], enabled: Bool) async {
        guard !targets.isEmpty else { return }
        var writes: [(String, UUID, Task<Void, Error>)] = []
        let aliases = Set(targets.map(\.alias))
        for source in targets {
            let id = UUID()
            let previous = enableWrites[source.alias]
            let repository = sourceRepository
            let task = Task {
                _ = try? await previous?.value
                try await repository.setSourceEnabled(source.alias, enabled: enabled)
            }
            pendingEnabled[source.alias] = (id, enabled)
            enableWrites[source.alias] = task
            writes.append((source.alias, id, task))
        }
        // Preserve the source buffer until this single assignment, rather than
        // copying its large values once for every enabled row.
        sources = sources.map { aliases.contains($0.alias) ? Self.source($0, enabled: enabled) : $0 }
        var failed = false
        for (alias, id, task) in writes {
            do { try await task.value }
            catch {
                if pendingEnabled[alias]?.id == id { failed = true }
            }
            if pendingEnabled[alias]?.id == id {
                pendingEnabled[alias] = nil
                enableWrites[alias] = nil
            }
        }
        if failed {
            logger.log("set sources enabled failed: enabled=\(enabled) count=\(targets.count)", category: "source")
            await loadSources()
            presentFailure("更新书源启用状态失败，已恢复数据库中的状态。")
        } else {
            if enabled {
                // 用户手动重新启用 = 想再给它一次机会，旧的失败记录不该继续挂着。
                // 成功时这里不重新读库，所以标记也要当场摘掉。
                healthStore.reset(aliases: Array(aliases))
                SourceExecutionSignalsStore.shared.reset(aliases: Array(aliases))
                searchFailingAliases.subtract(aliases)
                await refreshIntelligenceSnapshot(for: sources)
            }
            logger.log("set sources enabled ok: enabled=\(enabled) count=\(targets.count)", category: "source")
        }
    }

    /// 手动排序落库：入参是拖动后全量显示序（分区展平）展平的 alias 序列。
    /// 先乐观重排本地列表（与表格拖动后的视觉顺序一致，不整表刷新），
    /// 再串行写库；写失败以数据库为准恢复并提示。入参与当前书源集合
    /// 不完全一致（拖动期间书源被删/新增）时 fail-closed，整单不保存。
    @discardableResult
    func applyManualOrder(flattenedAliases: [String]) -> Bool {
        let currentAliases = sources.map(\.alias)
        guard flattenedAliases.count == currentAliases.count,
              Set(flattenedAliases) == Set(currentAliases) else {
            presentFailure("书源列表已变化，排序未保存，请重试")
            Task { await loadSources() }
            return false
        }
        let orders = SourceManualOrderPolicy.renumberedOrders(flattenedAliases: flattenedAliases)
        let orderByAlias = Dictionary(uniqueKeysWithValues: orders.map { ($0.alias, $0.order) })
        let byAlias = Dictionary(sources.map { ($0.alias, $0) }, uniquingKeysWith: { first, _ in first })
        sources = flattenedAliases.compactMap { alias in
            guard var source = byAlias[alias] else { return nil }
            source.customOrder = orderByAlias[alias] ?? source.customOrder
            return source
        }
        pendingManualOrders = orderByAlias
        let previous = manualOrderWrite
        let repository = sourceRepository
        let write = Task {
            _ = try? await previous?.value
            try await repository.updateCustomOrders(orders)
        }
        manualOrderWrite = write
        Task { [weak self] in
            do {
                try await write.value
                guard let self else { return }
                if self.pendingManualOrders == orderByAlias {
                    self.pendingManualOrders = nil
                }
                SourceManualOrderConfirmationStore.shared.markConfirmed(aliases: flattenedAliases)
                self.logger.log("manual order saved count=\(orders.count)", category: "source")
            } catch {
                guard let self else { return }
                if self.pendingManualOrders == orderByAlias {
                    self.pendingManualOrders = nil
                }
                self.logger.log("manual order save failed: \(error.localizedDescription)", category: "source")
                await self.loadSources()
                self.presentFailure("排序保存失败，已恢复数据库中的顺序。")
            }
        }
        return true
    }

    /// 书源分组编辑（站点管理批量与详情页单源共用）。
    /// 复用检测提交的元数据写入路径（`commitSourceCheck`，disable 固定为 false）：
    /// source_group 列与 rawJSON 同步更新，带乐观并发守卫，源被并发改动时宁可不动。
    @discardableResult
    func setSourceGroups(_ targets: [SourceSummary], groups: [String]) async -> (updatedCount: Int, totalCount: Int) {
        guard !targets.isEmpty else { return (0, 0) }
        let joined = SourceGroupTags.serialize(groups)
        let updates = Dictionary(targets.map { ($0.alias, joined) }, uniquingKeysWith: { first, _ in first })
        do {
            let result = try await commitGroupUpdates(updates, targets: targets)
            if result.updated == result.total {
                presentSuccess("已更新 \(result.updated) 个书源的分组")
            } else if result.updated == 0 {
                presentFailure("书源刚被其他操作修改，分组未保存，请重试")
            } else {
                presentFailure("分组已更新 \(result.updated) 个书源，其余 \(result.total - result.updated) 个刚被修改，未保存")
            }
            return (result.updated, result.total)
        } catch {
            logger.log("set source groups failed: \(error.localizedDescription)", category: "source")
            presentFailure("分组保存失败：\(error.localizedDescription)")
            await loadSources()
            return (0, targets.count)
        }
    }

    /// 新建自定义分组（仅记录分组名，不改任何书源）；返回校验错误或 nil 表示成功。
    @discardableResult
    func createCustomGroup(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let error = SourceGroupTags.validationError(trimmed) { return error }
        if !sourceGroups.contains(trimmed) {
            customEmptyGroups.append(trimmed)
            persistCustomEmptyGroups()
        }
        return nil
    }

    /// 重命名分组：同步更新所有包含该标签的书源及本机空分组表。
    @discardableResult
    func renameSourceGroup(from oldName: String, to newName: String) async -> String? {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let error = SourceGroupTags.validationError(trimmed) { return error }
        guard oldName != trimmed else { return nil }
        var updates: [String: String] = [:]
        var targets: [SourceSummary] = []
        for source in sources {
            if let replaced = SourceGroupTags.replacing(tag: oldName, with: trimmed, in: source.group) {
                updates[source.alias] = replaced
                targets.append(source)
            }
        }
        if let idx = customEmptyGroups.firstIndex(of: oldName) {
            customEmptyGroups[idx] = trimmed
            persistCustomEmptyGroups()
        }
        if !targets.isEmpty {
            do {
                _ = try await commitGroupUpdates(updates, targets: targets)
            } catch {
                logger.log("rename source group failed: \(error.localizedDescription)", category: "source")
                presentFailure("重命名分组失败：\(error.localizedDescription)")
                await loadSources()
                return error.localizedDescription
            }
        }
        presentSuccess("已将分组重命名为「\(trimmed)」")
        return nil
    }

    /// 删除分组：仅摘除成员书源上的该分组标签与本机空分组记录，绝不删除任何书源。
    @discardableResult
    func deleteSourceGroup(_ name: String) async -> Int {
        customEmptyGroups.removeAll { $0 == name }
        persistCustomEmptyGroups()
        var updates: [String: String] = [:]
        var targets: [SourceSummary] = []
        for source in sources {
            if let removed = SourceGroupTags.removing(tag: name, from: source.group) {
                updates[source.alias] = removed
                targets.append(source)
            }
        }
        guard !targets.isEmpty else {
            presentSuccess("已删除分组「\(name)」")
            return 0
        }
        do {
            let result = try await commitGroupUpdates(updates, targets: targets)
            presentSuccess("已删除分组「\(name)」（保留全部书源）")
            return result.updated
        } catch {
            logger.log("delete source group failed: \(error.localizedDescription)", category: "source")
            presentFailure("删除分组失败：\(error.localizedDescription)")
            await loadSources()
            return 0
        }
    }

    /// 脏分组整理预览项（仅在用户确认后写入数据库）。
    struct DirtyGroupCleanupItem: Equatable {
        let source: SourceSummary
        let originalGroup: String
        let cleanedGroup: String
    }

    func dirtyGroupCleanupPlan() -> [DirtyGroupCleanupItem] {
        var plan: [DirtyGroupCleanupItem] = []
        for source in sources {
            let raw = source.group?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !raw.isEmpty else { continue }
            let cleaned = SourceGroupTags.serialize(SourceGroupTags.cleanedTags(from: raw))
            if cleaned != raw {
                plan.append(DirtyGroupCleanupItem(source: source, originalGroup: raw, cleanedGroup: cleaned))
            }
        }
        return plan
    }

    @discardableResult
    func applyDirtyGroupCleanup(_ plan: [DirtyGroupCleanupItem]) async -> Int {
        guard !plan.isEmpty else { return 0 }
        let updates = Dictionary(plan.map { ($0.source.alias, $0.cleanedGroup) }, uniquingKeysWith: { first, _ in first })
        do {
            let result = try await commitGroupUpdates(updates, targets: plan.map(\.source))
            presentSuccess("已清理 \(result.updated) 个书源的分组符号")
            return result.updated
        } catch {
            logger.log("dirty group cleanup failed: \(error.localizedDescription)", category: "source")
            presentFailure("清理分组符号失败：\(error.localizedDescription)")
            await loadSources()
            return 0
        }
    }

    private func commitGroupUpdates(
        _ groupByAlias: [String: String],
        targets: [SourceSummary]
    ) async throws -> (updated: Int, total: Int) {
        let fullSources = try await loadSourcesForAction(targets)
        var updatedCount = 0
        for source in fullSources {
            guard let group = groupByAlias[source.alias] else { continue }
            if try await sourceRepository.commitSourceCheck(source: source, group: group, disable: false) {
                updatedCount += 1
            }
        }
        await loadSources()
        return (updatedCount, fullSources.count)
    }

    private func persistCustomEmptyGroups() {
        let deduped = SourceGroupTags.sortedForDisplay(Array(Set(customEmptyGroups)))
        customEmptyGroups = deduped
        if deduped.isEmpty {
            UserDefaults.standard.removeObjectIfPresent(forKey: Self.customGroupsDefaultsKey)
        } else {
            UserDefaults.standard.set(deduped, forKey: Self.customGroupsDefaultsKey)
        }
    }

    /// 异步计算书源管理页所需的失败标红、镜像组与质量分快照，避免在 SwiftUI `body` 同步读锁。
    private func refreshIntelligenceSnapshot(for targetSources: [SourceSummary]) async {
        let entries = targetSources.map {
            SourceIntelligenceLiveScores.EntryInput(
                alias: $0.alias,
                rawWeight: $0.weight,
                staticMetadataScore: SourceIntelligenceScorer.staticPriorScore(
                    hasCoverRule: $0.metadata.hasCoverRule,
                    hasIntroRule: $0.metadata.hasIntroRule,
                    hasCategoryRule: $0.metadata.hasCategoryRule,
                    supportsDiscover: $0.metadata.supportsDiscover,
                    supportsParagraphReviews: $0.metadata.supportsParagraphReviews,
                    hasDiscoverData: $0.metadata.hasDiscoverData
                )
            )
        }
        let aliases = targetSources.map(\.alias)
        let aliasSet = Set(aliases)
        let healthStore = self.healthStore
        let mirrorStore = self.mirrorStore

        let snapshot = await Task.detached(priority: .userInitiated) { () -> (
            failing: Set<String>,
            mirrors: [[String]],
            scores: [String: SourceIntelligenceScorer.EffectiveSourceScore]
        ) in
            let failing = healthStore.flaggedAliases().intersection(aliasSet)
            let mirrors = mirrorStore.groups(among: aliases)
            let scores = SourceIntelligenceLiveScores.scores(
                for: entries,
                affinityEnabled: false,
                healthStore: healthStore,
                mirrorStore: mirrorStore
            )
            return (failing, mirrors, scores)
        }.value

        guard !Task.isCancelled else { return }
        var changed = false
        if searchFailingAliases != snapshot.failing {
            searchFailingAliases = snapshot.failing
            changed = true
        }
        if mirrorAliasGroups != snapshot.mirrors {
            mirrorAliasGroups = snapshot.mirrors
            changed = true
        }
        if sourceQualityScores != snapshot.scores {
            sourceQualityScores = snapshot.scores
            changed = true
        }
        if changed {
            intelligenceRevision &+= 1
        }
    }

    /// 后台低优先级增量扫描书源发现入口分类标签与旧库 `supportsContent` 能力标记
    /// （单任务防重入、每批 ≤ 25 源、整批单次落盘并回刷副标题）。
    func refreshTaxonomyInBackground(maxSources: Int = 25) {
        guard taxonomyRefreshTask == nil else { return }
        let eligible = sources.filter(\.isDiscoverEligible)
        let missingContentAliases = sources
            .filter { $0.metadata.supportsDiscover && $0.metadata.supportsContent == nil }
            .map(\.alias)
        guard !eligible.isEmpty || !missingContentAliases.isEmpty else { return }
        let limit = max(1, min(maxSources, 25))
        let repository = sourceRepository
        let resolver = discoverEntryResolver

        taxonomyRefreshTask = Task { [weak self] in
            let metadataUpdated = await Task.detached(priority: .utility) { () -> Bool in
                var metadataUpdated = false
                if !missingContentAliases.isEmpty, !Task.isCancelled {
                    let count = (try? await repository.backfillMissingSupportsContent(aliases: missingContentAliases)) ?? 0
                    metadataUpdated = count > 0
                }
                let existing = SourceTaxonomyStore.shared.allProfiles()
                let targets = eligible.filter { existing[$0.alias]?.staticChannels.isEmpty ?? true }.prefix(limit)
                guard !targets.isEmpty else { return metadataUpdated }
                var batch: [SourceTaxonomyStore.StaticTitleBatchEntry] = []
                batch.reserveCapacity(targets.count)
                for summary in targets {
                    if Task.isCancelled { return metadataUpdated }
                    guard let full = try? await repository.fetchSource(alias: summary.alias) else { continue }
                    let fingerprint = FetchChapterListUseCase.ruleFingerprint(full)
                    let resolved = await resolver.entries(for: full)
                    let titles = resolved.map(\.entry.label)
                    if !titles.isEmpty {
                        batch.append(
                            SourceTaxonomyStore.StaticTitleBatchEntry(
                                alias: summary.alias,
                                fingerprint: fingerprint,
                                titles: titles,
                                sourceType: summary.sourceType
                            )
                        )
                    }
                }
                if !Task.isCancelled, !batch.isEmpty {
                    SourceTaxonomyStore.shared.recordStaticTitlesBatch(batch)
                }
                return metadataUpdated
            }.value

            guard let self else { return }
            self.taxonomyRefreshTask = nil
            if metadataUpdated {
                await self.loadSources()
            }
        }
    }

    private static func source(_ source: SourceSummary, enabled: Bool) -> SourceSummary {
        var updated = source
        updated.isEnabled = enabled
        return updated
    }

    /// 启用中、且日常搜索连续失败达到阈值的书源。
    var enabledSearchFailingSources: [SourceSummary] {
        sources.filter { $0.isEnabled && searchFailingAliases.contains($0.alias) }
    }

    /// 结果相同的每组里多出来的启用源：每组留一个，其余的列在这里。
    /// 留哪个：权重高的优先，其次是没被标「搜索屡次失败」的，再按名字。组里只剩一个启用的就不算。
    var redundantMirrorSources: [SourceSummary] {
        let byAlias = Dictionary(sources.map { ($0.alias, $0) }, uniquingKeysWith: { first, _ in first })
        return mirrorAliasGroups.flatMap { group -> [SourceSummary] in
            let enabled = group.compactMap { byAlias[$0] }.filter(\.isEnabled)
            guard enabled.count >= 2 else { return [] }
            let ranked = enabled.sorted { lhs, rhs in
                if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
                let lhsFailing = searchFailingAliases.contains(lhs.alias)
                if lhsFailing != searchFailingAliases.contains(rhs.alias) { return !lhsFailing }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            return Array(ranked.dropFirst())
        }
    }

    /// 有多余启用源的组数。
    var redundantMirrorGroupCount: Int {
        let redundant = Set(redundantMirrorSources.map(\.alias))
        return mirrorAliasGroups.filter { $0.contains(where: redundant.contains) }.count
    }

    /// 站点管理「整理重复站点」：每组只留一个启用。只是禁用，用户可随时在「禁用」里重新启用。
    func disableRedundantMirrorSources() async {
        let targets = redundantMirrorSources
        guard !targets.isEmpty else { return }
        do {
            for source in targets {
                try await sourceRepository.setSourceEnabled(source.alias, enabled: false)
            }
            logger.log(
                "disable redundant mirror sources ok: count=\(targets.count) aliases=\(targets.map(\.alias).joined(separator: ","))",
                category: .source
            )
            await loadSources()
            presentSuccess("已禁用 \(targets.count) 个重复站点，每组保留了一个")
        } catch {
            logger.log("disable redundant mirror sources failed: \(error.localizedDescription)", category: "source")
            presentFailure("禁用书源失败：\(error.localizedDescription)")
            await loadSources()
        }
    }

    /// 站点管理「禁用搜索屡次失败的站点」。只动启用中的，记录保留——用户若再启用会清零。
    func disableSearchFailingSources() async {
        let targets = enabledSearchFailingSources
        guard !targets.isEmpty else { return }
        do {
            for source in targets {
                try await sourceRepository.setSourceEnabled(source.alias, enabled: false)
            }
            logger.log(
                "disable search-failing sources ok: count=\(targets.count) aliases=\(targets.map(\.alias).joined(separator: ","))",
                category: .source
            )
            await loadSources()
            presentSuccess("已禁用 \(targets.count) 个搜索屡次失败的书源")
        } catch {
            logger.log("disable search-failing sources failed: \(error.localizedDescription)", category: "source")
            presentFailure("禁用书源失败：\(error.localizedDescription)")
            await loadSources()
        }
    }

    /// 判断重新读出来的书源和当前的是否一样，一样就不发布、不重绘。
    /// `StoredSource.==` 只比 alias、时间戳、启用状态与 rawJSON 字节（见那里的说明），86 个源在 SE 上约 10 毫秒。
    nonisolated static func hasSameStoredRows(_ lhs: [StoredSource], _ rhs: [StoredSource]) -> Bool {
        lhs == rhs
    }

    private static func sourceGroupNames(_ raw: String?) -> [String] {
        SourceGroupTags.parse(raw)
    }

    @discardableResult
    func previewFileImport(at url: URL) async -> Bool? {
        await runImportPreview { try await self.previewPrepared(Self.loadPayload(from: url)) }
    }

    /// 一次预览多份外部文件：书源文件合并成一个预览、一次确认导入；全是替换规则文件时合并规则预览（两者混选时提示分开导入）。
    @discardableResult
    func previewFileImports(at urls: [URL]) async -> Bool? {
        if urls.count == 1, let url = urls.first { return await previewFileImport(at: url) }
        guard !urls.isEmpty else { return false }
        return await runImportPreview {
            var payloads: [PendingImportPayload] = []
            var sourcePreviews: [(preview: SourceImportPreview, fileName: String?)] = []
            var rulePreviews: [ReaderFilterRuleCodec.ImportPreview] = []
            for url in urls {
                let payload = try await Self.loadPayload(from: url)
                let preview = try await self.importSourcesUseCase.previewImport(rawData: payload.rawData, fileExtension: payload.fileExtension)
                payloads.append(payload)
                if let rules = preview.replacementRules { rulePreviews.append(rules) }
                else { sourcePreviews.append((preview, url.lastPathComponent)) }
            }
            guard sourcePreviews.isEmpty || rulePreviews.isEmpty else {
                throw ReaderError.invalidSource(String(localized: "书源文件与替换规则文件请分开选择导入。"))
            }
            let preview = sourcePreviews.isEmpty
                ? SourceImportPreview(items: [], skipped: [], replacementRules: .merged(rulePreviews))
                : SourceImportPreview.merged(sourcePreviews)
            return PreparedImportPreview(payloads: payloads, preview: preview)
        }
    }

    private nonisolated static func loadPayload(from url: URL) async throws -> PendingImportPayload {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        return PendingImportPayload(rawData: try await loadImportData(from: url), fileExtension: url.pathExtension)
    }

    private func previewPrepared(_ payload: PendingImportPayload) async throws -> PreparedImportPreview {
        let preview = try await importSourcesUseCase.previewImport(rawData: payload.rawData, fileExtension: payload.fileExtension)
        return PreparedImportPreview(payloads: [payload], preview: preview)
    }

    func importFile(at url: URL) async {
        guard !isImporting else { return }
        clearFeedback()
        isImporting = true
        defer { isImporting = false }

        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let data = try await Self.loadImportData(from: url)
            importReport = try await importSourcesUseCase.execute(rawData: data, fileExtension: url.pathExtension)
            presentImportReport(importReport)
            await loadSources()
        } catch {
            logger.log("file import failed: \(error.localizedDescription)", category: "source")
            presentFailure(presentableImportError(error))
        }
    }

    @discardableResult
    func importFromURL(_ urlString: String) async -> Bool? {
        await runImportPreview {
            guard let parsed = SourceImportLinkParser.parse(urlString) else {
                throw ReaderError.invalidSource("请输入有效的书源网址、导入链接或 JSON。")
            }
            let payload: PendingImportPayload
            switch parsed {
            case .inlineJSON(let json):
                payload = PendingImportPayload(rawData: Data(json.utf8), fileExtension: "json")
            case .remoteURL(let resolvedURLString):
                guard let url = URL(string: resolvedURLString) else {
                    throw ReaderError.invalidSource("URL 格式不正确，需要 http 或 https 开头。")
                }
                let (data, response) = try await Self.fetchRemoteSourceData(
                    from: url, fallbackUserAgent: HTTPUserAgent.mobileSafari
                )
                guard (200...299).contains(response.statusCode) else {
                    throw ReaderError.networkFailure(Self.httpStatusFailureMessage(statusCode: response.statusCode))
                }
                let ext = SourceImportLinkParser.resolvedFileExtension(url: response.url ?? url, response: response, data: data)
                payload = PendingImportPayload(rawData: data, fileExtension: ext)
            }
            return try await self.previewPrepared(payload)
        }
    }

    nonisolated static func makeRemoteImportRequest(
        for url: URL,
        userAgent: String = HTTPUserAgent.legado,
        accept: String = "application/json, text/plain, */*",
        referer: String? = nil
    ) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        if let referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        return request
    }

    nonisolated static func fetchRemoteSourceData(
        from url: URL,
        fallbackUserAgent: String = HTTPUserAgent.desktopSafari,
        transport: @Sendable (URLRequest) async throws -> (Data, URLResponse) = {
            try await URLSession.shared.data(for: $0)
        }
    ) async throws -> (Data, HTTPURLResponse) {
        let primaryRequest = makeRemoteImportRequest(for: url)
        let (primaryData, primaryResponse) = try await transport(primaryRequest)
        guard let primaryHTTP = primaryResponse as? HTTPURLResponse else {
            throw ReaderError.networkFailure("服务器未返回有效的 HTTP 响应。")
        }
        if (200...299).contains(primaryHTTP.statusCode) {
            return (primaryData, primaryHTTP)
        }

        // 部分书源托管站 / CDN / 防盗链会拦截桌面 UA 或要求带站点 Referer，降级重试一次移动 Safari 请求头。
        let retryableStatuses: Set<Int> = [403, 406, 412, 418, 429, 503]
        guard retryableStatuses.contains(primaryHTTP.statusCode) else {
            return (primaryData, primaryHTTP)
        }

        let originReferer: String? = {
            guard let scheme = url.scheme, let host = url.host else { return nil }
            if let port = url.port {
                return "\(scheme)://\(host):\(port)/"
            }
            return "\(scheme)://\(host)/"
        }()
        let fallbackRequest = makeRemoteImportRequest(
            for: url,
            userAgent: fallbackUserAgent,
            accept: "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            referer: originReferer
        )
        let (fallbackData, fallbackResponse) = try await transport(fallbackRequest)
        if let fallbackHTTP = fallbackResponse as? HTTPURLResponse {
            return (fallbackData, fallbackHTTP)
        }
        return (primaryData, primaryHTTP)
    }

    nonisolated static func httpStatusFailureMessage(statusCode: Int) -> String {
        switch statusCode {
        case 403:
            return "URL 请求被拒绝（HTTP 403），该链接可能需要浏览器验证或开启了防盗链。"
        case 404:
            return "书源链接不存在或已失效（HTTP 404），请确认二维码或网址是否有效。"
        default:
            return "URL 请求失败（HTTP \(statusCode)），请检查网络或链接。"
        }
    }

    @discardableResult
    func importFromScannedText(_ scannedText: String) async -> Bool? {
        await importFromURL(scannedText)
    }

    func confirmImportPreview(selectedAliases: Set<String>) async {
        guard !isImporting else { return }
        clearFeedback()
        guard !selectedAliases.isEmpty || importPreview?.replacementRules?.rules.isEmpty == false else {
            presentFailure("请至少选择一个书源。")
            return
        }
        guard !pendingImportPayloads.isEmpty else {
            presentFailure("导入预览已失效，请重新选择文件或 URL。")
            return
        }

        isImporting = true
        defer { isImporting = false }

        let isRulesImport = importPreview?.replacementRules != nil
        // 单文件预览的选中键就是文件内 alias；多文件合并预览的选中键带文件序号作用域。
        let selectionByPayload = isRulesImport ? [:] : SourceImportPreview.splitBatchSelection(selectedAliases)
        do {
            var combined = SourceImportReport(importedCount: 0, updatedCount: 0, failedCount: 0, reports: [])
            for (index, payload) in pendingImportPayloads.enumerated() {
                let selected = selectionByPayload[index] ?? []
                if !isRulesImport, selected.isEmpty { continue }
                let report = try await importSourcesUseCase.execute(
                    rawData: payload.rawData, fileExtension: payload.fileExtension,
                    selectedInputAliases: isRulesImport ? nil : selected
                )
                combined = combined.merging(report)
            }
            importReport = combined
            presentImportReport(combined)
            clearPendingImportPreview()
            await loadSources()
        } catch {
            logger.log("selected import failed: \(error.localizedDescription)", category: "source")
            presentFailure(presentableImportError(error))
        }
    }

    func cancelImportPreview() {
        if let previewTask {
            previewTask.cancel()
            self.previewTask = nil
            isImporting = false
        }
        clearPendingImportPreview()
    }

    func presentError(_ message: String) {
        presentFailure(message)
    }

    /// 新请求接管正在下载的预览。已显示的预览和正在写库的导入需要先完成。
    /// 返回 nil 表示请求已被取代，调用方无需更新界面。
    private func runImportPreview(
        load: @escaping @MainActor () async throws -> PreparedImportPreview
    ) async -> Bool? {
        guard importPreview == nil, !isImporting || previewTask != nil else {
            presentFailure("请先完成或取消当前导入。")
            return false
        }
        previewTask?.cancel()
        clearFeedback()
        isImporting = true
        let task = Task {
            let prepared = try await load()
            try Task.checkCancellation()
            return prepared
        }
        previewTask = task
        let result = await task.result
        guard previewTask == task else { return nil }
        previewTask = nil
        defer { isImporting = false }
        switch result {
        case .success(let prepared):
            guard !prepared.preview.items.isEmpty || prepared.preview.replacementRules != nil else {
                presentFailure("没有可导入的书源，请检查文件或链接内容。")
                return false
            }
            pendingImportPayloads = prepared.payloads
            importPreview = prepared.preview
            importReport = nil
            return true
        case .failure(let error):
            logger.log("import preview failed: \(DiagnosticDescription.error(error))", category: "source")
            presentFailure(presentableImportError(error))
            return false
        }
    }

    private func clearPendingImportPreview() {
        isExternalImportPreviewPending = false
        pendingImportPayloads = []
        importPreview = nil
    }

    private func presentableImportError(_ error: Error) -> String {
        if let readerError = error as? ReaderError {
            return readerError.errorDescription ?? "导入失败"
        }
        if let decodingError = error as? DecodingError {
            return "导入失败：\(decodingError.localizedDescription)"
        }
        let raw = error.localizedDescription
        if raw.contains("isn’t in the correct format") || raw.contains("isn't in the correct format") {
            return "导入失败：文件格式不正确，请确认是有效的 JSON/JS/XBS 书源。"
        }
        return "导入失败：\(raw)"
    }

    func makeSourceDetailViewModel(source: StoredSource) -> SourceDetailViewModel {
        SourceDetailViewModel(
            source: source,
            fetchSourceBookWorldUseCase: fetchSourceBookWorldUseCase,
            discoverEntryResolver: discoverEntryResolver
        )
    }

    func runReplayWorkflow(sourceAlias: String, keyword: String) async {
        if isReplaying {
            replayErrorMessage = "回放进行中，请稍候。"
            return
        }

        let trimmedAlias = sourceAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAlias.isEmpty else {
            replayErrorMessage = "缺少 sourceAlias，无法执行验收回放。"
            return
        }
        guard !trimmedKeyword.isEmpty else {
            replayErrorMessage = "请输入验收关键词。"
            return
        }

        isReplaying = true
        replayErrorMessage = nil
        replayReport = nil
        defer { isReplaying = false }

        do {
            let report = try await replaySourceWorkflowUseCase.execute(
                sourceAlias: trimmedAlias,
                keyword: trimmedKeyword
            )
            replayReport = report
            exportReplayLog(report)
        } catch {
            replayErrorMessage = error.localizedDescription
            logger.log("replay workflow failed: \(error.localizedDescription)", category: "source")
        }
    }

    func runRuleTrace(
        sourceAlias: String,
        keyword: String,
        breakpointText: String = "",
        pauseEveryRule: Bool = false
    ) async {
        if isTracingRules || isReplaying {
            replayErrorMessage = "调试任务进行中，请稍候。"
            return
        }

        let trimmedAlias = sourceAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAlias.isEmpty else {
            replayErrorMessage = "缺少 sourceAlias，无法执行规则调试。"
            return
        }
        guard !trimmedKeyword.isEmpty else {
            replayErrorMessage = "请输入调试关键词。"
            return
        }

        let recorder = SourceRuleDebugTraceRecorder(
            breakpointText: breakpointText,
            pauseEveryRule: pauseEveryRule,
            onUpdate: { [weak self] events, pausedEvent in
                Task { @MainActor in
                    self?.ruleTraceEvents = events
                    self?.pausedRuleTraceEvent = pausedEvent
                }
            }
        )
        activeRuleTraceRecorder = recorder
        isTracingRules = true
        replayErrorMessage = nil
        ruleTraceEvents = []
        ruleTraceReport = nil
        pausedRuleTraceEvent = nil
        defer {
            isTracingRules = false
            pausedRuleTraceEvent = nil
            activeRuleTraceRecorder = nil
        }

        do {
            // iOS 16.0–16.3 TaskLocal.withValue 崩溃（详见 SourcePipelineAdmission.withPermit 注释）。
            // 老系统跳过：规则回放不带调试记录器，回放本身照常执行。
            let runReplay: () async throws -> SourceWorkflowReplayReport = { [self] in
                try await self.replaySourceWorkflowUseCase.execute(
                    sourceAlias: trimmedAlias,
                    keyword: trimmedKeyword
                )
            }
            let report: SourceWorkflowReplayReport
            if #available(iOS 17.0, *) {
                report = try await SourceRuleDebugTrace.$recorder.withValue(recorder) {
                    try await runReplay()
                }
            } else {
                report = try await runReplay()
            }
            ruleTraceReport = report
            ruleTraceEvents = recorder.events()
        } catch {
            ruleTraceEvents = recorder.events()
            replayErrorMessage = error.localizedDescription
            logger.log("rule trace failed: \(error.localizedDescription)", category: "source")
        }
    }

    func resumeRuleTrace(outputOverrideText: String? = nil, variableOverrideText: String? = nil) {
        let output = Self.parseRuleTraceOutputOverride(outputOverrideText)
        let variables = Self.parseRuleTraceVariables(variableOverrideText)
        let override = SourceRuleDebugTraceOverride(output: output, variables: variables)
        activeRuleTraceRecorder?.resume(
            override: override.isEmpty ? nil : override,
            eventID: pausedRuleTraceEvent?.id
        )
        pausedRuleTraceEvent = nil
    }

    func stopRuleTrace() {
        activeRuleTraceRecorder?.stop()
        pausedRuleTraceEvent = nil
    }

    private struct ReplayLogEntry: Codable {
        let timestamp: String
        let category: String
        let message: String
    }

    private static func parseRuleTraceOutputOverride(_ text: String?) -> [String]? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func parseRuleTraceVariables(_ text: String?) -> [String: String] {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return [:]
        }
        var output: [String: String] = [:]
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let separator = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<separator]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(trimmed[trimmed.index(after: separator)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            output[key] = value
        }
        return output
    }

    private struct ReplayLogEnvelope: Codable {
        let exportedAt: String
        let report: SourceWorkflowReplayReport
        let logs: [ReplayLogEntry]
    }

    private func exportReplayLog(_ report: SourceWorkflowReplayReport) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let now = Date()

        let logs = logger.entries
            .prefix(200)
            .reversed()
            .map { entry in
                ReplayLogEntry(
                    timestamp: formatter.string(from: entry.timestamp),
                    category: entry.category.rawValue,
                    message: entry.message
                )
            }
        let envelope = ReplayLogEnvelope(
            exportedAt: formatter.string(from: now),
            report: report,
            logs: Array(logs)
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            let data = try encoder.encode(envelope)
            let appSupportURL = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let outputDirectory = appSupportURL.appendingPathComponent("replay_logs", isDirectory: true)
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

            let stamp = formatter.string(from: now)
                .replacingOccurrences(of: ":", with: "-")
            let archivedURL = outputDirectory.appendingPathComponent("replay_\(stamp).json")
            let latestURL = outputDirectory.appendingPathComponent("latest_replay.json")
            try data.write(to: archivedURL, options: .atomic)
            try data.write(to: latestURL, options: .atomic)

            logger.log("replay log exported: \(latestURL.path)", category: "source")
        } catch {
            logger.log("replay log export failed: \(error.localizedDescription)", category: "source")
        }
    }

    private func importSummary(from report: SourceImportReport?) -> String? {
        guard let report else {
            return nil
        }
        if report.importedCount > 0 || report.updatedCount > 0 {
            let base = "导入成功 \(report.importedCount) 个，更新 \(report.updatedCount) 个。"
            return report.failedCount > 0
                ? "\(base)另有 \(report.failedCount) 个失败。"
                : base
        }
        if let firstFailure = report.reports.first(where: { !$0.passed }) {
            return firstFailure.errors.first ?? firstFailure.warnings.first ?? "书源导入失败。"
        }
        return "书源导入失败。"
    }

    /// 提示条显示多久后自动消失。成功/警告较短，失败留得久一点方便看清原因。
    private static let successNoticeDuration: TimeInterval = 3
    private static let failureNoticeDuration: TimeInterval = 6
    private var noticeDismissTask: Task<Void, Never>?

    private func clearFeedback() {
        noticeDismissTask?.cancel()
        notice = nil
        errorMessage = nil
    }

    /// 同一条提示只清它自己：期间若又来了新提示，旧的定时器不会误清新的。
    private func scheduleNoticeDismissal(after duration: TimeInterval) {
        noticeDismissTask?.cancel()
        let shown = notice
        noticeDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled, let self, self.notice == shown else { return }
            self.notice = nil
        }
    }

    private func presentSuccess(_ message: String) {
        errorMessage = nil
        notice = .success(message)
        scheduleNoticeDismissal(after: Self.successNoticeDuration)
    }

    private func presentWarning(_ message: String) {
        errorMessage = nil
        notice = .warning(message)
        scheduleNoticeDismissal(after: Self.successNoticeDuration)
    }

    private func presentFailure(_ message: String) {
        errorMessage = message
        notice = .error(message)
        scheduleNoticeDismissal(after: Self.failureNoticeDuration)
    }

    private func presentImportReport(_ report: SourceImportReport?) {
        guard let report,
              let message = importSummary(from: report) else {
            presentFailure("书源导入失败。")
            return
        }

        if report.importedCount > 0 || report.updatedCount > 0 {
            if report.failedCount > 0 {
                presentWarning(message)
            } else {
                presentSuccess(message)
            }
        } else if report.failedCount == 0 {
            presentSuccess("书源配置未变化，无需重复导入。")
        } else {
            presentFailure(message)
        }
    }

    private nonisolated static func loadImportData(from url: URL) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            try readCoordinatedImportData(from: url)
        }.value
    }

    private nonisolated static func readCoordinatedImportData(from url: URL) throws -> Data {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var readError: Error?
        var loadedData: Data?

        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { coordinatedURL in
            do {
                let tempDirectory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("booksource-import", isDirectory: true)
                try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

                let targetURL = tempDirectory.appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension(coordinatedURL.pathExtension)
                defer { try? FileManager.default.removeItem(at: targetURL) }

                try FileManager.default.copyItem(at: coordinatedURL, to: targetURL)
                loadedData = try Data(contentsOf: targetURL, options: .mappedIfSafe)
            } catch {
                do {
                    loadedData = try Data(contentsOf: coordinatedURL, options: .mappedIfSafe)
                } catch {
                    readError = error
                }
            }
        }

        if let readError {
            throw readError
        }
        if let coordinationError {
            throw coordinationError
        }
        guard let loadedData else {
            throw ReaderError.storageFailure("导入文件读取失败。")
        }
        return loadedData
    }
}
