//
//  ComicOfflineManager.swift
//  mtsk
//
//  PR-6：漫画离线下载。与阅读预加载分离的独立任务：
//  - 按章跟踪每页状态（待定/完成/失败），中断后重进只补缺页；
//  - 取消粒度到章；失败页可单独重试；
//  - 完成度以磁盘有效字节复检为准，全部通过才算“已缓存完成”；
//  - 章节完成后执行容量裁剪（保护正在读的书）。
//

import Foundation

actor ComicOfflineManager {
    /// 单页下载状态。
    enum PageState: Sendable, Equatable {
        case pending
        case done
        case failed(String)
    }

    /// 章节下载快照（UI 轮询用）。
    struct ChapterDownload: Sendable {
        let bookID: String
        let chapterIndex: Int
        var title: String
        var revision: String?
        /// 影响下载结果的完整请求版本标识（见 requestVersion(manifest:bundle:)）。
        var requestVersion: String
        var total: Int
        var pages: [Int: PageState]
        var isRunning: Bool

        var doneCount: Int { pages.values.filter { $0 == .done }.count }
        var failedPages: [Int] {
            pages.compactMap { index, state in
                if case .failed = state { return index }
                return nil
            }.sorted()
        }
        var isComplete: Bool { pages.count == total && failedPages.isEmpty && pages.values.allSatisfy { $0 == .done } }
    }

    private let pipeline: ComicImagePipeline
    private let maxBytes: Int?
    /// key: bookID#chapterIndex。
    private var tasks: [String: ChapterDownload] = [:]
    private var runningTasks: Set<String> = []
    private struct Worker {
        let generation: UUID
        let task: Task<Void, Never>
    }
    /// Worker ownership outlives activeGenerations while cancellation drains.
    private var workerTasks: [String: Worker] = [:]
    private var activeGenerations: [String: UUID] = [:]
    private var workerWaiters: [UUID: Set<UUID>] = [:]

    /// - Parameter maxBytes: 章节完成后触发的容量上限（nil 表示不裁剪；测试注入小值）。
    init(pipeline: ComicImagePipeline, maxBytes: Int? = 512_000_000) {
        self.pipeline = pipeline
        self.maxBytes = maxBytes
    }

    private static func taskKey(bookID: String, chapterIndex: Int) -> String {
        "\(bookID)#\(chapterIndex)"
    }

    /// 影响下载结果的请求版本标识。
    ///
    /// 正文 `revision` 只由正文字节决定，而 `finalURL`（相对地址与 imageDecode 的
    /// baseURL）和 `imageDecode` / `imageStyle`（解码脚本与落盘盐值）同样改变实际
    /// 请求与缓存键——`FetchComicChapterUseCase` 也把这三者当作清单重建条件。
    /// 只比对 revision 与页集合会让「正文没变、请求上下文变了」的新清单误复用旧
    /// worker，用户以为已按新规则缓存，实际落的还是旧规则的文件。
    static func requestVersion(
        manifest: ComicChapterManifest,
        bundle: ComicImageSourceBundle
    ) -> String {
        var parts: [String] = [
            manifest.sourceID,
            manifest.chapterID,
            String(manifest.chapterIndex),
            manifest.revision,
            manifest.decodePlan.salt,
            manifest.displayHintRaw ?? "",
            manifest.finalURL ?? "",
            bundle.authScope,
        ]
        parts.append(contentsOf: manifest.pages.map { "\($0.pageIndex):\($0.resource.resolvedURL)" })
        return parts.joined(separator: "\u{1F}")
    }

    /// 在跑任务是否与本次请求等价：完整请求版本标识一致才可复用其结果。
    private static func matches(
        task: ChapterDownload?,
        manifest: ComicChapterManifest,
        bundle: ComicImageSourceBundle
    ) -> Bool {
        guard let task else { return false }
        return task.requestVersion == requestVersion(manifest: manifest, bundle: bundle)
    }

    /// 开始/继续下载整章：已完成页跳过（磁盘复检通过），缺页补足。
    /// 调用方取消则剩余页保持 pending，下次调用继续。
    func downloadChapter(
        manifest: ComicChapterManifest,
        bundle: ComicImageSourceBundle,
        maxPixelDimension: CGFloat = 2048
    ) async {
        let key = Self.taskKey(bookID: manifest.bookID, chapterIndex: manifest.chapterIndex)
        
        // 1. 若已有运行中或正在退出的 worker：
        while let existingWorker = workerTasks[key] {
            if let activeGen = activeGenerations[key] {
                // 只有在跑任务的清单与本次等价时才能复用（版本与页集合一致）。
                // 清单已变时若仍走复用，本次请求会整个消失：旧 worker 只下旧页表，
                // 新增页永远补不上，而调用方以为缓存已经完成。
                if Self.matches(task: tasks[key], manifest: manifest, bundle: bundle) {
                    let token = UUID()
                    joinWaiters(generation: activeGen, token: token)
                    await withTaskCancellationHandler {
                        _ = await existingWorker.task.value
                    } onCancel: {
                        Task { [weak self] in
                            await self?.waiterCancelled(key: key, generation: activeGen, token: token, worker: existingWorker.task)
                        }
                    }
                    leaveWaiters(generation: activeGen, token: token)
                    return
                }
                // 清单不一致：排他等待旧任务退出（其 defer cleanup 会摘掉 workerTasks 登记），
                // 再由循环出口按本次清单重新登记并下载
                _ = await existingWorker.task.value
                continue
            } else {
                // 旧 worker 处于取消退出中：排他等待其彻底退出
                existingWorker.task.cancel()
                _ = await existingWorker.task.value
                cleanup(key: key, generation: existingWorker.generation)
            }
        }

        guard !Task.isCancelled else { return }

        // 2. 初始化或动态同步章节任务结构（跟随清单版本与页面集合）
        if var existing = tasks[key] {
            // 请求上下文变化意味着旧失败结论不再可信（正文、鉴权、解码与页面地址均参与）：
            // 保留 failed 会让这些页既不进入待下载列表、也不会被磁盘复检重置（复检只看 done），
            // 于是「重新点击缓存本章」永远补不齐。版本变化时统一降级为 pending 重下。
            // 相同请求仍保留 failed，维持「失败由 retryFailed 显式触发」的既有语义。
            let requestVersion = Self.requestVersion(manifest: manifest, bundle: bundle)
            let requestChanged = existing.requestVersion != requestVersion
            var updatedPages: [Int: PageState] = [:]
            for page in manifest.pages {
                if let oldState = existing.pages[page.pageIndex] {
                    if case .failed = oldState, requestChanged {
                        updatedPages[page.pageIndex] = .pending
                    } else {
                        updatedPages[page.pageIndex] = oldState
                    }
                } else {
                    updatedPages[page.pageIndex] = .pending
                }
            }
            existing.title = manifest.title
            existing.total = manifest.pages.count
            existing.pages = updatedPages
            existing.revision = manifest.revision
            existing.requestVersion = requestVersion
            existing.isRunning = true
            tasks[key] = existing
        } else {
            tasks[key] = ChapterDownload(
                bookID: manifest.bookID,
                chapterIndex: manifest.chapterIndex,
                title: manifest.title,
                revision: manifest.revision,
                requestVersion: Self.requestVersion(manifest: manifest, bundle: bundle),
                total: manifest.pages.count,
                pages: Dictionary(manifest.pages.map { ($0.pageIndex, PageState.pending) }, uniquingKeysWith: { first, _ in first }),
                isRunning: true
            )
        }

        // 3. 生成新代次并原子登记，杜绝挂起点期间重入拉起新任务
        let generation = UUID()
        activeGenerations[key] = generation
        runningTasks.insert(key)

        let token = UUID()
        joinWaiters(generation: generation, token: token)

        let worker = Task {
            await self.executeDownload(
                manifest: manifest,
                bundle: bundle,
                maxPixelDimension: maxPixelDimension,
                key: key,
                generation: generation
            )
        }
        workerTasks[key] = Worker(generation: generation, task: worker)

        await withTaskCancellationHandler {
            _ = await worker.value
        } onCancel: {
            Task { [weak self] in
                await self?.waiterCancelled(key: key, generation: generation, token: token, worker: worker)
            }
        }
        leaveWaiters(generation: generation, token: token)

        cleanup(key: key, generation: generation)
    }

    private func waiterCancelled(key: String, generation: UUID, token: UUID, worker: Task<Void, Never>) {
        leaveWaiters(generation: generation, token: token)
        if workerWaiters[generation]?.isEmpty ?? true {
            if activeGenerations[key] == generation {
                activeGenerations.removeValue(forKey: key)
                worker.cancel()
            }
        }
    }

    private func joinWaiters(generation: UUID, token: UUID) {
        workerWaiters[generation, default: []].insert(token)
    }

    private func leaveWaiters(generation: UUID, token: UUID) {
        guard var set = workerWaiters[generation] else { return }
        set.remove(token)
        if set.isEmpty {
            workerWaiters.removeValue(forKey: generation)
        } else {
            workerWaiters[generation] = set
        }
    }

    private func cleanup(key: String, generation: UUID) {
        // Cancellation revokes active ownership before the worker exits. Only
        // the matching worker may clear state, including when a newer cancelled
        // worker is already draining under the same chapter key.
        guard workerTasks[key]?.generation == generation else { return }
        if activeGenerations[key] == generation {
            activeGenerations.removeValue(forKey: key)
        }
        runningTasks.remove(key)
        workerTasks.removeValue(forKey: key)
        if var task = tasks[key] {
            task.isRunning = false
            tasks[key] = task
        }
    }

    private func executeDownload(
        manifest: ComicChapterManifest,
        bundle: ComicImageSourceBundle,
        maxPixelDimension: CGFloat,
        key: String,
        generation: UUID
    ) async {
        defer {
            cleanup(key: key, generation: generation)
        }
        guard activeGenerations[key] == generation, !Task.isCancelled else { return }

        // 磁盘条目真实有效性复检：必须存在于磁盘且能识别为有效图片字节（防止已被容量裁剪 prune 移除，或被内存缓存误判）
        if var task = tasks[key] {
            var updatedPages = task.pages
            for page in manifest.pages {
                guard activeGenerations[key] == generation, !Task.isCancelled else { return }
                if updatedPages[page.pageIndex] == .done {
                    let req = ComicImageLoadRequest.make(
                        page: page,
                        manifest: manifest,
                        bundle: bundle,
                        maxPixelDimension: maxPixelDimension,
                        priority: .utility
                    )
                    if !(await pipeline.verifyDisk(req)) {
                        updatedPages[page.pageIndex] = .pending
                    }
                } else if updatedPages[page.pageIndex] == nil {
                    updatedPages[page.pageIndex] = .pending
                }
            }
            // 清理已不在当前清单中的旧页面
            let validIndices = Set(manifest.pages.map { $0.pageIndex })
            for idx in updatedPages.keys where !validIndices.contains(idx) {
                updatedPages.removeValue(forKey: idx)
            }
            task.pages = updatedPages
            task.total = manifest.pages.count
            task.revision = manifest.revision
            task.requestVersion = Self.requestVersion(manifest: manifest, bundle: bundle)
            guard activeGenerations[key] == generation, !Task.isCancelled else { return }
            tasks[key] = task
        }

        guard activeGenerations[key] == generation, !Task.isCancelled else { return }
        // 缺页 = 非 done（含失败重试由 retryFailed 显式触发，此处跳过 failed 避免无声重下；
        // 中断续传只补 pending）。
        let pending = tasks[key]?.pages.compactMap { index, state in
            state == .pending ? index : nil
        }.sorted() ?? []
        await withTaskGroup(of: (Int, Result<Void, Error>).self) { group in
            for pageIndex in pending {
                guard activeGenerations[key] == generation, !Task.isCancelled else { break }
                guard let page = manifest.pages.first(where: { $0.pageIndex == pageIndex }) else { continue }
                group.addTask {
                    do {
                        _ = try await self.pipeline.load(ComicImageLoadRequest.make(
                            page: page,
                            manifest: manifest,
                            bundle: bundle,
                            maxPixelDimension: maxPixelDimension,
                            priority: .background,
                            requireDiskPersistence: true
                        ))
                        return (pageIndex, .success(()))
                    } catch is CancellationError {
                        return (pageIndex, .failure(ComicImageError.cancelled))
                    } catch {
                        return (pageIndex, .failure(error))
                    }
                }
            }
            for await (pageIndex, result) in group {
                guard activeGenerations[key] == generation, var task = tasks[key] else { continue }
                switch result {
                case .success:
                    task.pages[pageIndex] = .done
                case .failure(let error):
                    // 取消不记失败，保持 pending 可续传。
                    if (error as? ComicImageError) == .cancelled ||
                       error is CancellationError ||
                       (error as NSError).code == NSURLErrorCancelled {
                        break
                    }
                    task.pages[pageIndex] = .failed(error.localizedDescription)
                }
                tasks[key] = task
            }
        }
        // 章节完成后做一次容量裁剪（保护本书）。
        if let maxBytes, tasks[key]?.isComplete == true, activeGenerations[key] == generation {
            let shard = ComicImageCache.bookShard(sourceID: manifest.sourceID, bookID: manifest.bookID)
            _ = await pipeline.pruneDisk(targetBytes: maxBytes, protectedShards: [shard])
        }
    }

    /// 取消整章下载（剩余页保持 pending，可续传）。
    func cancelChapter(bookID: String, chapterIndex: Int) {
        let key = Self.taskKey(bookID: bookID, chapterIndex: chapterIndex)
        activeGenerations.removeValue(forKey: key)
        if let worker = workerTasks[key] {
            worker.task.cancel()
        }
        runningTasks.remove(key)
        if var task = tasks[key] {
            task.isRunning = false
            for (idx, state) in task.pages {
                if state != .done {
                    task.pages[idx] = .pending
                }
            }
            tasks[key] = task
        }
    }

    /// 重试失败页（显式触发）。
    func retryFailed(
        manifest: ComicChapterManifest,
        bundle: ComicImageSourceBundle,
        maxPixelDimension: CGFloat = 2048
    ) async {
        let key = Self.taskKey(bookID: manifest.bookID, chapterIndex: manifest.chapterIndex)
        guard let task = tasks[key], !task.failedPages.isEmpty else { return }
        for index in task.failedPages {
            tasks[key]?.pages[index] = .pending
        }
        await downloadChapter(manifest: manifest, bundle: bundle, maxPixelDimension: maxPixelDimension)
    }

    func progress(bookID: String, chapterIndex: Int) -> (done: Int, total: Int, failed: Int)? {
        guard let task = tasks[Self.taskKey(bookID: bookID, chapterIndex: chapterIndex)] else { return nil }
        return (task.doneCount, task.total, task.failedPages.count)
    }

    func isRunning(bookID: String, chapterIndex: Int) -> Bool {
        tasks[Self.taskKey(bookID: bookID, chapterIndex: chapterIndex)]?.isRunning ?? false
    }

    /// 完整性复检：每页磁盘字节有效才算数（“已缓存完成”的唯一依据）。
    func chapterCompleteness(
        manifest: ComicChapterManifest,
        bundle: ComicImageSourceBundle,
        maxPixelDimension: CGFloat = 2048
    ) async -> (cached: Int, total: Int) {
        var cached = 0
        for page in manifest.pages {
            let ok = await pipeline.verifyDisk(ComicImageLoadRequest.make(
                page: page,
                manifest: manifest,
                bundle: bundle,
                maxPixelDimension: maxPixelDimension,
                priority: nil
            ))
            if ok { cached += 1 }
        }
        return (cached, manifest.pages.count)
    }

    func isChapterComplete(
        manifest: ComicChapterManifest,
        bundle: ComicImageSourceBundle
    ) async -> Bool {
        let (cached, total) = await chapterCompleteness(manifest: manifest, bundle: bundle)
        return total > 0 && cached == total
    }
}
