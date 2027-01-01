//
//  ComicReaderBootstrap.swift
//  mtsk
//
//  PR-5：漫画阅读装配。目录描述 → 起始位置（历史重定位）→ 会话 → 自动保存。
//  章节切换与退出时落盘；滚动过程中的位置上报走尾随防抖。
//

import Combine
import SwiftUI
import UIKit

/// 漫画批量缓存章节切片规划：
/// - `.next(limit)`：从当前章起（含本章）顺序取最多 `limit` 章；
/// - `.wholeBook`：按目录顺序取整本全部章节。
enum ComicBatchCachePlanner {
    static func requests(
        preset: ComicCachePreset,
        currentChapterIndex: Int,
        chapters: [ComicChapterDescriptor],
        sourceID: String,
        bookURL: String?,
        bookContext: [String: String] = [:]
    ) -> [ReaderChapterCacheRequest] {
        let sorted = chapters.sorted { $0.index < $1.index }
        guard !sorted.isEmpty else { return [] }
        let slice: ArraySlice<ComicChapterDescriptor>
        switch preset {
        case .wholeBook:
            slice = sorted[...]
        case .next(let limit):
            guard limit > 0 else { return [] }
            let startPos = sorted.firstIndex(where: { $0.index >= currentChapterIndex }) ?? 0
            let endPos = min(sorted.count, startPos + limit)
            slice = sorted[startPos..<endPos]
        }
        return slice.indices.map { idx in
            let descriptor = sorted[idx]
            let nextURL = (idx + 1 < sorted.count) ? sorted[idx + 1].url : nil
            return ReaderChapterCacheRequest(
                chapter: descriptor.chapterItem(sourceID: sourceID, fallbackBookURL: bookURL),
                nextChapterURL: nextURL,
                bookContext: bookContext
            )
        }
    }
}

/// 漫画批量离线缓存控制器：复用 `ReaderChapterCacheBatch`（单章串行、章内复用 `ComicOfflineManager` 并发与磁盘复检）。
@MainActor
final class ComicBatchCacheController: ObservableObject {
    typealias ChapterLoader = @MainActor @Sendable (Int) async throws -> (manifest: ComicChapterManifest, source: ComicImageSourceBundle)
    typealias ChapterCacheRunner = @Sendable (
        ReaderChapterCacheRequest,
        @escaping @Sendable (String, Int, Int) -> Void
    ) async throws -> Bool

    @Published private(set) var state = ComicBatchCacheState()
    @Published private(set) var statusText: String?

    private var runID: UUID?
    private var batchTask: Task<Void, Never>?
    private var statusDismissTask: Task<Void, Never>?
    private let resultDisplayDuration: TimeInterval

    init(resultDisplayDuration: TimeInterval = 3) {
        self.resultDisplayDuration = resultDisplayDuration
    }

    deinit {
        batchTask?.cancel()
        statusDismissTask?.cancel()
    }

    func start(
        requests: [ReaderChapterCacheRequest],
        offlineManager: ComicOfflineManager,
        loadChapter: @escaping ChapterLoader
    ) {
        start(requests: requests) { request, onDetail in
            try await Self.cacheSingleChapter(
                request: request,
                offlineManager: offlineManager,
                loadChapter: loadChapter,
                onDetail: onDetail
            )
        }
    }

