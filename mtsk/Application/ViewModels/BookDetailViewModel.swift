//
//  BookDetailViewModel.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Combine
import Foundation

@MainActor
final class BookDetailViewModel: ObservableObject {
    @Published private(set) var detail: BookDetailModel?
    @Published private(set) var report: SourceRunReport?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var accessFailure: SourceAccessFailure?
    @Published private(set) var isInBookshelf = false
    /// 本地书详情模式：网络书源相关的操作都会绕开，数据取自 `LocalBookLibrary`。
    @Published private(set) var localBook: LocalBook?
    @Published private(set) var pdfCatalogFailed = false
    let localLibrary: LocalBookLibrary?

    var isLocalBook: Bool { localBook != nil }

    /// Use list metadata for the header while the detail request is pending.
    var displayDetail: BookDetailModel? {
        let base = detail ?? (errorMessage == nil ? fallbackDetail() : nil)
        guard !isLocalBook, let base, let customIntro = bookExtra?.customIntro else { return base }
        return base.replacingDescription(customIntro)
    }

    var currentSourceID: String {
        detail?.sourceID ?? item.sourceID
    }
    @Published private(set) var availableSources: [AlternativeSource] = []
    @Published private(set) var isLoadingSources = false
    @Published private(set) var sourceSearchProgress: CandidateSearchProgress?
    @Published private(set) var sourceSearchErrorMessage: String?
    @Published private(set) var retryingSourceID: String?
    private let candidateSearchRunner = AlternativeSourceSearchRunner()
    private var sourceSearchID: UUID?
    private var sessionDisabledSourceIDs: Set<String> = []
    @Published private(set) var currentProgress: ReadingProgressEntry?
    @Published private(set) var bookExtra: BookExtraEntry?
    private var bookshelfStatusRequestID: UUID?
    @Published private(set) var currentSourceType: String
    @Published private(set) var readingModeOverride: BookReadingModeOverride
    @Published private(set) var chapterListViewModel: ChapterListViewModel?
    @Published private(set) var isBookshelfActionRunning = false
    @Published private(set) var bookID: String
    @Published var sourceSwitchConflict: SourceSwitchConflict?
    /// 最近一次换源提交成功的结果（漫画阅读器据此重建新源 session；
    /// 文字/目录入口暂不消费，仅详情数据已通过 applyCommitResult 更新）。
    @Published private(set) var lastCompletedSwitch: PreparedSourceSwitch?

    let item: SearchBookItem
    let fetchChapterListUseCase: FetchChapterListUseCase
    let fetchChapterContentUseCase: FetchChapterContentUseCase
    let saveReadingProgressUseCase: SaveReadingProgressUseCase
    let progressRepository: any ProgressRepositoryProtocol
    let bookExtraRepository: any BookExtraRepositoryProtocol

    let searchBooksUseCase: SearchBooksUseCase
    let fetchBookDetailUseCase: FetchBookDetailUseCase
    let switchBookSourceUseCase: SwitchBookSourceUseCase
    /// 漫画进度仓：换源准备阶段读取**最新**漫画章节身份（general currentProgress
    /// 可能是进详情时的旧快照，且 comic 迁移仓库不搬漫画行）。
    let comicProgressRepository: (any ComicReadingProgressRepositoryProtocol)?
    let commitPreparedSourceSwitchUseCase: any CommitPreparedSourceSwitchUseCaseProtocol
    @Published private(set) var isSwitchingSource: Bool = false
    private var sourceSwitchOperationID: UUID?
    private(set) var sourceRepository: SQLiteSourceRepository
    private let removeBookFromBookshelfUseCase: RemoveBookFromBookshelfUseCase
    /// Set by factories with container access; detail failures land in
    /// exports when present.
    private let appLogger: AppLogger?
    private let sourceDefaultTypeLookup: (@Sendable (String) async -> String?)?
    private let readingModeOverrideStore: BookReadingModeOverrideStore
    private let runtimeKindStore: BookRuntimeKindStore
    private var readingModeResolutionVersion: UInt64 = 0
    private var chapterListViewModelKey: String?
    private var chapterListPrefetchTask: Task<Void, Never>?
    private var hasLoadedRemoteDetail = false
    /// 本次打开是否先用过书架详情快照（快照不含 infoHtml/tocHtml）。
    private var restoredCachedDetail = false

    init(
        item: SearchBookItem,
        searchBooksUseCase: SearchBooksUseCase,
        fetchBookDetailUseCase: FetchBookDetailUseCase,
        fetchChapterListUseCase: FetchChapterListUseCase,
        fetchChapterContentUseCase: FetchChapterContentUseCase,
        saveReadingProgressUseCase: SaveReadingProgressUseCase,
        progressRepository: any ProgressRepositoryProtocol,
        bookExtraRepository: any BookExtraRepositoryProtocol,
        removeBookFromBookshelfUseCase: RemoveBookFromBookshelfUseCase,
        sourceRepository: SQLiteSourceRepository,
        switchBookSourceUseCase: SwitchBookSourceUseCase? = nil,
        commitPreparedSourceSwitchUseCase: any CommitPreparedSourceSwitchUseCaseProtocol,
        preferredBookID: String? = nil,
        appLogger: AppLogger? = nil,
        comicProgressRepository: (any ComicReadingProgressRepositoryProtocol)? = nil,
        localBook: LocalBook? = nil,
        localLibrary: LocalBookLibrary? = nil,
        readingModeOverrideStore: BookReadingModeOverrideStore? = nil,
        runtimeKindStore: BookRuntimeKindStore? = nil,
        sourceDefaultTypeLookup: (@Sendable (String) async -> String?)? = nil
    ) {
        let isLocal = localBook != nil
        let resolvedBookID = localBook?.detailBookID ?? trimmedNonEmptyString(preferredBookID) ?? item.id
        let initialURLs: [String?] = [item.detailUrl, item.url]
        let resolvedOverrideStore = readingModeOverrideStore ?? .shared
        let resolvedRuntimeKindStore = runtimeKindStore ?? .shared
        let initialOverride = isLocal ? BookReadingModeOverride.auto : resolvedOverrideStore.mode(
            sourceID: item.sourceID,
            bookID: resolvedBookID,
            urls: initialURLs
        )
        self.item = item
        self.bookID = resolvedBookID
        self.readingModeOverrideStore = resolvedOverrideStore
        self.runtimeKindStore = resolvedRuntimeKindStore
        self.sourceDefaultTypeLookup = sourceDefaultTypeLookup
        self.readingModeOverride = initialOverride
        self.localBook = localBook
        self.localLibrary = localLibrary
        self.currentSourceType = isLocal ? "text" : (resolvedRuntimeKindStore.sourceType(
            sourceID: item.sourceID,
            bookID: resolvedBookID,
            urls: initialURLs
        ) ?? item.sourceType ?? "text")
        self.searchBooksUseCase = searchBooksUseCase
        self.fetchBookDetailUseCase = fetchBookDetailUseCase
        self.fetchChapterListUseCase = fetchChapterListUseCase
        self.fetchChapterContentUseCase = fetchChapterContentUseCase
        self.saveReadingProgressUseCase = saveReadingProgressUseCase
        self.progressRepository = progressRepository
        self.bookExtraRepository = bookExtraRepository
        self.removeBookFromBookshelfUseCase = removeBookFromBookshelfUseCase
        self.sourceRepository = sourceRepository
        self.switchBookSourceUseCase = switchBookSourceUseCase ?? SwitchBookSourceUseCase(
            fetchBookDetailUseCase: fetchBookDetailUseCase,
            fetchChapterListUseCase: fetchChapterListUseCase,
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            searchBooksUseCase: searchBooksUseCase,
            sourceRepository: sourceRepository,
            appLogger: appLogger ?? fetchChapterListUseCase.logger
        )
        self.commitPreparedSourceSwitchUseCase = commitPreparedSourceSwitchUseCase
        self.appLogger = appLogger
        self.comicProgressRepository = comicProgressRepository

        if let localBook {
            let localDetail = localBook.detailModel
            let progress = localBook.detailProgressEntry
            self.detail = localDetail
            self.currentProgress = progress
            self.isInBookshelf = true
            prepareChapterListViewModel(
                for: localDetail,
                initialChapters: localBook.detailChapters,
                initialProgress: progress
            )
        }
    }

    deinit {
        chapterListPrefetchTask?.cancel()
    }

    var supportsTextReader: Bool {
        normalizedSourceType(currentSourceType) == "text"
    }

    var supportsAudioPlayer: Bool {
        normalizedSourceType(currentSourceType) == "audio"
    }

    var supportsVideoReader: Bool {
        normalizedSourceType(currentSourceType) == "video"
    }

    /// 漫画阅读器支持：详情层的 "image" 与书架层的 "comic" 在此统一。
    var supportsComicReader: Bool {
        BookSourceKind.isComic(normalizedSourceType(currentSourceType))
    }

    var currentSourceTypeLabel: String {
        switch normalizedSourceType(currentSourceType) {
        case "text":
            return "文字"
        case "image":
            return "漫画/图片"
        case "audio":
            return "音频"
        case "video":
            return "视频"
        case "file":
            return "文件"
        default:
            return "未知"
        }
    }

    var unsupportedReaderMessage: String? {
        guard !supportsTextReader, !supportsAudioPlayer, !supportsComicReader, !supportsVideoReader else { return nil }
        return "当前书源是\(currentSourceTypeLabel)源，iOS 暂不支持此类阅读。"
    }

    private(set) var hasTextCatalogFailure = false

