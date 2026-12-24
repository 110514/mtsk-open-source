//
//  FetchBookshelfUseCase.swift
//  mtsk
//
//  Created by Codex on 2026/3/20.
//

import Foundation

struct FetchBookshelfUseCase {
    private static let maxConcurrentEnrichment = 4

    private let progressRepository: ProgressRepositoryProtocol
    private let coverStore: CoverStore
    private let cacheRepository: CacheRepositoryProtocol?
    private let bookExtraRepository: BookExtraRepositoryProtocol?
    private let sourceRepository: SourceRepositoryProtocol?

    init(
        progressRepository: ProgressRepositoryProtocol,
        coverStore: CoverStore,
        cacheRepository: CacheRepositoryProtocol? = nil,
        bookExtraRepository: BookExtraRepositoryProtocol? = nil,
        sourceRepository: SourceRepositoryProtocol? = nil
    ) {
        self.progressRepository = progressRepository
        self.coverStore = coverStore
        self.cacheRepository = cacheRepository
        self.bookExtraRepository = bookExtraRepository
        self.sourceRepository = sourceRepository
    }

    /// - Parameter onProvisional: 从进度快照拼出来的书架行（书名、进度、封面地址、分组），在逐本补全
    ///   （封面缓存、整本目录、书源类型）之前先交出去。补全要解码每本书的缓存目录，书多、目录长时
    ///   要好几秒；首屏先显示这一版，不用对着空白等。临时行没有书源类型，不能用来决定打开哪种阅读器。
    /// 书架要显示全部书：原来默认 100，超过 100 本时更早的书在书架和分组里都看不到、也没法管理。
    /// 与备份、书架计数用的上限一致。
    static let shelfLimit = 10_000

    func execute(
        limit: Int = FetchBookshelfUseCase.shelfLimit,
        onProvisional: (@MainActor ([BookshelfItemViewData]) -> Void)? = nil
    ) async throws -> [BookshelfItemViewData] {
        let progressEntries = try await progressRepository.fetchBookshelfProgress(limit: limit)
        guard !progressEntries.isEmpty else { return [] }

        // 临时行先带上书自己记的封面路径（本地书的封面只有它），不查文件是否还在：补全时再核对。
        let parts = progressEntries.map { parsedEntryParts(from: $0.entry) }
        var output = progressEntries.enumerated().map { index, progress in
            makeBookshelfItem(from: progress, parts: parts[index], cachedCoverPath: progress.entry.coverLocalPath,
                              catalog: nil, sourceType: nil, provisional: true)
        }
        if let onProvisional {
            let provisional = output
            await onProvisional(provisional)
        }
        let sourceTypes = BookshelfSourceTypeLookup(repository: sourceRepository)
        let concurrency = min(Self.maxConcurrentEnrichment, progressEntries.count)

        await withTaskGroup(of: BookshelfEnrichment.self) { group in
            var iterator = progressEntries.enumerated().makeIterator()

            func scheduleNext() {
                guard let (index, entry) = iterator.next() else { return }
                group.addTask {
                    await self.enrichedItem(index: index, entry: entry, parts: parts[index], sourceTypes: sourceTypes)
                }
            }

            for _ in 0..<concurrency {
                scheduleNext()
            }

            for await result in group {
                output[result.index] = result.item
                scheduleNext()
            }
        }

        return output
    }

    func itemForResuming(_ entry: ReadingProgressEntry) async -> BookshelfItemViewData {
        let extra = try? await bookExtraRepository?.fetch(bookID: entry.bookID)
        let snapshot = BookshelfProgressSnapshot(entry: entry, comic: nil, extra: extra)
        let types = BookshelfSourceTypeLookup(repository: sourceRepository)
        return await enrichedItem(index: 0, entry: snapshot, parts: parsedEntryParts(from: entry), sourceTypes: types).item
    }