    func start(
        requests: [ReaderChapterCacheRequest],
        cacheChapter: @escaping ChapterCacheRunner
    ) {
        guard !state.isRunning else { return }
        guard !requests.isEmpty else {
            state.preparationError = "没有可缓存的章节。"
            showResult("没有可缓存的章节。")
            return
        }
        let currentRunID = UUID()
        runID = currentRunID
        state = ComicBatchCacheState(isRunning: true)
        showStatus("正在准备缓存…")

        batchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.runID == currentRunID {
                    self.runID = nil
                    self.state.isRunning = false
                    self.state.detailText = nil
                    self.batchTask = nil
                }
            }
            let onChapterDetail: @Sendable (String, Int, Int) -> Void = { [weak self] title, done, total in
                guard let controller = self else { return }
                Task { @MainActor in
                    controller.updateChapterDetail(runID: currentRunID, title: title, done: done, total: total)
                }
            }
            let report = await ReaderChapterCacheBatch.run(
                requests: requests,
                maxConcurrency: 1,
                cachedIDs: { _ in [] },
                cache: { request in
                    try await cacheChapter(request, onChapterDetail)
                },
                onProgress: { [weak self] progress in
                    guard let self, self.runID == currentRunID, self.state.isRunning else { return }
                    self.state.progress = progress
                    if progress.total > 0 {
                        self.showStatus("正在缓存 \(progress.completed)/\(progress.total) 章")
                    }
                }
            )
            guard self.runID == currentRunID else { return }
            self.state.report = report
            self.showResult(report.message)
        }
    }

    private nonisolated static func cacheSingleChapter(
        request: ReaderChapterCacheRequest,
        offlineManager: ComicOfflineManager,
        loadChapter: ChapterLoader,
        onDetail: @escaping @Sendable (String, Int, Int) -> Void
    ) async throws -> Bool {
        try Task.checkCancellation()
        let (manifest, bundle) = try await loadChapter(request.chapter.index)
        try Task.checkCancellation()
        // 命中阅读缓存时仍走下载器，让下载管理为已有页面写入离线标记。
        let wasCached = await offlineManager.isChapterComplete(manifest: manifest, bundle: bundle)
        onDetail(manifest.title, 0, manifest.pages.count)
        let pollTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled else { return }
                if let progress = await offlineManager.progress(
                    bookID: manifest.bookID, chapterIndex: manifest.chapterIndex
                ), await offlineManager.isRunning(
                    bookID: manifest.bookID, chapterIndex: manifest.chapterIndex
                ) {
                    onDetail(manifest.title, progress.done, progress.total)
                }
            }
        }
        defer { pollTask.cancel() }
        let hasFailed = (await offlineManager.progress(
            bookID: manifest.bookID, chapterIndex: manifest.chapterIndex
        )?.failed ?? 0) > 0
        // 下载器按任务代次统计等待者。退出批量缓存只取消自己的等待，避免误停同章的新请求。
        try Task.checkCancellation()
        if hasFailed {
            await offlineManager.retryFailed(manifest: manifest, bundle: bundle)
        } else {
            await offlineManager.downloadChapter(manifest: manifest, bundle: bundle)
        }
        try Task.checkCancellation()
        if await offlineManager.isChapterComplete(manifest: manifest, bundle: bundle) {
            return wasCached
        }
        if let progress = await offlineManager.progress(
            bookID: manifest.bookID, chapterIndex: manifest.chapterIndex
        ), progress.failed > 0 {
            throw ReaderError.networkFailure("已缓存 \(progress.done)/\(progress.total) 页，\(progress.failed) 页失败")
        }
        throw ReaderError.networkFailure("章节图片未完全写入磁盘")
    }

    func cancel() {
        batchTask?.cancel()
    }

    func reset() {
        runID = nil
        batchTask?.cancel()
        batchTask = nil
        statusDismissTask?.cancel()
        statusDismissTask = nil
        state = ComicBatchCacheState()
        statusText = nil
    }

    private func updateChapterDetail(runID: UUID, title: String, done: Int, total: Int) {
        guard self.runID == runID, state.isRunning else { return }
        state.detailText = "正在缓存 \(title)（\(done)/\(total) 页）"
        if let progress = state.progress, progress.total > 0 {
            showStatus("正在缓存 \(progress.completed)/\(progress.total) 章 · \(done)/\(total) 页")
        }
    }

    private func showStatus(_ text: String?) {
        setStatus(text, dismissAfter: nil)
    }

    private func showResult(_ text: String) {
        setStatus(text, dismissAfter: resultDisplayDuration)
    }

    private func setStatus(_ text: String?, dismissAfter seconds: TimeInterval?) {
        statusDismissTask?.cancel()
        statusDismissTask = nil
        statusText = text
        guard let text, let seconds else { return }
        statusDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.statusText == text else { return }
            self.statusText = nil
        }
    }
}

/// 漫画启动上下文（详情页/书架构造，不含正文）。
struct ComicLaunchContext: Sendable, Equatable {
    let bookID: String
    let title: String
    let author: String?
    let coverURL: String?
    let sourceID: String
    let bookURL: String?
    let tocURL: String?
    let chapters: [ComicChapterDescriptor]
    /// 换源映射出的起始位置（目标书无漫画进度行时的回退，
    /// 有进度行时以进度行为准——打开已有书籍优先读其自身进度）。
    let fallbackStart: ComicNavigationTarget?
    /// 详情页目录里点选的章节：用户明确选的，优先于进度行。
    let requestedStart: ComicNavigationTarget?

    init(
        bookID: String,
        title: String,
        author: String?,
        coverURL: String?,
        sourceID: String,
        bookURL: String? = nil,
        tocURL: String? = nil,
        chapters: [ComicChapterDescriptor],
        fallbackStart: ComicNavigationTarget? = nil,
        requestedStart: ComicNavigationTarget? = nil
    ) {
        self.requestedStart = requestedStart
        self.bookID = bookID
        self.title = title
        self.author = author
        self.coverURL = coverURL
        self.sourceID = sourceID
        self.bookURL = bookURL
        self.tocURL = tocURL
        self.chapters = chapters
        self.fallbackStart = fallbackStart
    }
}