    func makeReaderViewModel(startingAt requested: ChapterItem? = nil) async -> ReaderViewModel? {
        guard !isLocalBook else { return nil }
        hasTextCatalogFailure = false
        guard supportsTextReader else { return nil }
        guard let detail = detail else { return nil }
        let trace = appLogger.map { ReaderOpeningTrace(logger: $0) }
        trace?.mark("entry")
        let seed = await buildReaderSeed(
            for: detail,
            loadChapterListImmediately: true,
            allowCachedProgress: requested == nil
        )
        trace?.mark("seedReady", count: seed.chapters.count)
        guard !Task.isCancelled else { return nil }
        guard !seed.isBlocked else {
            hasTextCatalogFailure = true
            accessFailure = SourceAccessFailure.from(seed.tocError)
            errorMessage = seed.blockedMessage(action: "阅读")
            return nil
        }
        accessFailure = nil
        let startChapter = requested.flatMap { pick in
            seed.chapters.first { $0.id == pick.id || chapterURLMatches($0.url, pick.url) } ?? pick
        } ?? seed.chapter
        let initialCatalog: ChapterCatalogSnapshot?
        if let prepared = seed.catalogSnapshot {
            initialCatalog = prepared
        } else {
            initialCatalog = try? await ChapterCatalogSnapshot.prepare(
                chapters: seed.chapters.isEmpty ? [startChapter] : seed.chapters)
        }
        guard let initialCatalog, !Task.isCancelled else { return nil }
        return ReaderViewModel(
            bookID: bookID,
            bookTitle: detail.displayTitle,
            bookAuthor: detail.author,
            bookCoverURL: detail.cover,
            bookCoverLocalPath: customCoverLocalPath,
            bookDetailURL: detail.url ?? item.detailUrl,
            chapterListURL: resolvedChapterListURL(for: detail),
            chapter: startChapter,
            chapters: seed.chapters,
            initialCatalogSnapshot: initialCatalog,
            chapterListLoader: seed.chapterListLoader,
            initialCatalogNeedsRefresh: ["cached-progress", "catalog-progress", "opening-snapshot"].contains(seed.origin),
            catalogBookContext: legadoBookContext(from: detail, url: resolvedChapterListURL(for: detail)),
            openingTrace: trace,
            searchBooksUseCase: searchBooksUseCase,
            fetchBookDetailUseCase: fetchBookDetailUseCase,
            fetchChapterListUseCase: fetchChapterListUseCase,
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            saveReadingProgressUseCase: saveReadingProgressUseCase,
            progressRepository: progressRepository,
            bookExtraRepository: bookExtraRepository,
            restoreSavedProgress: requested == nil,
            initialTocHTML: detail.tocHtml ?? detail.infoHtml,
            isPersistedBookshelfEntry: isInBookshelf,
            switchBookSourceUseCase: switchBookSourceUseCase,
            commitPreparedSourceSwitchUseCase: commitPreparedSourceSwitchUseCase
        )
    }

    func makeAudioPlayerViewModel(startingAt requested: ChapterItem? = nil) async -> AudioBookPlayerViewModel? {
        guard !isLocalBook else { return nil }
        guard supportsAudioPlayer else { return nil }
        guard let detail = detail else { return nil }
        let seed = await buildReaderSeed(for: detail, loadChapterListImmediately: true)
        guard !seed.isBlocked else {
            accessFailure = SourceAccessFailure.from(seed.tocError)
            errorMessage = seed.blockedMessage(action: "听书")
            return nil
        }
        accessFailure = nil
        let startChapter = requested.flatMap { pick in
            seed.chapters.first { $0.id == pick.id || $0.url == pick.url } ?? pick
        } ?? seed.chapter
        return AudioBookPlayerViewModel(
            bookID: bookID,
            bookTitle: detail.displayTitle,
            bookAuthor: detail.author,
            bookCoverURL: detail.cover,
            bookCoverLocalPath: customCoverLocalPath,
            bookDetailURL: detail.url ?? item.detailUrl,
            chapter: startChapter,
            chapters: seed.chapters,
            chapterListLoader: { try await seed.chapterListLoader(false, nil) },
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            saveReadingProgressUseCase: saveReadingProgressUseCase,
            progressRepository: progressRepository,
            isPersistedBookshelfEntry: isInBookshelf,
            diagnosticLogger: appLogger
        )
    }

    /// 视频：选集就是目录，每集正文给播放地址。目录取不到也进原生播放页，由它显示原因、重试或改用网页播放。
    func makeVideoPlayerViewModel(webFallback: VideoReaderRoute?, startingAt requested: ChapterItem? = nil) async -> VideoPlayerViewModel? {
        guard !isLocalBook else { return nil }
        guard supportsVideoReader, let detail else { return nil }
        let seed = await buildReaderSeed(for: detail, loadChapterListImmediately: true)
        let startChapter = requested.flatMap { pick in seed.chapters.first { $0.id == pick.id } } ?? seed.chapter
        let resolver = ResolveVideoStreamUseCase(
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            sourceRepository: sourceRepository
        )
        return VideoPlayerViewModel(
            bookID: bookID,
            bookTitle: detail.displayTitle,
            bookAuthor: detail.author,
            bookCoverURL: detail.cover,
            bookDetailURL: detail.url ?? item.detailUrl,
            sourceName: detail.sourceName,
            chapter: startChapter,
            chapters: seed.isBlocked ? [] : seed.chapters,
            chapterListLoader: { try await seed.chapterListLoader(false, nil) },
            webFallback: webFallback,
            saveReadingProgressUseCase: saveReadingProgressUseCase,
            isPersistedBookshelfEntry: isInBookshelf,
            resolveStream: { chapter, next, context, refresh in
                try await resolver.execute(chapter: chapter, nextChapterURL: next, bookContext: context, forceRefresh: refresh)
            }
        )
    }

    /// 漫画启动上下文：目录描述（过滤卷）+ 书籍身份。起始位置由装配层按
    /// 漫画进度重定位，失败/空目录返回 nil 并设置 errorMessage。
    func makeComicLaunchContext(startingAt requested: ChapterItem? = nil) async -> ComicLaunchContext? {
        guard !isLocalBook else { return nil }
        guard supportsComicReader else { return nil }
        guard let detail = detail else { return nil }
        let seed = await buildReaderSeed(for: detail, loadChapterListImmediately: true)
        guard !seed.isBlocked else {
            accessFailure = SourceAccessFailure.from(seed.tocError)
            errorMessage = seed.blockedMessage(action: "看漫画")
            return nil
        }
        accessFailure = nil
        let descriptors = seed.chapters
            .filter { !$0.isVolume }
            .map {
                ComicChapterDescriptor(
                    chapter: $0,
                    bookURL: detail.url ?? item.detailUrl,
                    tocURL: detail.chapterListUrl
                )
            }
        guard !descriptors.isEmpty else {
            errorMessage = "漫画目录为空，无法开始阅读"
            return nil
        }
        return ComicLaunchContext(
            bookID: bookID,
            title: detail.displayTitle,
            author: detail.author,
            coverURL: detail.cover,
            sourceID: detail.sourceID,
            bookURL: detail.url ?? item.detailUrl,
            tocURL: detail.chapterListUrl,
            chapters: descriptors,
            requestedStart: requested.map { ComicNavigationTarget(chapterIndex: $0.index, pageIndex: 0) }
        )
    }

    /// 漫画/视频详情页「查看所有目录」：章节或选集列表，点选后从该项开始。
    /// 失败返回 `.failure(提示文案)`，与开始阅读的拦截文案一致。
    func loadMediaCatalog() async -> Result<[ChapterItem], MediaCatalogError> {
        if isLocalBook {
            return .success(chapterListViewModel?.chapters ?? [])
        }
        guard supportsComicReader || supportsVideoReader, let detail else {
            return .failure(MediaCatalogError(message: unsupportedReaderMessage ?? "当前书源类型暂不支持目录阅读。"))
        }
        let seed = await buildReaderSeed(for: detail, loadChapterListImmediately: true)
        if seed.tocError is CancellationError { return .failure(MediaCatalogError(message: "已取消")) }
        var items = seed.isBlocked ? [] : seed.chapters
        // The seed may be only the progressive opening prefix; the sheet
        // needs every chapter, so read the full catalog through its loader.
        if !items.isEmpty, let full = try? await seed.chapterListLoader(false, nil), full.count > items.count {
            items = full
        }
        guard !items.isEmpty else {
            accessFailure = SourceAccessFailure.from(seed.tocError)
            return .failure(MediaCatalogError(message: seed.blockedMessage(action: supportsVideoReader ? "播放" : "看漫画")))
        }
        accessFailure = nil
        return .success(items)
    }