    private func enrichedItem(
        index: Int, entry progress: BookshelfProgressSnapshot,
        parts: BookshelfEntryParts, sourceTypes: BookshelfSourceTypeLookup
    ) async -> BookshelfEnrichment {
        let entry = progress.entry
        async let coverPath = resolveCoverPath(
            localPath: entry.coverLocalPath,
            remoteURL: entry.coverURL
        )
        async let catalog = catalogSummary(
            sourceID: parts.sourceID,
            bookID: entry.bookID,
            detailURL: parts.detailURL,
            chapterURL: entry.chapterURL
        )
        async let sourceType = sourceTypes.value(alias: parts.sourceID)

        let cachedCoverPath = await coverPath
        let catalogSummary = await catalog
        let declaredSourceType = await sourceType
        // 书源默认类型之外叠加自动识别结果（手动模式 > 已确认正文类型 > 目录脚本声明），
        // 否则聚合源里的漫画/听书在书架上仍按文字书处理。
        let resolvedSourceType = await MainActor.run {
            BookRuntimeKindStore.shared.resolvedSourceType(
                sourceID: parts.sourceID, bookID: entry.bookID,
                urls: [parts.detailURL, catalogSummary?.catalogURL, catalogSummary?.cacheChapterListURL],
                fallbackSourceType: declaredSourceType
            )
        }
        return BookshelfEnrichment(
            index: index,
            item: makeBookshelfItem(
                from: progress,
                parts: parts,
                cachedCoverPath: cachedCoverPath,
                catalog: catalogSummary,
                sourceType: resolvedSourceType
            )
        )
    }

    private func makeBookshelfItem(
        from progress: BookshelfProgressSnapshot,
        parts: BookshelfEntryParts,
        cachedCoverPath: String,
        catalog: BookshelfCatalogSummary?,
        sourceType: String?,
        provisional: Bool = false
    ) -> BookshelfItemViewData {
        let entry = progress.entry
        let declaredComic = BookSourceKind.isComic(sourceType)
        // Mixed sources can save comic and text positions for the same book. The
        // matching atomic write identifies a comic read even if the source is text.
        let comic = progress.comic.flatMap { position in
            ReadingDataHealth.urlsMatch(position.chapterURL, entry.chapterURL)
                && (declaredComic || position.updatedAt == entry.updatedAt) ? position : nil
        }
        let chapterIndex = comic?.chapterIndex ?? entry.locator?.chapterIndex ?? 0
        let totalChapterNum = progress.totalChapterNum
        let cachedChapterCount = catalog?.chapterCount ?? 0
        let unread = Self.unreadChapterCount(
            totalChapterNum: totalChapterNum,
            cachedChapterCount: cachedChapterCount,
            readChapterIndex: declaredComic && comic == nil ? 0 : chapterIndex,
            hasReadCurrentChapter: comic?.hasFinishedChapter ?? !declaredComic
        )
        let comicReadFraction = (comic != nil || declaredComic) ? unread.map {
            let total = max(totalChapterNum, cachedChapterCount)
            return Double(total - $0) / Double(total)
        } : nil
        let storedWholeBookProgress: Double? = {
            let total = max(totalChapterNum, cachedChapterCount)
            guard total > 0 else { return nil }
            if let comic {
                let safeIndex = min(max(comic.chapterIndex, 0), total - 1)
                let phase: Double
                if comic.hasFinishedChapter {
                    phase = 1
                } else {
                    let pages = max(comic.pageCount, 1)
                    phase = min(max((Double(comic.pageIndex) + comic.progressInPage) / Double(pages), 0), 1)
                }
                return min(max((Double(safeIndex) + phase) / Double(total), 0), 1)
            }
            guard !declaredComic, let locator = entry.locator else { return nil }
            let safeIndex = min(max(locator.chapterIndex, 0), total - 1)
            let phase = min(max(locator.progressPercent, 0), 1)
            return min(max((Double(safeIndex) + phase) / Double(total), 0), 1)
        }()
        return BookshelfItemViewData(
            bookID: entry.bookID,
            sourceID: parts.sourceID,
            sourceType: sourceType,
            detailURL: parts.detailURL,
            title: progress.customTitle ?? (entry.bookTitle.isEmpty ? "未命名书籍" : entry.bookTitle),
            originalTitle: entry.bookTitle,
            author: entry.author.isEmpty ? "未知作者" : entry.author,
            coverURL: entry.coverURL.isEmpty ? nil : entry.coverURL,
            localCoverPath: (provisional ? nil : customCoverPath(progress.customCover)) ?? (cachedCoverPath.isEmpty ? nil : cachedCoverPath),
            progressText: ReadingDataHealth.progressText(
                chapterURL: entry.chapterURL,
                chapterTitle: entry.chapterTitle,
                detailURL: parts.detailURL
            ),
            chapterURL: entry.chapterURL,
            chapterTitle: entry.chapterTitle,
            chapterIndex: chapterIndex,
            cachedChapters: nil,
            isUpdatePaused: progress.stopUpdate,
            createdAt: entry.createdAt,
            updatedAt: entry.updatedAt,
            unreadChapterCount: unread,
            comicReadFraction: comicReadFraction,
            comicChapterFinished: comic?.hasFinishedChapter,
            cachedChapterCount: catalog?.chapterCount,
            latestCachedChapterTitle: catalog?.latestChapterTitle,
            cachedChapterListURL: catalog?.catalogURL,
            cachedCatalogRevision: catalog?.cacheRevision,
            groupID: progress.groupID,
            storedWholeBookProgress: storedWholeBookProgress
        )
    }