extension ComicLaunchContext {
    /// 保留书架已知的目录地址：章节快照缺席时也无需再次请求详情。
    init(bookshelfItem item: BookshelfItemViewData) {
        self.init(
            bookID: item.bookID, title: item.title, author: item.author,
            coverURL: item.coverURL ?? item.localCoverPath,
            sourceID: item.sourceID, bookURL: item.detailURL,
            tocURL: item.cachedChapterListURL,
            chapters: (item.cachedChapters ?? []).filter { !$0.isVolume }.map {
                ComicChapterDescriptor(chapter: $0, bookURL: item.detailURL, tocURL: item.cachedChapterListURL)
            }
        )
    }
}

/// 失败态展示：空目录与取目录失败给出不同标题，避免把失败伪装成「没有章节」。
struct ComicCatalogFailure: Equatable {
    let title: String
    let message: String?
    let accessFailure: SourceAccessFailure?

    init(error: Error) {
        if let catalog = error as? ComicCatalogError, catalog == .empty {
            self.title = "本书暂无可用目录"
            self.message = nil
            self.accessFailure = nil
        } else {
            self.title = "漫画目录加载失败"
            self.message = error.localizedDescription
            self.accessFailure = SourceAccessFailure.from(error)
        }
    }
}

/// 任务宿主不随「加载占位 → 阅读器」的内容替换而销毁，首次进度恢复才能完成。
@MainActor
struct ComicReaderBootstrapTaskHost<Content: View>: View {
    let generation: Int
    let load: () async -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        ZStack(content: content)
            .task(id: generation) { await load() }
    }
}

/// 以无 `@Published` 的容器持有批量缓存控制器，避免 `ComicReaderBootstrapView` 因 0.4s 页进度刷新整棵阅读页重求值。
@MainActor
private final class ComicBatchCacheBox: ObservableObject {
    let controller = ComicBatchCacheController()
}

/// 漫画阅读装配视图：解析起始位置后展示 ComicReaderView。
@MainActor
struct ComicReaderBootstrapView: View {
    let context: ComicLaunchContext
    let container: DependencyContainer

    @Environment(\.dismiss) private var dismiss
    @Environment(\.bookCloseAction) private var bookCloseAction
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var settings = ComicReaderSettings()
    @StateObject private var batchCacheBox = ComicBatchCacheBox()
    private var batchCache: ComicBatchCacheController { batchCacheBox.controller }
    @State private var viewModel: ComicReaderViewModel?
    @State private var autosave: ComicProgressAutosave?
    @State private var readingSession = ReadingSessionCoordinator(mediaType: .comic)
    @State private var isComicReaderVisible = false
    @State private var startPage: Int = 0
    /// 实际用于阅读的目录：书架入口先读取持久化目录，其余入口优先使用装配层快照。
    @State private var chapters: [ComicChapterDescriptor] = []
    @State private var loadFailure: ComicCatalogFailure?
    @State private var isCatalogPresented = false
    /// 全屏目录转场会话（与在线/本地阅读器共用 `ReaderCatalogSwipeDismissContainer` 状态机）。
    @State private var catalogSession = ReaderCatalogTransitionSession()
    @State private var catalogCloseToken = 0
    @State private var isCatalogInteractiveDismissing = false
    @State private var catalogNavigationTask: Task<Void, Never>?
    @State private var catalogNavigationError: String?
    /// 会话代次：换源开始时递增，旧代次的异步续体与进度上报一律丢弃，
    /// 防止旧源 session 在新源提交后继续写库（旧 bookID 写回书架）。
    @State private var sessionGeneration = 0
    /// 换源流程中冻结进度上报（prepare/commit 期间不写库）。
    @State private var isSessionFrozen = false
    /// 换源前落盘失败提示（中止换源，可重试）。
    @State private var isSwitchPrepareFailed = false
    @State private var authUnavailableMessage: String?
    @State private var sourceToastScope: UUID?
    @State private var sourceToastScopeKey: String?
    /// 书架状态未查清前按「已在书架」处理，避免误弹试看退出提示。
    @State private var isInBookshelf = true
    @State private var downloadPresenceToken = UUID()

    var bookshelfItem: BookshelfItemViewData?
    var onOpenCatalog: (() -> Void)?
    var onRequestSourceSwitch: (() -> Void)?
    var onDismiss: (() -> Void)?