    func load() async {
        guard !isLocalBook else {
            syncLocalBookSnapshot()
            return
        }
        hasTextCatalogFailure = false
        // 书架书先展示本地详情快照，网络刷新在后台进行，避免从书架进入时白屏等待。
        if detail == nil {
            await restoreCachedDetailIfAvailable()
        }
        isLoading = true
        errorMessage = nil
        accessFailure = nil
        defer { isLoading = false }

        do {
            if isBookWorldPlaceholderURL(item.detailUrl) {
                detail = fallbackDetail()
                await updateCurrentSourceType(sourceID: item.sourceID)
                errorMessage = "这个分类结果缺少详情链接，暂时只能展示列表信息。"
                await checkBookshelfStatus()
                return
            }
            // A hung detail rule (slow host, saturated lanes during a batch
            // check, waitsForConnectivity) must never spin the page forever:
            // cap the wait and fall through to the retryable error state.
            let useCase = fetchBookDetailUseCase
            let sourceID = item.sourceID
            let detailURL = item.detailUrl
            let book = legadoBookContext(from: item)
            let output = try await withDetailTimeout(seconds: 30) {
                try await useCase.execute(
                    sourceID: sourceID,
                    detailURL: detailURL,
                    book: book
                )
            }
            detail = mergedDetail(output.0)
            appLogger?.log(
                "[detail.stage] stage=detailMerged sourceID=\(item.sourceID) hasChapterListURL=\(!(detail?.chapterListUrl?.isEmpty ?? true))",
                category: .diagnostic,
                level: .info,
                storeInMemory: false
            )
            hasLoadedRemoteDetail = true
            report = output.1
            await checkBookshelfStatus()
            appLogger?.log(
                "[detail.stage] stage=bookshelfChecked sourceID=\(item.sourceID) inBookshelf=\(isInBookshelf)",
                category: .diagnostic,
                level: .info,
                storeInMemory: false
            )
            if let detail {
                let cachedList = chapterListViewModel
                let replacesCachedCatalog = restoredCachedDetail && cachedList.map { $0.detail != detail } == true
                let previousChapters = cachedList?.chapters
                let previousCatalog = cachedList?.catalogSnapshot
                if replacesCachedCatalog {
                    // 快照里的详情不含原始 HTML；联网补全后重建目录视图，避免目录规则缺上下文。
                    chapterListViewModelKey = nil
                }
                restoredCachedDetail = false
                await updateCurrentSourceType(sourceID: detail.sourceID)
                prepareChapterListViewModel(
                    for: detail,
                    initialChapters: replacesCachedCatalog ? previousChapters : nil,
                    initialCatalogSnapshot: replacesCachedCatalog ? previousCatalog : nil,
                    initialProgress: currentProgress
                )
                if replacesCachedCatalog, let list = chapterListViewModel {
                    // 旧目录只用于维持页面稳定，新实例仍要用补全后的详情重新加载目录。
                    prefetchPreparedChapterList(list, reloadSeededCatalog: true)
                }
                backfillShelfMetadata(from: detail)
                await persistCachedDetailSnapshot(detail)
            }
        } catch is CancellationError {
            // View disappeared (.task cancelled): leave detail/error untouched
            // so a later retry starts clean instead of flashing "cancelled".
            return
        } catch {
            // 联网失败时保留已经展示的本地快照，不要退回占位详情。
            if detail == nil { detail = fallbackDetail() }
            await updateCurrentSourceType(sourceID: item.sourceID)
            await checkBookshelfStatus()
            if let detail {
                prepareChapterListViewModel(for: detail, initialProgress: currentProgress)
            }
            accessFailure = SourceAccessFailure.from(error)
            errorMessage = error.localizedDescription
            appLogger?.log(
                "book detail load failed: bookID=\(bookID) sourceID=\(item.sourceID) error=\(error.localizedDescription)",
                category: .source,
                level: .error
            )
        }
    }

    /// 登录恢复入口：若远端详情尚未成功加载则重拉详情，否则重拉当前目录以确认授权生效。
    @discardableResult
    func reloadAfterAuthentication() async -> Bool {
        guard !isLocalBook else { return false }
        if !hasLoadedRemoteDetail {
            await load()
            return hasLoadedRemoteDetail && errorMessage == nil
        }
        guard let detail else { return false }
        accessFailure = nil
        errorMessage = nil
        let seed = await buildReaderSeed(for: detail, loadChapterListImmediately: true)
        if seed.isBlocked {
            accessFailure = SourceAccessFailure.from(seed.tocError)
            let action = supportsVideoReader ? "播放" : (supportsComicReader ? "看漫画" : (supportsAudioPlayer ? "听书" : "阅读"))
            errorMessage = seed.blockedMessage(action: action)
            return false
        }
        prepareChapterListViewModel(
            for: detail,
            initialChapters: seed.chapters,
            initialCatalogSnapshot: seed.catalogSnapshot,
            initialProgress: currentProgress,
            isPersistedBookshelfEntry: isInBookshelf
        )
        return true
    }