    /// 总章数取"上次检查更新记下的章数"和"本地缓存目录章数"里较大的那个：
    /// 书架下拉更新会同时刷新两者；只打开过阅读器的书只有缓存目录。
    static func unreadChapterCount(
        totalChapterNum: Int,
        cachedChapterCount: Int,
        readChapterIndex: Int,
        hasReadCurrentChapter: Bool = true
    ) -> Int? {
        let total = max(totalChapterNum, cachedChapterCount)
        guard total > 0 else { return nil }
        let remaining = total - min(max(readChapterIndex, 0), total)
        return max(remaining - (hasReadCurrentChapter ? 1 : 0), 0)
    }

    private func customCoverPath(_ name: String?) -> String? {
        guard let name, let url = BookCustomCoverFiles.url(for: name),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url.path
    }

    private func parsedEntryParts(from entry: ReadingProgressEntry) -> BookshelfEntryParts {
        return BookshelfEntryParts(
            sourceID: ReadingDataHealth.sourceID(from: entry.bookID),
            detailURL: ReadingDataHealth.detailURL(from: entry.bookID)
        )
    }

    private func resolveCoverPath(localPath: String, remoteURL: String) async -> String {
        if !localPath.isEmpty, FileManager.default.fileExists(atPath: localPath) {
            return localPath
        }
        return await coverStore.cachedPath(forRemoteURL: remoteURL) ?? ""
    }

    /// 书架一本书的目录摘要。存下的摘要仍对应当前缓存行就直接用，不解码任何目录；
    /// 否则按原来的顺序（详情地址直查 → 同源按当前章节查找）取一次完整目录，算出摘要存起来。
    private func catalogSummary(
        sourceID: String,
        bookID: String,
        detailURL: String?,
        chapterURL: String
    ) async -> BookshelfCatalogSummary? {
        guard let cacheRepository else { return nil }
        let candidateURLs = Self.directCatalogCandidates(detailURL: detailURL, bookID: bookID)
        if let stored = try? await cacheRepository.fetchBookshelfCatalogSummary(bookID: bookID),
           await isCurrent(stored, sourceID: sourceID, directCandidates: candidateURLs, repository: cacheRepository) {
            return stored
        }
        guard let entry = await cachedChapterListEntry(
            sourceID: sourceID,
            candidateURLs: candidateURLs,
            chapterURL: chapterURL,
            repository: cacheRepository
        ) else { return nil }
        let chapters = ReaderCatalogOrder.normalize(entry.chapters)
        let summary = BookshelfCatalogSummary(
            bookID: bookID,
            sourceID: sourceID,
            cacheChapterListURL: entry.chapterListURL,
            cacheFetchedAt: entry.fetchedAt.timeIntervalSince1970,
            chapterCount: chapters.count,
            latestChapterTitle: chapters.last?.title,
            catalogURL: Self.catalogURL(in: chapters)
        )
        try? await cacheRepository.saveBookshelfCatalogSummary(summary)
        return summary
    }