    var body: some View {
        ComicReaderBootstrapTaskHost(generation: sessionGeneration, load: {
            guard viewModel == nil else { return }
            await bootstrap()
        }) {
            if let viewModel {
                ComicReaderView(
                    viewModel: viewModel,
                    settings: settings,
                    bookTitle: context.title,
                    sessionSourceID: context.sourceID,
                    batchCache: batchCache,
                    isCatalogPresented: isCatalogPresented,
                    onOpenCatalog: {
                        if let onOpenCatalog {
                            onOpenCatalog()
                        } else {
                            presentCatalog()
                        }
                    },
                    onRequestBatchCache: { preset in
                        startBatchCache(preset: preset, currentChapterIndex: viewModel.currentChapterIndex)
                    },
                    onRequestCancelBatchCache: {
                        batchCache.cancel()
                    },
                    onRequestRetryBatchCache: { requests in
                        startBatchCache(requests: requests)
                    },
                    onRequestSourceSwitch: {
                        requestSourceSwitch()
                    },
                    isInBookshelf: isInBookshelf,
                    onAddToBookshelf: addToBookshelf,
                    onRequestAuthLogin: { _, reason in
                        SourceAuthRecoveryLauncher.requestLoginAndResume(
                            sourceID: context.sourceID,
                            reason: reason,
                            kind: .reloadComicChapter,
                            bookID: context.bookID,
                            chapterID: viewModel.descriptor(at: viewModel.currentChapterIndex)?.id,
                            dependencies: container.sourceAuthRecoveryDependencies,
                            onUnavailable: { authUnavailableMessage = $0 },
                            resume: { await viewModel.retryCurrentChapter() }
                        )
                    },
                    onDismiss: {
                        if let onDismiss {
                            onDismiss()
                        } else if bookCloseAction?() != true {
                            dismiss()
                        }
                    }
                )
                .overlay {
                    if isCatalogPresented {
                        ReaderCatalogSwipeDismissContainer(
                            session: $catalogSession,
                            isInteractiveDismissing: $isCatalogInteractiveDismissing,
                            isGesturePaused: isCatalogGesturePaused,
                            paperColor: InkPaper.pageCanvas,
                            onInteractiveDismissCommit: { _ in
                                commitInteractiveCatalogDismissToReading()
                            },
                            onExitCompleted: completeCatalogExit
                        ) {
                            ComicCatalogPanel(
                                chapters: chapters,
                                sourceID: context.sourceID,
                                bookURL: context.bookURL,
                                currentChapterIndex: viewModel.currentChapterIndex,
                                onSelectChapter: { index in
                                    selectCatalogChapter(index, in: viewModel)
                                },
                                onRequestSourceSwitch: { requestSourceSwitch() },
                                onClose: { dismissCatalog() },
                                isInteractiveDismissing: isCatalogInteractiveDismissing
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .appContainerEnvironment(container)
                    }
                }
                .alert("切换章节失败", isPresented: Binding(
                    get: { catalogNavigationError != nil },
                    set: { if !$0 { catalogNavigationError = nil } }
                )) {
                    Button("好", role: .cancel) { catalogNavigationError = nil }
                } message: {
                    Text(catalogNavigationError ?? "章节暂时无法打开，请重试。")
                }
                .onAppear {
                    isComicReaderVisible = true
                    viewModel.activateActualReadingSessionIfNeeded()
                    syncComicReadingSession()
                }
                .onDisappear {
                    isComicReaderVisible = false
                    viewModel.invalidateActualReadingSession()
                    readingSession.end()
                    catalogNavigationTask?.cancel()
                    catalogNavigationTask = nil
                    dismissCatalogImmediately()
                    // 退出阅读落盘最新位置（幂等：无排队时为空操作）。
                    // 离线下载独立于页面生命周期，继续在后台完成；只停掉进度轮询。
                    // 已冻结/已换代的旧 session 不再落盘，防止旧 bookID 写回书架。
                    let gen = sessionGeneration
                    let frozen = isSessionFrozen
                    let pendingAutosave = autosave
                    let exitBookID = context.bookID
                    Task {
                        guard gen == sessionGeneration, !isSessionFrozen, !frozen else { return }
                        if let pendingAutosave {
                            let ok = await pendingAutosave.flush()
                            await MainActor.run {
                                // 与文字阅读器一致：阅读期间落盘不打扰书架，退出排空后统一通知一次。
                                BookshelfChangeEvent.post(.progressUpdated(bookID: exitBookID))
                                if !ok {
                                    container.logger.log(
                                        "[ComicAutosave] Flush failed on exit for book=\(exitBookID)",
                                        category: .reader,
                                        level: .error
                                    )
                                }
                            }
                        }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                    readingSession.pause()
                    // 退后台立即落盘：防抖 1.5 s 未到点时 App 可能被系统清掉，最后几页进度会丢。
                    // 小说阅读器在同一时机落盘；已冻结/已换代的 session 不写。
                    guard !isSessionFrozen, let pendingAutosave = autosave else { return }
                    AppBackgroundTaskLease.run(name: "mtsk.comic.flush") {
                        _ = await pendingAutosave.flush()
                    }
                }
            } else if let loadFailure {
                AppPageStateView(
                    kind: .error,
                    title: loadFailure.title,
                    message: loadFailure.message,
                    actionTitle: "重试",
                    action: {
                        self.loadFailure = nil
                        sessionGeneration &+= 1
                    },
                    secondaryActionTitle: loadFailure.accessFailure?.kind == .authentication ? "登录后重试" : nil,
                    secondaryAction: loadFailure.accessFailure?.kind == .authentication ? {
                        SourceAuthRecoveryLauncher.requestLoginAndResume(
                            sourceID: context.sourceID,
                            reason: loadFailure.message ?? loadFailure.title,
                            kind: .reloadComicChapter,
                            bookID: context.bookID,
                            dependencies: container.sourceAuthRecoveryDependencies,
                            onUnavailable: { authUnavailableMessage = $0 },
                            resume: { await retryCatalogAfterAuthentication() }
                        )
                    } : nil
                )
                .padding(.horizontal, AppSpacing.standard)
            } else {
                ProgressView("正在打开漫画…")
            }
        }
        .onAppear {
            // 换源取消返回时解冻，旧 session 继续上报；新 context 走 onChange 重建。
            container.downloadManagement.setReader(downloadPresenceToken, bookID: context.bookID, kind: .comic)
            if let viewModel {
                isSessionFrozen = false
                viewModel.activateActualReadingSessionIfNeeded()
                syncComicReadingSession()
            }
        }
        .onChangeCompat(of: scenePhase) { newPhase in
            syncComicReadingSession(phase: newPhase)
        }
        .onChangeCompat(of: context.bookID) { newBookID in
            container.downloadManagement.setReader(downloadPresenceToken, bookID: newBookID, kind: .comic)
            // 换源成功：旧 VM/autosave/批量缓存全部丢弃，新 session 按新 context 重建。
            // 重建交给稳定宿主的 .task(id: sessionGeneration)，
            // 不再另起 Task —— 两次同代次 bootstrap 会竞争发布 VM。
            isComicReaderVisible = false
            viewModel?.invalidateActualReadingSession()
            readingSession.end()
            batchCache.reset()
            dismissCatalogImmediately()
            viewModel = nil
            autosave = nil
            chapters = []
            loadFailure = nil
            isSessionFrozen = false
            sessionGeneration &+= 1
        }
        .task(id: context.sourceID) {
            endSourceToastScope()
            await refreshSourceToastScope(for: context.sourceID)
        }
        .onDisappear {
            container.downloadManagement.setReader(downloadPresenceToken, bookID: nil, kind: .comic)
            isComicReaderVisible = false
            viewModel?.invalidateActualReadingSession()
            readingSession.end()
            batchCache.cancel()
            endSourceToastScope()
        }
        .alert("进度保存失败", isPresented: $isSwitchPrepareFailed) {
            Button("重试") { requestSourceSwitch() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("旧阅读进度没能落盘，已取消换源以免进度丢失。可重试或继续阅读后再试。")
        }
        .alert("无法打开登录页", isPresented: Binding(
            get: { authUnavailableMessage != nil },
            set: { if !$0 { authUnavailableMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { authUnavailableMessage = nil }
        } message: {
            Text(authUnavailableMessage ?? "")
        }
    }

    private func retryCatalogAfterAuthentication() async -> Bool {
        guard viewModel == nil else { return true }
        loadFailure = nil
        await bootstrap()
        return viewModel != nil && loadFailure == nil
    }

    private var isCatalogGesturePaused: Bool {
        catalogNavigationError != nil || isSwitchPrepareFailed || authUnavailableMessage != nil
    }

    /// 取消在途选章导航并清掉失败提示。
    private func cancelCatalogNavigation() {
        catalogNavigationTask?.cancel()
        catalogNavigationTask = nil
        catalogNavigationError = nil
    }

    private func presentCatalog() {
        AppHaptics.light()
        catalogNavigationError = nil
        isCatalogInteractiveDismissing = false
        let direction = ReaderCatalogDismissDirectionPreference.resolved()
        catalogSession.beginOpen(direction: direction)
        isCatalogPresented = true
    }

    /// 程序化退出（返回按钮、选章成功）：由统一目录转场会话驱动退场动画，完成后卸载。
    private func dismissCatalog(intent: ReaderCatalogExitIntent = .returnToCurrent) {
        cancelCatalogNavigation()
        guard isCatalogPresented else { return }
        catalogCloseToken += 1
        _ = catalogSession.beginExit(intent: intent, closeToken: catalogCloseToken)
    }

    /// 目录即将被外部页面替换或阅读页关闭时立即收起，不等退场动画回调。
    private func dismissCatalogImmediately() {
        cancelCatalogNavigation()
        catalogSession.invalidate()
        isCatalogInteractiveDismissing = false
        isCatalogPresented = false
    }

    /// 跟手拖动松手并达到退出阈值：返回本次退场令牌，转场容器据此播放退出动画。
    private func commitInteractiveCatalogDismissToReading() -> Int? {
        cancelCatalogNavigation()
        guard isCatalogPresented else { return nil }
        catalogCloseToken += 1
        guard catalogSession.beginExit(intent: .returnToCurrent, closeToken: catalogCloseToken) else {
            return nil
        }
        return catalogCloseToken
    }

    private func completeCatalogExit(sessionID: Int, closeToken: Int, endpoint: ReaderCatalogTransitionEndpoint) {
        guard catalogSession.completeExit(
            sessionID: sessionID,
            closeToken: closeToken,
            endpoint: endpoint
        ) != nil else { return }
        isCatalogPresented = false
    }

    private func selectCatalogChapter(_ index: Int, in session: ComicReaderViewModel) {
        catalogNavigationTask?.cancel()
        catalogNavigationError = nil
        let generation = sessionGeneration
        catalogNavigationTask = Task { @MainActor in
            let success = await session.moveToChapter(index)
            guard !Task.isCancelled, generation == sessionGeneration, !isSessionFrozen else { return }
            catalogNavigationTask = nil
            if success {
                dismissCatalog(intent: .selectTarget)
            } else {
                catalogNavigationError = session.chapterErrorMessage ?? "章节暂时无法打开，请重试。"
            }
        }
    }

    private func refreshSourceToastScope(for sourceID: String) async {
        let sourceID = sourceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sourceID.isEmpty else {
            updateSourceToastScope(nil)
            return
        }

        let stored: StoredSource?
        do {
            if let byAlias = try await container.sourceRepository.fetchSource(alias: sourceID) {
                stored = byAlias
            } else {
                stored = try await container.sourceRepository.fetchSource(bookSourceUrl: sourceID)
            }
        } catch {
            stored = nil
        }

        guard !Task.isCancelled, context.sourceID == sourceID else { return }
        let key = stored.map {
            SourceScriptToastCenter.scopeKey(
                bookSourceUrl: $0.source.legadoSource?.bookSourceUrl ?? $0.bookSourceUrl,
                bookSourceName: $0.source.legadoSource?.bookSourceName ?? $0.source.sourceName
            )
        }
        updateSourceToastScope(key)
    }

    private func updateSourceToastScope(_ key: String?) {
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let desired = trimmed.isEmpty ? nil : trimmed
        guard desired != sourceToastScopeKey else { return }
        endSourceToastScope()
        guard let desired else { return }
        sourceToastScope = container.sourceScriptToastCenter.beginForegroundScope(sourceKey: desired)
        sourceToastScopeKey = desired
    }

    private func endSourceToastScope() {
        if let sourceToastScope {
            container.sourceScriptToastCenter.endForegroundScope(sourceToastScope)
        }
        sourceToastScope = nil
        sourceToastScopeKey = nil
    }

    private func bootstrap() async {
        let gen = sessionGeneration
        await refreshSourceToastScope(for: context.sourceID)
        guard gen == sessionGeneration, !Task.isCancelled else { return }
        let shelfEntry = try? await container.progressRepository.fetch(bookID: context.bookID)
        guard gen == sessionGeneration else { return }
        isInBookshelf = shelfEntry?.isInBookshelf ?? false
        // 书架路径只带阅读进度快照，目录快照可能为空（漫画源在详情页不预取目录）。
        // 此处复用文字阅读器那条「详情 → 真实目录地址 → 目录」策略实时拉取。
        let resolved: [ComicChapterDescriptor]
        do {
            resolved = try await resolveChapters()
        } catch {
            guard gen == sessionGeneration else { return }
            loadFailure = ComicCatalogFailure(error: error)
            return
        }
        guard gen == sessionGeneration else { return }
        chapters = resolved
        // 起始位置：有历史则按 URL>ID>标题>序号重定位，否则首章首页。
        let start: (chapterIndex: Int, pageIndex: Int)
        var startProgress: Float = 0.0
        if let requested = context.requestedStart,
           let target = resolved.first(where: { $0.index == requested.chapterIndex }) {
            start = (target.index, max(0, requested.pageIndex))
        } else if let progress = try? await container.comicReadingProgressRepository.fetch(bookID: context.bookID) {
            guard gen == sessionGeneration else { return }
            let resolution = ComicProgressMigration.resolve(
                chapters: resolved,
                progress: progress
            )
            // 页内位置由 resolver 判定（强匹配 + 页序号未被钳制），
            // 不能拿「章节序号有没有变」当可靠性判据 —— 目录插章会让同一章
            // 序号迁移（5 → 6），URL 命中依然是强匹配，长图比例必须照常恢复。
            start = (resolution.chapterIndex, resolution.pageIndex)
            startProgress = resolution.progressInPage
        } else if let fallback = context.fallbackStart,
                  let target = resolved.first(where: { $0.index == fallback.chapterIndex }) {
            // 换源后新 bookID 没有漫画进度行（迁移仓库只搬通用进度）：
            // 用映射出的章节身份起步，页码由 loadInitial 按真实页数铉制。
            start = (target.index, max(0, fallback.pageIndex))
            startProgress = fallback.progressInPage
        } else if let first = resolved.map(\.index).sorted().first {
            start = (first, 0)
        } else {
            guard gen == sessionGeneration else { return }
            loadFailure = ComicCatalogFailure(error: ComicCatalogError.empty)
            return
        }
        guard gen == sessionGeneration else { return }
        let autosave = ComicProgressAutosave(
            onSaveFailed: { locator, error in
                #if DEBUG
                print("[ComicAutosave] Failed to persist progress for book=\(locator.bookID) ch=\(locator.chapterIndex) p=\(locator.pageIndex): \(error)")
                #endif
                Task { @MainActor in
                    container.logger.log(
                        "[ComicAutosave] Failed to persist progress for book=\(locator.bookID) ch=\(locator.chapterIndex) p=\(locator.pageIndex): \(error)",
                        category: .reader,
                        level: .error
                    )
                }
            },
            save: { [context] locator in
                try await container.saveComicProgressUseCase.execute(
                    locator: locator,
                    bookTitle: context.title,
                    author: context.author,
                    coverURL: context.coverURL,
                    // 用上报时刻，不用落盘时刻：写链里迟到的旧位置才会被数据库「只收更新的」守卫挡住。
                    updatedAt: locator.updatedAt,
                    // 滚动跨章频繁落盘期间不广播书架重载，避免主线程重绘卡顿；退出时统一刷新一次。
                    notifyBookshelf: false
                )
            }
        )
        let chapterAssembly = container.comicChapterAssembly
        let vm = ComicReaderViewModel(
            chapters: resolved,
            startIndex: start.chapterIndex,
            provider: { [context] index in
                try await chapterAssembly.loadChapter(
                    context: context,
                    chapters: resolved,
                    chapterIndex: index
                )
            },
            refreshProvider: { [context] index in
                try await chapterAssembly.loadChapter(
                    context: context,
                    chapters: resolved,
                    chapterIndex: index,
                    forceRefresh: true
                )
            },
            imagePipeline: container.comicImagePipeline,
            settings: settings,
            logger: container.logger
        )
        vm.onProgressUpdate = { [gen, weak vm] locator in
            // 旧代次、冻结中或尚未呈现真实漫画图片时不上报，
            // 避免 SaveComicProgressUseCase 在未确认前抢占最近实际阅读记录。
            guard gen == sessionGeneration,
                  !isSessionFrozen,
                  let vm,
                  vm.canRecordActualReadingProgressSave else { return }
            autosave.report(locator)
        }
        guard gen == sessionGeneration else { return }
        self.autosave = autosave
        startPage = start.pageIndex
        viewModel = vm
        await vm.loadInitial(startPage: start.pageIndex, startProgress: startProgress)
    }

    /// 试看转入书架：先排空自动保存，再以当前位置写一次带书架标记的进度（同一原子双写）。
    private func addToBookshelf() async throws {
        guard !isSessionFrozen, let viewModel, let autosave else {
            throw ReaderError.storageFailure("正在保存或换源，请稍后再试。")
        }
        guard let locator = viewModel.locatorForSave() else {
            throw ReaderError.storageFailure("漫画还在加载，请稍后再加入书架。")
        }
        let gen = sessionGeneration
        _ = await autosave.flush()
        // 自动保存有自己的写链：期间换章的保存若带着更新的时间戳先落库，
        // 数据库的 updated_at 守卫会把这次写入整条拒掉。写完回读确认，没进书架就换新时间戳重试。
        for _ in 0..<3 {
            guard gen == sessionGeneration, !isSessionFrozen else { throw CancellationError() }
            try await container.saveComicProgressUseCase.execute(
                locator: locator,
                bookTitle: context.title,
                author: context.author,
                coverURL: context.coverURL,
                updatedAt: Date(),
                addToBookshelf: true
            )
            if try await container.progressRepository.fetch(bookID: context.bookID)?.isInBookshelf == true {
                guard gen == sessionGeneration else { throw CancellationError() }
                isInBookshelf = true
                return
            }
        }
        throw ReaderError.storageFailure("加入书架没有保存成功，请重试。")
    }

    /// 换源唯一入口：底栏 tab、目录内换源、未来更多菜单都必须走这里。
    /// 顺序契约：flush 成功且完成 → 冻结完成 → 才打开换源 UI。
    /// flush 失败：中止换源、解除冻结（阅读可继续尝试保存）、提示可重试。
    private func requestSourceSwitch() {
        Task { @MainActor in
            guard await prepareForSourceSwitch() else {
                isSessionFrozen = false
                isSwitchPrepareFailed = true
                viewModel?.activateActualReadingSessionIfNeeded()
                syncComicReadingSession()
                return
            }
            if isCatalogPresented {
                dismissCatalogImmediately()
            }
            onRequestSourceSwitch?()
        }
    }

    /// 换源 UI 打开前的 handoff：落盘旧进度后冻结上报。
    /// **不递增 sessionGeneration** —— generation 只表示 "session 已被替换"：
    /// 取消换源时旧 VM 仍持有原代次，onAppear 解冻后照常写库；
    /// 换源成功由 context.bookID 变化统一 bump + 重建新 session。
    /// - Returns: 旧进度是否全部落盘（false = 不允许进入换源）。
    private func prepareForSourceSwitch() async -> Bool {
        isSessionFrozen = true
        viewModel?.invalidateActualReadingSession()
        readingSession.pause()
        guard let pending = autosave else { return true }
        let flushed = await pending.flush()
        if !flushed {
            container.logger.log(
                "[ComicSourceSwitch] prepare flush failed, abort switch for book=\(context.bookID)",
                category: .reader,
                level: .error
            )
        }
        return flushed
    }

    /// 换源提交成功后调用：用新源重建漫画会话。
    /// - Returns: 新 `ComicLaunchContext`（调用方负责替换导航栈里的旧 context）。
    static func switchedContext(from prepared: PreparedSourceSwitch) -> ComicLaunchContext {
        let chapters = prepared.targetChapters
            .filter { !$0.isVolume }
            .map {
                ComicChapterDescriptor(
                    chapter: $0,
                    bookURL: prepared.targetDetailURL,
                    tocURL: prepared.targetChapterListURL
                )
            }
        return ComicLaunchContext(
            bookID: prepared.targetBookID,
            title: prepared.targetDetail.displayTitle,
            author: prepared.targetDetail.author,
            coverURL: prepared.targetDetail.cover,
            sourceID: prepared.targetSourceID,
            bookURL: prepared.targetDetailURL,
            tocURL: prepared.targetChapterListURL,
            chapters: chapters,
            // 换源映射位置：目标书没有漫画进度行时（迁移仓库不搬漫画行）
            // 作为新会话起点；有进度行时 bootstrap 优先进度行，不被它覆盖。
            fallbackStart: ComicNavigationTarget(
                chapterIndex: prepared.mappedChapter.index,
                pageIndex: max(0, Int(prepared.suggestedOffset)),
                progressInPage: 0
            )
        )
    }

    /// 目录解析：交给 `ComicCatalogResolver`（可单测的那条「详情 → 真实目录地址 → 目录」）。
    private func resolveChapters() async throws -> [ComicChapterDescriptor] {
        let latestShelfChapters: [ChapterItem]?
        if let bookshelfItem {
            latestShelfChapters = await container.fetchBookshelfUseCase.cachedChapters(for: bookshelfItem)
        } else {
            latestShelfChapters = nil
        }
        try Task.checkCancellation()
        return try await container.comicCatalogResolver.resolve(context, latestShelfChapters: latestShelfChapters)
    }

    /// 批量缓存（10 章 / 50 章 / 全本漫画）：复用 `ReaderChapterCacheBatch` 与 `ComicOfflineManager`。
    private func startBatchCache(preset: ComicCachePreset, currentChapterIndex: Int) {
        let requests = ComicBatchCachePlanner.requests(
            preset: preset,
            currentChapterIndex: currentChapterIndex,
            chapters: chapters,
            sourceID: context.sourceID,
            bookURL: context.bookURL
        )
        startBatchCache(requests: requests)
    }

    private func startBatchCache(requests: [ReaderChapterCacheRequest]) {
        let currentContext = context
        let currentChapters = chapters
        let chapterAssembly = container.comicChapterAssembly
        batchCache.start(
            requests: requests,
            offlineManager: container.comicOfflineManager,
            loadChapter: { chapterIndex in
                try await chapterAssembly.loadChapter(
                    context: currentContext,
                    chapters: currentChapters,
                    chapterIndex: chapterIndex
                )
            }
        )
    }

    private func syncComicReadingSession(phase: ScenePhase? = nil) {
        let effectivePhase = phase ?? scenePhase
        let canTrack = ReadingSessionPolicy.canTrack(
            isSceneActive: effectivePhase == .active,
            isViewVisible: isComicReaderVisible && !isSessionFrozen,
            hasBlockingError: loadFailure != nil,
            hasReadableContent: viewModel != nil
        )
        readingSession.sync(
            bookID: context.bookID,
            bookTitle: context.title,
            canTrack: canTrack
        )
    }
}