    @discardableResult
    func addToBookshelf(destination: BookshelfShelfSelection? = nil) async -> Bool {
        guard !isLocalBook else { return false }
        guard let detail = detail else {
            errorMessage = "书籍详情还在加载，请稍后再加入书架。"
            return false
        }
        guard !isBookshelfActionRunning else { return false }
        isBookshelfActionRunning = true
        defer { isBookshelfActionRunning = false }

        do {
            let seed = await buildReaderSeed(for: detail)
            let updatedAt = Date()
            // Promote an existing (possibly transient) progress row: keep its
            // saved chapter, offset, and locator, only flipping the shelf flag.
            // Writing zeros here would silently reset the user's position.
            let existing: ReadingProgressEntry?
            if let currentProgress {
                existing = currentProgress
            } else {
                existing = try? await progressRepository.fetch(bookID: bookID)
            }
            let initialChapter: ChapterItem
            let initialOffset: Double
            let initialLocator: ReaderLocator?
            if let existing {
                initialChapter = ChapterItem(
                    sourceID: detail.sourceID,
                    title: existing.chapterTitle,
                    url: existing.chapterURL,
                    index: existing.locator?.chapterIndex ?? 0
                )
                initialOffset = existing.offset
                initialLocator = existing.locator
            } else {
                initialChapter = bookshelfInitialChapter(from: seed.chapter, detail: detail)
                initialOffset = 0
                initialLocator = ReaderLocator.legacy(
                    bookID: bookID,
                    sourceID: detail.sourceID,
                    chapterID: initialChapter.id,
                    chapterURL: initialChapter.url,
                    chapterTitle: initialChapter.title,
                    chapterIndex: initialChapter.index,
                    offset: 0,
                    updatedAt: updatedAt
                )
            }
            let entry = try await saveReadingProgressUseCase.buildEntry(
                bookID: bookID,
                bookTitle: detail.displayTitle,
                bookAuthor: detail.author,
                coverURL: detail.cover,
                chapterURL: initialChapter.url,
                chapterTitle: initialChapter.title,
                offset: initialOffset,
                locator: initialLocator,
                isInBookshelf: true,
                updatedAt: updatedAt,
                shouldCacheCover: true
            )
            switch destination {
            case .custom(let groupID):
                try await progressRepository.saveToBookshelf(entry, groupID: groupID)
            case .primary:
                try await progressRepository.saveToBookshelf(entry, groupID: nil)
            case nil:
                try await progressRepository.save(entry)
                try await ensureBookExtraExists()
            }
            await checkBookshelfStatus()
            await persistCachedDetailSnapshot(detail)
            postBookshelfDidChange(.bookUpserted(bookID: bookID))
            return true
        } catch {
            errorMessage = "加入书架失败：\(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func removeFromBookshelf() async -> Bool {
        guard !isLocalBook else { return false }
        guard detail != nil else {
            errorMessage = "书籍详情还在加载，请稍后再移出书架。"
            return false
        }
        guard !isBookshelfActionRunning else { return false }
        isBookshelfActionRunning = true
        defer { isBookshelfActionRunning = false }

        do {
            try await removeBookFromBookshelfUseCase.execute(bookID: bookID, catalogURL: detail?.chapterListUrl)
            bookshelfStatusRequestID = nil
            currentProgress = nil
            bookExtra = nil
            isInBookshelf = false
            postBookshelfDidChange(.bookRemoved(bookID: bookID))
            return true
        } catch {
            errorMessage = "移出书架失败：\(error.localizedDescription)"
            return false
        }
    }

    func setStopUpdate(_ value: Bool) async {
        guard !isLocalBook else { return }
        guard isInBookshelf else { return }
        do {
            let updated = try await bookExtraRepository.update(bookID: bookID) {
                $0.stopUpdate = value
                $0.lastCheckTime = Date()
            }
            bookExtra = updated
        } catch {
            errorMessage = "更新书架设置失败：\(error.localizedDescription)"
        }
    }

    var customCoverLocalPath: String? {
        if let localBook { return localBook.detailCoverLocalPath }
        guard let name = bookExtra?.customCover,
              let url = BookCustomCoverFiles.url(for: name),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url.path
    }

    func renameLocalBook(to title: String) async throws {
        try await editLocalBook(title: title, coverData: nil)
    }

    func updateLocalIntroduction(_ text: String) async throws {
        guard let localLibrary, let localBook else { throw LocalBookImportError.invalid("书籍已不存在。") }
        try await localLibrary.updateIntroduction(id: localBook.id, text: text)
        syncLocalBookSnapshot()
    }

    func updateLocalBookInfo(title: String, author: String, tags: [String]?, introduction: String?) async throws {
        guard let localLibrary, let localBook else { throw LocalBookImportError.invalid("书籍已不存在。") }
        try await localLibrary.updateInfo(
            id: localBook.id,
            title: title,
            author: author,
            tags: tags,
            introduction: introduction
        )
        syncLocalBookSnapshot()
    }

    /// 在线书把用户修改的简介保存在书架扩展资料中；清空后记录为空串，不再回退到书源简介。
    func updateOnlineIntroduction(_ text: String) async throws {
        guard !isLocalBook else { throw LocalBookImportError.invalid("当前书籍不是在线书。") }
        guard isInBookshelf else { throw LocalBookImportError.invalid("请先将书籍加入书架。") }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : text
        let expectedBookID = bookID
        let updated = try await bookExtraRepository.update(bookID: expectedBookID) { entry in
            entry.customIntro = value
        }
        guard bookID == expectedBookID else { return }
        bookExtra = updated
    }

    func applyMatchedLocalInfo(from item: SearchBookItem, coverData: Data?) async throws {
        let detail: BookDetailModel?
        do {
            let result = try await fetchBookDetailUseCase.execute(
                sourceID: item.sourceID, detailURL: item.detailUrl, book: legadoBookContext(from: item)
            )
            detail = result.0.filled(from: item)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // 有些书源只在搜索结果中提供书籍信息。
            detail = nil
        }
        try Task.checkCancellation()
        // 书源常把缺失字段解析成空串，按「第一个非空值」回退，避免空串盖掉搜索结果里的信息。
        func firstNonEmpty(_ values: [String?]) -> String? {
            values.compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        let author = SearchBookCoversUseCase.isUnknownAuthor(detail?.author)
            ? firstNonEmpty([item.author])
            : firstNonEmpty([detail?.author, item.author])
        let title = firstNonEmpty([detail?.displayTitle, item.bookName])
        guard let info = LocalBookMatchedInfo(
            title: title,
            author: author,
            category: firstNonEmpty([detail?.category, item.category]),
            introduction: firstNonEmpty([detail?.desc, item.desc])
        ) else {
            throw LocalBookImportError.invalid(
                coverData == nil
                    ? "未获取到可用的书名、作者或简介信息，请选择其他结果。"
                    : "未获取到书籍信息，请选择其他封面或关闭「匹配信息」。"
            )
        }
        try await editLocalBook(title: info.title, coverData: coverData, removeCustomCover: false, matchedInfo: info)
    }

    private func editLocalBook(title: String?, coverData: Data?, removeCustomCover: Bool = false,
                               matchedInfo: LocalBookMatchedInfo? = nil) async throws {
        guard let localLibrary, let localBook,
              let book = localLibrary.books.first(where: { $0.id == localBook.id }) else {
            throw LocalBookImportError.invalid("书籍已不存在。")
        }
        try await localLibrary.edit(id: book.id, title: title ?? book.title,
                                     coverData: coverData, removeCustomCover: removeCustomCover, matchedInfo: matchedInfo)
        syncLocalBookSnapshot()
    }

    /// 传入 nil 仅清除自定义封面，保留书源或本地文件自带的封面。
    func updateCustomCover(_ coverData: Data?) async throws {
        if isLocalBook {
            try await editLocalBook(title: nil, coverData: coverData, removeCustomCover: coverData == nil)
            return
        }
        guard isInBookshelf else { throw LocalBookImportError.invalid("请先将书籍加入书架。") }
        try await EditBookshelfBookUseCase(repository: bookExtraRepository)
            .execute(bookID: bookID, title: nil, coverData: coverData, removeCustomCover: coverData == nil)
        bookExtra = try await bookExtraRepository.fetch(bookID: bookID)
    }

    @discardableResult
    func switchToSource(_ source: AlternativeSource) async -> Bool {
        guard !isLocalBook else { return false }
        guard !isSwitchingSource, sourceSwitchConflict == nil else { return false }
        guard let currentDetail = detail else { return false }
        isSwitchingSource = true
        let operationID = UUID()
        sourceSwitchOperationID = operationID
        let initialBookID = bookID
        let initialSourceID = currentDetail.sourceID
        errorMessage = nil
        defer {
            if sourceSwitchOperationID == operationID {
                isSwitchingSource = false
                sourceSwitchOperationID = nil
            }
        }

        do {
            // 漫画（P1）：currentChapter=nil 会让 mapChapter 直接回退第一章
            //（连 currentChapterIndex 都不看）。用最新漫画进度构造章节身份，
            // 页码随 currentOffset 传入，映射结果经 switchedContext(fallbackStart)
            // 传给新会话（迁移仓库不搬漫画行，新 bookID 查不到进度行）。
            var chapterForMapping: ChapterItem?
            var mappingIndex: Int? = currentProgress?.locator?.chapterIndex
            var mappingOffset = currentProgress?.offset ?? 0.0
            if BookSourceKind.isComic(currentSourceType),
               let repo = comicProgressRepository,
               let locator = try? await repo.fetch(bookID: bookID),
               !locator.chapterURL.isEmpty {
                chapterForMapping = ChapterItem(
                    sourceID: locator.sourceID,
                    title: locator.chapterTitle,
                    url: locator.chapterURL,
                    index: locator.chapterIndex
                )
                mappingIndex = locator.chapterIndex
                mappingOffset = Double(locator.pageIndex)
            }
            // await 漫画进度读取后防 stale：操作可能已被新点击接管。
            guard !Task.isCancelled else { return false }
            guard sourceSwitchOperationID == operationID else { return false }

            let prepared = try await switchBookSourceUseCase.prepareSwitch(
                candidate: source,
                currentDetail: currentDetail,
                currentChapter: chapterForMapping,
                currentChapterIndex: mappingIndex,
                currentOffset: mappingOffset,
                precheckContent: false,
                expectedSourceType: currentSourceType
            )

            // Resolve target source type BEFORE commit so Apply phase has 0 await
            let targetSourceType = await resolveSourceType(
                sourceID: prepared.targetSourceID,
                bookID: prepared.targetBookID,
                urls: [prepared.targetDetail.chapterListUrl, prepared.targetDetail.url]
            )
            let preparedCatalog = try await ChapterCatalogSnapshot.prepare(chapters: prepared.targetChapters)

            // Pre-commit validation
            guard !Task.isCancelled else { return false }
            guard sourceSwitchOperationID == operationID else { return false }
            guard bookID == initialBookID, detail?.sourceID == initialSourceID else { return false }

            let request = SourceSwitchCommitRequest(
                previousBookID: bookID,
                previousProgress: currentProgress,
                previousExtra: bookExtra,
                prepared: prepared,
                mode: isInBookshelf ? .replaceBookshelfEntry : .transient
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
                    mode: isInBookshelf ? .replaceBookshelfEntry : .transient
                )
                self.sourceSwitchConflict = conflict
                return false
            }

            // --- APPLY PHASE: Synchronous, 0 await, 0 cancellation checks ---
            applyCommitResult(
                prepared: prepared,
                targetSourceType: targetSourceType,
                commitResult: commitResult,
                sourceID: source.sourceID,
                catalog: preparedCatalog
            )
            lastCompletedSwitch = prepared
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
        targetSourceType: String,
        commitResult: SourceSwitchCommitResult,
        sourceID: String,
        catalog: ChapterCatalogSnapshot
    ) {
        _ = nextReadingModeResolutionVersion()
        self.currentSourceType = targetSourceType
        self.detail = prepared.targetDetail
        self.bookID = prepared.targetBookID
        self.readingModeOverride = currentStoredReadingModeOverride()
        self.report = prepared.reports.first
        self.currentProgress = commitResult.targetProgress
        self.isInBookshelf = commitResult.didReplaceBookshelfEntry
        self.bookExtra = commitResult.targetExtra
        if commitResult.didReplaceBookshelfEntry {
            BookshelfChangeEvent.post(.bulkReload)
        }
        prepareChapterListViewModel(
            for: prepared.targetDetail,
            initialChapters: prepared.targetChapters,
            initialCatalogSnapshot: catalog,
            initialProgress: currentProgress,
            isPersistedBookshelfEntry: isInBookshelf
        )
        availableSources.removeAll { $0.sourceID == sourceID }
    }

    @discardableResult
    func openExistingTargetBook(_ conflict: SourceSwitchConflict) async -> Bool {
        // Same lock as switch/force: clearing the conflict re-enables source
        // selection, so a second tap must be rejected while this open runs.
        guard !isSwitchingSource else { return false }
        isSwitchingSource = true
        defer { isSwitchingSource = false }
        let operationID = UUID()
        sourceSwitchOperationID = operationID
        sourceSwitchConflict = nil
        // Read everything into locals first; shared state is only touched
        // after every await, guarded by the operation token, so a superseded
        // open can never publish stale results.
        let targetDetail = conflict.prepared.targetDetail
        let targetSourceType = await resolveSourceType(
            sourceID: conflict.prepared.targetSourceID,
            bookID: conflict.targetBookID,
            urls: [targetDetail.chapterListUrl, targetDetail.url]
        )
        guard sourceSwitchOperationID == operationID else { return false }
        let targetProgress = try? await progressRepository.fetch(bookID: conflict.targetBookID)
        guard sourceSwitchOperationID == operationID else { return false }
        let targetExtra = try? await bookExtraRepository.fetch(bookID: conflict.targetBookID)
        guard sourceSwitchOperationID == operationID else { return false }
        guard let catalog = try? await ChapterCatalogSnapshot.prepare(chapters: conflict.prepared.targetChapters),
              sourceSwitchOperationID == operationID else { return false }
        _ = nextReadingModeResolutionVersion()
        self.bookID = conflict.targetBookID
        self.detail = targetDetail
        self.currentSourceType = targetSourceType
        self.readingModeOverride = currentStoredReadingModeOverride()
        self.currentProgress = targetProgress
        self.isInBookshelf = targetProgress?.isInBookshelf == true || targetExtra != nil
        self.bookExtra = isInBookshelf ? (targetExtra ?? BookExtraEntry(bookID: conflict.targetBookID)) : nil
        prepareChapterListViewModel(
            for: targetDetail,
            initialChapters: conflict.prepared.targetChapters,
            initialCatalogSnapshot: catalog,
            initialProgress: currentProgress,
            isPersistedBookshelfEntry: isInBookshelf
        )
        availableSources.removeAll { $0.sourceID == conflict.prepared.targetSourceID }
        // 打开现有书籍同样要发布 handoff：详情已切到 B，旧漫画 Reader 必须重建，
        // 否则 SourceSwitchPage dismiss 后旧 A session 重新出现且与详情不一致。
        lastCompletedSwitch = conflict.prepared
        return true
    }

    func forceSwitchToSource(_ conflict: SourceSwitchConflict) async -> Bool {
        // Lock selection while the overwrite runs: the conflict is cleared
        // below, and without the flag a second tap could start a competing
        // switch from the same previous book.
        guard !isSwitchingSource else { return false }
        isSwitchingSource = true
        defer { isSwitchingSource = false }
        sourceSwitchConflict = nil
        let targetSourceType = await resolveSourceType(
            sourceID: conflict.prepared.targetSourceID,
            bookID: conflict.targetBookID,
            urls: [conflict.prepared.targetDetail.chapterListUrl, conflict.prepared.targetDetail.url]
        )
        let request = SourceSwitchCommitRequest(
            previousBookID: bookID,
            previousProgress: currentProgress,
            previousExtra: bookExtra,
            prepared: conflict.prepared,
            mode: conflict.mode,
            overwriteTarget: true
        )
        do {
            let preparedCatalog = try await ChapterCatalogSnapshot.prepare(chapters: conflict.prepared.targetChapters)
            let commitResult = try await commitPreparedSourceSwitchUseCase.execute(request: request)
            applyCommitResult(
                prepared: conflict.prepared,
                targetSourceType: targetSourceType,
                commitResult: commitResult,
                sourceID: conflict.prepared.targetSourceID,
                catalog: preparedCatalog
            )
            lastCompletedSwitch = conflict.prepared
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

    /// 书架里已有这本书、但封面/作者原本是空的：详情页现在有了就补上（封面下载放后台，不挡详情页）。
    private func backfillShelfMetadata(from detail: BookDetailModel) {
        guard isInBookshelf else { return }
        let useCase = BackfillShelfMetadataUseCase(
            progressRepository: progressRepository,
            bookExtraRepository: bookExtraRepository,
            saveReadingProgressUseCase: saveReadingProgressUseCase
        )
        let bookID = bookID
        let cover = detail.cover
        let author = detail.author
        Task {
            if await useCase.execute(bookID: bookID, coverURL: cover, author: author) {
                await MainActor.run { postBookshelfDidChange(.bookUpserted(bookID: bookID)) }
            }
        }
    }

    /// 从书架进入详情页时先用本地缓存的详情快照渲染，避免等待书源网络。
    private func restoreCachedDetailIfAvailable() async {
        guard detail == nil, !isBookWorldPlaceholderURL(item.detailUrl) else { return }
        await checkBookshelfStatus()
        guard !Task.isCancelled, detail == nil,
              let cached = bookExtra?.detailSnapshot,
              cached.sourceID == item.sourceID else { return }
        let restored = mergedDetail(cached)
        detail = restored
        restoredCachedDetail = true
        await updateCurrentSourceType(sourceID: restored.sourceID)
        prepareChapterListViewModel(for: restored, initialProgress: currentProgress)
    }

    /// 缓存书架书的详情快照，下次从书架进入时可直接展示。
    private func persistCachedDetailSnapshot(_ detail: BookDetailModel) async {
        guard !isLocalBook, isInBookshelf else { return }
        let snapshot = detail.displaySnapshot
        guard bookExtra?.detailSnapshot != snapshot else { return }
        let expectedBookID = bookID
        guard let updated = try? await bookExtraRepository.update(bookID: expectedBookID, { entry in
            entry.detailSnapshot = snapshot
        }), bookID == expectedBookID else { return }
        bookExtra = updated
    }

    /// 从阅读器回到详情页时重读进度：`currentProgress` 只在首次加载时读过，
    /// 漫画/视频的「查看所有目录」和继续阅读都要按最新进度来。
    func refreshReadingProgress() async {
        if isLocalBook {
            syncLocalBookSnapshot()
            return
        }
        guard detail != nil else { return }
        await checkBookshelfStatus()
    }

    func applyPDFCatalog(_ pages: [ChapterItem]?) {
        guard let book = localBook, book.format == .pdf else { return }
        guard let pages, !pages.isEmpty else { pdfCatalogFailed = true; return }
        pdfCatalogFailed = false
        chapterListViewModelKey = nil
        prepareChapterListViewModel(for: book.detailModel, initialChapters: pages, initialProgress: currentProgress)
    }

    /// 本地书的进度、标题、目录都在 `LocalBookLibrary` 里；阅读器保存进度后刷新详情页。
    private func syncLocalBookSnapshot() {
        guard let current = localBook else { return }
        let latest = localLibrary?.books.first(where: { $0.id == current.id }) ?? current
        guard latest != current else { return }
        let latestDetail = latest.detailModel
        let latestProgress = latest.detailProgressEntry
        localBook = latest
        detail = latestDetail
        currentProgress = latestProgress
        isInBookshelf = true

        if let list = chapterListViewModel {
            let catalogChanged = latest.format != .pdf && (latest.chapters != current.chapters || latest.navigation != current.navigation)
            if catalogChanged, list.detail.sourceID == latestDetail.sourceID {
                list.applyLocalCatalogUpdate(
                    detail: latestDetail,
                    chapters: latest.detailChapters,
                    progress: latestProgress
                )
            } else if list.detail != latestDetail || catalogChanged {
                chapterListViewModelKey = nil
                prepareChapterListViewModel(
                    for: latestDetail,
                    initialChapters: catalogChanged ? latest.detailChapters : list.chapters,
                    initialCatalogSnapshot: catalogChanged ? nil : list.catalogSnapshot,
                    initialProgress: latestProgress
                )
            } else {
                list.applyReadingProgress(latestProgress)
            }
        } else {
            prepareChapterListViewModel(
                for: latestDetail,
                initialChapters: latest.detailChapters,
                initialProgress: latestProgress
            )
        }
    }

    private func checkBookshelfStatus() async {
        let requestedBookID = bookID
        let requestID = UUID()
        bookshelfStatusRequestID = requestID
        do {
            let progress = try await progressRepository.fetch(bookID: requestedBookID)
            // A target whose conflict came solely from book_extra is still a
            // bookshelf book; progress alone cannot tell.
            let extra = try? await bookExtraRepository.fetch(bookID: requestedBookID)
            guard bookshelfStatusRequestID == requestID, bookID == requestedBookID else { return }
            let onBookshelf = progress?.isInBookshelf == true || extra != nil
            currentProgress = progress
            isInBookshelf = onBookshelf
            if onBookshelf {
                bookExtra = extra ?? BookExtraEntry(bookID: requestedBookID)
            } else {
                bookExtra = nil
            }
        } catch {
            guard bookshelfStatusRequestID == requestID, bookID == requestedBookID else { return }
            currentProgress = nil
            bookExtra = nil
            isInBookshelf = false
        }
    }

    private func ensureBookExtraExists() async throws {
        if try await bookExtraRepository.fetch(bookID: bookID) == nil {
            try await bookExtraRepository.update(bookID: bookID) { current in
                if current.lastCheckTime == Date(timeIntervalSince1970: 0) { current.lastCheckTime = Date() }
            }
        }
    }

    private func postBookshelfDidChange(_ event: BookshelfChangeEvent) {
        BookshelfChangeEvent.post(event)
    }

    /// 换源只需已有书籍身份和本地进度，不应等待原书源的详情网络请求。
    func loadSourceSwitchPage() async {
        guard !isLocalBook else { return }
        if detail == nil { detail = fallbackDetail() }
        await checkBookshelfStatus()
        await updateCurrentSourceType(sourceID: detail?.sourceID ?? item.sourceID)
        guard !Task.isCancelled else { return }
        await loadAvailableSources()
    }

    func loadAvailableSources(forceRefresh: Bool = false) async {
        guard !isLocalBook else { return }
        guard let detail = detail else { return }
        // 不再拿 availableSources.isEmpty 当缓存：非空结果会阻断 TTL 刷新，
        // 且 A→B 切换后 A 不在数组里导致无法切回。真缓存在 use case 层。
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
            PerfTrace.mark("switch.done", "ms=\(PerfTrace.elapsedMs(since: perfStart)) candidates=\(availableSources.count) from=detail")
        }

        do {
            let sources = try await candidateSearchRunner.run(
                useCase: switchBookSourceUseCase,
                title: detail.displayTitle,
                author: detail.author,
                currentSourceID: detail.sourceID,
                expectedSourceType: currentSourceType,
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
                        PerfTrace.mark("switch.first", "ms=\(PerfTrace.elapsedMs(since: perfStart)) completed=\(filteredProgress.completedSources) from=detail")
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
        guard let detail else { return false }
        let key = "\(bookID)|\(detail.displayTitle)|\(detail.sourceID)|\(SourceSwitchPreferences.requireAuthorMatch)"
        return await candidateSearchRunner.retrySingleSource(
            sourceID: sourceID,
            useCase: switchBookSourceUseCase,
            title: detail.displayTitle,
            author: detail.author,
            currentSourceID: detail.sourceID,
            expectedSourceType: currentSourceType,
            expectedBookKey: key,
            currentBookKey: { [weak self] in
                guard let self, let d = self.detail else { return nil }
                return "\(self.bookID)|\(d.displayTitle)|\(d.sourceID)|\(SourceSwitchPreferences.requireAuthorMatch)"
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
    private func nextReadingModeResolutionVersion() -> UInt64 {
        readingModeResolutionVersion &+= 1
        return readingModeResolutionVersion
    }

    @discardableResult
    private func applyReadingModeResolution(
        expectedMode: BookReadingModeOverride,
        sourceID: String,
        alwaysRebuildCatalog: Bool
    ) async -> Bool {
        let version = nextReadingModeResolutionVersion()
        readingModeOverride = expectedMode
        let resolved = await resolveSourceType(sourceID: sourceID)
        guard readingModeResolutionVersion == version,
              currentSourceID == sourceID,
              currentStoredReadingModeOverride() == expectedMode else {
            return false
        }
        guard alwaysRebuildCatalog || resolved != currentSourceType else {
            return true
        }
        let previousChapters = chapterListViewModel?.chapters
        let previousSnapshot = chapterListViewModel?.catalogSnapshot
        currentSourceType = resolved
        if let detail {
            chapterListViewModelKey = nil
            prepareChapterListViewModel(
                for: detail,
                initialChapters: previousChapters,
                initialCatalogSnapshot: previousSnapshot,
                initialProgress: currentProgress,
                isPersistedBookshelfEntry: isInBookshelf
            )
        }
        return true
    }

    /// 手动切换书源级阅读模式：仅写入独立 override 存储，不修改书源规则、不清除阅读进度。
    func setReadingModeOverride(_ mode: BookReadingModeOverride) async {
        guard !isLocalBook else { return }
        let sourceID = currentSourceID
        readingModeOverrideStore.set(
            mode,
            sourceID: sourceID,
            bookID: bookID,
            urls: readingModeOverrideURLs
        )
        guard await applyReadingModeResolution(
            expectedMode: mode,
            sourceID: sourceID,
            alwaysRebuildCatalog: true
        ) else {
            return
        }
        postBookshelfDidChange(.bookUpserted(bookID: bookID))
    }

    /// 响应其他页面或备份恢复造成的书源级阅读模式变化，同步存活详情页状态。
    func syncReadingModeOverrideFromStore() async {
        guard !isLocalBook else { return }
        let stored = currentStoredReadingModeOverride()
        guard stored != readingModeOverride else { return }
        _ = await applyReadingModeResolution(
            expectedMode: stored,
            sourceID: currentSourceID,
            alwaysRebuildCatalog: false
        )
    }

    private var readingModeOverrideURLs: [String?] {
        [detail?.url, item.detailUrl, item.url]
    }

    private func currentStoredReadingModeOverride() -> BookReadingModeOverride {
        readingModeOverrideStore.mode(
            sourceID: currentSourceID,
            bookID: bookID,
            urls: readingModeOverrideURLs
        )
    }

    private func resolveSourceType(
        sourceID: String,
        bookID targetBookID: String? = nil,
        urls targetURLs: [String?]? = nil
    ) async -> String {
        let resolvedBookID = targetBookID ?? bookID
        let resolvedURLs = targetURLs ?? [detail?.chapterListUrl, detail?.url, item.detailUrl, item.url]
        if let perBook = runtimeKindStore.sourceType(
            sourceID: sourceID,
            bookID: resolvedBookID,
            urls: resolvedURLs
        ) {
            return perBook
        }
        if let sourceDefaultTypeLookup {
            if let lookedUp = await sourceDefaultTypeLookup(sourceID) {
                return lookedUp
            }
        } else if let stored = try? await sourceRepository.fetchSource(alias: sourceID) {
            return stored.normalized.sourceType
        }
        if sourceID == item.sourceID {
            return item.sourceType ?? "text"
        }
        return "text"
    }

    private func updateCurrentSourceType(sourceID: String) async {
        let version = nextReadingModeResolutionVersion()
        let expectedMode = readingModeOverrideStore.mode(
            sourceID: sourceID,
            bookID: bookID,
            urls: readingModeOverrideURLs
        )
        readingModeOverride = expectedMode
        let resolved = await resolveSourceType(sourceID: sourceID)
        guard readingModeResolutionVersion == version,
              currentSourceID == sourceID,
              readingModeOverrideStore.mode(
                  sourceID: sourceID,
                  bookID: bookID,
                  urls: readingModeOverrideURLs
              ) == expectedMode else {
            return
        }
        currentSourceType = resolved
    }

    private func prepareChapterListViewModel(
        for detail: BookDetailModel,
        initialChapters: [ChapterItem]? = nil,
        initialCatalogSnapshot: ChapterCatalogSnapshot? = nil,
        initialProgress: ReadingProgressEntry? = nil,
        isPersistedBookshelfEntry: Bool? = nil
    ) {
        // 漫画同样准备目录视图模型：详情页目录卡片与目录页复用小说的同一套（InkDetailCatalogCard / ChapterListView）。
        guard supportsTextReader || supportsAudioPlayer || supportsComicReader else {
            chapterListPrefetchTask?.cancel()
            chapterListPrefetchTask = nil
            chapterListViewModel?.cancelInFlightLoad()
            chapterListViewModel = nil
            chapterListViewModelKey = nil
            return
        }
        let key = chapterListKey(for: detail)
        guard chapterListViewModelKey != key else { return }
        chapterListViewModelKey = key
        chapterListPrefetchTask?.cancel()
        chapterListPrefetchTask = nil
        chapterListViewModel?.cancelInFlightLoad()
        let resolvedIsPersisted = isPersistedBookshelfEntry ?? isInBookshelf
        let preparedViewModel = ChapterListViewModel(
            detail: detail,
            bookID: bookID,
            sourceType: currentSourceType,
            initialChapters: initialChapters,
            initialCatalogSnapshot: initialCatalogSnapshot,
            initialProgress: initialProgress,
            initialBookExtra: bookExtra,
            isPersistedBookshelfEntry: resolvedIsPersisted,
            fetchChapterListUseCase: fetchChapterListUseCase,
            searchBooksUseCase: searchBooksUseCase,
            fetchBookDetailUseCase: fetchBookDetailUseCase,
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            saveReadingProgressUseCase: saveReadingProgressUseCase,
            progressRepository: progressRepository,
            bookExtraRepository: bookExtraRepository,
            switchBookSourceUseCase: switchBookSourceUseCase,
            commitPreparedSourceSwitchUseCase: commitPreparedSourceSwitchUseCase
        )
        chapterListViewModel = preparedViewModel
        if initialChapters == nil || initialChapters?.isEmpty == true, !isLocalBook {
            prefetchPreparedChapterList(preparedViewModel)
        }
    }

    private func chapterListKey(for detail: BookDetailModel) -> String {
        [
            bookID,
            detail.sourceID,
            normalizedSourceType(currentSourceType),
            detail.chapterListUrl ?? "",
            detail.url ?? ""
        ].joined(separator: "\u{1f}")
    }

    private func prefetchPreparedChapterList(_ viewModel: ChapterListViewModel, reloadSeededCatalog: Bool = false) {
        chapterListPrefetchTask?.cancel()
        appLogger?.log(
            "[detail.stage] stage=catalogPrefetchStart sourceID=\(viewModel.detail.sourceID) reloadSeeded=\(reloadSeededCatalog)",
            category: .diagnostic,
            level: .info,
            storeInMemory: false
        )
        chapterListPrefetchTask = Task { [weak self, weak viewModel] in
            if reloadSeededCatalog {
                await viewModel?.load()
            } else {
                await viewModel?.loadIfNeeded()
            }
            // 目录脚本可能按书改了类型（听书分类的书是音频），载入后重新判定。
            guard let self, !Task.isCancelled, let sourceID = self.detail?.sourceID else { return }
            let expectedMode = self.currentStoredReadingModeOverride()
            let version = self.readingModeResolutionVersion
            let resolved = await self.resolveSourceType(sourceID: sourceID)
            guard !Task.isCancelled,
                  self.readingModeResolutionVersion == version,
                  self.currentSourceID == sourceID,
                  self.currentStoredReadingModeOverride() == expectedMode else {
                return
            }
            // 目录脚本声明的类型可能只记在目录/重定向后的详情地址上：补挂到书籍自己的详情地址，
            // 加入书架后书架行按详情地址查也能认出漫画/听书/视频。
            if let detail = self.detail {
                self.runtimeKindStore.aliasScriptDeclaredType(
                    sourceID: sourceID,
                    urls: [detail.chapterListUrl, detail.url, self.item.detailUrl, self.item.url]
                )
            }
            if resolved != self.currentSourceType {
                self.currentSourceType = resolved
                if let detail = self.detail {
                    self.chapterListViewModelKey = nil
                    self.prepareChapterListViewModel(for: detail, initialChapters: viewModel?.chapters, initialCatalogSnapshot: viewModel?.catalogSnapshot, initialProgress: self.currentProgress)
                }
            }
        }
    }

    private func mergedDetail(_ fetched: BookDetailModel) -> BookDetailModel {
        fetched.filled(from: item).keepingListCover(item.cover, sourceID: item.sourceID)
    }

    private func legadoBookContext(from item: SearchBookItem) -> [String: String] {
        var book = [
            "bookUrl": item.detailUrl,
            "bookName": item.bookName,
            "name": item.bookName,
            "title": item.bookName
        ]
        if let detailRequestUrl = item.detailRequestUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !detailRequestUrl.isEmpty {
            book["detailRequestUrl"] = detailRequestUrl
        }
        if let author = item.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            book["author"] = author
        }
        if let cover = item.cover?.trimmingCharacters(in: .whitespacesAndNewlines), !cover.isEmpty {
            book["coverUrl"] = cover
            book["cover"] = cover
        }
        // Android SearchBook.toBook() keeps successful empty nullable fields
        // as explicit values. BookInfo retention distinguishes that state
        // from a missing field, so preserve presence for detail inputs.
        if let desc = item.desc?.trimmingCharacters(in: .whitespacesAndNewlines) {
            book["intro"] = desc
            book["desc"] = desc
        }
        if let category = item.category?.trimmingCharacters(in: .whitespacesAndNewlines) {
            book["kind"] = category
            book["category"] = category
        }
        if let lastChapterTitle = item.lastChapterTitle?.trimmingCharacters(in: .whitespacesAndNewlines) {
            book["latestChapterTitle"] = lastChapterTitle
            book["lastChapterTitle"] = lastChapterTitle
        }
        if let wordCount = item.wordCount?.trimmingCharacters(in: .whitespacesAndNewlines) {
            book["wordCount"] = wordCount
        }
        if let infoHtml = item.infoHtml?.trimmingCharacters(in: .whitespacesAndNewlines), !infoHtml.isEmpty {
            book["infoHtml"] = infoHtml
        }
        return book
    }

    private func legadoBookContext(from detail: BookDetailModel, url: String? = nil) -> [String: String] {
        let title = detail.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        var book = [
            "bookUrl": detail.url ?? detail.chapterListUrl ?? url ?? "",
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
        // 目录地址 == 详情地址时复用详情页（见 ChapterListViewModel.legadoBookContext）。
        if let tocHtml = detail.tocHtml?.trimmingCharacters(in: .whitespacesAndNewlines), !tocHtml.isEmpty {
            book["tocHtml"] = tocHtml
        }
        return book.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func fallbackDetail() -> BookDetailModel {
        let placeholderURL = isBookWorldPlaceholderURL(item.detailUrl)
        return BookDetailModel(
            sourceID: item.sourceID,
            sourceName: item.sourceName,
            title: item.bookName,
            bookName: item.bookName,
            author: item.author,
            cover: item.cover,
            desc: item.desc,
            category: item.category,
            status: item.status,
            lastChapterTitle: item.lastChapterTitle,
            updateTime: nil,
            chapterListUrl: placeholderURL ? nil : item.detailUrl,
            url: item.url ?? (placeholderURL ? nil : item.detailUrl),
            infoHtml: nil
        )
    }

    private func isBookWorldPlaceholderURL(_ url: String) -> Bool {
        URLComponents(string: url)?.fragment?.hasPrefix("bookWorld-") == true
    }

    /// Explicit reader-entry seed.
    ///
    /// `chapter` carries a readable URL only when the catalog (or confirmed
    /// progress) produced one. A blocked seed (`isBlocked`) means "do not
    /// enter the reader": surface `blockedMessage` and retry the catalog
    /// instead of minting a detail URL as a chapter.
    struct ReaderSeed {
        let chapter: ChapterItem
        let chapters: [ChapterItem]
        let chapterListLoader: ReaderChapterListLoader
        /// Preserved catalog failure (nil when the catalog loaded, was empty, or came from prepared data).
        let tocError: Error?
        /// True when the catalog definitively resolved to zero chapters.
        let tocEmpty: Bool
        /// Where `chapter` came from: catalog-progress-match / catalog-title-match /
        /// catalog-first / fallback-progress / blocked.
        let origin: String
        let diagnostic: String
        var catalogSnapshot: ChapterCatalogSnapshot? = nil

        var isBlocked: Bool {
            chapter.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        func blockedMessage(action: String) -> String {
            if let tocError {
                return "目录加载失败，暂时无法进入\(action)（\(tocError.localizedDescription)），可稍后重试。"
            }
            return "目录为空，暂无可读章节。"
        }
    }

    private(set) var lastSeedDiagnostic: String?

    private func buildReaderSeed(for detail: BookDetailModel) async -> ReaderSeed {
        await buildReaderSeed(for: detail, loadChapterListImmediately: true)
    }

    /// A detail that loaded can still carry a TOC URL built from a failed
    /// upstream reply (10-29 书山聚合: `/details` 500 → tocUrl without the
    /// book → `/catalog` 400). Retrying the catalog alone reuses that URL
    /// forever, so a catalog failure refetches the detail once and retries
    /// only when it yields a different TOC.
    private func buildReaderSeed(
        for detail: BookDetailModel,
        loadChapterListImmediately: Bool,
        allowCachedProgress: Bool = false
    ) async -> ReaderSeed {
        let seed = await buildReaderSeedOnce(
            for: detail,
            loadChapterListImmediately: loadChapterListImmediately,
            allowCachedProgress: allowCachedProgress
        )
        guard seed.isBlocked, let tocError = seed.tocError, !(tocError is CancellationError),
              !Task.isCancelled, !isBookWorldPlaceholderURL(item.detailUrl),
              let refreshed = await refetchedDetailAfterCatalogFailure(),
              chapterListKey(for: refreshed) != chapterListKey(for: detail) else {
            return seed
        }
        appLogger?.log(
            "catalog failed; detail refetched with a new TOC URL: bookID=\(bookID) sourceID=\(refreshed.sourceID) toc=\(DiagnosticDescription.url(resolvedChapterListURL(for: refreshed)))",
            category: .source,
            level: .info
        )
        self.detail = refreshed
        prepareChapterListViewModel(for: refreshed, initialProgress: currentProgress)
        backfillShelfMetadata(from: refreshed)
        return await buildReaderSeedOnce(
            for: refreshed,
            loadChapterListImmediately: loadChapterListImmediately,
            allowCachedProgress: allowCachedProgress
        )
    }

    private func refetchedDetailAfterCatalogFailure() async -> BookDetailModel? {
        let useCase = fetchBookDetailUseCase
        let sourceID = item.sourceID
        let detailURL = item.detailUrl
        let book = legadoBookContext(from: item)
        do {
            let output = try await withDetailTimeout(seconds: 30) {
                try await useCase.execute(sourceID: sourceID, detailURL: detailURL, book: book)
            }
            report = output.1
            return mergedDetail(output.0)
        } catch {
            appLogger?.log(
                "detail refetch after catalog failure failed: bookID=\(bookID) error=\(DiagnosticDescription.error(error))",
                category: .source,
                level: .info
            )
            return nil
        }
    }

    private func buildReaderSeedOnce(
        for detail: BookDetailModel,
        loadChapterListImmediately: Bool,
        allowCachedProgress: Bool
    ) async -> ReaderSeed {
        let progress: ReadingProgressEntry?
        if let currentProgress {
            progress = currentProgress
        } else {
            progress = try? await progressRepository.fetch(bookID: bookID)
        }
        let fallbackChapter = makeFallbackChapter(detail: detail, progress: progress)
        let chapterListLoader = makeChapterListLoader(detail: detail)
        let tocURL = resolvedChapterListURL(for: detail)
        if allowCachedProgress, let progress,
           progress.bookID == bookID, progress.locator?.sourceID == detail.sourceID,
           !fallbackChapter.url.isEmpty,
           let cached = try? await fetchChapterListUseCase.readerOpeningCatalog(
                sourceID: detail.sourceID, chapterListURL: tocURL,
                bookContext: legadoBookContext(from: detail, url: tocURL)
           ), let cachedCatalog = try? await ChapterCatalogSnapshot.prepare(chapters: cached) {
            let first = cachedCatalog.firstURLMatch(progress.chapterURL)
            let chapter: ChapterItem?
            if let first, first.sourceID == detail.sourceID, !first.isVolume {
                chapter = first
            } else {
                // Preserve the original predicate for malformed mixed-source
                // catalogs and duplicate URLs whose first row is a volume.
                let progressURL = normalizedChapterURLMatchText(progress.chapterURL)
                chapter = cached.first {
                    $0.sourceID == detail.sourceID && !$0.isVolume
                        && normalizedChapterURLMatchText($0.url) == progressURL
                }
            }
            if let chapter, ReaderCatalogCoordinator.isReadableChapterCandidate(chapter, bookID: bookID) {
                let diagnostic = "seed toc=cached(n=\(cached.count)) origin=cached-progress"
                lastSeedDiagnostic = diagnostic
                return ReaderSeed(chapter: chapter, chapters: cached,
                                  chapterListLoader: chapterListLoader, tocError: nil, tocEmpty: false,
                                  origin: "cached-progress", diagnostic: diagnostic, catalogSnapshot: cachedCatalog)
            }
        }
        if allowCachedProgress, let progress,
           let snapshot = await fetchChapterListUseCase.readerOpeningSnapshot(
                sourceID: detail.sourceID,
                bookURL: legadoBookContext(from: detail, url: tocURL)["bookUrl"] ?? detail.url ?? tocURL,
                chapterURL: progress.chapterURL) {
            let diagnostic = "seed toc=checkpoint origin=opening-snapshot"
            lastSeedDiagnostic = diagnostic
            return ReaderSeed(chapter: snapshot.chapter, chapters: [snapshot.chapter],
                chapterListLoader: chapterListLoader, tocError: nil, tocEmpty: false,
                origin: "opening-snapshot", diagnostic: diagnostic)
        }
        var preparedChapters = await preparedChapterList(for: detail, shouldLoad: false)
        var preparedCatalog = matchingPreparedCatalog(for: detail, chapters: preparedChapters)
        // Progress may exist even when the full catalog is cold. Join the
        // running parse and release the reader as soon as this target is ready.
        if loadChapterListImmediately, preparedChapters.isEmpty {
            if let prefix = try? await fetchChapterListUseCase.readerOpeningPrefix(
                sourceID: detail.sourceID, chapterListURL: tocURL,
                bookContext: legadoBookContext(from: detail, url: tocURL),
                chapterURL: progress?.chapterURL),
               let match = resolveInitialChapter(in: prefix, progress: progress) {
                let diagnostic = "seed toc=progressive(n=\(prefix.count)) origin=catalog-progress chapterURL=\(match.chapter.url)"
                lastSeedDiagnostic = diagnostic
                return ReaderSeed(chapter: match.chapter, chapters: prefix,
                    chapterListLoader: chapterListLoader, tocError: nil, tocEmpty: false,
                    origin: "catalog-progress", diagnostic: diagnostic)
            }
        }
        if Task.isCancelled {
            return ReaderSeed(chapter: fallbackChapter, chapters: [], chapterListLoader: chapterListLoader,
                tocError: CancellationError(), tocEmpty: false, origin: "cancelled", diagnostic: "seed cancelled")
        }
        if preparedChapters.isEmpty {
            preparedChapters = await preparedChapterList(for: detail, shouldLoad: loadChapterListImmediately)
            preparedCatalog = matchingPreparedCatalog(for: detail, chapters: preparedChapters)
        }
        let loadedChapters: [ChapterItem]
        var tocError: Error?
        var tocSource = "deferred"
        if !preparedChapters.isEmpty {
            loadedChapters = preparedChapters
            tocSource = "prepared(n=\(preparedChapters.count))"
        } else if loadChapterListImmediately {
            do {
                loadedChapters = try await chapterListLoader(false, nil)
                tocSource = "loaded(n=\(loadedChapters.count))"
            } catch {
                // Preserve the original catalog error instead of collapsing it
                // into an empty array: callers report it and offer a retry.
                tocError = error
                loadedChapters = []
                tocSource = "failed(\(error.localizedDescription))"
            }
        } else {
            loadedChapters = []
        }
        if tocError == nil, loadedChapters.isEmpty {
            tocSource += "/empty"
        }
        let resolved: (chapter: ChapterItem, origin: String)
        if let match = resolveInitialChapter(in: loadedChapters, progress: progress) {
            resolved = match
        } else if !loadedChapters.isEmpty {
            // A catalog containing only volumes/navigation has no content URL.
            // Old progress pointing at a volume must not revive its sentinel.
            resolved = (ChapterItem(sourceID: detail.sourceID, title: detail.displayTitle,
                                    url: "", index: 0), "blocked")
        } else {
            resolved = (
                fallbackChapter,
                fallbackChapter.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "blocked" : "fallback-progress"
            )
        }
        let chapters = !loadedChapters.isEmpty
            ? loadedChapters
            : (resolved.chapter.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [resolved.chapter])
        let diagnostic = "seed detailURL=\(item.detailUrl) tocURL=\(tocURL) toc=\(tocSource) origin=\(resolved.origin) chapterURL=\(resolved.chapter.url)"
        lastSeedDiagnostic = diagnostic
        return ReaderSeed(
            chapter: resolved.chapter,
            chapters: chapters,
            chapterListLoader: chapterListLoader,
            tocError: tocError,
            tocEmpty: tocError == nil && loadedChapters.isEmpty,
            origin: resolved.origin,
            diagnostic: diagnostic,
            catalogSnapshot: preparedCatalog
        )
    }

    private func matchingPreparedCatalog(for detail: BookDetailModel, chapters: [ChapterItem]) -> ChapterCatalogSnapshot? {
        guard !chapters.isEmpty, chapterListViewModelKey == chapterListKey(for: detail),
              let snapshot = chapterListViewModel?.catalogSnapshot,
              snapshot.sharesChapterStorage(with: chapters) else { return nil }
        return snapshot
    }

    /// 点「开始阅读」时目录可能还在后台加载：目录脚本若会按书改 `book.type`（聚合源的听书分类），
    /// 先等目录开头解析出来把类型记下来，再决定进文字阅读器还是听书播放器。
    /// 只对目录规则里写了 book.type 的书源这样做，其他书源不多发请求。
    /// 类型在目录第 1 页解析时就记下了，所以这里加入详情页正在跑的那次目录加载
    ///（与 buildReaderSeedOnce 同参数、同一个在飞会话），等到类型记下或前缀就绪即可，不另发请求：
    /// 另起的请求会占住该源的 JS 锁，SE 实测被服务器挂住时阅读器白等 60 秒。
    /// 只有目录直接命中缓存（脚本没跑、持久的类型记录可能已被挤掉）时才单独跑一次目录开头。
    func resolveRuntimeMediaTypeBeforeOpening() async {
        guard let detail else { return }
        let sourceID = detail.sourceID
        let previousOverride = readingModeOverride
        let manualOverride = readingModeOverrideStore.mode(
            sourceID: sourceID,
            bookID: bookID,
            urls: readingModeOverrideURLs
        )
        readingModeOverride = manualOverride
        if let manualType = manualOverride.sourceTypeValue {
            _ = nextReadingModeResolutionVersion()
            if currentSourceType != manualType {
                currentSourceType = manualType
                chapterListViewModelKey = nil
                prepareChapterListViewModel(for: detail, initialChapters: chapterListViewModel?.chapters, initialCatalogSnapshot: chapterListViewModel?.catalogSnapshot, initialProgress: currentProgress)
            }
            return
        }
        if previousOverride != .auto {
            guard await applyReadingModeResolution(
                expectedMode: .auto,
                sourceID: sourceID,
                alwaysRebuildCatalog: false
            ) else {
                return
            }
        }
        guard supportsTextReader else { return }
        let tocURL = resolvedChapterListURL(for: detail)
        let urls = [detail.chapterListUrl, detail.url, item.detailUrl, tocURL]
        await BookMediaTypeAutoResolver(sourceRepository: sourceRepository, fetchChapterListUseCase: fetchChapterListUseCase,
                                        runtimeKindStore: runtimeKindStore)
            .detectScriptDeclaredTypeIfNeeded(sourceID: sourceID, bookID: bookID, urls: urls, chapterListURL: tocURL,
                                              bookContext: legadoBookContext(from: detail, url: tocURL))
        let version = nextReadingModeResolutionVersion()
        let resolved = await resolveSourceType(sourceID: sourceID)
        guard readingModeResolutionVersion == version,
              currentSourceID == sourceID,
              currentStoredReadingModeOverride() == .auto,
              resolved != currentSourceType else { return }
        currentSourceType = resolved
        chapterListViewModelKey = nil
        prepareChapterListViewModel(for: detail, initialChapters: chapterListViewModel?.chapters, initialCatalogSnapshot: chapterListViewModel?.catalogSnapshot, initialProgress: currentProgress)
    }

    private func preparedChapterList(for detail: BookDetailModel, shouldLoad: Bool) async -> [ChapterItem] {
        guard chapterListViewModelKey == chapterListKey(for: detail),
              let chapterListViewModel else {
            return []
        }
        if !chapterListViewModel.chapters.isEmpty {
            return chapterListViewModel.chapters
        }
        guard shouldLoad else {
            return []
        }
        return await chapterListViewModel.ensureLoaded()
    }

    private func makeChapterListLoader(detail: BookDetailModel) -> ReaderChapterListLoader {
        let sourceID = detail.sourceID
        let chapterListURL = resolvedChapterListURL(for: detail)
        let prepared = supportsTextReader && chapterListViewModelKey == chapterListKey(for: detail) ? chapterListViewModel : nil
        return { [fetchChapterListUseCase] forceRefresh, refreshContext in
            if !forceRefresh, let prepared {
                let chapters = await prepared.ensureLoaded()
                try Task.checkCancellation()
                if !chapters.isEmpty { return chapters }
            }
            guard !chapterListURL.isEmpty else {
                return []
            }
            var tocContext = self.legadoBookContext(from: detail, url: chapterListURL)
            if forceRefresh { tocContext["tocHtml"] = nil }
            let chapters = try await fetchChapterListUseCase.execute(
                sourceID: sourceID,
                chapterListURL: chapterListURL,
                forceRefresh: forceRefresh,
                refreshContext: refreshContext,
                bookContext: tocContext
            ).0
            return chapters
        }
    }

    private func makeFallbackChapter(
        detail: BookDetailModel,
        progress: ReadingProgressEntry?
    ) -> ChapterItem {
        let chapterListURL = resolvedChapterListURL(for: detail)
        let chapterURL = ReaderCatalogCoordinator.isVolumeSentinel(url: progress?.chapterURL, title: progress?.chapterTitle) ? "" : fallbackReadableChapterURL(
            progressChapterURL: progress?.chapterURL,
            detail: detail,
            chapterListURL: chapterListURL
        )
        return ChapterItem(
            sourceID: detail.sourceID,
            title: progress?.chapterTitle ?? detail.lastChapterTitle ?? "开始阅读",
            url: chapterURL,
            detailUrl: chapterListURL.isEmpty ? detail.url : chapterListURL,
            index: 0
        )
    }

    private func bookshelfInitialChapter(from chapter: ChapterItem, detail: BookDetailModel) -> ChapterItem {
        let chapterListURL = resolvedChapterListURL(for: detail)
        if !chapter.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ChapterItem(
                sourceID: chapter.sourceID,
                title: chapter.title,
                url: chapter.url,
                baseUrl: chapter.baseUrl,
                detailUrl: chapter.detailUrl ?? chapterListURL,
                bookUrl: chapter.bookUrl,
                index: chapter.index,
                isVolume: chapter.isVolume,
                updateTime: chapter.updateTime,
                ruleVariables: chapter.ruleVariables
            )
        }

        // Blocked seed (no usable catalog, no confirmed progress): never persist
        // a detail/TOC URL as the chapter URL. An empty URL keeps the shelf row
        // honest; the next successful catalog load re-resolves by title/first.
        return ChapterItem(
            sourceID: detail.sourceID,
            title: detail.lastChapterTitle ?? "开始阅读",
            url: "",
            detailUrl: chapterListURL.isEmpty ? detail.url : chapterListURL,
            index: 0
        )
    }

    private func resolvedChapterListURL(for detail: BookDetailModel) -> String {
        preferredChapterListURL(for: detail, fallback: item.detailUrl)
    }

    private func resolveInitialChapter(
        in chapters: [ChapterItem],
        progress: ReadingProgressEntry?
    ) -> (chapter: ChapterItem, origin: String)? {
        let classifier = ReaderCatalogCoordinator.NavigationClassifier(bookID: bookID)
        guard let first = chapters.first(where: classifier.isReadable) else { return nil }
        if let progress {
            if let locator = progress.locator,
               let chapter = chapters.first(where: { $0.id == locator.chapterID && classifier.isReadable($0) }) {
                return (chapter, "catalog-progress-match")
            }
            for url in [progress.locator?.chapterURL, progress.chapterURL] {
                guard let url = trimmedNonEmptyString(url) else { continue }
                if let chapter = chapters.first(where: { chapterURLMatches($0.url, url) && classifier.isReadable($0) }) {
                    return (chapter, "catalog-progress-match")
                }
            }
            if let chapter = ReaderCatalogCoordinator.matchingTitle(
                progress.locator?.chapterTitle ?? progress.chapterTitle, in: chapters,
                near: progress.locator?.chapterIndex, classifier: classifier
            ) {
                return (chapter, "catalog-title-match")
            }
        }
        // 目录可能以「第一卷」这类卷标题行开头：必须落在第一个可读章节上，
        // 而不是 chapters.first（卷行没有正文地址，阅读器会报「当前章节地址已失效」）。
        return (first, "catalog-first-fallback")
    }

    /// Watchdog for the detail request. Mirrors the source-check `withTimeout`
    /// pattern: the first branch to finish wins, the loser is cancelled.
    /// A timeout surfaces as a retryable network error (never a hang), and a
    /// cancelled wait stays silent so navigation-away doesn't flash errors.
    private func withDetailTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(seconds, 0.1) * 1_000_000_000))
                throw BookDetailTimeoutError(seconds: seconds)
            }
            do {
                guard let value = try await group.next() else {
                    throw ReaderError.networkFailure("书籍详情加载超时，请重试。")
                }
                group.cancelAll()
                return value
            } catch is BookDetailTimeoutError {
                group.cancelAll()
                throw ReaderError.networkFailure("书籍详情加载超时，请重试。")
            }
        }
    }
}

/// File-scope watchdog error (a generic function cannot nest the type).
private struct BookDetailTimeoutError: Error {
    let seconds: TimeInterval
}

struct MediaCatalogError: Error, Equatable {
    let message: String
}