    /// 摘要仍有效：来源一致、它取自的缓存行抓取时间没变；并且详情地址若已有直查能命中的目录行，
    /// 那一行就是摘要用的那一行（原逻辑直查优先，不能被更早的同源查找结果顶替）。
    private func isCurrent(
        _ stored: BookshelfCatalogSummary,
        sourceID: String,
        directCandidates: [String],
        repository: any CacheRepositoryProtocol
    ) async -> Bool {
        guard stored.sourceID == sourceID,
              let fetchedAts = try? await repository.chapterListFetchedAt(
                sourceID: sourceID, chapterListURL: stored.cacheChapterListURL
              ),
              fetchedAts.contains(where: { abs($0 - stored.cacheFetchedAt) < 0.001 }) else { return false }
        let storedKey = normalizedChapterURLMatchText(stored.cacheChapterListURL)
        for candidate in directCandidates {
            // 同一个目录刚通过时间戳校验，无需再读一次。
            if candidate == stored.cacheChapterListURL { return true }
            guard let rows = try? await repository.chapterListFetchedAt(sourceID: sourceID, chapterListURL: candidate),
                  !rows.isEmpty else { continue }
            return normalizedChapterURLMatchText(candidate) == storedKey
        }
        return true
    }

    private static func directCatalogCandidates(detailURL: String?, bookID: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for candidateURL in [detailURL, ReadingDataHealth.detailURL(from: bookID)] {
            guard let candidateURL = candidateURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !candidateURL.isEmpty,
                  seen.insert(normalizedChapterURLMatchText(candidateURL)).inserted else { continue }
            result.append(candidateURL)
        }
        return result
    }

    private func cachedChapterListEntry(
        sourceID: String,
        candidateURLs: [String],
        chapterURL: String,
        repository: any CacheRepositoryProtocol
    ) async -> ChapterListCacheEntry? {
        for candidateURL in candidateURLs {
            if let cached = try? await repository.fetchChapterList(
                sourceID: sourceID,
                chapterListURL: candidateURL
            ), !cached.chapters.isEmpty {
                return cached
            }
        }
        if let cached = try? await repository.fetchChapterListContaining(
            sourceID: sourceID,
            chapterURL: chapterURL
        ), !cached.chapters.isEmpty {
            return cached
        }
        return nil
    }

    /// 书架行的完整缓存目录（开书、漫画目录用）：按摘要记下的缓存行读一份，排序归一化后返回。
    /// 没有摘要（测试替身、旧数据）时按原路径查找。
    func cachedChapters(for item: BookshelfItemViewData) async -> [ChapterItem]? {
        guard let cacheRepository else { return nil }
        if let stored = try? await cacheRepository.fetchBookshelfCatalogSummary(bookID: item.bookID),
           stored.sourceID == item.sourceID,
           let cached = try? await cacheRepository.fetchChapterList(
               sourceID: item.sourceID, chapterListURL: stored.cacheChapterListURL
           ), !cached.chapters.isEmpty {
            return ReaderCatalogOrder.normalize(cached.chapters)
        }
        guard let entry = await cachedChapterListEntry(
            sourceID: item.sourceID,
            candidateURLs: Self.directCatalogCandidates(detailURL: item.detailURL, bookID: item.bookID),
            chapterURL: item.chapterURL,
            repository: cacheRepository
        ) else { return nil }
        return ReaderCatalogOrder.normalize(entry.chapters)
    }

    /// 刷新目录、开书时用的目录地址：取章节 detailUrl 里第一个可信、且不是章节自身地址的那个。
    static func catalogURL(in chapters: [ChapterItem]) -> String? {
        chapters.lazy.compactMap { chapter -> String? in
            guard let candidate = ReadingDataHealth.trustedChapterListURL(chapter.detailUrl),
                  !ReadingDataHealth.urlsMatch(candidate, chapter.url) else { return nil }
            return candidate
        }.first
    }

    private struct BookshelfEntryParts {
        let sourceID: String
        let detailURL: String?
    }

    private struct BookshelfEnrichment: Sendable {
        let index: Int
        let item: BookshelfItemViewData
    }
}

/// One lookup (including misses) per alias per load. No cache survives source edits.
private actor BookshelfSourceTypeLookup {
    let repository: SourceRepositoryProtocol?
    private var tasks: [String: Task<String?, Never>] = [:]
    init(repository: SourceRepositoryProtocol?) { self.repository = repository }
    func value(alias: String) async -> String? {
        if let task = tasks[alias] { return await task.value }
        let task = Task { [repository] in try? await repository?.fetchSourceType(alias: alias) }
        tasks[alias] = task
        return await task.value
    }
}
