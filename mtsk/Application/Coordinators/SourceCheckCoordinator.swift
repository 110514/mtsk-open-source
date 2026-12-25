//
//  SourceCheckCoordinator.swift
//  mtsk
//
//  Owns source-check batches: queue, bounded-concurrency dispatch,
//  pause/cancel, and SQLite checkpoints. Pages observe; they never own a
//  run. WebView-backed sources ride an isolated serial lane; thermal and
//  low-power states gate dispatch without dropping queued work.
//

import Combine
import Foundation

@MainActor
final class SourceCheckCoordinator: ObservableObject {
    @Published private(set) var activeJob: SourceCheckJobRecord?
    @Published private(set) var progress: SourceCheckProgress?
    @Published private(set) var results: [String: SourceCheckResult] = [:]
    @Published private(set) var isPaused = false
    @Published private(set) var isCancelling = false
    @Published private(set) var currentSourceName: String?
    @Published private(set) var resumableJob: SourceCheckJobRecord?
    @Published private(set) var resumablePendingCount = 0
    /// Single authority for bottom-of-screen check UI. Pages render exactly
    /// one container from this; parallel toast/progress/resume props below
    /// only feed its content, never compete with it.
    @Published private(set) var display: SourceCheckDisplayState = .idle

    var isJobActive: Bool {
        guard let activeJob else { return false }
        return activeJob.status == .running || activeJob.status == .paused
    }

    var bannerLine: String? {
        guard let job = activeJob, isJobActive else { return nil }
        let done = progress?.completedCount ?? 0
        let total = max(job.totalCount, done)
        let modeName = SourceCheckMode(rawValue: job.mode)?.title ?? ""
        if isCancelling {
            return "正在取消 \(done)/\(total)"
        }
        if isPaused {
            return "检测已暂停 \(done)/\(total)"
        }
        return "\(modeName)检测中 \(done)/\(total)"
    }

    private let checkService: SourceCheckService
    private let quickCheckService: SourceCheckService
    private let readingCheckService: SourceCheckService
    private let sourceRepository: any SourceRepositoryProtocol
    private let jobRepository: any SourceCheckJobRepositoryProtocol
    private let logger: AppLogger

    private var workerTask: Task<Void, Never>?
    // MainActor is reentrant across persistence awaits. Serialize mutations
    // from start/append/resume and the worker's terminal transition.
    private var mutatingJob = false
    private var mutationWaiters: [CheckedContinuation<Void, Never>] = []
    private var completionWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var queue: [String] = []
    private var disabledAliases = Set<String>()
    private var dismissedDisplayJobIDs = Set<String>()
    private var didBootstrap = false
    /// 进后台时由本类自动暂停（区别于用户手动暂停）：回前台只恢复自己暂停的。
    private var isPausedForBackground = false
    private var lifecycleObservers: [NSObjectProtocol] = []
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(
        checkService: SourceCheckService,
        quickCheckService: SourceCheckService,
        readingCheckService: SourceCheckService,
        sourceRepository: any SourceRepositoryProtocol,
        jobRepository: any SourceCheckJobRepositoryProtocol,
        logger: AppLogger
    ) {
        self.checkService = checkService
        self.quickCheckService = quickCheckService
        self.readingCheckService = readingCheckService
        self.sourceRepository = sourceRepository
        self.jobRepository = jobRepository
        self.logger = logger
        observeApplicationLifecycle()
    }

    deinit {
        lifecycleObservers.forEach(NotificationCenter.default.removeObserver)
    }

