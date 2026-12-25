//
//  SaveComicProgressUseCase.swift
//  mtsk
//
//  PR-5：漫画进度保存。双写：
//  1) 书架行（SaveReadingProgressUseCase，章节身份 + offset=页序号，
//     locator 传 nil——保留既有文字 locator，绝不覆盖）；
//  2) 漫画位置行（页序号/页内位置独立存放）。
//  保存后发送 .bookshelfDidChange，书架即时刷新当前章节。
//

import Foundation

struct SaveComicProgressUseCase {
    private let readingProgress: SaveReadingProgressUseCase
    private let comicProgressRepository: ComicReadingProgressRepositoryProtocol
    private let autoAddOnRead: @Sendable () -> Bool

    init(
        readingProgress: SaveReadingProgressUseCase,
        comicProgressRepository: ComicReadingProgressRepositoryProtocol,
        autoAddOnRead: @escaping @Sendable () -> Bool = { UserDefaults.standard.bool(forKey: "bs_autoAddOnRead") }
    ) {
        self.readingProgress = readingProgress
        self.comicProgressRepository = comicProgressRepository
        self.autoAddOnRead = autoAddOnRead
    }

    func execute(
        locator: ComicReaderLocator,
        bookTitle: String,
        author: String?,
        coverURL: String?,
        updatedAt: Date = Date(),
        addToBookshelf: Bool = false,
        notifyBookshelf: Bool = true
    ) async throws {
        let updatedLocator = ComicReaderLocator(
            bookID: locator.bookID,
            sourceID: locator.sourceID,
            chapterID: locator.chapterID,
            chapterURL: locator.chapterURL,
            chapterTitle: locator.chapterTitle,
            chapterIndex: locator.chapterIndex,
            pageIndex: locator.pageIndex,
            pageCount: locator.pageCount,
            progressInPage: locator.progressInPage,
            mode: locator.mode,
            updatedAt: updatedAt
        )

        let generalEntry = try await readingProgress.buildEntry(
            bookID: locator.bookID,
            bookTitle: bookTitle,
            bookAuthor: author,
            coverURL: coverURL,
            chapterURL: locator.chapterURL,
            chapterTitle: locator.chapterTitle,
            offset: Double(max(locator.pageIndex, 0)),
            locator: nil,
            // nil 保留现有书架状态；数据库对 in_bookshelf 取 MAX，旧写入也不会把书移出书架。
            isInBookshelf: addToBookshelf || autoAddOnRead() ? true : nil,
            updatedAt: updatedAt,
            shouldCacheCover: false
        )

        // 单个原子事务内双写，彻底消除非原子提交导致的书架/阅读器进度撕裂
        let applied = try await comicProgressRepository.saveAtomic(
            locator: updatedLocator,
            generalProgress: generalEntry
        )
        if applied && !addToBookshelf {
            await MainActor.run {
                LastActualReadingStore.shared.record(
                    bookID: updatedLocator.bookID,
                    sourceID: updatedLocator.sourceID,
                    mediaKind: "comic",
                    isLocal: false,
                    lastReadAt: updatedAt
                )
            }
        }
        // 协同跳过时两表都未改动，广播只会让书架做一次无意义刷新；
        // 阅读滚动期间的后台自动落盘可关闭通知（与文字阅读器一致），待退出阅读时统一通知一次书架。
        if applied && notifyBookshelf {
            let event: BookshelfChangeEvent = (addToBookshelf || autoAddOnRead())
                ? .bookUpserted(bookID: updatedLocator.bookID)
                : .progressUpdated(bookID: updatedLocator.bookID)
            await MainActor.run {
                BookshelfChangeEvent.post(event)
            }
        }
    }
}

/// 漫画位置自动保存：尾随防抖 + 串行安全写链 + 退出等待排空。
/// 调用方把会话每次上报的位置交给 report，退出时调 flush。
/// 跨章时先落盘旧章最终位置再排队新章位置，保证严格保序、无死锁、无覆盖。
final class ComicProgressAutosave: @unchecked Sendable {
    private let lock = NSLock()
    private let save: @Sendable (ComicReaderLocator) async throws -> Void
    private let debounceNanoseconds: UInt64
    private let maxRetries: Int
    private let onSaveFailed: (@Sendable (ComicReaderLocator, Error) -> Void)?
    private var pending: ComicReaderLocator?
    private var lastChapterIndex: Int?
    private var debounceTask: Task<Void, Never>?
    private var lastFailedLocator: ComicReaderLocator?
    private var lastSaveError: Error?
    /// 串行写链：所有物理写库 Task 串接于此，保证写库严格保序、不并发冲突，flush 可完整等待排空。
    private var writeChain: Task<Void, Never> = Task { }

    /// 当前是否存在尚未成功落盘的失败进度（用于诊断与重试）。
    var failedLocator: ComicReaderLocator? {
        lock.withLock { lastFailedLocator }
    }

    /// 最近一次失败错误。
    var saveError: Error? {
        lock.withLock { lastSaveError }
    }

