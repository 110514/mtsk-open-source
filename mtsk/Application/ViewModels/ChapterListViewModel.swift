//
//  ChapterListViewModel.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Combine
import Foundation
import OSLog

@MainActor
final class ChapterListViewModel: ObservableObject {
    @Published private(set) var catalogSnapshot = ChapterCatalogSnapshot(chapters: [])
    var chapters: [ChapterItem] { catalogSnapshot.chapters }
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var progress: ReadingProgressEntry?
    @Published private(set) var availableSources: [AlternativeSource] = []
    @Published private(set) var isLoadingSources = false
    @Published private(set) var sourceSearchProgress: CandidateSearchProgress?
    @Published private(set) var sourceSearchErrorMessage: String?
    @Published private(set) var retryingSourceID: String?
    private let candidateSearchRunner = AlternativeSourceSearchRunner()
    private var sourceSearchID: UUID?
    private var sessionDisabledSourceIDs: Set<String> = []

    @Published private(set) var detail: BookDetailModel
    @Published private(set) var bookID: String
    @Published private(set) var bookExtra: BookExtraEntry?
    private var bookExtraRevision = UUID()
    @Published var sourceSwitchConflict: SourceSwitchConflict?
    let sourceType: String

    private let fetchChapterListUseCase: FetchChapterListUseCase
    private let searchBooksUseCase: SearchBooksUseCase
    private let fetchBookDetailUseCase: FetchBookDetailUseCase
    private let fetchChapterContentUseCase: FetchChapterContentUseCase
    private let saveReadingProgressUseCase: SaveReadingProgressUseCase
    private let progressRepository: ProgressRepositoryProtocol
    private let bookExtraRepository: BookExtraRepositoryProtocol?
    private let switchBookSourceUseCase: SwitchBookSourceUseCase
    private let commitPreparedSourceSwitchUseCase: any CommitPreparedSourceSwitchUseCaseProtocol
    private(set) var isPersistedBookshelfEntry: Bool
    private(set) var isSwitchingSource: Bool = false
    private var sourceSwitchOperationID: UUID?
    private var didAttemptInitialLoad = false
    private var didAttemptProgressHydration = false
    private(set) var loadTask: Task<Void, Never>?
    private var activeLoadID: UUID?
    private var activeLoadWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    var activeLoadWaiterCount: Int { activeLoadWaiters.count }
    private var stateGeneration = UUID()
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "mtsk", category: "chapter-list")
    /// When set, warnings/errors go to AppLogger and land in diagnostic
    /// exports; otherwise they fall back to Console-only OSLog.
    private let appLogger: AppLogger?

    private func logWarning(_ message: String) {
        if let appLogger {
            appLogger.log(message, category: .chapterList, level: .warning)
        } else {
            Self.logger.warning("\(message, privacy: .public)")
        }
    }

    private func logError(_ message: String) {
        if let appLogger {
            appLogger.log(message, category: .chapterList, level: .error)
        } else {
            Self.logger.error("\(message, privacy: .public)")
        }
    }

    init(
        detail: BookDetailModel,
        bookID: String,
        sourceType: String = "text",
        initialChapters: [ChapterItem]? = nil,
        initialCatalogSnapshot: ChapterCatalogSnapshot? = nil,
        initialProgress: ReadingProgressEntry? = nil,
        initialBookExtra: BookExtraEntry? = nil,
        isPersistedBookshelfEntry: Bool = false,
        fetchChapterListUseCase: FetchChapterListUseCase,
        searchBooksUseCase: SearchBooksUseCase,
        fetchBookDetailUseCase: FetchBookDetailUseCase,
        fetchChapterContentUseCase: FetchChapterContentUseCase,
        saveReadingProgressUseCase: SaveReadingProgressUseCase,
        progressRepository: ProgressRepositoryProtocol,
        bookExtraRepository: BookExtraRepositoryProtocol? = nil,
        switchBookSourceUseCase: SwitchBookSourceUseCase? = nil,
        appLogger: AppLogger? = nil,
        commitPreparedSourceSwitchUseCase: any CommitPreparedSourceSwitchUseCaseProtocol
    ) {
        self.detail = detail
        self.bookID = bookID
        self.appLogger = appLogger
        self.sourceType = sourceType
        self.isPersistedBookshelfEntry = isPersistedBookshelfEntry
        self.bookExtra = initialBookExtra
        if let initialCatalogSnapshot, !initialCatalogSnapshot.chapters.isEmpty {
            self.catalogSnapshot = initialCatalogSnapshot
            self.didAttemptInitialLoad = true
        } else if let initialChapters, !initialChapters.isEmpty {
            self.catalogSnapshot = ChapterCatalogSnapshot(chapters: initialChapters)
            self.didAttemptInitialLoad = true
        }
        if let initialProgress {
            self.progress = initialProgress
            self.didAttemptProgressHydration = true
        }
        self.fetchChapterListUseCase = fetchChapterListUseCase
        self.searchBooksUseCase = searchBooksUseCase
        self.fetchBookDetailUseCase = fetchBookDetailUseCase
        self.fetchChapterContentUseCase = fetchChapterContentUseCase
        self.saveReadingProgressUseCase = saveReadingProgressUseCase
        self.progressRepository = progressRepository
        self.bookExtraRepository = bookExtraRepository
        self.switchBookSourceUseCase = switchBookSourceUseCase ?? SwitchBookSourceUseCase(
            fetchBookDetailUseCase: fetchBookDetailUseCase,
            fetchChapterListUseCase: fetchChapterListUseCase,
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            searchBooksUseCase: searchBooksUseCase,
            appLogger: fetchChapterListUseCase.logger
        )
        self.commitPreparedSourceSwitchUseCase = commitPreparedSourceSwitchUseCase
    }

    deinit {
        loadTask?.cancel()
    }

    func cancelInFlightLoad() {
        activeLoadID = nil
        loadTask?.cancel()
        loadTask = nil
        if chapters.isEmpty {
            didAttemptInitialLoad = false
        }
        isLoading = false
        resumeAllLoadWaiters()
    }

    private func resumeAllLoadWaiters() {
        let continuations = Array(activeLoadWaiters.values)
        activeLoadWaiters.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }

    /// 目录页每次出现都重读进度：这个 view model 在详情页里复用，
    /// 读完书回来时手里的还是进详情页那一刻的进度，目录会定位到旧章节。
    func refreshProgress() async {
        let expectedBookID = bookID
        let generation = stateGeneration
        didAttemptProgressHydration = true
        do {
            let loaded = try await progressRepository.fetch(bookID: expectedBookID)
            guard bookID == expectedBookID, stateGeneration == generation, !Task.isCancelled,
                  let loaded else { return }
            progress = loaded
            isPersistedBookshelfEntry = loaded.isInBookshelf
        } catch {
            logWarning("Failed to refresh reading progress for \(self.bookID): \(error.localizedDescription)")
        }
    }

    /// 本地书进度保存在 `LocalBookLibrary`，不经过在线进度仓库；由详情页直接同步过来。
    func applyReadingProgress(_ entry: ReadingProgressEntry?) {
        progress = entry
        if let entry {
            isPersistedBookshelfEntry = entry.isInBookshelf
        }
    }

    /// 本地书目录刷新（如 EPUB 导航补齐分卷）后就地更新当前快照，让已打开的目录页即时生效。
    func applyLocalCatalogUpdate(
        detail: BookDetailModel,
        chapters: [ChapterItem],
        progress: ReadingProgressEntry?
    ) {
        self.detail = detail
        self.catalogSnapshot = ChapterCatalogSnapshot(chapters: chapters)
        self.didAttemptInitialLoad = true
        self.progress = progress
        if let progress {
            isPersistedBookshelfEntry = progress.isInBookshelf
        }
    }

    func hydrateBookExtraIfNeeded() async {
        guard let bookExtraRepository else { return }
        let expectedBookID = bookID
        let generation = stateGeneration
        let revision = bookExtraRevision
        do {
            let loaded = try await bookExtraRepository.fetch(bookID: expectedBookID)
            guard bookID == expectedBookID, stateGeneration == generation,
                  bookExtraRevision == revision, !Task.isCancelled else { return }
            bookExtra = loaded
        } catch {
            logWarning("Failed to hydrate book extra for \(self.bookID): \(error.localizedDescription)")
        }
    }

    func updateBookExtra(_ extra: BookExtraEntry?) {
        bookExtraRevision = UUID()
        bookExtra = extra
    }

    func loadIfNeeded() async {
        guard !Task.isCancelled else { return }
        guard !didAttemptInitialLoad else {
            await refreshProgress()
            await hydrateBookExtraIfNeeded()
            if let existing = loadTask {
                await awaitLoadTask(existing)
            }
            return
        }
        await load()
    }

    @discardableResult
    func ensureLoaded(forceRefresh: Bool = false) async -> [ChapterItem] {
        if !forceRefresh, !chapters.isEmpty {
            return chapters
        }
        await load(forceRefresh: forceRefresh)
        return chapters
    }

    func load(forceRefresh: Bool = false) async {
        guard !Task.isCancelled else { return }
        if let existing = loadTask {
            await awaitLoadTask(existing)
            return
        }
        didAttemptInitialLoad = true
        let generation = stateGeneration
        let loadID = UUID()
        activeLoadID = loadID
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performLoad(forceRefresh: forceRefresh, generation: generation, loadID: loadID)
            if self.activeLoadID == loadID {
                self.activeLoadID = nil
                self.loadTask = nil
                self.resumeAllLoadWaiters()
            }
        }
        loadTask = task
        await awaitLoadTask(task)
    }

    private func awaitLoadTask(_ task: Task<Void, Never>) async {
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if loadTask != task {
                    continuation.resume()
                    return
                }
                if Task.isCancelled {
                    if activeLoadWaiters.isEmpty {
                        activeLoadID = nil
                        loadTask?.cancel()
                        loadTask = nil
                        if chapters.isEmpty {
                            didAttemptInitialLoad = false
                        }
                        isLoading = false
                    }
                    continuation.resume()
                    return
                }
                activeLoadWaiters[waiterID] = continuation
            }
        } onCancel: {
            Task<Void, Never> { @MainActor [weak self] in
                guard let self else { return }
                self.cancelLoadWaiter(waiterID, matching: task)
            }
        }
    }

    private func cancelLoadWaiter(_ waiterID: UUID, matching task: Task<Void, Never>) {
        guard let continuation = activeLoadWaiters.removeValue(forKey: waiterID) else { return }
        if activeLoadWaiters.isEmpty, loadTask == task {
            activeLoadID = nil
            loadTask?.cancel()
            loadTask = nil
            if chapters.isEmpty {
                didAttemptInitialLoad = false
            }
            isLoading = false
        }
        continuation.resume()
    }

    private func performLoad(forceRefresh: Bool, generation: UUID, loadID: UUID) async {
        guard stateGeneration == generation, activeLoadID == loadID else { return }
        if Task.isCancelled {
            if chapters.isEmpty {
                didAttemptInitialLoad = false
            }
            return
        }
        isLoading = true
        errorMessage = nil
        defer {
            if stateGeneration == generation, activeLoadID == loadID {
                isLoading = false
            }
        }
        let loadBookID = bookID
        let loadDetail = detail

        do {
            let loadedProgress = try await progressRepository.fetch(bookID: loadBookID)
            let extraRevision = bookExtraRevision
            let loadedExtra = try? await bookExtraRepository?.fetch(bookID: loadBookID)
            guard stateGeneration == generation, activeLoadID == loadID else { return }
            try Task.checkCancellation()
            let chapterListURL = preferredChapterListURL(for: loadDetail)
            guard !chapterListURL.isEmpty else {
                errorMessage = "目录 URL 为空，无法加载目录"
                return
            }
            var tocContext = legadoBookContext(
                from: loadDetail,
                url: chapterListURL,
                bookID: loadBookID
            )
            // 用户明确要刷新时必须真的重新请求，不能复用详情页里缓存的目录页。
            if forceRefresh { tocContext["tocHtml"] = nil }
            let output = try await fetchChapterListUseCase.execute(
                sourceID: loadDetail.sourceID,
                chapterListURL: chapterListURL,
                forceRefresh: forceRefresh,
                bookContext: tocContext
            )
            let catalog = try await ChapterCatalogSnapshot.prepare(chapters: output.0)
            guard stateGeneration == generation, activeLoadID == loadID else { return }
            try Task.checkCancellation()
            progress = loadedProgress
            if let loadedProgress {
                isPersistedBookshelfEntry = loadedProgress.isInBookshelf
            }
            if bookExtraRevision == extraRevision {
                bookExtra = loadedExtra
            }
            didAttemptProgressHydration = true
            catalogSnapshot = catalog
            if chapters.isEmpty {
                errorMessage = "目录为空，未生成详情页占位章节。"
            }
        } catch is CancellationError {
            if stateGeneration == generation, activeLoadID == loadID, chapters.isEmpty {
                didAttemptInitialLoad = false
            }
            return
        } catch {
            guard stateGeneration == generation, activeLoadID == loadID, !Task.isCancelled else { return }
            errorMessage = "加载目录失败：\(error.localizedDescription)"
            logError(
                "load failed: sourceID=\(loadDetail.sourceID), chapterListUrl=\(loadDetail.chapterListUrl ?? "nil"), url=\(loadDetail.url ?? "nil"), error=\(String(describing: error))"
            )
        }
    }

    func loadAvailableSources(forceRefresh: Bool = false) async {
        // 同 BookDetailViewModel：真缓存在 use case 层，VM 不再二级缓存。
        if isLoadingSources {
            guard forceRefresh else { return }
            candidateSearchRunner.cancel()
        }
        guard !Task.isCancelled else { return }
        let searchID = UUID()
        sourceSearchID = searchID
        isLoadingSources = true
        sourceSearchErrorMessage = nil
        sourceSearchProgress = nil
        if forceRefresh { availableSources = [] }
        defer {
            if sourceSearchID == searchID {
                isLoadingSources = false
                sourceSearchID = nil
            }
        }
        let perfStart = ProcessInfo.processInfo.systemUptime
        var perfFirstLogged = false
        defer {
            PerfTrace.mark("switch.done", "ms=\(PerfTrace.elapsedMs(since: perfStart)) candidates=\(availableSources.count) from=catalog")
        }

        do {
            let sources = try await candidateSearchRunner.run(
                useCase: switchBookSourceUseCase,
                title: detail.displayTitle,
                author: detail.author,
                currentSourceID: detail.sourceID,
                expectedSourceType: effectiveSourceType,
                forceRefresh: forceRefresh,
                onProgress: { [weak self] progress in
                    guard let self, self.sourceSearchID == searchID else { return }
                    let filteredCandidates = progress.candidates.filter { !self.sessionDisabledSourceIDs.contains($0.sourceID) }
                    let filteredUnmatched = progress.unmatchedSources.filter { !self.sessionDisabledSourceIDs.contains($0.sourceID) }
                    let filteredProgress = CandidateSearchProgress(
                        candidates: filteredCandidates,
                        completedSources: progress.completedSources,
                        failedSources: progress.failedSources,
                        snapshotDate: progress.snapshotDate,
                        unmatchedSources: filteredUnmatched
                    )
                    if !perfFirstLogged, !filteredCandidates.isEmpty {
                        perfFirstLogged = true
                        PerfTrace.mark("switch.first", "ms=\(PerfTrace.elapsedMs(since: perfStart)) completed=\(filteredProgress.completedSources) from=catalog")
                    }
                    self.sourceSearchProgress = filteredProgress
                    if !filteredCandidates.isEmpty || self.availableSources.isEmpty {
                        self.availableSources = filteredCandidates
                    }
                }
            )
            guard sourceSearchID == searchID else { return }
            availableSources = sources.filter { !sessionDisabledSourceIDs.contains($0.sourceID) }
        } catch is CancellationError {
            // 用户停止或被新的 forceRefresh 取代：保留已收到的候选。
        } catch {
            guard sourceSearchID == searchID else { return }
            if availableSources.isEmpty {
                sourceSearchErrorMessage = error.localizedDescription
            }
        }
    }

    func cancelAlternativeSourceSearch() {
        sourceSearchID = nil
        candidateSearchRunner.cancel()
        isLoadingSources = false
        retryingSourceID = nil
    }

    /// 仅重新搜索单个未命中书源（极简单飞策略）。
    @discardableResult
    func retryUnmatchedAlternativeSource(sourceID: String) async -> Bool {
        let key = "\(bookID)|\(detail.displayTitle)|\(detail.sourceID)|\(SourceSwitchPreferences.requireAuthorMatch)"
        return await candidateSearchRunner.retrySingleSource(
            sourceID: sourceID,
            useCase: switchBookSourceUseCase,
            title: detail.displayTitle,
            author: detail.author,
            currentSourceID: detail.sourceID,
            expectedSourceType: effectiveSourceType,
            expectedBookKey: key,
            currentBookKey: { [weak self] in
                guard let self else { return nil }
                return "\(self.bookID)|\(self.detail.displayTitle)|\(self.detail.sourceID)|\(SourceSwitchPreferences.requireAuthorMatch)"
            },
            disabledSourceIDs: { [weak self] in self?.sessionDisabledSourceIDs ?? [] },
            readCurrentState: { [weak self] in
                guard let self else { return ([], []) }
                return (self.availableSources, self.unmatchedAlternativeSources)
            },
            applyMergedState: { [weak self] candidates, unmatched in
                guard let self else { return }
                self.availableSources = candidates
                let prev = self.sourceSearchProgress
                self.sourceSearchProgress = CandidateSearchProgress(
                    candidates: candidates,
                    completedSources: prev?.completedSources ?? 0,
                    failedSources: prev?.failedSources ?? 0,
                    snapshotDate: prev?.snapshotDate,
                    unmatchedSources: unmatched
                )
            },
            onRetryingChanged: { [weak self] retrying in
                self?.retryingSourceID = retrying
            }
        )
    }

    /// 给候选书源打好/差评（Legado 式评分），并立即按新评分重排列表。
    func rateAlternativeSource(_ source: AlternativeSource, score: Int) {
        availableSources = availableSources.ratingApplied(to: source, score: score)
    }

    var unmatchedAlternativeSources: [UnmatchedSwitchSource] {
        sourceSearchProgress?.unmatchedSources ?? []
    }

    /// 禁用候选书源并从当前列表移除。
    func disableAlternativeSource(_ source: AlternativeSource) async throws {
        try await disableAlternativeSource(sourceID: source.sourceID)
    }

    /// 按书源 ID 禁用换源列表中的书源（包括未命中/需验证书源）。
    func disableAlternativeSource(sourceID: String) async throws {
        try await switchBookSourceUseCase.disableSource(id: sourceID)
        sessionDisabledSourceIDs.insert(sourceID)
        availableSources.removeAll { $0.sourceID == sourceID }
        if var progress = sourceSearchProgress {
            progress.unmatchedSources.removeAll { $0.sourceID == sourceID }
            sourceSearchProgress = progress
        }
    }

    @discardableResult
    func switchToSource(_ source: AlternativeSource) async -> Bool {
        guard !isSwitchingSource, sourceSwitchConflict == nil else { return false }
        isSwitchingSource = true
        let operationID = UUID()
        sourceSwitchOperationID = operationID
        let initialBookID = bookID
        let initialSourceID = detail.sourceID
        errorMessage = nil
        defer {
            if sourceSwitchOperationID == operationID {
                isSwitchingSource = false
                sourceSwitchOperationID = nil
            }
        }

        do {
            let currentChapter = chapters.first(where: { $0.url == progress?.chapterURL })
            let prepared = try await switchBookSourceUseCase.prepareSwitch(
                candidate: source,
                currentDetail: detail,
                currentChapter: currentChapter,
                currentChapterIndex: progress?.locator?.chapterIndex ?? currentChapter?.index,
                currentOffset: progress?.offset ?? 0.0,
                precheckContent: false,
                expectedSourceType: effectiveSourceType
            )

            let preparedCatalog = try await ChapterCatalogSnapshot.prepare(chapters: prepared.targetChapters)

            // Pre-commit validation
            guard !Task.isCancelled else { return false }
            guard sourceSwitchOperationID == operationID else { return false }
            guard bookID == initialBookID, detail.sourceID == initialSourceID else { return false }

            let request = SourceSwitchCommitRequest(
                previousBookID: bookID,
                previousProgress: progress,
                previousExtra: nil,
                prepared: prepared,
                mode: isPersistedBookshelfEntry ? .replaceBookshelfEntry : .transient
            )

            let commitResult: SourceSwitchCommitResult
            do {
                commitResult = try await commitPreparedSourceSwitchUseCase.execute(request: request)
            } catch SourceSwitchCommitError.targetAlreadyExists(let targetBookID) {
                guard sourceSwitchOperationID == operationID else { return false }
                let existingProgress = try? await progressRepository.fetch(bookID: targetBookID)
                let conflict = SourceSwitchConflict(
                    targetBookID: targetBookID,
                    targetSourceName: source.sourceName,
                    bookTitle: prepared.targetDetail.displayTitle,
                    existingChapterTitle: existingProgress?.chapterTitle,
                    existingProgressPercent: existingProgress?.locator?.progressPercent,
                    prepared: prepared,
                    mode: isPersistedBookshelfEntry ? .replaceBookshelfEntry : .transient
                )
                self.sourceSwitchConflict = conflict
                return false
            }

            // --- APPLY PHASE: Synchronous, 0 await, 0 cancellation checks ---
            applyCommitResult(prepared: prepared, commitResult: commitResult, sourceID: source.sourceID, catalog: preparedCatalog)
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard sourceSwitchOperationID == operationID else { return false }
            errorMessage = "换源失败：\(error.localizedDescription)"
            return false
        }
    }

    private func applyCommitResult(
        prepared: PreparedSourceSwitch,
        commitResult: SourceSwitchCommitResult,
        sourceID: String,
        catalog: ChapterCatalogSnapshot
    ) {
        let newGeneration = UUID()
        stateGeneration = newGeneration
        activeLoadID = nil
        loadTask?.cancel()
        loadTask = nil
        resumeAllLoadWaiters()

        // The cancelled load can no longer clear its own spinner: `performLoad` only resets
        // `isLoading` when its generation still matches, and the generation just changed. The
        // apply phase owns the state from here, so it clears the flag itself.
        isLoading = false

        detail = prepared.targetDetail
        bookID = prepared.targetBookID
        updateBookExtra(commitResult.targetExtra)
        catalogSnapshot = catalog
        didAttemptInitialLoad = true
        progress = commitResult.targetProgress
        isPersistedBookshelfEntry = commitResult.didReplaceBookshelfEntry
        if commitResult.didReplaceBookshelfEntry {
            BookshelfChangeEvent.post(.bulkReload)
        }
        didAttemptProgressHydration = true
        availableSources.removeAll { $0.sourceID == sourceID }
    }

    @discardableResult
    func openExistingTargetBook(_ conflict: SourceSwitchConflict) async -> Bool {
        // Same lock as switch/force: clearing the conflict re-enables source
        // selection, so a second tap must be rejected while this open runs.
        guard !isSwitchingSource else { return false }
        isSwitchingSource = true
        defer { isSwitchingSource = false }
        sourceSwitchConflict = nil
        let newGeneration = UUID()
        stateGeneration = newGeneration
        activeLoadID = nil
        loadTask?.cancel()
        loadTask = nil
        resumeAllLoadWaiters()
        isLoading = false

        // Read into locals first; shared state is only touched after the
        // await, guarded by the generation token, so a superseded open can
        // never publish another target's progress into this UI state.
        let targetProgress = try? await progressRepository.fetch(bookID: conflict.targetBookID)
        guard stateGeneration == newGeneration else { return false }
        let targetExtra: BookExtraEntry?
        if let bookExtraRepository {
            targetExtra = try? await bookExtraRepository.fetch(bookID: conflict.targetBookID)
        } else {
            targetExtra = nil
        }
        guard stateGeneration == newGeneration else { return false }
        guard let catalog = try? await ChapterCatalogSnapshot.prepare(chapters: conflict.prepared.targetChapters),
              stateGeneration == newGeneration else { return false }

        detail = conflict.prepared.targetDetail
        bookID = conflict.targetBookID
        updateBookExtra(targetExtra)
        catalogSnapshot = catalog
        didAttemptInitialLoad = true
        progress = targetProgress
        // An extra-only conflict target is still a bookshelf book; progress
        // alone cannot tell. Without an extra repository fall back to shelf,
        // since conflicts only arise for bookshelf-classified targets.
        if targetProgress?.isInBookshelf == true {
            isPersistedBookshelfEntry = true
        } else if bookExtraRepository != nil {
            isPersistedBookshelfEntry = targetExtra != nil
        } else {
            isPersistedBookshelfEntry = true
        }
        didAttemptProgressHydration = true
        availableSources.removeAll { $0.sourceID == conflict.prepared.targetSourceID }
        return true
    }

    func forceSwitchToSource(_ conflict: SourceSwitchConflict) async -> Bool {
        // Lock selection while the overwrite runs (see BookDetailViewModel).
        guard !isSwitchingSource else { return false }
        isSwitchingSource = true
        defer { isSwitchingSource = false }
        sourceSwitchConflict = nil
        let request = SourceSwitchCommitRequest(
            previousBookID: bookID,
            previousProgress: progress,
            previousExtra: nil,
            prepared: conflict.prepared,
            mode: conflict.mode,
            overwriteTarget: true
        )
        do {
            let preparedCatalog = try await ChapterCatalogSnapshot.prepare(chapters: conflict.prepared.targetChapters)
            let commitResult = try await commitPreparedSourceSwitchUseCase.execute(request: request)
            applyCommitResult(prepared: conflict.prepared, commitResult: commitResult, sourceID: conflict.prepared.targetSourceID, catalog: preparedCatalog)
            return true
        } catch {
            errorMessage = "覆盖换源失败：\(error.localizedDescription)"
            // Keep the conflict so the sheet stays presented with the error and
            // the user can retry or cancel.
            sourceSwitchConflict = conflict
            return false
        }
    }

    func dismissSourceSwitchConflict() {
        sourceSwitchConflict = nil
    }

    var effectiveSourceType: String {
        BookRuntimeKindStore.shared.resolvedSourceType(
            sourceID: detail.sourceID,
            bookID: bookID,
            urls: [detail.chapterListUrl, detail.url, ReadingDataHealth.detailURL(from: bookID)],
            fallbackSourceType: sourceType
        ) ?? sourceType
    }

    var effectiveDestinationKind: ReaderDestinationKind {
        ReaderDestinationKind(sourceType: effectiveSourceType)
    }

    var supportsAudioPlayer: Bool {
        effectiveDestinationKind == .audio
    }

    var supportsComicReader: Bool {
        effectiveDestinationKind == .comic
    }

    var supportsVideoReader: Bool {
        effectiveDestinationKind == .video
    }

    func makeComicLaunchContext(for chapter: ChapterItem) -> ComicLaunchContext {
        let fallbackBookURL = detail.url ?? ReadingDataHealth.detailURL(from: bookID)
        let descriptors = chapters
            .filter { !$0.isVolume }
            .map {
                ComicChapterDescriptor(chapter: $0, bookURL: fallbackBookURL, tocURL: detail.chapterListUrl)
            }
        let resolvedDescriptors: [ComicChapterDescriptor]
        if descriptors.isEmpty {
            resolvedDescriptors = [
                ComicChapterDescriptor(chapter: chapter, bookURL: fallbackBookURL, tocURL: detail.chapterListUrl)
            ]
        } else {
            resolvedDescriptors = descriptors
        }
        return ComicLaunchContext(
            bookID: bookID,
            title: detail.displayTitle,
            author: detail.author,
            coverURL: detail.cover,
            sourceID: detail.sourceID,
            bookURL: fallbackBookURL,
            tocURL: detail.chapterListUrl,
            chapters: resolvedDescriptors,
            requestedStart: ComicNavigationTarget(chapterIndex: chapter.index, pageIndex: 0)
        )
    }

    func makeVideoPlayerViewModel(
        for chapter: ChapterItem,
        sourceRepository: SQLiteSourceRepository,
        webFallback: VideoReaderRoute?
    ) -> VideoPlayerViewModel {
        let chapterListURL = resolveChapterListURL()
        let loader: () async throws -> [ChapterItem] = { [self] in
            guard !chapterListURL.isEmpty else { return [] }
            return try await self.fetchChapterListUseCase.execute(
                sourceID: chapter.sourceID,
                chapterListURL: chapterListURL,
                forceRefresh: false,
                refreshContext: nil,
                bookContext: self.legadoBookContext(from: self.detail, url: chapterListURL)
            ).0
        }
        let resolver = ResolveVideoStreamUseCase(
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            sourceRepository: sourceRepository
        )
        return VideoPlayerViewModel(
            bookID: bookID,
            bookTitle: detail.displayTitle,
            bookAuthor: detail.author,
            bookCoverURL: detail.cover,
            bookDetailURL: detail.url ?? ReadingDataHealth.detailURL(from: bookID),
            sourceName: detail.sourceName,
            chapter: chapter,
            chapters: chapters,
            chapterListLoader: loader,
            webFallback: webFallback,
            saveReadingProgressUseCase: saveReadingProgressUseCase,
            isPersistedBookshelfEntry: isPersistedBookshelfEntry,
            resolveStream: { targetChapter, next, context, refresh in
                try await resolver.execute(
                    chapter: targetChapter,
                    nextChapterURL: next,
                    bookContext: context,
                    forceRefresh: refresh
                )
            }
        )
    }

    /// 与书架页/详情页同一规则解析出的自定义封面：播放器没有本地路径时只能按远程地址取图，
    /// 书上换过封面就会和书架页不一致。
    var customCoverLocalPath: String? {
        guard let name = bookExtra?.customCover,
              let url = BookCustomCoverFiles.url(for: name),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url.path
    }

    func makeReaderViewModel(for chapter: ChapterItem) -> ReaderViewModel {
        let chapterListURL = resolveChapterListURL()
        let chapterListLoader: ReaderChapterListLoader = { [fetchChapterListUseCase] forceRefresh, refreshContext in
            guard !chapterListURL.isEmpty else {
                return []
            }
            let loaded = try await fetchChapterListUseCase.execute(
                sourceID: chapter.sourceID,
                chapterListURL: chapterListURL,
                forceRefresh: forceRefresh,
                refreshContext: refreshContext,
                bookContext: self.legadoBookContext(from: self.detail, url: chapterListURL)
            ).0
            return loaded
        }
        return ReaderViewModel(
            bookID: bookID,
            bookTitle: detail.displayTitle,
            bookAuthor: detail.author,
            bookCoverURL: detail.cover,
            bookCoverLocalPath: customCoverLocalPath,
            bookDetailURL: detail.url ?? ReadingDataHealth.detailURL(from: bookID),
            chapterListURL: chapterListURL,
            chapter: chapter,
            chapters: chapters,
            initialCatalogSnapshot: catalogSnapshot,
            chapterListLoader: chapterListLoader,
            searchBooksUseCase: searchBooksUseCase,
            fetchBookDetailUseCase: fetchBookDetailUseCase,
            fetchChapterListUseCase: fetchChapterListUseCase,
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            saveReadingProgressUseCase: saveReadingProgressUseCase,
            progressRepository: progressRepository,
            bookExtraRepository: bookExtraRepository,
            restoreSavedProgress: false,
            isPersistedBookshelfEntry: isPersistedBookshelfEntry,
            switchBookSourceUseCase: switchBookSourceUseCase,
            commitPreparedSourceSwitchUseCase: commitPreparedSourceSwitchUseCase
        )
    }

    func makeAudioPlayerViewModel(for chapter: ChapterItem) -> AudioBookPlayerViewModel {
        let chapterListURL = resolveChapterListURL()
        let loader: () async throws -> [ChapterItem] = { [self] in
            guard !chapterListURL.isEmpty else { return [] }
            return try await self.fetchChapterListUseCase.execute(
                sourceID: chapter.sourceID,
                chapterListURL: chapterListURL,
                forceRefresh: false,
                refreshContext: nil,
                bookContext: self.legadoBookContext(from: self.detail, url: chapterListURL)
            ).0
        }
        return AudioBookPlayerViewModel(
            bookID: bookID,
            bookTitle: detail.displayTitle,
            bookAuthor: detail.author,
            bookCoverURL: detail.cover,
            bookCoverLocalPath: customCoverLocalPath,
            bookDetailURL: detail.url ?? ReadingDataHealth.detailURL(from: bookID),
            chapter: chapter,
            chapters: chapters,
            chapterListLoader: loader,
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            saveReadingProgressUseCase: saveReadingProgressUseCase,
            progressRepository: progressRepository,
            isPersistedBookshelfEntry: isPersistedBookshelfEntry,
            diagnosticLogger: appLogger
        )
    }

    private func resolveChapterListURL() -> String {
        preferredChapterListURL(for: detail)
    }

    var catalogCacheBookURL: String? {
        trimmedNonEmptyString(detail.url) ?? ReadingDataHealth.detailURL(from: bookID) ?? trimmedNonEmptyString(resolveChapterListURL())
    }

    private func legadoBookContext(
        from detail: BookDetailModel,
        url: String? = nil,
        bookID contextBookID: String? = nil
    ) -> [String: String] {
        let title = detail.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        var book = [
            "bookUrl": detail.url
                ?? ReadingDataHealth.detailURL(from: contextBookID ?? bookID)
                ?? detail.chapterListUrl
                ?? url
                ?? "",
            "tocUrl": url ?? detail.chapterListUrl ?? detail.url ?? "",
            "bookName": title,
            "name": title,
            "title": title
        ]
        if let author = detail.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            book["author"] = author
        }
        if let infoHtml = detail.infoHtml?.trimmingCharacters(in: .whitespacesAndNewlines), !infoHtml.isEmpty {
            book["infoHtml"] = infoHtml
        }
        // 目录地址就是详情地址时，详情请求拿到的页面就是目录页：带上它，目录请求直接复用，
        // 不再对同一个地址发第二次请求（对标 Legado 的 tocHtml 复用；服务器偶发卡住时这第二次请求会白等 60 秒）。
        if let tocHtml = detail.tocHtml?.trimmingCharacters(in: .whitespacesAndNewlines), !tocHtml.isEmpty {
            book["tocHtml"] = tocHtml
        }
        return book.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

}