    /// 后台不继续派发新的检测：书源检测是大量网络请求加脚本执行，退到后台后仍在跑，
    /// 会耗尽后台 CPU 配额（系统以 CPU 超限直接杀进程）。已在跑的少量条目自然收尾。
    private func observeApplicationLifecycle() {
        let center = NotificationCenter.default
        if let backgroundName = AppLifecycleNotification.didEnterBackground {
            lifecycleObservers.append(center.addObserver(
                forName: backgroundName, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.pauseForBackground() }
            })
        }
        if let foregroundName = AppLifecycleNotification.willEnterForeground {
            lifecycleObservers.append(center.addObserver(
                forName: foregroundName, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.resumeFromBackground() }
            })
        }
    }

    func pauseForBackground() {
        // 用户已手动暂停时不接管，回前台也不替用户恢复。
        guard isJobActive, !isPaused, !isCancelling else { return }
        isPausedForBackground = true
        pause()
    }

    func resumeFromBackground() {
        guard isPausedForBackground else { return }
        isPausedForBackground = false
        resume()
    }

    /// Bounded concurrency per mode. Zero means "hold dispatch" (severe
    /// thermal state): the worker waits like it does for pause, it never
    /// drops queued work.
    static nonisolated func maxConcurrency(
        mode: SourceCheckMode,
        thermalState: ProcessInfo.ThermalState,
        lowPowerMode: Bool
    ) -> Int {
        switch thermalState {
        case .serious, .critical:
            return 0
        case .nominal, .fair:
            break
        @unknown default:
            break
        }
        let base: Int
        switch mode {
        case .quick:
            base = 3
        case .reading, .full:
            base = 2
        }
        return lowPowerMode ? min(base, 1) : base
    }

    private struct LaneRelease: Sendable {
        let alias: String
        let webLane: Bool
    }

    // MARK: - Display state

    // MARK: - Entry points

    /// Starts a batch, or appends to the active one. Never runs two batches:
    /// concurrent callers share the active job and each awaits its end.
    @discardableResult
    func startJob(
        targets: [StoredSource],
        keyword: String? = nil,
        mode: SourceCheckMode = .full,
        autoDisable: Bool = false
    ) async -> UUID {
        await acquireJobMutation()
        defer { releaseJobMutation() }
        await ensureBootstrapped()
        if let active = activeJob, isJobActive {
            await append(targets: targets, to: active)
            return UUID(uuidString: active.jobID) ?? UUID()
        }
        let uniqueTargets = targets.uniqueByAlias()
        let job = SourceCheckJobRecord(
            keyword: keyword ?? "",
            mode: mode.rawValue,
            totalCount: uniqueTargets.count,
            autoDisable: autoDisable
        )
        try? await jobRepository.saveJob(job)
        for source in uniqueTargets {
            try? await jobRepository.saveItem(SourceCheckItemRecord(
                jobID: job.jobID,
                sourceAlias: source.alias,
                sourceName: source.source.sourceName,
                sourceRevision: source.updatedAt.timeIntervalSince1970
            ))
        }
        activeJob = job
        results = [:]
        disabledAliases = []
        isPaused = false
        isCancelling = false
        currentSourceName = nil
        queue = uniqueTargets.map(\.alias)
        publishProgress()
        resumableJob = nil
        resumablePendingCount = 0
        display = .running(jobID: job.jobID)
        logger.log("source check job started id=\(job.jobID) mode=\(mode.rawValue) total=\(uniqueTargets.count)", category: "source")
        ensureWorker()
        return UUID(uuidString: job.jobID) ?? UUID()
    }

    /// Dismisses the current terminal card (completed/cancelled/resumable).
    /// Active runs are never affected; the next refresh may surface an older
    /// resumable job, which is history — not a second competing banner.
    func dismissDisplay() {
        if let id = display.jobID {
            dismissedDisplayJobIDs.insert(id)
        }
        if display.isResumable {
            resumableJob = nil
            resumablePendingCount = 0
        }
        switch display {
        case .completed, .cancelled:
            display = .idle
        case .idle, .running, .paused, .cancelling, .resumable:
            break
        }
        recomputeIdleDisplay()
    }

    func pause() {
        guard isJobActive, !isPaused else { return }
        isPaused = true
        logger.log("source check job paused id=\(activeJob?.jobID ?? "?")", category: "source")
        if let id = activeJob?.jobID {
            display = .paused(jobID: id)
        }
        publishProgress()
    }

    func resume() {
        guard isJobActive, isPaused else { return }
        isPausedForBackground = false
        isPaused = false
        logger.log("source check job resumed id=\(activeJob?.jobID ?? "?")", category: "source")
        if let id = activeJob?.jobID {
            display = .running(jobID: id)
        }
        publishProgress()
    }

    func cancel() {
        guard isJobActive else { return }
        isCancelling = true
        logger.log("source check cancel requested id=\(activeJob?.jobID ?? "?")", category: "source")
        if let id = activeJob?.jobID {
            display = .cancelling(jobID: id)
        }
        publishProgress()
        workerTask?.cancel()
    }

    /// Suspends until the given job reaches a terminal state. Survives pause.
    /// The status check and waiter registration run back-to-back with no
    /// suspension between them, so a job that finishes concurrently either
    /// returns immediately or gets resumed by the settler.
    func waitForCompletion(jobID: UUID) async {
        let key = jobID.uuidString
        guard let current = activeJob, current.jobID == key,
              current.status == .running || current.status == .paused else { return }
        await withCheckedContinuation { continuation in
            completionWaiters[key, default: []].append(continuation)
        }
    }

    func refreshResumable() async {
        await ensureBootstrapped()
        guard !isJobActive else {
            resumableJob = nil
            resumablePendingCount = 0
            return
        }
        guard let job = try? await jobRepository.latestUnfinishedJob() else {
            resumableJob = nil
            resumablePendingCount = 0
            recomputeIdleDisplay()
            return
        }
        let pending = (try? await jobRepository.items(jobID: job.jobID))?.filter { Self.needsWork($0.status) } ?? []
        if pending.isEmpty || dismissedDisplayJobIDs.contains(job.jobID) {
            resumableJob = nil
            resumablePendingCount = 0
        } else {
            resumableJob = job
            resumablePendingCount = pending.count
        }
        recomputeIdleDisplay()
    }

    /// Shows a resumable card only when nothing more important is on screen.
    /// A visible completion/cancellation, an active run, or an explicit
    /// dismiss always wins over history.
    private func recomputeIdleDisplay() {
        guard !isJobActive else { return }
        switch display {
        case .running, .paused, .cancelling, .completed, .cancelled:
            return
        case .idle, .resumable:
            break
        }
        if let job = resumableJob,
           !dismissedDisplayJobIDs.contains(job.jobID) {
            display = .resumable(jobID: job.jobID, remaining: resumablePendingCount)
        } else {
            display = .idle
        }
    }

    private struct DisplayCounts {
        var passed = 0
        var failed = 0
        var timeout = 0
        var skipped = 0
        var cancelled = 0
    }

    private func displayCounts() -> DisplayCounts {
        var counts = DisplayCounts()
        for result in results.values {
            switch result.outcome {
            case .success where result.failureGroup == nil:
                counts.passed += 1
            case .fail where result.failureGroup == "校验超时":
                counts.timeout += 1
            case .fail:
                counts.failed += 1
            case .skipped:
                counts.skipped += 1
            case .cancelled:
                counts.cancelled += 1
            case .blocked, .success:
                counts.failed += 1
            }
        }
        return counts
    }

    /// Requeues unfinished items of a job and continues it. Finished sources
    /// are never re-run; revisions are re-read at dispatch.
    /// Returns false when there was nothing to resume (unknown job or no
    /// unfinished items) so callers can dismiss stale resumable UI instead
    /// of leaving it on screen next to a "nothing to resume" toast.
    @discardableResult
    func resumeJob(id: UUID) async -> Bool {
        await acquireJobMutation()
        defer { releaseJobMutation() }
        await ensureBootstrapped()
        guard !isJobActive else { return false }
        guard var job = try? await jobRepository.fetchJob(id: id.uuidString) else { return false }
        let items = (try? await jobRepository.items(jobID: job.jobID)) ?? []
        let unfinished = items.filter { Self.needsWork($0.status) }
        guard !unfinished.isEmpty else { return false }
        for item in unfinished {
            var reset = item
            reset.status = .pending
            reset.startedAt = nil
            reset.finishedAt = nil
            reset.note = nil
            try? await jobRepository.saveItem(reset)
        }
        job.status = .running
        job.finishedAt = nil
        try? await jobRepository.saveJob(job)
        activeJob = job
        results = [:]
        disabledAliases = []
        for item in items where item.status.isTerminal && !Self.needsWork(item.status) {
            if let result = decodeResult(item) {
                results[item.sourceAlias] = result
            }
        }
        isPaused = false
        isCancelling = false
        currentSourceName = nil
        queue = unfinished.map(\.sourceAlias)
        publishProgress()
        resumableJob = nil
        resumablePendingCount = 0
        display = .running(jobID: job.jobID)
        ensureWorker()
        return true
    }

    /// Summary over the finished job for legacy toast call sites.
    func summary() -> SourceCheckBatchSummary {
        let values = Array(results.values)
        let classified = SourceCheckBatchSummary.classified(
            totalCount: activeJob?.totalCount ?? values.count,
            results: values,
            disabledCount: disabledAliases.count
        )
        return classified
    }

    private static func needsWork(_ status: SourceCheckItemStatus) -> Bool {
        // Cancelled items are re-runnable: explicit resume after an explicit
        // stop must pick them back up; finished verdicts never re-run.
        // Interrupted items (a previous process died mid-item) are re-runnable
        // too: "pending" work left behind is not a verdict.
        status == .cancelled || status == .interrupted || !status.isTerminal
    }

    // MARK: - Worker

    private func ensureWorker() {
        guard workerTask == nil, isJobActive else { return }
        workerTask = Task { [weak self] in
            await self?.runWorker()
        }
    }

    private func runWorker() async {
        let jobID = activeJob?.jobID
        repeat {
            await drain()
            // An append may land while drain awaits its terminal mutation.
        } while activeJob?.jobID == jobID && isJobActive && !queue.isEmpty && !Task.isCancelled
        workerTask = nil
        // A new job may have started after the old one became terminal.
        if isJobActive && !queue.isEmpty { ensureWorker() }
        if let jobID {
            await settleWaiters(jobID: jobID)
        }
    }

    private func settleWaiters(jobID: String) async {
        guard let record = try? await jobRepository.fetchJob(id: jobID),
              record.status == .done || record.status == .cancelled else { return }
        let waiters = completionWaiters.removeValue(forKey: jobID) ?? []
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func append(targets: [StoredSource], to job: SourceCheckJobRecord) async {
        var job = job
        var known = Set((try? await jobRepository.items(jobID: job.jobID))?.map(\.sourceAlias) ?? [])
        var added = 0
        for source in targets where known.insert(source.alias).inserted {
            try? await jobRepository.saveItem(SourceCheckItemRecord(
                jobID: job.jobID,
                sourceAlias: source.alias,
                sourceName: source.source.sourceName,
                sourceRevision: source.updatedAt.timeIntervalSince1970
            ))
            queue.append(source.alias)
            added += 1
        }
        if added > 0 {
            job.totalCount += added
            try? await jobRepository.updateJobTotalCount(id: job.jobID, totalCount: job.totalCount)
            activeJob = job
            publishProgress()
        }
        ensureWorker()
    }

    private func service(for mode: SourceCheckMode) -> SourceCheckService {
        switch mode {
        case .quick:
            return quickCheckService
        case .reading:
            return readingCheckService
        case .full:
            return checkService
        }
    }

    private func modeOfActiveJob() -> SourceCheckMode {
        guard let raw = activeJob?.mode else { return .full }
        return SourceCheckMode(rawValue: raw) ?? .full
    }

    private func drain() async {
        let mode = modeOfActiveJob()
        let service = service(for: mode)
        var inFlight = 0
        var webLaneBusy = false
        var inFlightAliases: [String] = []
        do {
            try await withThrowingTaskGroup(of: LaneRelease.self) { group in
                while !queue.isEmpty || inFlight > 0 {
                    if Task.isCancelled {
                        group.cancelAll()
                        break
                    }
                    while (isPaused || currentCap(mode: mode) == 0) && !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                    if Task.isCancelled {
                        group.cancelAll()
                        break
                    }
                    // Scan past a head-blocked web item so the normal lane
                    // never starves behind one slow WebView source.
                    while inFlight < currentCap(mode: mode) {
                        var pick: (index: Int, webLane: Bool)?
                        for (index, alias) in queue.enumerated() {
                            let webLane = await isWebLane(alias: alias)
                            if webLane, webLaneBusy { continue }
                            pick = (index, webLane)
                            break
                        }
                        guard let found = pick else { break }
                        let alias = queue.remove(at: found.index)
                        let webLane = found.webLane
                        if webLane { webLaneBusy = true }
                        inFlight += 1
                        inFlightAliases.append(alias)
                        group.addTask { [alias, webLane] in
                            await self.runOne(alias: alias, service: service)
                            return LaneRelease(alias: alias, webLane: webLane)
                        }
                    }
                    if inFlight > 0 {
                        if let release = try await group.next() {
                            inFlight -= 1
                            if release.webLane { webLaneBusy = false }
                            inFlightAliases.removeAll { $0 == release.alias }
                            if inFlightAliases.isEmpty { currentSourceName = nil }
                            publishProgress()
                        }
                    } else if !queue.isEmpty {
                        // Unreachable in practice (a busy web lane implies
                        // inFlight > 0); defensive nap against hot spin.
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                }
            }
        } catch is CancellationError {
            // Worker cancelled: in-flight items settle through the group;
            // finishIfDrained below marks the remainder.
        } catch {
            logger.log("source check dispatch error: \(error.localizedDescription)", category: "source")
        }
        await finishIfDrained(cancelled: Task.isCancelled)
    }

    private func currentCap(mode: SourceCheckMode) -> Int {
        Self.maxConcurrency(
            mode: mode,
            thermalState: ProcessInfo.processInfo.thermalState,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
    }

    private func isWebLane(alias: String) async -> Bool {
        guard let source = try? await sourceRepository.fetchSource(alias: alias) else { return false }
        return SourceCheckService.requiresIsolatedLane(in: source.normalized)
    }

    private func runOne(alias: String, service: SourceCheckService) async {
        guard let job = activeJob else { return }
        guard var item = try? await currentItem(jobID: job.jobID, alias: alias) else { return }
        currentSourceName = item.sourceName
        // Revision gate: the source changed (or vanished) after enqueue.
        // Never check stale config, never write stale verdicts.
        guard let fresh = try? await sourceRepository.fetchSource(alias: alias) else {
            await storeSkipped(item: &item, note: "书源已删除，跳过")
            return
        }
        let revision = fresh.updatedAt.timeIntervalSince1970
        guard revision == item.sourceRevision else {
            await storeSkipped(item: &item, note: "书源已变更，跳过本次检测")
            return
        }
        item.status = .running
        item.startedAt = Date()
        try? await jobRepository.saveItem(item)
        logger.log("source check started alias=\(fresh.alias)", category: "source")
        var result = await service.checkAndUpdate(source: fresh, autoDisable: job.autoDisable)
        result.checkMode = modeOfActiveJob()
        item.status = status(for: result.outcome)
        item.outcomeRaw = result.outcome.rawValue
        item.failureGroup = result.failureGroup
        item.stagesJSON = stagesJSON(result.stages)
        item.finishedAt = Date()
        result.checkedAt = item.finishedAt
        try? await jobRepository.saveItem(item)
        results[alias] = result
        // Immediate disable: a confirmed-broken source leaves the enabled
        // pool the moment its verdict lands — cancelling or killing the app
        // afterwards cannot lose it.
        if result.didAutoDisable == true {
            disabledAliases.insert(alias)
            logger.log("source check auto-disabled alias=\(alias) group=\(result.failureGroup ?? "?")", category: "source")
        }
        logger.log(
            "source health alias=\(fresh.alias) outcome=\(result.outcome.rawValue) failureGroup=\(result.failureGroup ?? "none") stages=\(result.stages.map(\.stage).joined(separator: ","))",
            category: "source"
        )
    }

    private func finishIfDrained(cancelled: Bool) async {
        await acquireJobMutation()
        defer { releaseJobMutation() }
        guard let finished = activeJob else { return }
        guard cancelled || queue.isEmpty else { return }
        if cancelled {
            var job = finished
            job.status = .cancelled
            job.finishedAt = Date()
            try? await jobRepository.saveJob(job)
            let items = (try? await jobRepository.items(jobID: job.jobID)) ?? []
            for item in items where !item.status.isTerminal {
                var cancelledItem = item
                cancelledItem.status = .cancelled
                cancelledItem.finishedAt = Date()
                try? await jobRepository.saveItem(cancelledItem)
            }
            activeJob = job
            isCancelling = false
            publishProgress()
            let done = items.filter(\.status.isTerminal).count
            display = .cancelled(jobID: job.jobID, done: done, total: job.totalCount)
            logger.log(
                "source check job cancelled id=\(job.jobID) completed=\(done)/\(job.totalCount) elapsed=\(String(format: "%.1f", Date().timeIntervalSince(job.createdAt)))s",
                category: "source"
            )
            await refreshResumable()
            return
        }
        let items = (try? await jobRepository.items(jobID: finished.jobID)) ?? []
        guard items.allSatisfy(\.status.isTerminal) else {
            // Paused with work left: job stays alive, worker exits quietly.
            return
        }
        var job = finished
        job.status = .done
        job.finishedAt = Date()
        try? await jobRepository.saveJob(job)
        activeJob = job
        isCancelling = false
        publishProgress()
        let counts = displayCounts()
        display = .completed(
            jobID: job.jobID,
            passed: counts.passed,
            failed: counts.failed,
            timeout: counts.timeout,
            skipped: counts.skipped,
            cancelled: counts.cancelled,
            disabled: disabledAliases.count
        )
        logger.log(
            "source check job finished id=\(job.jobID) total=\(job.totalCount) passed=\(counts.passed) elapsed=\(String(format: "%.1f", Date().timeIntervalSince(job.createdAt)))s",
            category: "source"
        )
        await refreshResumable()
    }

    // MARK: - Helpers

    private func acquireJobMutation() async {
        if !mutatingJob {
            mutatingJob = true
            return
        }
        await withCheckedContinuation { mutationWaiters.append($0) }
    }

    private func releaseJobMutation() {
        if mutationWaiters.isEmpty {
            mutatingJob = false
        } else {
            mutationWaiters.removeFirst().resume()
        }
    }

    private func ensureBootstrapped() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        try? await jobRepository.markStaleRunningAsInterrupted()
        await refreshResumable()
    }

    private func currentItem(jobID: String, alias: String) async throws -> SourceCheckItemRecord? {
        try await jobRepository.items(jobID: jobID).first { $0.sourceAlias == alias }
    }

    private func storeSkipped(item: inout SourceCheckItemRecord, note: String) async {
        item.status = .skipped
        item.note = note
        item.finishedAt = Date()
        try? await jobRepository.saveItem(item)
        results[item.sourceAlias] = SourceCheckResult(
            sourceAlias: item.sourceAlias,
            sourceName: item.sourceName,
            keyword: activeJob?.keyword ?? "",
            outcome: .skipped,
            failureGroup: nil,
            stages: [SourceCheckStageReport(stage: "queue", outcome: .skipped, message: note)]
        )
    }

    private func status(for outcome: SourceCheckOutcome) -> SourceCheckItemStatus {
        switch outcome {
        case .success:
            return .passed
        case .blocked, .fail:
            return .failed
        case .cancelled:
            return .cancelled
        case .skipped:
            return .skipped
        }
    }

    private func decodeResult(_ item: SourceCheckItemRecord) -> SourceCheckResult? {
        guard let outcome = item.outcome else { return nil }
        let stages: [SourceCheckStageReport]
        if let json = item.stagesJSON?.data(using: .utf8),
           let decoded = try? decoder.decode([SourceCheckStageReport].self, from: json) {
            stages = decoded
        } else {
            stages = []
        }
        var result = SourceCheckResult(
            sourceAlias: item.sourceAlias,
            sourceName: item.sourceName,
            keyword: activeJob?.keyword ?? "",
            outcome: outcome,
            failureGroup: item.failureGroup,
            stages: stages
        )
        result.checkMode = modeOfActiveJob()
        result.checkedAt = item.finishedAt
        return result
    }

    private func stagesJSON(_ stages: [SourceCheckStageReport]) -> String? {
        guard !stages.isEmpty,
              let data = try? encoder.encode(stages) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func publishProgress() {
        guard let job = activeJob else {
            progress = nil
            return
        }
        let items = results
        let completed = items.count
        let passed = items.values.filter { $0.outcome == .success && $0.failureGroup == nil }.count
        let failed = items.values.filter { !($0.outcome == .success && $0.failureGroup == nil) }.count
        progress = SourceCheckProgress(
            totalCount: max(job.totalCount, completed),
            completedCount: completed,
            passedCount: passed,
            failedCount: failed,
            disabledCount: disabledAliases.count,
            currentSourceName: currentSourceName,
            status: job.status
        )
    }
}

private extension Array where Element == StoredSource {
    /// Deduplicates batch targets by alias, keeping first-seen order, so one
    /// source is never dispatched twice in the same job.
    func uniqueByAlias() -> [StoredSource] {
        var seen = Set<String>()
        return filter { seen.insert($0.alias).inserted }
    }
}