    /// - Parameters:
    ///   - debounceNanoseconds: 尾随防抖窗口（测试可注入极小值）。
    ///   - maxRetries: 失败重试次数（默认 2 次）。
    ///   - onSaveFailed: 最终保存失败回调（可观测性与日志记录）。
    ///   - save: 持久化执行闭包。
    init(
        debounceNanoseconds: UInt64 = 1_500_000_000,
        maxRetries: Int = 2,
        onSaveFailed: (@Sendable (ComicReaderLocator, Error) -> Void)? = nil,
        save: @escaping @Sendable (ComicReaderLocator) async throws -> Void
    ) {
        self.debounceNanoseconds = debounceNanoseconds
        self.maxRetries = max(0, maxRetries)
        self.onSaveFailed = onSaveFailed
        self.save = save
    }

    /// 会话位置上报入口（高频调用安全）：同章尾随防抖；跨章时先落盘旧章最终位置，再落盘新章初始位置。
    func report(_ locator: ComicReaderLocator) {
        lock.lock()
        let oldChapterIndex = lastChapterIndex
        let isChapterChanged = (oldChapterIndex != nil && oldChapterIndex != locator.chapterIndex)
        lastChapterIndex = locator.chapterIndex

        if isChapterChanged {
            debounceTask?.cancel()
            debounceTask = nil

            let oldPending = pending
            pending = nil

            enqueueSaveLocked(oldPending)
            enqueueSaveLocked(locator)
            lock.unlock()
            return
        }

        pending = locator
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            guard let self else { return }
            if self.debounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: self.debounceNanoseconds)
            }
            guard !Task.isCancelled else { return }
            await self.flushPending()
        }
        lock.unlock()
    }

    private func flushPending() async {
        // 取出 pending 与加入写链必须在同一把锁里：分两次持锁时，中间插进来的 report / flush
        // 会先把更新的位置写下并返回，随后这里才把旧位置排进写链，旧位置覆盖新位置。
        let chain: Task<Void, Never>? = lock.withLock {
            debounceTask?.cancel()
            debounceTask = nil
            guard let toSave = pending else { return nil }
            pending = nil
            enqueueSaveLocked(toSave)
            return writeChain
        }
        await chain?.value
    }

    /// 立即落盘排队中的最新位置，并等待全部在途落盘完成（退出/后台调用）。
    /// - Returns: 排空后是否**不存在**未恢复的落盘失败。注意这是全局判定而非单次判定：
    ///   只要还有任何一本书处于「最终失败且其后没有该书的成功写入」，就返回 false。
    @discardableResult
    func flush() async -> Bool {
        let chain = lock.withLock {
            debounceTask?.cancel()
            debounceTask = nil
            let toSave = pending
            pending = nil
            if let toSave {
                enqueueSaveLocked(toSave)
            }
            return writeChain
        }
        await chain.value
        return lock.withLock { lastFailedLocator == nil }
    }

    /// 显式跨章落盘
    @discardableResult
    func flushOnChapterChange(_ locator: ComicReaderLocator) async -> Bool {
        let chain = lock.withLock {
            debounceTask?.cancel()
            debounceTask = nil
            let oldPending = pending
            pending = nil
            lastChapterIndex = locator.chapterIndex
            enqueueSaveLocked(oldPending)
            enqueueSaveLocked(locator)
            return writeChain
        }
        await chain.value
        return lock.withLock { lastFailedLocator == nil }
    }

    @discardableResult
    private func enqueueSaveLocked(_ item: ComicReaderLocator?) -> Task<Void, Never> {
        guard let item else { return writeChain }
        let previousChain = writeChain
        let saveClosure = save
        let maxRetries = maxRetries
        let failureHandler = onSaveFailed
        let nextChain = Task { [weak self] in
            await previousChain.value
            var lastError: Error?
            for attempt in 0...maxRetries {
                guard !Task.isCancelled else { return }
                do {
                    try await saveClosure(item)
                    // 写链严格串行，同一本书的成功写入即代表该书进度已落盘，按 bookID 清除。
                    // 不能要求章节号也相同：第 2 章失败、第 3 章成功时旧失败会永久滞留，
                    // flush() 从此恒报失败，退出时打出无法消除的假错误日志。
                    self?.clearFailure(bookID: item.bookID)
                    return
                } catch is CancellationError {
                    return
                } catch {
                    lastError = error
                    if attempt < maxRetries {
                        let delayMs = UInt64(100 * (1 << attempt))
                        try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
                    }
                }
            }
            if let lastError {
                self?.recordFailure(item, error: lastError)
                failureHandler?(item, lastError)
            }
        }
        writeChain = nextChain
        return nextChain
    }

    /// 清除某本书的失败标记（该书随后已有成功写入）。
    private func clearFailure(bookID: String) {
        lock.withLock {
            guard lastFailedLocator?.bookID == bookID else { return }
            lastFailedLocator = nil
            lastSaveError = nil
        }
    }

    /// 记录最终失败的位置与错误，供 flush 判定与退出诊断使用。
    private func recordFailure(_ locator: ComicReaderLocator, error: Error) {
        lock.withLock {
            lastFailedLocator = locator
            lastSaveError = error
        }
    }
}

private extension NSLock {
    func withLock<T>(_ work: () -> T) -> T {
        lock()
        defer { unlock() }
        return work()
    }
}
