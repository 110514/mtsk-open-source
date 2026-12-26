//
//  ReaderStore.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Combine
import Foundation
import OSLog

private let readerPrefetchLogger = Logger(subsystem: "com.mantou.mtsk", category: "reader.prefetch")

enum ReaderIssueContext: String {
    case initialLoad
    case reloadCurrentChapter
    case retryCurrentChapter
    case previousChapter
    case nextChapter
    case jumpChapter
    case catalogLoad
}

enum ReaderRecoveryAction: String, Identifiable {
    case retryFailedLoad = "重试正文"
    case skipFailedChapter = "跳过该章"
    case reloadCatalog = "重试目录"
    case openCatalog = "打开目录"
    case switchSource = "换源"
    case recoverFirstChapter = "转到首章"
    case openLogin = "打开登录"
    case openPayment = "打开购买"
    case dismiss = "返回原章"
    case closeReader = "返回上一级"
    case copyDiagnostics = "复制信息"

    var id: String { rawValue }
}

typealias ReaderChapterListLoader = (_ forceRefresh: Bool, _ refreshContext: ChapterListRefreshContext?) async throws -> [ChapterItem]

struct ReaderIssue: Identifiable {
    enum Presentation {
        case blocking
        case banner
    }

    let id = UUID()
    let title: String
    let message: String
    let recoverySuggestion: String
    let presentation: Presentation
    let actions: [ReaderRecoveryAction]
    let context: ReaderIssueContext
    let chapterTitle: String?
    let failedChapterID: String?
    let failedChapterURL: String?
    let errorCategory: String?
    let underlyingMessage: String
}

enum ReaderProgressDisplay: Equatable {
    case catalog(current: Int, total: Int)
    case catalogSyncing
    case catalogNeedsRefresh

    var text: String {
        switch self {
        case .catalog(let current, let total):
            return "\(current)/\(total)"
        case .catalogSyncing:
            return "目录同步中"
        case .catalogNeedsRefresh:
            return "目录待刷新"
        }
    }

    static func resolve(
        chapterPosition: Int,
        totalChapters: Int,
        hasUsableCatalog: Bool,
        catalogNotice: String?
    ) -> ReaderProgressDisplay {
        guard totalChapters > 1, hasUsableCatalog else {
            if let catalogNotice,
               catalogNotice.contains("失败")
                   || catalogNotice.contains("为空")
                   || catalogNotice.contains("重试目录") {
                return .catalogNeedsRefresh
            }
            return .catalogSyncing
        }
        return .catalog(current: min(max(chapterPosition, 1), totalChapters), total: totalChapters)
    }
}

enum ReaderFailedChapterSkipResolver {
    static func targetIndex(
        failedIndex: Int,
        context: ReaderIssueContext,
        chapterCount: Int,
        isReadable: (Int) -> Bool = { _ in true }
    ) -> Int? {
        let step: Int
        switch context {
        case .previousChapter:
            step = -1
        case .nextChapter, .jumpChapter:
            step = 1
        case .initialLoad, .reloadCurrentChapter, .retryCurrentChapter, .catalogLoad:
            return nil
        }
        var index = failedIndex + step
        while index >= 0, index < chapterCount {
            if isReadable(index) { return index }
            index += step
        }
        return nil
    }
}

enum ReaderCatalogRepairPolicy {
    static func shouldAttempt(
        errorCategory: String,
        failedChapterIsReadable: Bool,
        hasUsableCatalog: Bool,
        chapterCount: Int,
        canLoadCatalog: Bool
    ) -> Bool {
        guard canLoadCatalog else { return false }
        if !failedChapterIsReadable {
            return true
        }
        guard errorCategory == "parserFailure" || errorCategory == "invalidChapter" else {
            return false
        }
        return chapterCount <= 1 || !hasUsableCatalog
    }
}

struct ReaderCatalogRefreshPolicy {
    static func shouldScheduleBackgroundSync(
        hasUsableCatalog: Bool,
        currentIndex: Int,
        totalChapters: Int,
        lastRefreshAt: Date?,
        now: Date = Date()
    ) -> Bool {
        ChapterListRefreshPolicy.shouldScheduleBackgroundSync(
            hasUsableCatalog: hasUsableCatalog,
            currentIndex: currentIndex,
            totalChapters: totalChapters,
            lastRefreshAt: lastRefreshAt,
            now: now
        )
    }
}

struct ReaderChapterFailureTracker {
    private struct Record {
        var count: Int
        var cooldownUntil: Date?
        var category: String
    }

    static let deterministicFailureCategories: Set<String> = ["parserFailure", "invalidChapter", "sourceMissing"]
    static let maxNetworkFailuresBeforeCooldown = 3
    static let cooldownDuration: TimeInterval = 5 * 60

    private var records: [String: Record] = [:]

    func shouldSuppressAutomaticLoad(key: String, now: Date = Date()) -> Bool {
        guard let record = records[key] else { return false }
        if let cooldownUntil = record.cooldownUntil {
            return now < cooldownUntil
        }
        return false
    }

    mutating func recordFailure(key: String, category: String, now: Date = Date()) {
        var record = records[key] ?? Record(count: 0, cooldownUntil: nil, category: category)
        record.count += 1
        record.category = category
        if Self.deterministicFailureCategories.contains(category)
            || record.count >= Self.maxNetworkFailuresBeforeCooldown {
            record.cooldownUntil = now.addingTimeInterval(Self.cooldownDuration)
        }
        records[key] = record
    }

    mutating func recordSuccess(key: String) {
        records[key] = nil
    }

    mutating func clear(key: String) {
        records[key] = nil
    }

    mutating func reset() {
        records.removeAll()
    }
}

private enum ReaderIssueCategory {
    case parserFailure
    case invalidChapter
    /// 书架里的书引用的书源已被删除：重试/重拉目录都不会成功，只能换源。
    case sourceMissing
    case networkFailure
    case blocked
    case unknown

    var diagnosticName: String {
        switch self {
        case .parserFailure:
            return "parserFailure"
        case .invalidChapter:
            return "invalidChapter"
        case .sourceMissing:
            return "sourceMissing"
        case .networkFailure:
            return "networkFailure"
        case .blocked:
            return "blocked"
        case .unknown:
            return "unknown"
        }
    }
}

private enum ReaderRetryOperation {
    case loadCurrentChapter(context: ReaderIssueContext)
    case loadSpecificChapter(ChapterItem, offset: Double, context: ReaderIssueContext)
    case reloadCatalog
}

/// 失败操作记录：绑定失败时的书籍与导航代次。登录后只恢复仍有效的
/// 失败项；用户已切换书籍或再次导航后，旧记录失效，不得恢复
/// （见 retryLastFailedOperation）。
private struct FailedOperationRecord {
    let operation: ReaderRetryOperation
    let bookID: String
    let generation: UInt64
}

struct ReaderAdjacentChapterPageCandidate: Identifiable, Equatable {
    let id: String
    let bookID: String
    let chapter: ChapterItem
    let chapterIndex: Int
    let contentRevision: String
    let sourceID: String
    let finalURL: String?
    let cleanContent: String
    var contentTitle: String = ""
    var nativeDisplayText: String? = nil
    var nativeChapterID: String? = nil

    // ChapterItem equality represents source identity, not rendered metadata.
    // A corrected catalog title must reach observers and the pagination cache.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.bookID == rhs.bookID &&
            lhs.chapter.id == rhs.chapter.id && lhs.chapter.title == rhs.chapter.title &&
            lhs.chapterIndex == rhs.chapterIndex && lhs.contentRevision == rhs.contentRevision &&
            lhs.sourceID == rhs.sourceID && lhs.finalURL == rhs.finalURL &&
            lhs.cleanContent == rhs.cleanContent && lhs.contentTitle == rhs.contentTitle &&
            lhs.nativeDisplayText == rhs.nativeDisplayText && lhs.nativeChapterID == rhs.nativeChapterID
    }
}

private struct ReaderChapterContentSlot {
    let chapterID: String
    let chapterURL: String
    let chapterIndex: Int
    let content: ChapterContentModel

    func matches(_ chapter: ChapterItem) -> Bool {
        content.sourceID == chapter.sourceID
            && (chapterID == chapter.id || chapterURLMatches(chapterURL, chapter.url))
    }
}

/// Tracks in-flight progress saves so a source-switch commit can drain them
/// first. A save that started before the switch must finish before the
/// migration deletes the previous row; otherwise the resumed save would
/// recreate the deleted row after the transaction. All methods are
/// synchronous and never block: `enter`/`leave` bracket the save body (so
/// `defer` covers cancellation paths), and the drain cooperatively yields
/// until the counter reaches zero.
private final class ReaderProgressSaveGate: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = 0

    func enter() {
        lock.withLock { inFlight += 1 }
    }

    func leave() {
        lock.withLock {
            inFlight = max(inFlight - 1, 0)
        }
    }

    func waitUntilDrained() async throws {
        while true {
            try Task.checkCancellation()
            let drained: Bool = lock.withLock { inFlight == 0 }
            if drained {
                return
            }
            await Task.yield()
        }
    }
}

private struct ReaderProgressSaveSnapshot: Sendable {    let bookID: String
    let bookTitle: String
    let bookAuthor: String?
    let bookCoverURL: String?
    let chapterURL: String
    let chapterTitle: String
    let offset: Double
    let locator: ReaderLocator
    let updatedAt: Date
    var lineOffsetFraction: Double? = nil
    var chapterHeaderOffset: Double? = nil
    var layoutSignature: String? = nil
}

private struct ReaderChapterLoadFailureSnapshot {
    let bookID: String
    let sourceID: String
    let chapterID: String
    let chapterIndex: Int
    let title: String
    let url: String
    let cacheKey: String
    let loadGeneration: String
    let loadMode: String
    let errorCategory: String
    let errorMessage: String
    let catalogCount: Int
    let contentRevision: String
    let hasFallbackContent: Bool
    let timestamp: Date

    var diagnosticLines: [String] {
        [
            "失败目标章节：\(title)",
            "失败目标章节 ID：\(chapterID)",
            "失败目标章节序号：\(chapterIndex)",
            "失败目标地址：\(url)",
            "失败目标来源：\(sourceID)",
            "失败缓存 Key：\(cacheKey)",
            "加载代次：\(loadGeneration)",
            "加载模式：\(loadMode)",
            "错误分类：\(errorCategory)",
            "错误信息：\(errorMessage)",
            "目录数量：\(catalogCount)",
            "是否保留旧正文：\(hasFallbackContent ? "是" : "否")",
            "最近正文版本：\(contentRevision)",
            "失败时间：\(timestamp)"
        ]
    }
}

private struct ReaderPrefetchCandidateResult: @unchecked Sendable {
    let chapter: ChapterItem
    let output: ChapterContentModel
    let wasCached: Bool
}

@MainActor
final class ReaderStore: ObservableObject {
    @Published private(set) var content: ChapterContentModel?
    /// 正文自带的段评气泡（段评面板在书源没有 ruleReview 时列出它们）。
    @Published private(set) var inlineParagraphComments: [ReaderInlineMedia.ParagraphComment] = []
    @Published private(set) var hasInlineParagraphCommentBubbles = false
    @Published private(set) var contentRevision = "nil"
    @Published private(set) var isLoading = false
    @Published private(set) var isRefreshingCatalog = false
    @Published private(set) var isLoadingSources = false
    /// 换源候选流式搜索的进度与失败原因（失败不再被吞成"暂无书源"）。
    @Published private(set) var sourceSearchProgress: CandidateSearchProgress?
    @Published private(set) var sourceSearchErrorMessage: String?
    @Published private(set) var retryingSourceID: String?
    private let candidateSearchRunner = AlternativeSourceSearchRunner()
    private var sourceSearchID: UUID?
    private var sessionDisabledSourceIDs: Set<String> = []
    @Published private(set) var isSwitchingSource = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var issue: ReaderIssue?
    @Published private(set) var catalogNotice: String?
    @Published private(set) var availableSources: [AlternativeSource] = []
    @Published var sourceSwitchConflict: SourceSwitchConflict?
    @Published private(set) var initialOffset: Double = 0
    @Published private(set) var initialTextOffset: Int = 0
    private(set) var restoredSublinePosition: ReaderScrollSublinePosition? = nil
    @Published private(set) var currentChapter: ChapterItem
    @Published private(set) var catalogSnapshot: ChapterCatalogSnapshot
    var chapters: [ChapterItem] { catalogSnapshot.chapters }
    @Published private(set) var adjacentPageCandidates: [ReaderAdjacentChapterPageCandidate] = []
    @Published private(set) var pageWindowCandidates: [ReaderAdjacentChapterPageCandidate] = []
    @Published private(set) var pageWindowCenterChapterIndex = 0
    @Published private(set) var chapterReviews: [LegadoChapterReviewItem] = []
    @Published private(set) var isLoadingChapterReviews = false
    @Published private(set) var chapterReviewsMessage: String?

    @Published private(set) var bookID: String
    @Published private(set) var bookTitle: String
    @Published private(set) var bookAuthor: String?
    @Published private(set) var bookCoverURL: String?
    /// 书架页当前使用的本地封面文件（自定义封面或缓存文件），构造时由书架/详情侧传入。
    /// 换源后它属于旧书，`bookCoverURL` 被新详情覆盖时一并清掉，改走远程地址。
    private(set) var bookCoverLocalPath: String?
    @Published private(set) var bookExtra: BookExtraEntry?
    private var bookExtraRevision = UUID()
    private var bookDetailURL: String?
    var catalogCacheBookURL: String? { bookDetailURL ?? chapterListURL }
    private(set) var chapterListURL: String?
    private var initialTocHTML: String?
    private(set) var sourceType: String
    /// 根据实际拉取到的章节正文自动确认的阅读模式（nil 表示尚未确认或命中登录/验证页）。
    @Published private(set) var detectedContentKind: BookSourceKind?

    private var chapterListLoader: ReaderChapterListLoader?
    private var initialCatalogNeedsRefresh: Bool
    private var catalogBookContext: [String: String]?
    private var openingSnapshot: ReaderOpeningSnapshot?
    private var checkpointChapterID: String?
    /// 从书架直接进入阅读器时没有详情页创建的 trace，由阅读页在加载前补一个，用来拆分首开耗时。
    var openingTrace: ReaderOpeningTrace?
    private let searchBooksUseCase: SearchBooksUseCase
    private let fetchBookDetailUseCase: FetchBookDetailUseCase
    private let fetchChapterListUseCase: FetchChapterListUseCase
    private let fetchChapterContentUseCase: FetchChapterContentUseCase
    private let progressService: ReaderProgressService
    private let progressRepository: ProgressRepositoryProtocol
    private let bookExtraRepository: BookExtraRepositoryProtocol?
    private let restoreSavedProgressOnInitialLoad: Bool
    private var didBootstrapProgress = false
    private var prefetchTask: Task<Void, Never>?
    private var catalogSyncTask: Task<Void, Never>?
    private var automaticPrefetchAnchorIndex: Int?
    private var automaticPrefetchCount = ReaderPrefetchPolicy.configuredForwardCount()
    private var automaticPrefetchAttemptedKeys: Set<String> = []
    private var automaticPrefetchGeneration = UUID()
    private var automaticChapterWorkPaused = false
    private var saveTimerTask: Task<Void, Never>?
    private var debouncedProgressSaveTask: Task<Void, Never>?
    private var actualReadingGate = ActualReadingSessionGate()
    private var lastSavedOffset: Double = 0
    private var lastProgressUpdate: ReaderProgressUpdate?
    private var lastFailedRecord: FailedOperationRecord?
    /// 导航代次：每次非重试的章节切换与书籍切换递增。失败记录快照当时的
    /// 代次；自动恢复（登录后）要求代次仍一致，显式用户重试可 bypass。
    private var navigationGeneration: UInt64 = 0
    private var lastChapterLoadFailure: ReaderChapterLoadFailureSnapshot?
    private let chapterLoadCoordinator = ReaderChapterLoadCoordinator()
    private var chapterLoadGeneration = UUID()
    private var lastCatalogRefreshAt: Date?
    private var chapterFailureTracker = ReaderChapterFailureTracker()
    private var previousChapterSlot: ReaderChapterContentSlot?
    private var currentChapterSlot: ReaderChapterContentSlot?
    private var nextChapterSlot: ReaderChapterContentSlot?
    private var pageWindowSlots: [Int: ReaderChapterContentSlot] = [:]
    private var pageWindowRecenterCenter: Int?
    private var pageWindowRecenterID: UUID?
    private var pageWindowRecenterTask: Task<Void, Never>?
    private var priorityNextChapterIndex: Int?
    private var priorityNextChapterTask: Task<Void, Never>?
    private var priorityPreviousChapterIndex: Int?
    private var priorityPreviousChapterTask: Task<Void, Never>?
    private var chapterReviewsTask: Task<Void, Never>?
    private var chapterReviewsKey: String?
    private let switchBookSourceUseCase: SwitchBookSourceUseCase
    private let commitPreparedSourceSwitchUseCase: any CommitPreparedSourceSwitchUseCaseProtocol
    private var sourceSwitchOperationID: UUID?
    @Published private(set) var isPersistedBookshelfEntry: Bool
    @Published private(set) var isAddingToBookshelf = false
    private let progressSaveGate = ReaderProgressSaveGate()
    private var progressSavesSuspended = false

    init(
        bookID: String,
        bookTitle: String,
        bookAuthor: String? = nil,
        bookCoverURL: String? = nil,
        bookCoverLocalPath: String? = nil,
        bookDetailURL: String? = nil,
        chapterListURL: String? = nil,
        sourceType: String = "text",
        chapter: ChapterItem,
        chapters: [ChapterItem] = [],
        initialCatalogSnapshot: ChapterCatalogSnapshot? = nil,
        chapterListLoader: ReaderChapterListLoader? = nil,
        initialCatalogNeedsRefresh: Bool = false,
        catalogBookContext: [String: String]? = nil,
        openingTrace: ReaderOpeningTrace? = nil,
        searchBooksUseCase: SearchBooksUseCase,
        fetchBookDetailUseCase: FetchBookDetailUseCase,
        fetchChapterListUseCase: FetchChapterListUseCase,
        fetchChapterContentUseCase: FetchChapterContentUseCase,
        saveReadingProgressUseCase: SaveReadingProgressUseCase,
        progressRepository: ProgressRepositoryProtocol,
        bookExtraRepository: BookExtraRepositoryProtocol? = nil,
        restoreSavedProgress: Bool = true,
        initialTocHTML: String? = nil,
        isPersistedBookshelfEntry: Bool = false,
        switchBookSourceUseCase: SwitchBookSourceUseCase? = nil,
        commitPreparedSourceSwitchUseCase: any CommitPreparedSourceSwitchUseCaseProtocol
    ) {
        let initialSnapshot: ChapterCatalogSnapshot
        if let prepared = initialCatalogSnapshot, !prepared.chapters.isEmpty {
            initialSnapshot = prepared
        } else {
            initialSnapshot = ChapterCatalogSnapshot(chapters: chapters.isEmpty ? [chapter] : chapters)
        }
        let initialChapters = initialSnapshot.chapters
        self.bookID = bookID
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
        self.bookCoverURL = bookCoverURL
        self.bookCoverLocalPath = bookCoverLocalPath
        self.sourceType = sourceType
        self.bookDetailURL = Self.trimmedNonEmptyString(bookDetailURL) ?? ReadingDataHealth.detailURL(from: bookID)
        let seedURL = Self.trimmedNonEmptyString(chapterListURL) ?? ""
        // An explicitly supplied catalog URL is authoritative here: it comes from Detail/TOC or
        // progress, and after a switch it is `PreparedSourceSwitch.targetChapterListURL`, which is
        // already canonical. Per-chapter `detailUrl` is not trustworthy evidence in this direction -
        // the app itself stores book-detail URLs in it (`BookshelfViewModel.readerSeed`,
        // `RootView.makeReaderView`), so promoting a single chapter's `detailUrl` over the caller's
        // URL turns the reader's catalog URL into the book detail page. The resolver is therefore
        // consulted only where it adds real consensus (more than one chapter), or as a last resort
        // when no explicit URL is known at all.
        let resolvedTOC: String
        if initialChapters.count > 1 {
            resolvedTOC = initialSnapshot.resolvedChapterListURL(requestedURL: seedURL)
        } else if seedURL.isEmpty {
            resolvedTOC = initialSnapshot.resolvedChapterListURL(requestedURL: "")
        } else {
            resolvedTOC = seedURL
        }
        self.chapterListURL = resolvedTOC.isEmpty ? nil : resolvedTOC
        self.initialTocHTML = Self.trimmedNonEmptyString(initialTocHTML)
        self.currentChapter = chapter
        self.catalogSnapshot = initialSnapshot
        self.chapterListLoader = chapterListLoader
        self.initialCatalogNeedsRefresh = initialCatalogNeedsRefresh
        self.catalogBookContext = catalogBookContext
        self.openingTrace = openingTrace
        self.searchBooksUseCase = searchBooksUseCase
        self.fetchBookDetailUseCase = fetchBookDetailUseCase
        self.fetchChapterListUseCase = fetchChapterListUseCase
        self.fetchChapterContentUseCase = fetchChapterContentUseCase
        self.progressRepository = progressRepository
        self.bookExtraRepository = bookExtraRepository
        self.restoreSavedProgressOnInitialLoad = restoreSavedProgress
        self.isPersistedBookshelfEntry = isPersistedBookshelfEntry
        self.progressService = ReaderProgressService(
            saveReadingProgressUseCase: saveReadingProgressUseCase,
            progressRepository: progressRepository
        )
        self.switchBookSourceUseCase = switchBookSourceUseCase ?? SwitchBookSourceUseCase(
            fetchBookDetailUseCase: fetchBookDetailUseCase,
            fetchChapterListUseCase: fetchChapterListUseCase,
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            searchBooksUseCase: searchBooksUseCase,
            appLogger: fetchChapterListUseCase.logger
        )
        self.commitPreparedSourceSwitchUseCase = commitPreparedSourceSwitchUseCase
        self.pageWindowCenterChapterIndex = self.chapterIndex
    }

    deinit {
        actualReadingGate.invalidate()
        prefetchTask?.cancel()
        catalogSyncTask?.cancel()
        saveTimerTask?.cancel()
        debouncedProgressSaveTask?.cancel()
        pageWindowRecenterTask?.cancel()
        priorityNextChapterTask?.cancel()
        priorityPreviousChapterTask?.cancel()
        chapterReviewsTask?.cancel()
    }

    /// 多级阅读模式解析：`用户手动指定 > 已确认的实际正文类型 > 书源脚本动态声明 > 书源默认类型 > 文本模式兜底`。
    func resolvedContentMode(manualOverride: BookSourceKind? = nil) -> BookContentModeResolution {
        BookRuntimeKindStore.shared.resolvedContentMode(
            sourceID: currentChapter.sourceID,
            bookID: bookID,
            urls: [bookDetailURL, chapterListURL, currentChapter.bookUrl],
            manualOverride: manualOverride,
            sourceDefaultType: sourceType
        )
    }

    private func refreshDetectedContentKind(from content: ChapterContentModel?, chapter: ChapterItem) {
        let urls: [String?] = [bookDetailURL, chapterListURL, chapter.bookUrl]
        if let content {
            let existing = ConfirmedBookContentKindStore.shared.kind(
                sourceID: chapter.sourceID,
                bookID: bookID,
                urls: urls
            )
            if let existing {
                if detectedContentKind != existing {
                    detectedContentKind = existing
                }
                return
            }
            if let detected = BookRuntimeKindStore.shared.confirmContentMode(
                from: content,
                chapterURL: chapter.url,
                sourceID: chapter.sourceID,
                bookID: bookID,
                urls: urls
            ) {
                detectedContentKind = detected
            }
        } else if let confirmed = ConfirmedBookContentKindStore.shared.kind(
            sourceID: chapter.sourceID,
            bookID: bookID,
            urls: urls
        ) {
            detectedContentKind = confirmed
        }
    }

    func activateActualReadingSessionIfNeeded() {
        guard !actualReadingGate.isActive else { return }
        actualReadingGate.reset(active: true)
    }

    func invalidateActualReadingSession() {
        actualReadingGate.invalidate()
    }

    func confirmActualReadingIfVisible(bookID: String, sourceID: String, eventTime: Date = Date()) {
        guard !bookID.isEmpty, bookID == self.bookID,
              let confirmedTime = actualReadingGate.confirmActualReading(eventTime: eventTime) else { return }
        LastActualReadingStore.shared.record(
            bookID: bookID,
            sourceID: sourceID,
            mediaKind: "text",
            isLocal: false,
            lastReadAt: confirmedTime,
            source: .actualReading
        )
    }

    private func applyContent(_ output: ChapterContentModel?) {
        contentRevision = Self.makeContentRevision(for: output, chapterID: currentChapter.id)
        content = output
        if let output {
            currentChapterSlot = makeContentSlot(for: currentChapter, content: output)
            pageWindowCenterChapterIndex = chapterIndex
            storePageWindowSlot(output, for: currentChapter)
            trimChapterSlots(around: currentChapter)
        } else {
            currentChapterSlot = nil
        }
        refreshAdjacentPageCandidates()
        refreshPageWindowCandidates()
    }

    var readerActionBookURL: String {
        currentChapter.bookUrl ?? bookDetailURL ?? ReadingDataHealth.detailURL(from: bookID) ?? chapterListURL ?? ""
    }

    var readerFilterBookScope: ReaderFilterBookScope? {
        ReaderFilterBookScope(sourceID: currentChapter.sourceID, context: readerBookContext(for: currentChapter))
    }

    var readerBookReviewMetadata: [String: String] {
        var book = catalogBookContext ?? [:]
        book["bookName"] = bookTitle
        book["name"] = bookTitle
        book["bookUrl"] = readerActionBookURL
        if let chapterListURL { book["tocUrl"] = chapterListURL }
        if let bookAuthor { book["author"] = bookAuthor }
        if let bookCoverURL { book["coverUrl"] = bookCoverURL }
        return book
    }

    private static func makeContentRevision(for output: ChapterContentModel?, chapterID: String) -> String {
        guard let output else {
            return "\(chapterID)|nil"
        }
        return [
            chapterID,
            output.sourceID,
            output.finalURL ?? "nil",
            ReaderContentFingerprint.make(for: output.cleanContent),
            ReaderContentFingerprint.make(for: output.title ?? "")
        ].joined(separator: "|")
    }

    private func makeContentSlot(for chapter: ChapterItem, content: ChapterContentModel) -> ReaderChapterContentSlot {
        ReaderChapterContentSlot(
            chapterID: chapter.id,
            chapterURL: chapter.url,
            chapterIndex: chapterCacheIndex(for: chapter),
            content: ChapterContentModel(
                sourceID: content.sourceID, title: content.title, rawContent: "",
                cleanContent: content.cleanContent, nextPageUrl: content.nextPageUrl, finalURL: content.finalURL
            )
        )
    }

    private func slotContent(for chapter: ChapterItem) -> ChapterContentModel? {
        if let currentChapterSlot, currentChapterSlot.matches(chapter) {
            return currentChapterSlot.content
        }
        if let previousChapterSlot, previousChapterSlot.matches(chapter) {
            return previousChapterSlot.content
        }
        if let nextChapterSlot, nextChapterSlot.matches(chapter) {
            return nextChapterSlot.content
        }
        let index = chapterCacheIndex(for: chapter)
        if let slot = pageWindowSlots[index], slot.matches(chapter) {
            return slot.content
        }
        return chapterLoadCoordinator.readyContent(cacheKey: contentCacheKey(for: chapter))
    }

    private func updateSlotsAfterTransition(
        from previousChapter: ChapterItem,
        previousContent: ChapterContentModel?,
        previousIndex: Int,
        to targetChapter: ChapterItem,
        targetContent: ChapterContentModel
    ) {
        let targetIndex = chapterCacheIndex(for: targetChapter)
        let targetSlot = makeContentSlot(for: targetChapter, content: targetContent)
        let previousSlot = previousContent.map { makeContentSlot(for: previousChapter, content: $0) } ?? currentChapterSlot
        if targetIndex == previousIndex + 1 {
            previousChapterSlot = previousSlot
            currentChapterSlot = targetSlot
            nextChapterSlot = nil
        } else if targetIndex == previousIndex - 1 {
            nextChapterSlot = previousSlot
            currentChapterSlot = targetSlot
            previousChapterSlot = nil
        } else {
            previousChapterSlot = nil
            currentChapterSlot = targetSlot
            nextChapterSlot = nil
        }
        if let previousContent {
            storePageWindowSlot(previousContent, for: previousChapter)
        }
        storePageWindowSlot(targetContent, for: targetChapter)
        pageWindowCenterChapterIndex = targetIndex
        refreshAdjacentPageCandidates()
        refreshPageWindowCandidates()
    }

    private func storePrefetchedSlot(
        _ output: ChapterContentModel,
        for chapter: ChapterItem,
        anchorIndex: Int
    ) {
        guard chapters.contains(where: { $0.id == chapter.id && $0.sourceID == chapter.sourceID && $0.url == chapter.url }) else { return }
        let candidateIndex = chapterCacheIndex(for: chapter)
        let slot = makeContentSlot(for: chapter, content: output)
        if candidateIndex == chapterIndex - 1 {
            previousChapterSlot = slot
        } else if candidateIndex == chapterIndex + 1 {
            nextChapterSlot = slot
        }
        pageWindowSlots[candidateIndex] = slot
        pruneChapterTextCaches()
        // Only the rendering neighborhood publishes candidates. Filling farther
        // text entries must not repeatedly fingerprint and lay out the page window.
        if abs(candidateIndex - chapterIndex) == 1 { refreshAdjacentPageCandidates() }
        if abs(candidateIndex - pageWindowCenterChapterIndex) <= 1 { refreshPageWindowCandidates() }
    }

    private func trimChapterSlots(around chapter: ChapterItem) {
        let index = chapterCacheIndex(for: chapter)
        if let previousChapterSlot, previousChapterSlot.chapterIndex != index - 1 {
            self.previousChapterSlot = nil
        }
        if let nextChapterSlot, nextChapterSlot.chapterIndex != index + 1 {
            self.nextChapterSlot = nil
        }
        refreshAdjacentPageCandidates()
    }

    private func clearChapterSlots() {
        previousChapterSlot = nil
        currentChapterSlot = nil
        nextChapterSlot = nil
        pageWindowSlots.removeAll()
        refreshAdjacentPageCandidates()
        refreshPageWindowCandidates()
    }

    private func refreshAdjacentPageCandidates() {
        let index = chapterIndex
        let candidates = [
            adjacentPageCandidate(from: previousChapterSlot, expectedIndex: index - 1),
            adjacentPageCandidate(from: nextChapterSlot, expectedIndex: index + 1)
        ].compactMap { $0 }
        if candidates != adjacentPageCandidates {
            adjacentPageCandidates = candidates
        }
    }

    private func storePageWindowSlot(_ output: ChapterContentModel, for chapter: ChapterItem) {
        let index = chapterCacheIndex(for: chapter)
        pageWindowSlots[index] = makeContentSlot(for: chapter, content: output)
        pruneChapterTextCaches()
    }

    private func refreshPageWindowCandidates() {
        guard !chapters.isEmpty else {
            pageWindowCandidates = []
            pageWindowCenterChapterIndex = 0
            return
        }
        let center = min(max(pageWindowCenterChapterIndex, 0), chapters.count - 1)
        if pageWindowCenterChapterIndex != center {
            pageWindowCenterChapterIndex = center
        }
        let candidates = [center - 1, center, center + 1]
            .compactMap { pageWindowCandidate(at: $0) }
        if candidates != pageWindowCandidates {
            pageWindowCandidates = candidates
        }
    }

    private func pageWindowCandidate(at index: Int) -> ReaderAdjacentChapterPageCandidate? {
        guard chapters.indices.contains(index) else { return nil }
        let chapter = chapters[index]
        guard !chapter.isVolume else { return nil }
        guard let content = pageWindowContent(for: chapter, at: index) else { return nil }
        return ReaderAdjacentChapterPageCandidate(
            id: "\(chapter.id)|\(content.sourceID)|\(content.finalURL ?? "nil")|\(ReaderContentFingerprint.make(for: content.cleanContent))",
            bookID: bookID,
            chapter: chapter,
            chapterIndex: index,
            contentRevision: Self.makeContentRevision(for: content, chapterID: chapter.id),
            sourceID: content.sourceID,
            finalURL: content.finalURL,
            cleanContent: content.cleanContent,
            contentTitle: content.title ?? ""
        )
    }

    private func pageWindowContent(for chapter: ChapterItem, at index: Int) -> ChapterContentModel? {
        if let slot = pageWindowSlots[index], slot.matches(chapter) {
            return slot.content
        }
        if let content = slotContent(for: chapter) {
            return content
        }
        return nil
    }

    /// Content for the chapter at an explicit index (e.g. the visible
    /// chapter for read-aloud), or nil when it is not loaded. Callers fall
    /// back to the current chapter content.
    func contentForChapter(at index: Int) -> ChapterContentModel? {
        guard chapters.indices.contains(index) else { return nil }
        let chapter = chapters[index]
        guard !chapter.isVolume else { return nil }
        return pageWindowContent(for: chapter, at: index)
    }

    /// 导出快照复用正常阅读的书籍上下文，避免依赖书名/目录的规则在导出时失效。
    func makeBookExportRequests() -> [BookExportChapterRequest] {
        BookExportPreparation.requests(
            chapters: chapters.isEmpty ? [currentChapter] : chapters,
            bookContextForChapter: { readerBookContext(for: $0) }
        )
    }

    func completeBookRequests() async throws -> [BookExportChapterRequest] {
        guard initialCatalogNeedsRefresh || chapters.count <= 1 else { return makeBookExportRequests() }
        guard let chapterListLoader else {
            if initialCatalogNeedsRefresh { throw ReaderError.storageFailure("目录尚未完整加载") }
            return makeBookExportRequests()
        }
        let originalBook = bookID
        let source = currentChapter.sourceID
        let full = try await chapterListLoader(false, nil)
        try Task.checkCancellation()
        guard originalBook == bookID, source == currentChapter.sourceID else { throw CancellationError() }
        guard !full.isEmpty else { throw ReaderError.storageFailure("未能读取完整目录") }
        return BookExportPreparation.requests(chapters: full, bookContextForChapter: { readerBookContext(for: $0) })
    }

    /// 独立听书章节源（硬化 P0-1）：快照当前目录 + 抓取用例，不持有 ReaderStore。
    /// Session 此后自己 fetch 章节，ReaderView/ReaderStore 释放后仍能自动下一章，
    /// 且听书翻章不再反写阅读器的 currentChapter（耳朵和眼睛彻底分离）。
    func makeReadAloudChapterSource(
        textTransform: ReadAloudTextTransform
    ) -> RepositoryReadAloudChapterSource {
        let snapshot = chapters
        let fetcher = fetchChapterContentUseCase
        let context = ReadAloudBookContext(
            bookID: bookID,
            bookTitle: bookTitle,
            author: bookAuthor ?? "",
            coverURL: bookCoverURL ?? "",
            coverSourceID: currentChapter.sourceID,
            coverLocalPath: effectiveCoverLocalPath
        )
        // 每章单独调 nextChapterURL(after:) 会对整个目录做 firstIndex，目录几千章、id 又有很长的
        // 公共前缀时是 O(n²)，会把主线程冻住十几秒（听书点了没反应）。这里一次反向扫描算完。
        var firstIndexByID: [String: Int] = [:]
        firstIndexByID.reserveCapacity(snapshot.count)
        for (index, chapter) in snapshot.enumerated() where firstIndexByID[chapter.id] == nil {
            firstIndexByID[chapter.id] = index
        }
        var nextURLByIndex = [String?](repeating: nil, count: snapshot.count)
        var nextReadableURL: String?
        for index in snapshot.indices.reversed() {
            nextURLByIndex[index] = nextReadableURL
            if isReadableChapterCandidate(snapshot[index]) {
                nextReadableURL = Self.trimmedNonEmptyString(snapshot[index].url)
            }
        }
        let descriptors = snapshot.enumerated().map { (index, chapter) in
            RepositoryReadAloudChapterSource.ChapterDescriptor(
                index: index,
                title: chapter.title,
                isVolume: chapter.isVolume,
                sourceID: chapter.sourceID,
                chapterID: chapter.id,
                chapterURL: chapter.url,
                // 与正常正文加载同构：跳过卷的下一章 URL（硬化 P0-1 执行契约等价）
                nextChapterURL: nextURLByIndex[firstIndexByID[chapter.id] ?? index],
                chapterTitle: chapter.title,
                bookContext: readerBookContext(for: chapter),
                chapterVariables: chapter.ruleVariables
            )
        }
        return RepositoryReadAloudChapterSource(
            context: context,
            chapters: descriptors,
            textTransform: textTransform,
            fetchText: { [fetcher] descriptor in
                let (content, _) = try await fetcher.execute(
                    sourceID: descriptor.sourceID,
                    chapterURL: descriptor.chapterURL,
                    nextChapterURL: descriptor.nextChapterURL,
                    chapterTitle: descriptor.chapterTitle,
                    bookContext: descriptor.bookContext,
                    chapterVariables: descriptor.chapterVariables
                )
                return content.readerDisplayableText
            },
            // 页面按未裁剪的正文排版（章首的全角缩进也算字符）；朗读文本若被裁掉首尾空白，
            // 朗读位置就比页面坐标少几个字，高亮整体左移并少盖住句尾（切到自动播放的后续章节时尤其明显）。
            preservesSourceOffsets: true
        )
    }

    private func adjacentPageCandidate(
        from slot: ReaderChapterContentSlot?,
        expectedIndex: Int
    ) -> ReaderAdjacentChapterPageCandidate? {
        guard let slot, slot.chapterIndex == expectedIndex else { return nil }
        guard chapters.indices.contains(slot.chapterIndex) else { return nil }
        let chapter = chapters[slot.chapterIndex]
        return ReaderAdjacentChapterPageCandidate(
            id: "\(chapter.id)|\(slot.content.sourceID)|\(slot.content.finalURL ?? "nil")|\(ReaderContentFingerprint.make(for: slot.content.cleanContent))",
            bookID: bookID,
            chapter: chapter,
            chapterIndex: slot.chapterIndex,
            contentRevision: Self.makeContentRevision(for: slot.content, chapterID: chapter.id),
            sourceID: slot.content.sourceID,
            finalURL: slot.content.finalURL,
            cleanContent: slot.content.cleanContent,
            contentTitle: slot.content.title ?? ""
        )
    }

    var chapterIndex: Int {
        if chapters.count == 1,
           chaptersRepresentSameChapter(chapters[0], currentChapter),
           currentChapter.index > 0 {
            return currentChapter.index
        }
        if let index = catalogSnapshot.firstOffsetByID[currentChapter.id] {
            return index
        }
        if let match = catalogSnapshot.firstURLMatch(currentChapter.url),
           match.sourceID == currentChapter.sourceID,
           let offset = catalogSnapshot.firstOffsetByID[match.id] {
            return offset
        }
        if chapters.indices.contains(currentChapter.index) {
            return currentChapter.index
        }
        guard !chapters.isEmpty else {
            return 0
        }
        return min(max(currentChapter.index, 0), chapters.count - 1)
    }

    var canGoPrevious: Bool {
        hasUsableCatalog && readableChapterIndex(before: chapterIndex) != nil
    }

    var canGoNext: Bool {
        hasUsableCatalog && readableChapterIndex(after: chapterIndex) != nil
    }

    var progressText: String {
        progressDisplay.text
    }

    var progressDisplay: ReaderProgressDisplay {
        ReaderProgressDisplay.resolve(
            chapterPosition: chapterIndex + 1,
            totalChapters: chapters.count,
            hasUsableCatalog: hasUsableCatalog && !initialCatalogNeedsRefresh,
            catalogNotice: catalogNotice
        )
    }

    var hasUsableCatalog: Bool {
        chapters.count > 1 && chapters.contains { isReadableChapterCandidate($0) }
    }

    var hasBlockingIssue: Bool {
        issue?.presentation == .blocking
    }

    var diagnosticSummary: String {
        let lines: [String?] = [
            "书名：\(bookTitle)",
            "作者：\(bookAuthor ?? "未知作者")",
            "书籍 ID：\(bookID)",
            "来源：\(currentChapter.sourceID)",
            "当前章节：\(currentChapter.title)",
            "章节地址：\(currentChapter.url)",
            "目录状态：\(catalogNotice ?? (hasUsableCatalog ? "可用，共 \(chapters.count) 章" : "仅保留当前章节"))",
            "当前正文版本：\(contentRevision)",
            "是否有 fallback 正文：\(content == nil ? "否" : "是")",
            "错误标题：\(issue?.title ?? "无")",
            "错误详情：\(issue?.underlyingMessage ?? "无")",
            lastChapterLoadFailure?.diagnosticLines.joined(separator: "\n")
        ]
        return lines.compactMap { $0 }.joined(separator: "\n")
    }

    /// 与书架页同一优先级：自定义封面（bookExtra 异步加载到后即生效）> 构造时传入的本地封面文件。
    /// 朗读封面只按远程地址取会拿到原书封面，与书架页换过的封面不一致。
    var customCoverLocalPath: String? {
        guard let name = bookExtra?.customCover,
              let url = BookCustomCoverFiles.url(for: name),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url.path
    }

    var effectiveCoverLocalPath: String? {
        customCoverLocalPath
            ?? bookCoverLocalPath.flatMap { $0.isEmpty ? nil : $0 }
    }

    func refreshBookExtra() async {
        guard let bookExtraRepository else { return }
        let expectedBookID = bookID
        let revision = bookExtraRevision
        do {
            let loaded = try await bookExtraRepository.fetch(bookID: expectedBookID)
            guard bookID == expectedBookID, bookExtraRevision == revision, !Task.isCancelled else { return }
            bookExtra = loaded
        } catch {
            // Keep an already loaded preference if a later read fails.
        }
    }

    func setBookFanjianMode(_ mode: Int?) async {
        guard let bookExtraRepository, !isSwitchingSource, !progressSavesSuspended else { return }
        let expectedBookID = bookID
        let revision = UUID()
        bookExtraRevision = revision
        // Source migration must drain metadata writes as well as progress writes,
        // so an old-book save cannot recreate a row deleted by the migration.
        progressSaveGate.enter()
        defer { progressSaveGate.leave() }
        do {
            _ = try await bookExtraRepository.fetch(bookID: expectedBookID)
            guard bookID == expectedBookID, bookExtraRevision == revision, !Task.isCancelled else { return }
            let updated = try await bookExtraRepository.update(bookID: expectedBookID) { $0.fanjianMode = mode }
            guard bookID == expectedBookID, bookExtraRevision == revision else { return }
            bookExtra = updated
        } catch {
            guard bookID == expectedBookID, bookExtraRevision == revision else { return }
            errorMessage = "更新书籍繁简设置失败：\(error.localizedDescription)"
        }
    }

    func load() async {
        openingTrace?.mark("readerLoad")
        let loadGeneration = beginChapterLoad()
        isLoading = true
        errorMessage = nil
        issue = nil
        defer {
            if isCurrentChapterLoad(loadGeneration) {
                isLoading = false
            }
        }

        do {
            await refreshBookExtra()
            guard isCurrentChapterLoad(loadGeneration) else { return }
            let progress = try await progressService.fetch(bookID: bookID)
            openingTrace?.mark("progressFetched")
            guard isCurrentChapterLoad(loadGeneration) else { return }
            let shouldUseSavedPreferredChapter = !didBootstrapProgress && restoreSavedProgressOnInitialLoad
            let preferredURL = shouldUseSavedPreferredChapter ? progress?.chapterURL : currentChapter.url
            let preferredTitle = shouldUseSavedPreferredChapter ? progress?.chapterTitle : currentChapter.title

            if chapters.count <= 1, !didBootstrapProgress, restoreSavedProgressOnInitialLoad,
               let progress, let savedChapter = openingChapter(from: progress) {
                // A one-row seed can predate the progress write from the last session.
                // Use the new chapter address before fetching an opening snapshot.
                currentChapter = savedChapter
                catalogSnapshot = ChapterCatalogSnapshot(chapters: [savedChapter])
                initialCatalogNeedsRefresh = chapterListLoader != nil
            }
            if chapters.count <= 1,
               let bookURL = catalogBookContext?["bookUrl"] ?? currentChapter.bookUrl ?? bookDetailURL,
               let snapshot = await fetchChapterListUseCase.readerOpeningSnapshot(
                    sourceID: currentChapter.sourceID, bookURL: bookURL, chapterURL: currentChapter.url) {
                guard isCurrentChapterLoad(loadGeneration) else { return }
                openingSnapshot = snapshot
                currentChapter = snapshot.chapter
                catalogSnapshot = ChapterCatalogSnapshot(chapters: [snapshot.chapter])
                if !snapshot.chapterListURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    chapterListURL = snapshot.chapterListURL
                }
                initialTocHTML = snapshot.tocHTML ?? initialTocHTML
                catalogBookContext = snapshot.bookContext
                initialCatalogNeedsRefresh = true
                openingTrace?.mark("openingSnapshotRestored")
            }
            let shouldSyncCatalogBeforeContent = !isReadableChapterCandidate(currentChapter)
            if shouldSyncCatalogBeforeContent {
                _ = await syncChapterList(
                    preferredChapterURL: preferredURL,
                    preferredChapterTitle: preferredTitle,
                    reason: .readerInitial,
                    expectedLoadGeneration: loadGeneration
                )
            } else if chapters.count <= 1 || !hasUsableCatalog {
                catalogNotice = "正在后台补全目录。"
            }
            guard isCurrentChapterLoad(loadGeneration) else { return }

            if let progress {
                if progress.isInBookshelf {
                    isPersistedBookshelfEntry = true
                }
            }

            if let progress, !didBootstrapProgress, restoreSavedProgressOnInitialLoad {
                let shouldRestoreProgress = shouldRestoreSavedProgress(
                    chapterURL: progress.chapterURL,
                    chapterTitle: progress.chapterTitle
                )

                if shouldRestoreProgress,
                   let relocated = ReaderCatalogCoordinator.relocatedChapter(
                       for: progress,
                       in: chapters,
                       fallbackIndex: progress.locator?.chapterIndex ?? currentChapter.index
                   ) {
                    currentChapter = relocated
                    restoreInitialPosition(from: progress)
                } else if shouldRestoreProgress,
                          !isCatalogNavigationChapter(currentChapter),
                          chapterMatchesProgress(currentChapter, progress: progress) {
                    restoreInitialPosition(from: progress)
                } else {
                    if isCatalogNavigationChapter(currentChapter) {
                        currentChapter = preferredCatalogFallbackChapter(in: chapters)
                    }
                    initialOffset = 0
                    initialTextOffset = 0
                    restoredSublinePosition = nil
                }
            }
            guard isReadableChapterCandidate(currentChapter) else {
                throw ReaderError.invalidSource("目录中没有可阅读章节，请刷新目录")
            }
            let output: ChapterContentModel
            do {
                openingTrace?.mark("contentStart")
                output = try await fetchContentWithTransientRetry(for: currentChapter)
                openingTrace?.mark("contentFetched")
            } catch {
                if await repairChapterFromCatalog(
                    after: error,
                    failedChapter: currentChapter,
                    preferredOffset: initialOffset,
                    loadGeneration: loadGeneration
                ) {
                    return
                }
                throw error
            }
            guard isCurrentChapterLoad(loadGeneration) else { return }
            resetChapterReviews(for: currentChapter)
            applyContent(output)
            openingTrace?.mark("contentApplied")
            let firstOpening = !didBootstrapProgress
            didBootstrapProgress = true
            lastFailedRecord = nil
            lastChapterLoadFailure = nil
            schedulePrefetchIfNeeded()
            if !shouldSyncCatalogBeforeContent {
                scheduleBackgroundCatalogSync(
                    preferredChapterURL: preferredURL,
                    preferredChapterTitle: preferredTitle,
                    firstOpening: firstOpening
                )
            }
        } catch {
            guard isCurrentChapterLoad(loadGeneration) else { return }
            presentIssue(
                error,
                context: .initialLoad,
                failedChapter: currentChapter,
                hasFallbackContent: content != nil,
                loadGeneration: loadGeneration
            )
            recordFailedOperation(.loadCurrentChapter(context: .initialLoad))
        }
    }

    /// 过滤规则变化后：丢掉按旧规则整理好的相邻章节，再重读当前章节（缓存里是原文，不重新下载）。
    @discardableResult
    func applyContentFilterChange() async -> Bool {
        clearChapterSlots()
        return await reload()
    }

    @discardableResult
    func reload() async -> Bool {
        guard didBootstrapProgress else {
            await load()
            return content != nil
        }
        return await transitionToChapter(
            currentChapter,
            offset: initialOffset,
            context: .reloadCurrentChapter,
            retry: true
        )
    }

    @discardableResult
    func goToPreviousChapter() async -> Bool {
        await goToPreviousChapter(from: chapterIndex)
    }

    /// Chapter turn relative to an explicit base index. Toolbar commands pass
    /// the *visible* chapter: after continuous page turning, the store's own
    /// `chapterIndex` may still point at the originally opened chapter, and
    /// stepping from it would move the user backwards.
    @discardableResult
    func goToPreviousChapter(from baseIndex: Int) async -> Bool {
        guard let targetIndex = readableChapterIndex(before: baseIndex) else { return false }
        return await transitionToChapter(
            chapters[targetIndex],
            offset: 0,
            context: .previousChapter
        )
    }

    @discardableResult
    func goToNextChapter() async -> Bool {
        await goToNextChapter(from: chapterIndex)
    }

    /// See `goToPreviousChapter(from:)`.
    @discardableResult
    func goToNextChapter(from baseIndex: Int, retry: Bool = false, autoReadTargetID: String? = nil) async -> Bool {
        let targetIndex: Int
        if let autoReadTargetID {
            guard let offset = catalogSnapshot.firstOffsetByID[autoReadTargetID],
                  isReadableChapterCandidate(chapters[offset]) else { return false }
            targetIndex = offset
        } else {
            guard let offset = readableChapterIndex(after: baseIndex) else { return false }
            targetIndex = offset
        }
        return await transitionToChapter(
            chapters[targetIndex],
            offset: 0,
            context: .nextChapter,
            retry: retry
        )
    }

    func chapterCacheRequests(after index: Int, limit: Int) -> [ReaderChapterCacheRequest] {
        forwardReadableChapterIndices(after: index, count: limit).map { index in
            let chapter = chapters[index]
            return ReaderChapterCacheRequest(chapter: chapter, nextChapterURL: nextChapterURL(after: chapter),
                                             bookContext: readerBookContext(for: chapter))
        }
    }

    func completeChapterCacheRequests(after anchor: ChapterItem, limit: Int? = nil) async throws -> [ReaderChapterCacheRequest] {
        let requests = try await completeBookRequests().filter { isReadableChapterCandidate($0.chapter) }
        let index: Int
        if let exact = requests.firstIndex(where: { $0.chapter.id == anchor.id || chapterURLMatches($0.chapter.url, anchor.url) }) {
            index = exact
        } else {
            let matches = requests.indices.filter { chaptersRepresentSameChapter(requests[$0].chapter, anchor) }
            guard matches.count == 1, let match = matches.first else {
                throw ReaderError.storageFailure("完整目录未找到当前章节。请刷新目录后重试。")
            }
            index = match
        }
        let upcoming = requests.indices.dropFirst(index + 1)
        return upcoming.prefix(limit ?? upcoming.count).map { index in
            let request = requests[index]
            return ReaderChapterCacheRequest(chapter: request.chapter,
                                             nextChapterURL: requests.indices.contains(index + 1) ? requests[index + 1].chapter.url : nil,
                                             bookContext: request.bookContext)
        }
    }

    func recenterPageWindow(around requestedChapterIndex: Int) async {
        guard !chapters.isEmpty else { return }
        let center = min(max(requestedChapterIndex, 0), chapters.count - 1)
        if pageWindowRecenterCenter == center, let existing = pageWindowRecenterTask {
            await existing.value
            return
        }
        pageWindowRecenterTask?.cancel()
        let recenterID = UUID()
        pageWindowRecenterCenter = center
        pageWindowRecenterID = recenterID
        let task = Task { @MainActor in
            await performPageWindowRecenter(around: center)
        }
        pageWindowRecenterTask = task
        await task.value
        if pageWindowRecenterID == recenterID {
            pageWindowRecenterTask = nil
            pageWindowRecenterCenter = nil
            pageWindowRecenterID = nil
        }
    }

    func hasWindowContent(at index: Int) -> Bool {
        guard chapters.indices.contains(index) else { return false }
        return pageWindowContent(for: chapters[index], at: index) != nil
    }

    func ensureNextChapterVisible(after sourceChapterIndex: Int) {
        ensureAdjacentChapterVisible(previous: false, from: sourceChapterIndex)
    }

    func ensurePreviousChapterVisible(before sourceChapterIndex: Int) {
        ensureAdjacentChapterVisible(previous: true, from: sourceChapterIndex)
    }

    private func ensureAdjacentChapterVisible(previous: Bool, from sourceChapterIndex: Int) {
        let targetIndex = previous
            ? readableChapterIndex(before: sourceChapterIndex)
            : readableChapterIndex(after: sourceChapterIndex)
        guard let targetIndex, chapters.indices.contains(targetIndex) else { return }
        let clampedCenter = min(max(sourceChapterIndex, 0), chapters.count - 1)
        if let existing = pageWindowContent(for: chapters[targetIndex], at: targetIndex) {
            syncAdjacentSlotIfNeeded(existing, for: chapters[targetIndex], at: targetIndex)
            if abs(clampedCenter - pageWindowCenterChapterIndex) <= 1,
               !pageWindowCandidates.contains(where: { $0.chapterIndex == targetIndex }) {
                pageWindowCenterChapterIndex = clampedCenter
                refreshPageWindowCandidates()
            }
            return
        }
        let expectedNavGen = navigationGeneration
        let expectedLoadGen = chapterLoadGeneration
        if previous {
            guard priorityPreviousChapterIndex != targetIndex || priorityPreviousChapterTask == nil else { return }
            priorityPreviousChapterTask?.cancel()
            priorityPreviousChapterIndex = targetIndex
            priorityPreviousChapterTask = Task(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                await self.loadPageWindowChapter(
                    at: targetIndex,
                    mode: .foreground,
                    anchorCenter: clampedCenter,
                    expectedNavGeneration: expectedNavGen,
                    expectedLoadGeneration: expectedLoadGen
                )
                await MainActor.run {
                    if self.priorityPreviousChapterIndex == targetIndex {
                        self.priorityPreviousChapterIndex = nil
                        self.priorityPreviousChapterTask = nil
                    }
                }
            }
        } else {
            guard priorityNextChapterIndex != targetIndex || priorityNextChapterTask == nil else { return }
            priorityNextChapterTask?.cancel()
            priorityNextChapterIndex = targetIndex
            priorityNextChapterTask = Task(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                await self.loadPageWindowChapter(
                    at: targetIndex,
                    mode: .foreground,
                    anchorCenter: clampedCenter,
                    expectedNavGeneration: expectedNavGen,
                    expectedLoadGeneration: expectedLoadGen
                )
                await MainActor.run {
                    if self.priorityNextChapterIndex == targetIndex {
                        self.priorityNextChapterIndex = nil
                        self.priorityNextChapterTask = nil
                    }
                }
            }
        }
    }

    private func syncAdjacentSlotIfNeeded(_ output: ChapterContentModel, for chapter: ChapterItem, at index: Int) {
        if index == chapterIndex - 1 {
            previousChapterSlot = makeContentSlot(for: chapter, content: output)
            refreshAdjacentPageCandidates()
        } else if index == chapterIndex + 1 {
            nextChapterSlot = makeContentSlot(for: chapter, content: output)
            refreshAdjacentPageCandidates()
        }
    }

    /// 连续滚动模式下将相邻章节加载进页面窗口（不触发整章切换与跳转至末页），
    /// 以便滚动容器无缝前插/追加并保持当前阅读偏移不变。
    @discardableResult
    func loadAdjacentChapterIntoWindow(previous: Bool, from sourceChapterIndex: Int) async -> Bool {
        let targetIndex = previous
            ? readableChapterIndex(before: sourceChapterIndex)
            : readableChapterIndex(after: sourceChapterIndex)
        guard let targetIndex, chapters.indices.contains(targetIndex) else { return false }
        let targetChapter = chapters[targetIndex]
        guard isReadableChapterCandidate(targetChapter) else { return false }
        let expectedBookID = bookID
        let expectedNavGen = navigationGeneration
        let expectedLoadGen = chapterLoadGeneration
        let clampedCenter = min(max(sourceChapterIndex, 0), chapters.count - 1)
        if let existing = pageWindowContent(for: targetChapter, at: targetIndex) {
            if abs(clampedCenter - pageWindowCenterChapterIndex) <= 1 {
                pageWindowCenterChapterIndex = clampedCenter
            }
            syncAdjacentSlotIfNeeded(existing, for: targetChapter, at: targetIndex)
            refreshPageWindowCandidates()
            return true
        }
        do {
            let output = try await fetchContent(for: targetChapter, mode: .foreground)
            guard !Task.isCancelled,
                  bookID == expectedBookID,
                  navigationGeneration == expectedNavGen,
                  chapterLoadGeneration == expectedLoadGen,
                  chapters.indices.contains(targetIndex),
                  chapters[targetIndex].id == targetChapter.id,
                  chapters[targetIndex].sourceID == targetChapter.sourceID else { return false }
            if abs(clampedCenter - pageWindowCenterChapterIndex) <= 1 {
                pageWindowCenterChapterIndex = clampedCenter
            }
            storePageWindowSlot(output, for: targetChapter)
            syncAdjacentSlotIfNeeded(output, for: targetChapter, at: targetIndex)
            refreshPageWindowCandidates()
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard bookID == expectedBookID,
                  navigationGeneration == expectedNavGen,
                  chapterLoadGeneration == expectedLoadGen else { return false }
            let context: ReaderIssueContext = previous ? .previousChapter : .nextChapter
            presentIssue(
                error,
                context: context,
                failedChapter: targetChapter,
                hasFallbackContent: content != nil
            )
            recordFailedOperation(.loadSpecificChapter(targetChapter, offset: 0, context: context))
            return false
        }
    }

    private func performPageWindowRecenter(around center: Int) async {
        pageWindowCenterChapterIndex = center
        pruneChapterTextCaches()
        refreshPageWindowCandidates()
        schedulePrefetchIfNeeded(around: center)

        await loadPageWindowChapter(at: center, mode: .prefetch)
        if let nextIndex = readableChapterIndex(after: center) {
            await loadPageWindowChapter(at: nextIndex, mode: .prefetch)
        }
        if let previousIndex = readableChapterIndex(before: center) {
            await loadPageWindowChapter(at: previousIndex, mode: .prefetch)
        }

        refreshPageWindowCandidates()
        if !Task.isCancelled { schedulePrefetchIfNeeded(around: center) }
    }

    private func loadPageWindowChapter(
        at index: Int,
        mode: ReaderChapterContentLoadMode,
        anchorCenter: Int? = nil,
        expectedNavGeneration: UInt64? = nil,
        expectedLoadGeneration: UUID? = nil
    ) async {
        guard chapters.indices.contains(index),
              mode == .foreground || !automaticChapterWorkPaused else { return }
        let chapter = chapters[index]
        guard isReadableChapterCandidate(chapter), !Task.isCancelled else { return }
        let expectedBookID = bookID
        if let existing = pageWindowContent(for: chapter, at: index) {
            if ReaderRichTextPolicy.preparesDisplayAttributes {
                _ = try? await fetchChapterContentUseCase.prepareForDisplay(existing, chapterURL: chapter.url, bookURL: readerBookContext(for: chapter)["bookUrl"], bookScope: readerFilterBookScope)
            }
            return
        }
        do {
            let output = try await fetchContent(for: chapter, mode: mode)
            guard !Task.isCancelled, bookID == expectedBookID,
                  expectedNavGeneration == nil || navigationGeneration == expectedNavGeneration,
                  expectedLoadGeneration == nil || chapterLoadGeneration == expectedLoadGeneration,
                  chapters.indices.contains(index), chapters[index].id == chapter.id,
                  chapters[index].sourceID == chapter.sourceID else { return }
            if let anchorCenter, abs(anchorCenter - pageWindowCenterChapterIndex) <= 1 {
                pageWindowCenterChapterIndex = anchorCenter
            }
            storePageWindowSlot(output, for: chapter)
            syncAdjacentSlotIfNeeded(output, for: chapter, at: index)
            refreshPageWindowCandidates()
        } catch {
            return
        }
    }

    func cancelBackgroundChapterWork() {
        cancelAutomaticPrefetch()
        pageWindowRecenterTask?.cancel()
        pageWindowRecenterTask = nil
        pageWindowRecenterCenter = nil
        pageWindowRecenterID = nil
        priorityNextChapterTask?.cancel()
        priorityNextChapterTask = nil
        priorityNextChapterIndex = nil
        priorityPreviousChapterTask?.cancel()
        priorityPreviousChapterTask = nil
        priorityPreviousChapterIndex = nil
        chapterLoadCoordinator.cancelPrefetchLoads()
        automaticPrefetchAnchorIndex = nil
    }

    /// Promote the current trial only after older trial writes have drained.
    /// New saves are suspended until membership is durable, so they cannot
    /// overwrite it with a captured `false` value. Source switches share this gate.
    func addToBookshelf() async throws {
        guard !isAddingToBookshelf, !isSwitchingSource,
              !progressSavesSuspended, sourceSwitchConflict == nil else {
            throw ReaderError.storageFailure("正在保存或换源，请稍后再试。")
        }
        guard !isPersistedBookshelfEntry else { return }
        let expectedBookID = bookID
        isAddingToBookshelf = true
        suspendProgressSaves()
        defer {
            resumeProgressSaves()
            isAddingToBookshelf = false
        }
        try await progressSaveGate.waitUntilDrained()
        try Task.checkCancellation()
        guard bookID == expectedBookID else { throw CancellationError() }
        let snapshot = makeProgressSaveSnapshot(offset: lastSavedOffset, update: lastProgressUpdate)
        try await progressService.save(
            bookID: snapshot.bookID, bookTitle: snapshot.bookTitle,
            bookAuthor: snapshot.bookAuthor, coverURL: snapshot.bookCoverURL,
            chapterURL: snapshot.chapterURL, chapterTitle: snapshot.chapterTitle,
            offset: snapshot.offset, locator: snapshot.locator,
            isInBookshelf: true, updatedAt: snapshot.updatedAt
        )
        // There is no suspension between confirming identity and publishing it.
        guard bookID == expectedBookID else { throw CancellationError() }
        isPersistedBookshelfEntry = true
        BookshelfChangeEvent.post(.bookUpserted(bookID: expectedBookID))
    }

    func persist(offset: Double) async {
        await persist(snapshot: makeProgressSaveSnapshot(offset: offset, update: lastProgressUpdate))
    }

    private func persist(snapshot: ReaderProgressSaveSnapshot) async {
        // Suspended while a switch commit runs, and stale for any book that is
        // no longer current. The gate below additionally serializes against
        // the commit: saves already in flight finish before the migration runs.
        guard !progressSavesSuspended, snapshot.bookID == bookID else { return }
        progressSaveGate.enter()
        defer { progressSaveGate.leave() }
        let checkpointChapter = checkpointChapterID == snapshot.locator.chapterID ? nil : chapters.first {
            $0.id == snapshot.locator.chapterID || ($0.sourceID == snapshot.locator.sourceID && $0.url == snapshot.chapterURL)
        }
        let checkpointContext = checkpointChapter.map { catalogBookContext ?? readerBookContext(for: $0) }
        let checkpointNext = checkpointChapter.flatMap { chapter in
            nextChapterURL(after: chapter).flatMap { url in chapters.first { $0.url == url && !$0.isVolume } }
        }
        let checkpointUseCase = fetchChapterListUseCase
        // 指纹查询并发进行，只在后台落盘时才等待，不拖慢进度保存。
        let checkpointFingerprint: Task<String?, Never>? = checkpointChapter.map { chapter in
            Task(priority: .utility) {
                (try? await checkpointUseCase.sourceRepositoryForOpeningSnapshot(chapter.sourceID))
                    .map(FetchChapterListUseCase.ruleFingerprint)
            }
        }
        do {
            let belongsToShelf = isPersistedBookshelfEntry || UserDefaults.standard.bool(forKey: "bs_autoAddOnRead")
            try await progressService.save(
                bookID: snapshot.bookID,
                bookTitle: snapshot.bookTitle,
                bookAuthor: snapshot.bookAuthor,
                coverURL: snapshot.bookCoverURL,
                chapterURL: snapshot.chapterURL,
                chapterTitle: snapshot.chapterTitle,
                offset: snapshot.offset,
                locator: snapshot.locator,
                isInBookshelf: belongsToShelf,
                updatedAt: snapshot.updatedAt
            )
            if actualReadingGate.canRecordProgressSave(source: .actualReading), bookID == snapshot.bookID {
                LastActualReadingStore.shared.record(
                    bookID: snapshot.bookID,
                    sourceID: snapshot.locator.sourceID,
                    mediaKind: "text",
                    isLocal: false,
                    lastReadAt: snapshot.updatedAt,
                    source: .actualReading
                )
            }
            if bookID == snapshot.bookID { isPersistedBookshelfEntry = belongsToShelf }
            if let chapter = checkpointChapter, let context = checkpointContext {
                checkpointChapterID = chapter.id
                Task(priority: .utility) {
                    await checkpointUseCase.rememberReaderOpeningChapter(chapter, nextChapter: checkpointNext,
                        chapterListURL: context["tocUrl"] ?? "", bookContext: context,
                        expectingFingerprint: await checkpointFingerprint?.value, capturedAt: snapshot.updatedAt)
                }
            }
            ReaderPageProgressStore.save(
                bookID: snapshot.locator.bookID,
                chapterID: snapshot.locator.chapterID,
                chapterIndex: snapshot.locator.chapterIndex,
                chapterTitle: snapshot.locator.chapterTitle,
                pageIndex: snapshot.locator.pageIndex,
                totalPages: snapshot.locator.totalPages,
                textOffset: snapshot.locator.textOffset,
                paragraphIndex: snapshot.locator.paragraphIndex,
                lineOffsetFraction: snapshot.locator.readingMode == .verticalScroll ? snapshot.lineOffsetFraction : nil,
                chapterHeaderOffset: snapshot.locator.readingMode == .verticalScroll ? snapshot.chapterHeaderOffset : nil,
                layoutSignature: snapshot.locator.readingMode == .verticalScroll ? snapshot.layoutSignature : nil,
                updatedAt: snapshot.updatedAt
            )
            if isCurrentProgressSnapshot(snapshot) {
                lastSavedOffset = snapshot.offset
            }
        } catch {
            if isCurrentProgressSnapshot(snapshot) {
                errorMessage = error.localizedDescription
            }
        }
    }

    func recordProgress(update: ReaderProgressUpdate) {
        let clampedUpdate = clampedProgressUpdate(update)
        lastProgressUpdate = clampedUpdate
        lastSavedOffset = Double(clampedUpdate.pageIndex)
    }

    func recordPagePosition(pageIndex: Int, totalPages: Int) {
        recordProgress(update: fallbackProgressUpdate(pageIndex: pageIndex, totalPages: totalPages))
    }

    func scheduleProgressSave(update: ReaderProgressUpdate) {
        let previousUpdate = lastProgressUpdate
        recordProgress(update: update)
        guard previousUpdate != lastProgressUpdate else {
            return
        }
        debouncedProgressSaveTask?.cancel()
        let snapshot = makeProgressSaveSnapshot(offset: Double(max(update.pageIndex, 0)), update: lastProgressUpdate)
        debouncedProgressSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.persist(snapshot: snapshot)
        }
    }

    func scheduleProgressSave(
        chapterID: String,
        chapterURL: String,
        chapterTitle: String,
        chapterIndex: Int,
        sourceID: String,
        update: ReaderProgressUpdate
    ) {
        let clampedUpdate = clampedProgressUpdate(update)
        let previousUpdate = lastProgressUpdate
        lastProgressUpdate = clampedUpdate
        lastSavedOffset = Double(clampedUpdate.pageIndex)
        guard previousUpdate != lastProgressUpdate else {
            return
        }
        debouncedProgressSaveTask?.cancel()
        let snapshot = makeProgressSaveSnapshot(
            chapterID: chapterID,
            chapterURL: chapterURL,
            chapterTitle: chapterTitle,
            chapterIndex: chapterIndex,
            sourceID: sourceID,
            offset: Double(max(clampedUpdate.pageIndex, 0)),
            update: clampedUpdate
        )
        debouncedProgressSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.persist(snapshot: snapshot)
        }
    }

    func scheduleProgressSave(pageIndex: Int, totalPages: Int) {
        scheduleProgressSave(update: fallbackProgressUpdate(pageIndex: pageIndex, totalPages: totalPages))
    }

    func flushPendingProgressSave() async {
        let snapshot = makeProgressSaveSnapshot(offset: lastSavedOffset, update: lastProgressUpdate)
        debouncedProgressSaveTask?.cancel()
        debouncedProgressSaveTask = nil
        await persist(snapshot: snapshot)
    }

    func flushPendingProgressSaveInBackground() {
        let snapshot = makeProgressSaveSnapshot(offset: lastSavedOffset, update: lastProgressUpdate)
        debouncedProgressSaveTask?.cancel()
        debouncedProgressSaveTask = nil
        Task { [self] in
            await self.persist(snapshot: snapshot)
        }
    }

    @discardableResult
    func flushProgressSaveInBackground(
        chapterID: String,
        chapterURL: String,
        chapterTitle: String,
        chapterIndex: Int,
        sourceID: String,
        update: ReaderProgressUpdate,
        notifyBookshelfWhenSaved: Bool = false
    ) -> Task<Void, Never> {
        let clampedUpdate = clampedProgressUpdate(update)
        lastProgressUpdate = clampedUpdate
        lastSavedOffset = Double(clampedUpdate.pageIndex)
        let snapshot = makeProgressSaveSnapshot(
            chapterID: chapterID,
            chapterURL: chapterURL,
            chapterTitle: chapterTitle,
            chapterIndex: chapterIndex,
            sourceID: sourceID,
            offset: Double(max(clampedUpdate.pageIndex, 0)),
            update: clampedUpdate
        )
        debouncedProgressSaveTask?.cancel()
        debouncedProgressSaveTask = nil
        return Task { [self] in
            await self.persist(snapshot: snapshot)
            // 书架只在启动、下拉和少数事件时重载，读完退回书架看到的还是旧进度；
            // 退出阅读页时进度落盘后通知一次（不在每次翻页保存时通知，避免打扰其他监听者）。
            if notifyBookshelfWhenSaved {
                BookshelfChangeEvent.post(.progressUpdated(bookID: snapshot.bookID))
            }
        }
    }

    private func clampedProgressUpdate(_ update: ReaderProgressUpdate) -> ReaderProgressUpdate {
        let clampedPage = min(max(update.pageIndex, 0), max(update.totalPages - 1, 0))
        let clampedTotal = max(update.totalPages, 1)
        return ReaderProgressUpdate(
            pageIndex: clampedPage,
            totalPages: clampedTotal,
            paragraphIndex: max(update.paragraphIndex, 0),
            textOffset: max(update.textOffset, 0),
            scrollOffset: update.scrollOffset,
            progressPercent: ReaderProgressUpdate.progressPercent(pageIndex: clampedPage, totalPages: clampedTotal),
            fontSize: update.fontSize,
            lineHeight: update.lineHeight,
            screenSize: update.screenSize,
            readingMode: update.readingMode,
            lineOffsetFraction: update.readingMode == .verticalScroll ? update.lineOffsetFraction : nil,
            chapterHeaderOffset: update.readingMode == .verticalScroll ? update.chapterHeaderOffset : nil,
            layoutSignature: update.readingMode == .verticalScroll ? update.layoutSignature : nil
        )
    }

    func dismissIssue() {
        issue = nil
        errorMessage = nil
    }

    /// 当前导航代次（只读快照）：支付确认等跨时长的显式流程在打开时
    /// 捕获，回调时校验，避免在用户已导航后自动刷新旧上下文。
    var currentGeneration: UInt64 { navigationGeneration }

    /// 记录失败操作并绑定当前书籍与导航代次，供登录后恢复时校验有效性。
    private func recordFailedOperation(_ operation: ReaderRetryOperation) {
        lastFailedRecord = FailedOperationRecord(
            operation: operation,
            bookID: bookID,
            generation: navigationGeneration
        )
    }

    @discardableResult
    func retryLastFailedOperation(requireCurrentGeneration: Bool = true) async -> Bool {
        guard let record = lastFailedRecord else {
            return await reload()
        }
        // 登录后只恢复仍有效的失败项：用户已切换书籍或再次导航后，旧记录
        // 失效，不得把旧章节/目录操作重放到新上下文上。显式用户重试
        // （问题卡片、支付后刷新）传 false，保持原有行为。
        if record.bookID != bookID || (requireCurrentGeneration && record.generation != navigationGeneration) {
            lastFailedRecord = nil
            return false
        }

        let retryGeneration = navigationGeneration
        switch record.operation {
        case .loadCurrentChapter(let context):
            let retryChapter = await refreshCatalogBeforeRetryIfNeeded(for: currentChapter)
            guard !Task.isCancelled, bookID == record.bookID, navigationGeneration == retryGeneration else { return false }
            clearContentCache(for: retryChapter)
            return await transitionToChapter(
                retryChapter,
                offset: initialOffset,
                context: context == .initialLoad ? .retryCurrentChapter : context,
                retry: true
            )
        case .loadSpecificChapter(let chapter, let offset, let context):
            let retryChapter = await refreshCatalogBeforeRetryIfNeeded(for: chapter)
            guard !Task.isCancelled, bookID == record.bookID, navigationGeneration == retryGeneration else { return false }
            clearContentCache(for: retryChapter)
            return await transitionToChapter(retryChapter, offset: offset, context: context, retry: true)
        case .reloadCatalog:
            return await reloadCatalog()
        }
    }

    /// 显式重试指定章节跳转：核对仍属于当前书籍，复用现有重试与目录修复机制，
    /// 同时保留普通跳转 `jumpToChapter(_:)` 的重复失败保护。
    @discardableResult
    func retryChapterJump(_ chapter: ChapterItem, bookID expectedBookID: String) async -> Bool {
        guard !chapter.isVolume, bookID == expectedBookID else { return false }
        if let record = lastFailedRecord, record.bookID == expectedBookID {
            let targetsChapter: Bool
            switch record.operation {
            case .loadSpecificChapter(let failedChapter, _, _):
                targetsChapter = chaptersRepresentSameChapter(failedChapter, chapter)
            case .loadCurrentChapter:
                targetsChapter = chaptersRepresentSameChapter(currentChapter, chapter)
            case .reloadCatalog:
                targetsChapter = false
            }
            if targetsChapter {
                return await retryLastFailedOperation(requireCurrentGeneration: false)
            }
        }
        if let failure = lastChapterLoadFailure,
           failure.bookID == expectedBookID,
           (failure.chapterID == chapter.id || chapterURLMatches(failure.url, chapter.url)) {
            let retryGeneration = navigationGeneration
            let retryChapter = await refreshCatalogBeforeRetryIfNeeded(for: chapter)
            guard !Task.isCancelled, bookID == expectedBookID, navigationGeneration == retryGeneration else { return false }
            clearContentCache(for: retryChapter)
            return await transitionToChapter(retryChapter, offset: 0, context: .jumpChapter, retry: true)
        }
        clearContentCache(for: chapter)
        return await transitionToChapter(chapter, offset: 0, context: .jumpChapter, retry: true)
    }

    @discardableResult
    func reloadCatalog() async -> Bool {
        guard !isRefreshingCatalog else { return false }
        isRefreshingCatalog = true
        defer { isRefreshingCatalog = false }
        catalogSyncTask?.cancel()
        catalogSyncTask = nil
        recordFailedOperation(.reloadCatalog)
        clearFailedTargetErrorCache()
        let loadGeneration = chapterLoadGeneration
        let previousChapter = currentChapter
        let previousOffset = initialOffset
        let success = await syncChapterList(
            preferredChapterURL: currentChapter.url,
            preferredChapterTitle: currentChapter.title,
            forceRefresh: true,
            reason: .explicitReload,
            expectedLoadGeneration: loadGeneration
        )
        guard isCurrentChapterLoad(loadGeneration) else { return false }
        if success {
            if issue?.context == .catalogLoad {
                dismissIssue()
            }
            let targetChapter = isReadableChapterCandidate(currentChapter)
                ? currentChapter
                : preferredCatalogFallbackChapter(in: chapters)
            if content == nil
                || previousChapter.id != targetChapter.id
                || !isReadableChapterCandidate(previousChapter) {
                let offset = chaptersRepresentSameChapter(previousChapter, targetChapter) ? previousOffset : 0
                return await transitionToChapter(
                    targetChapter,
                    offset: offset,
                    context: .reloadCurrentChapter
                )
            }
        } else {
            presentIssue(
                ReaderError.storageFailure(catalogNotice ?? "目录加载失败"),
                context: .catalogLoad,
                failedChapter: currentChapter,
                hasFallbackContent: content != nil
            )
        }
        return success
    }

    private func refreshCatalogBeforeRetryIfNeeded(for chapter: ChapterItem) async -> ChapterItem {
        guard let failure = lastChapterLoadFailure,
              failure.chapterID == chapter.id || failure.url == chapter.url else {
            return chapter
        }
        guard ReaderCatalogRepairPolicy.shouldAttempt(
            errorCategory: failure.errorCategory,
            failedChapterIsReadable: isReadableChapterCandidate(chapter),
            hasUsableCatalog: hasUsableCatalog,
            chapterCount: chapters.count,
            canLoadCatalog: chapterListLoader != nil
        ) else {
            return chapter
        }
        _ = await syncChapterList(
            preferredChapterURL: chapter.url,
            preferredChapterTitle: chapter.title,
            reason: .readerRepair
        )
        clearContentCache(for: chapter)
        return chapters.first(where: { chaptersRepresentSameChapter($0, chapter) }) ?? chapter
    }

    @discardableResult
    func recoverToFirstChapter() async -> Bool {
        let firstReadable = preferredCatalogFallbackChapter(in: chapters)
        return await transitionToChapter(firstReadable, offset: 0, context: .jumpChapter)
    }

    @discardableResult
    func skipFailedChapter() async -> Bool {
        let context = issue?.context ?? .jumpChapter
        guard let failure = lastChapterLoadFailure,
              let failedChapter = chapters.first(where: {
                  $0.id == failure.chapterID
                      || ($0.sourceID == failure.sourceID && $0.url == failure.url)
              }),
              let target = skipTargetChapter(after: failedChapter, context: context) else {
            return false
        }
        clearContentCache(for: failedChapter)
        chapterFailureTracker.clear(key: chapterFailureKey(for: failedChapter))
        return await transitionToChapter(target, offset: 0, context: context)
    }

    /// 内存里的章节槽为省内存会清空 rawContent；段评标记在 cleanContent 里原样保留，
    /// 所以 rawContent 为空时改用 cleanContent，预取/回看过的章节也能列出段评。
    static func inlineParagraphComments(in content: ChapterContentModel) -> [ReaderInlineMedia.ParagraphComment] {
        let raw = ReaderInlineMedia.paragraphComments(in: content.rawContent)
        return raw.isEmpty ? ReaderInlineMedia.paragraphComments(in: content.cleanContent) : raw
    }

    static func canDisplayInlineParagraphCommentBubbles(in content: ChapterContentModel) -> Bool {
        ReaderInlineMedia.attachments(in: content.cleanContent).contains { $0.listedCommentCount != nil }
            && content.readerDisplayableText.contains("\u{fffc}")
    }

    static func emptyReviewsMessage(
        inline: [ReaderInlineMedia.ParagraphComment],
        sourceError: String? = nil
    ) -> String? {
        guard inline.isEmpty else { return nil }
        if sourceError?.contains("缺少 reviewUrl") == true {
            return "本章没有段评。这个书源的段评随正文返回；若提示免登录次数已用完，请先登录书源再刷新本章。"
        }
        return sourceError ?? "暂无段评"
    }

    func loadChapterReviews() {
        let chapter = currentChapter
        let key = chapterReviewCacheKey(for: chapter)
        inlineParagraphComments = content.map { Self.inlineParagraphComments(in: $0) } ?? []
        hasInlineParagraphCommentBubbles = content.map { Self.canDisplayInlineParagraphCommentBubbles(in: $0) } ?? false
        if chapterReviewsKey == key, !chapterReviews.isEmpty {
            return
        }
        chapterReviewsTask?.cancel()
        chapterReviews = []
        chapterReviewsMessage = nil
        isLoadingChapterReviews = true
        chapterReviewsKey = key
        chapterReviewsTask = Task { [weak self] in
            guard let self else { return }
            do {
                let reviews = try await self.fetchChapterContentUseCase.executeReviews(
                    sourceID: chapter.sourceID,
                    chapterURL: chapter.url,
                    title: chapter.title,
                    nextChapterURL: self.nextChapterURL(after: chapter)
                ).0
                guard !Task.isCancelled else { return }
                self.chapterReviews = reviews
                self.chapterReviewsMessage = reviews.isEmpty ? Self.emptyReviewsMessage(inline: self.inlineParagraphComments) : nil
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self.chapterReviews = []
                // 没有 ruleReview 的聚合源把段评放在正文里，不算错误。
                self.chapterReviewsMessage = self.inlineParagraphComments.isEmpty
                    ? Self.emptyReviewsMessage(inline: [], sourceError: error.localizedDescription)
                    : nil
            }
            if self.chapterReviewsKey == key {
                self.isLoadingChapterReviews = false
                self.chapterReviewsTask = nil
            }
        }
    }

    func clearChapterReviewsMessage() {
        chapterReviewsMessage = nil
    }

    func loadAlternativeSources(forceRefresh: Bool = false) async {
        if isLoadingSources {
            guard forceRefresh else { return }
            candidateSearchRunner.cancel()
        }
        let keyword = bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else {
            sourceSearchID = nil
            isLoadingSources = false
            availableSources = []
            return
        }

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

        do {
            let sources = try await candidateSearchRunner.run(
                useCase: switchBookSourceUseCase,
                title: bookTitle,
                author: bookAuthor,
                currentSourceID: currentChapter.sourceID,
                expectedSourceType: sourceType,
                forceRefresh: forceRefresh,
                onProgress: { [weak self] progress in
                    self?.applyCandidateProgress(progress, searchID: searchID)
                }
            )
            guard sourceSearchID == searchID else { return }
            availableSources = sources.filter { !sessionDisabledSourceIDs.contains($0.sourceID) }
        } catch is CancellationError {
            // 用户停止或被新的 forceRefresh 取代：保留已流式收到的候选。
        } catch {
            guard sourceSearchID == searchID else { return }
            if availableSources.isEmpty {
                sourceSearchErrorMessage = error.localizedDescription
            }
        }
    }

    /// 给候选书源打好/差评（Legado 式评分），并立即按新评分重排列表。
    func rateAlternativeSource(_ source: AlternativeSource, score: Int) {
        availableSources = availableSources.ratingApplied(to: source, score: score)
    }

    var unmatchedAlternativeSources: [UnmatchedSwitchSource] {
        sourceSearchProgress?.unmatchedSources ?? []
    }

    /// 禁用候选书源并从当前列表移除（对标 legado 换源菜单"禁用书源"）。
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

    /// 停止候选搜索，保留已收到的结果（对标 legado 换源面板的"停止"）。
    func cancelAlternativeSourceSearch() {
        sourceSearchID = nil
        candidateSearchRunner.cancel()
        isLoadingSources = false
        retryingSourceID = nil
    }

    /// 仅重新搜索单个未命中书源（极简单飞策略）。
    @discardableResult
    func retryUnmatchedAlternativeSource(sourceID: String) async -> Bool {
        let key = "\(bookID)|\(bookTitle)|\(currentChapter.sourceID)|\(SourceSwitchPreferences.requireAuthorMatch)"
        return await candidateSearchRunner.retrySingleSource(
            sourceID: sourceID,
            useCase: switchBookSourceUseCase,
            title: bookTitle,
            author: bookAuthor,
            currentSourceID: currentChapter.sourceID,
            expectedSourceType: sourceType,
            expectedBookKey: key,
            currentBookKey: { [weak self] in
                guard let self else { return nil }
                return "\(self.bookID)|\(self.bookTitle)|\(self.currentChapter.sourceID)|\(SourceSwitchPreferences.requireAuthorMatch)"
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

    private func applyCandidateProgress(_ progress: CandidateSearchProgress, searchID: UUID) {
        guard sourceSearchID == searchID else { return }
        let filteredCandidates = progress.candidates.filter { !sessionDisabledSourceIDs.contains($0.sourceID) }
        let filteredUnmatched = progress.unmatchedSources.filter { !sessionDisabledSourceIDs.contains($0.sourceID) }
        let filteredProgress = CandidateSearchProgress(
            candidates: filteredCandidates,
            completedSources: progress.completedSources,
            failedSources: progress.failedSources,
            snapshotDate: progress.snapshotDate,
            unmatchedSources: filteredUnmatched
        )
        sourceSearchProgress = filteredProgress
        // 不用空结果覆盖已有候选（缓存命中回调、尚无匹配时）。
        if !filteredCandidates.isEmpty || availableSources.isEmpty {
            availableSources = filteredCandidates
        }
    }

    private var readerSwitchDetail: BookDetailModel {
        BookDetailModel(
            sourceID: currentChapter.sourceID,
            sourceName: currentChapter.sourceID,
            title: bookTitle,
            bookName: bookTitle,
            author: bookAuthor,
            cover: bookCoverURL,
            desc: nil,
            category: nil,
            status: nil,
            lastChapterTitle: nil,
            updateTime: nil,
            chapterListUrl: chapterListURL,
            url: bookDetailURL,
            infoHtml: initialTocHTML
        )
    }

    func prepareReviewChapter(from candidate: AlternativeSource) async throws -> PreparedSourceSwitch {
        let book = bookID
        let chapter = currentChapter
        let result = try await switchBookSourceUseCase.prepareSwitch(
            candidate: candidate, currentDetail: readerSwitchDetail, currentChapter: chapter,
            currentChapterIndex: chapterIndex, currentOffset: 0, precheckContent: false, expectedSourceType: sourceType
        )
        try Task.checkCancellation()
        guard book == bookID, chapter.id == currentChapter.id else { throw CancellationError() }
        guard Self.reviewBookMatches(title: bookTitle, author: bookAuthor, otherTitle: result.targetDetail.displayTitle,
                                     otherAuthor: result.targetDetail.author ?? candidate.author) else {
            throw ReaderError.parserFailure("无法确认这个书源返回的是同一本书")
        }
        return result
    }

    static func reviewBookMatches(title: String, author: String?, otherTitle: String, otherAuthor: String?) -> Bool {
        let name = normalizedBookMatchText(title)
        let writer = normalizedBookMatchText(author)
        return !name.isEmpty && name == normalizedBookMatchText(otherTitle)
            && (writer.isEmpty || writer == normalizedBookMatchText(otherAuthor))
    }

    static func matchingReviewChapter(_ original: ChapterItem, in chapters: [ChapterItem]) -> ChapterItem? {
        let title = normalizedBookMatchText(original.title)
        guard !title.isEmpty else { return nil }
        let matches = chapters.filter { !$0.isVolume && normalizedBookMatchText($0.title) == title }
        return matches.count == 1 ? matches[0] : nil
    }

    func switchToSource(_ source: AlternativeSource, preservedOffset: Double) async throws -> String {
        guard !isSwitchingSource, !isAddingToBookshelf, sourceSwitchConflict == nil else {
            throw ReaderError.storageFailure("换源处理中，请稍后再试。")
        }
        isSwitchingSource = true
        let operationID = UUID()
        sourceSwitchOperationID = operationID
        let initialBookID = bookID
        let initialChapterID = currentChapter.id
        let initialChapterURL = currentChapter.url
        defer {
            if sourceSwitchOperationID == operationID {
                isSwitchingSource = false
                sourceSwitchOperationID = nil
            }
        }



        let prepared = try await switchBookSourceUseCase.prepareSwitch(
            candidate: source,
            currentDetail: readerSwitchDetail,
            currentChapter: currentChapter,
            currentChapterIndex: chapterIndex,
            currentOffset: preservedOffset,
            precheckContent: true,
            expectedSourceType: sourceType
        )

        let preparedCatalog = try await ChapterCatalogSnapshot.prepare(chapters: prepared.targetChapters)

        // Pre-commit validation
        try Task.checkCancellation()
        guard sourceSwitchOperationID == operationID else {
            throw CancellationError()
        }
        guard bookID == initialBookID,
              currentChapter.id == initialChapterID,
              currentChapter.url == initialChapterURL else {
            throw CancellationError()
        }
        guard let content = prepared.prefetchedContent else {
            throw SourceSwitchError.unreadableContent("换源预检未获取到正文")
        }

        let commitRequest = SourceSwitchCommitRequest(
            previousBookID: bookID,
            previousProgress: nil,
            previousExtra: nil,
            prepared: prepared,
            mode: isPersistedBookshelfEntry ? .replaceBookshelfEntry : .transient
        )

        let commitResult: SourceSwitchCommitResult
        // Serialize against progress saves: block new entries, drain the ones
        // already in flight, then commit. The defer guarantees the flag is
        // restored on every exit including cancellation.
        suspendProgressSaves()
        defer { resumeProgressSaves() }
        do {
            try await progressSaveGate.waitUntilDrained()
            commitResult = try await commitPreparedSourceSwitchUseCase.execute(request: commitRequest)
        } catch SourceSwitchCommitError.targetAlreadyExists(let targetBookID) {
            let existingProgress = try? await progressService.fetch(bookID: targetBookID)
            let conflict = SourceSwitchConflict(
                targetBookID: targetBookID,
                targetSourceName: source.sourceName,
                bookTitle: prepared.targetDetail.displayTitle,
                existingChapterTitle: existingProgress?.chapterTitle,
                existingProgressPercent: existingProgress?.locator?.progressPercent,
                prepared: prepared,
                mode: isPersistedBookshelfEntry ? .replaceBookshelfEntry : .transient,
                preservedOffset: preservedOffset
            )
            self.sourceSwitchConflict = conflict
            throw SourceSwitchCommitError.targetAlreadyExists(targetBookID)
        }

        // --- APPLY PHASE: Synchronous, 0 await, 0 cancellation checks ---
        applyPreparedSourceSwitch(
            prepared: prepared,
            commitResult: commitResult,
            content: content,
            catalog: preparedCatalog
        )

        return "已切换到 \(source.sourceName)"
    }

    private func applyPreparedSourceSwitch(
        prepared: PreparedSourceSwitch,
        commitResult: SourceSwitchCommitResult,
        content: ChapterContentModel,
        catalog: ChapterCatalogSnapshot
    ) {
        _ = beginChapterLoad()

        // A pending debounced save belongs to the previous book; cancel it so
        // it never fires (persist() additionally guards by bookID).
        debouncedProgressSaveTask?.cancel()
        debouncedProgressSaveTask = nil

        // A chapter load that was in flight lost its generation above, so its own deferred
        // `isLoading = false` (guarded by `isCurrentChapterLoad`) can no longer run. The apply
        // phase owns the state from here and clears the flag itself, otherwise the reader would
        // stay in its loading state for the book that was just switched to.
        isLoading = false

        let targetChapter = prepared.mappedChapter
        let effectiveBookDetailURL = prepared.targetDetail.url ?? prepared.targetDetailURL
        let effectiveChapterListURL = prepared.targetChapterListURL
        let newBookID = prepared.targetBookID
        let switchedBookContext = prepared.catalogBookContext ?? readerBookContext(
            for: targetChapter,
            bookID: newBookID,
            bookTitle: prepared.targetDetail.displayTitle,
            bookAuthor: prepared.targetDetail.author ?? bookAuthor,
            coverURL: prepared.targetDetail.cover ?? bookCoverURL,
            bookDetailURL: effectiveBookDetailURL,
            chapterListURL: effectiveChapterListURL
        )
        let switchedChapterListLoader: ReaderChapterListLoader = {
            [fetchChapterListUseCase] forceRefresh, refreshContext in
            var context = switchedBookContext
            let requestURL = forceRefresh ? effectiveChapterListURL : (prepared.catalogBookContext?["tocUrl"] ?? effectiveChapterListURL)
            if forceRefresh {
                context["tocUrl"] = requestURL
                context["chapterListUrl"] = requestURL
                context["tocHtml"] = nil
            }
            return try await fetchChapterListUseCase.execute(
                sourceID: prepared.targetSourceID, chapterListURL: requestURL,
                forceRefresh: forceRefresh, refreshContext: refreshContext, bookContext: context).0
        }

        bookID = newBookID
        actualReadingGate.reset()
        bookExtraRevision = UUID()
        bookExtra = commitResult.targetExtra
        // 切换书籍后旧书的失败记录失效：登录后不得恢复到新书上。
        lastFailedRecord = nil
        navigationGeneration &+= 1
        bookTitle = prepared.targetDetail.displayTitle
        bookAuthor = prepared.targetDetail.author ?? bookAuthor
        bookCoverURL = prepared.targetDetail.cover ?? bookCoverURL
        // 旧书的本地封面文件不能带到新书上；自定义封面走 bookExtra，不受影响。
        bookCoverLocalPath = nil
        bookDetailURL = effectiveBookDetailURL
        self.chapterListURL = effectiveChapterListURL
        chapterListLoader = switchedChapterListLoader
        catalogBookContext = prepared.catalogBookContext ?? switchedBookContext
        initialTocHTML = prepared.targetDetail.tocHtml ?? prepared.targetDetail.infoHtml
        openingSnapshot = nil
        checkpointChapterID = nil
        initialCatalogNeedsRefresh = prepared.isPartialCatalog
        catalogSnapshot = catalog
        currentChapter = targetChapter
        clearChapterContentMemoryCache()
        chapterFailureTracker.reset()
        resetChapterReviews(for: targetChapter)
        applyContent(content)
        initialOffset = prepared.suggestedOffset
        initialTextOffset = 0
        restoredSublinePosition = nil
        isPersistedBookshelfEntry = commitResult.didReplaceBookshelfEntry
        lastSavedOffset = commitResult.targetProgress.offset
        if let locator = commitResult.targetProgress.locator {
            ReaderPageProgressStore.save(
                bookID: locator.bookID,
                chapterID: locator.chapterID,
                chapterIndex: locator.chapterIndex,
                chapterTitle: locator.chapterTitle,
                pageIndex: locator.pageIndex,
                totalPages: locator.totalPages,
                textOffset: locator.textOffset,
                paragraphIndex: locator.paragraphIndex,
                updatedAt: locator.updatedAt
            )
        }
        if commitResult.didReplaceBookshelfEntry {
            BookshelfChangeEvent.post(.bulkReload)
        }
        if prepared.isPartialCatalog {
            // 换源只解析到当前章附近：正文已经打开，后台补齐完整目录（与懒加载入口一致）。
            let anchor = targetChapter
            Task { [weak self] in
                await self?.syncChapterList(
                    preferredChapterURL: anchor.url,
                    preferredChapterTitle: anchor.title,
                    reason: .readerBackground
                )
            }
        }
        lastProgressUpdate = fallbackProgressUpdate(pageIndex: Int(initialOffset.rounded()), totalPages: 1)
        automaticPrefetchAnchorIndex = nil
        issue = nil
        errorMessage = nil
        catalogNotice = prepared.isFallbackToFirstChapter ? "未在目标书源找到原章节，已为你跳转至第一章。" : nil
        lastFailedRecord = nil
        lastChapterLoadFailure = nil
        availableSources.removeAll { $0.sourceID == prepared.targetSourceID }

        schedulePrefetchIfNeeded()
    }

    @discardableResult
    func openExistingTargetBook(_ conflict: SourceSwitchConflict) async -> Bool {
        // Serialize with switch/force paths: clearing the conflict re-enables
        // source selection, so hold the lock for the whole open.
        guard !isSwitchingSource else { return false }
        isSwitchingSource = true
        defer { isSwitchingSource = false }
        let operationID = UUID()
        sourceSwitchOperationID = operationID
        sourceSwitchConflict = nil

        let generation = beginChapterLoad()
        isLoading = false
        debouncedProgressSaveTask?.cancel()
        debouncedProgressSaveTask = nil

        // Resolve the persisted target progress first, into locals: nothing
        // shared is touched until every read is done and the token still
        // matches, so a superseded open can never pollute newer state.
        // Product rule when the read fails or the row is missing: still open
        // the target at its first chapter (a conflict implies a bookshelf
        // target), never keep showing the old book.
        let persisted = try? await progressService.fetch(bookID: conflict.targetBookID)
        guard sourceSwitchOperationID == operationID else { return false }
        // Authoritative shelf status, same rule as repository/Detail/TOC: a
        // bookshelf progress row OR any book_extra row means bookshelf.
        let targetExtra: BookExtraEntry?
        if let bookExtraRepository {
            targetExtra = try? await bookExtraRepository.fetch(bookID: conflict.targetBookID)
        } else {
            targetExtra = nil
        }
        guard sourceSwitchOperationID == operationID else { return false }
        guard isCurrentChapterLoad(generation) else { return false }
        guard let catalog = try? await ChapterCatalogSnapshot.prepare(chapters: conflict.prepared.targetChapters),
              sourceSwitchOperationID == operationID, isCurrentChapterLoad(generation) else { return false }

        bookID = conflict.targetBookID
        actualReadingGate.reset()
        bookExtraRevision = UUID()
        bookExtra = targetExtra
        // 同上：旧书失败记录不得带入新书。
        lastFailedRecord = nil
        navigationGeneration &+= 1
        bookTitle = conflict.prepared.targetDetail.displayTitle
        bookAuthor = conflict.prepared.targetDetail.author ?? bookAuthor
        bookCoverURL = conflict.prepared.targetDetail.cover ?? bookCoverURL
        // 旧书的本地封面文件不能带到新书上；自定义封面走 bookExtra，不受影响。
        bookCoverLocalPath = nil
        let effectiveBookDetailURL = conflict.prepared.targetDetail.url ?? conflict.prepared.targetDetailURL
        bookDetailURL = effectiveBookDetailURL
        chapterListURL = conflict.prepared.targetChapterListURL

        let switchedBookContext = readerBookContext(
            for: conflict.prepared.mappedChapter,
            bookID: conflict.targetBookID,
            bookTitle: conflict.prepared.targetDetail.displayTitle,
            bookAuthor: conflict.prepared.targetDetail.author ?? bookAuthor,
            coverURL: conflict.prepared.targetDetail.cover ?? bookCoverURL,
            bookDetailURL: effectiveBookDetailURL,
            chapterListURL: conflict.prepared.targetChapterListURL
        )
        chapterListLoader = { [fetchChapterListUseCase] forceRefresh, refreshContext in
            try await fetchChapterListUseCase.execute(
                sourceID: conflict.prepared.targetSourceID,
                chapterListURL: conflict.prepared.targetChapterListURL,
                forceRefresh: forceRefresh,
                refreshContext: refreshContext,
                bookContext: switchedBookContext
            ).0
        }
        catalogSnapshot = catalog
        currentChapter = chapters.first(where: { !isCatalogNavigationChapter($0) }) ?? chapters.first ?? currentChapter
        if let persisted {
            if let relocated = ReaderCatalogCoordinator.relocatedChapter(
                for: persisted,
                in: chapters,
                fallbackIndex: persisted.locator?.chapterIndex ?? currentChapter.index
            ) {
                currentChapter = relocated
                restoreInitialPosition(from: persisted)
            } else if chapterMatchesProgress(currentChapter, progress: persisted) {
                restoreInitialPosition(from: persisted)
            } else {
                initialOffset = 0
                initialTextOffset = 0
                restoredSublinePosition = nil
            }
            lastSavedOffset = persisted.offset
        } else {
            initialOffset = 0
            initialTextOffset = 0
        }
        isPersistedBookshelfEntry = persisted?.isInBookshelf == true || targetExtra != nil
        // One-shot restore consumed here; load() must not re-apply it.
        didBootstrapProgress = true
        // Drop stale published content now so a failed target load never shows
        // the previous book's text under the new title.
        applyContent(nil)
        clearChapterContentMemoryCache()
        chapterFailureTracker.reset()
        await load()
        return true
    }

    func forceSwitchToSource(_ conflict: SourceSwitchConflict) async throws -> String {
        // Lock selection while the overwrite runs so a second tap cannot start
        // a competing switch from the same previous book.
        guard !isSwitchingSource else {
            throw ReaderError.storageFailure("换源处理中，请稍后再试。")
        }
        isSwitchingSource = true
        defer { isSwitchingSource = false }
        sourceSwitchConflict = nil
        guard let content = conflict.prepared.prefetchedContent else {
            sourceSwitchConflict = conflict
            throw SourceSwitchError.unreadableContent("换源预检未获取到正文")
        }

        let commitRequest = SourceSwitchCommitRequest(
            previousBookID: bookID,
            previousProgress: nil,
            previousExtra: nil,
            prepared: conflict.prepared,
            mode: conflict.mode,
            overwriteTarget: true
        )
        suspendProgressSaves()
        defer { resumeProgressSaves() }
        do {
            let preparedCatalog = try await ChapterCatalogSnapshot.prepare(chapters: conflict.prepared.targetChapters)
            try await progressSaveGate.waitUntilDrained()
            let commitResult = try await commitPreparedSourceSwitchUseCase.execute(request: commitRequest)
            applyPreparedSourceSwitch(
                prepared: conflict.prepared,
                commitResult: commitResult,
                content: content,
                catalog: preparedCatalog
            )
        } catch {
            // Keep the alert so the user can retry or cancel.
            sourceSwitchConflict = conflict
            throw error
        }
        return "已切换到 \(conflict.targetSourceName)（已覆盖原记录）"
    }

    func dismissSourceSwitchConflict() {
        sourceSwitchConflict = nil
    }

    func startAutoSave(intervalSeconds: TimeInterval = 30) {
        saveTimerTask?.cancel()
        saveTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(intervalSeconds * 1_000_000_000))
                guard let self, !Task.isCancelled else { break }
                await self.persist(offset: self.lastSavedOffset)
            }
        }
    }

    func stopAutoSave() {
        saveTimerTask?.cancel()
        saveTimerTask = nil
        debouncedProgressSaveTask?.cancel()
        debouncedProgressSaveTask = nil
        catalogSyncTask?.cancel()
        catalogSyncTask = nil
        Task { await fetchChapterListUseCase.pauseCatalogSessions() }
        cancelReaderLoads()
    }

    /// The reader owns these subscriptions, not globally shared speech/source
    /// requests. Invalidate before cancelling so late completions cannot apply.
    func cancelReaderLoads() {
        chapterLoadGeneration = UUID()
        cancelBackgroundChapterWork()
        chapterLoadCoordinator.cancelPendingLoads()
        if isLoading { isLoading = false }
    }

    /// Pause automatic chapter work when the reader goes to background.
    ///
    /// Cancels prefetch scheduling tasks and already-started prefetch downloads,
    /// but never touches foreground loads (the coordinator only drops entries
    /// still marked as prefetch). Returning to foreground refills the window
    /// through the normal cache-hit path.
    func pauseAutomaticChapterWorkForBackground() {
        automaticChapterWorkPaused = true
        Task { await fetchChapterListUseCase.pauseCatalogSessions() }
        cancelAutomaticPrefetch()
        pageWindowRecenterTask?.cancel()
        pageWindowRecenterTask = nil
        pageWindowRecenterCenter = nil
        pageWindowRecenterID = nil
        catalogSyncTask?.cancel()
        catalogSyncTask = nil
        priorityNextChapterTask?.cancel()
        priorityNextChapterTask = nil
        priorityNextChapterIndex = nil
        priorityPreviousChapterTask?.cancel()
        priorityPreviousChapterTask = nil
        priorityPreviousChapterIndex = nil
        chapterLoadCoordinator.cancelPrefetchLoads()
    }

    @discardableResult
    func jumpToChapter(_ chapter: ChapterItem) async -> Bool {
        guard !chapter.isVolume else { return false }
        if currentChapter.id == chapter.id {
            guard content == nil || issue != nil else {
                return true
            }
        }
        return await transitionToChapter(chapter, offset: 0, context: .jumpChapter)
    }

    private func beginChapterLoad(preservingPrefetchFor targetChapter: ChapterItem? = nil) -> UUID {
        let generation = UUID()
        chapterLoadGeneration = generation
        chapterLoadCoordinator.cancelSupersededForegroundLoads(keeping: targetChapter.map(contentCacheKey(for:)))
        priorityNextChapterTask?.cancel()
        priorityNextChapterTask = nil
        priorityNextChapterIndex = nil
        priorityPreviousChapterTask?.cancel()
        priorityPreviousChapterTask = nil
        priorityPreviousChapterIndex = nil
        catalogSyncTask?.cancel()
        catalogSyncTask = nil
        if let targetChapter {
            let targetIndex = chapterCacheIndex(for: targetChapter)
            // Move the queue at the next completion, retaining useful in-flight
            // requests even before the foreground target finishes loading.
            automaticPrefetchAnchorIndex = targetIndex
            automaticPrefetchCount = ReaderPrefetchPolicy.configuredForwardCount()
            automaticPrefetchAttemptedKeys.formIntersection(chapterTextWindowKeys(around: targetIndex))
            chapterLoadCoordinator.cancelPrefetchLoads(keeping: chapterTextWindowKeys(around: targetIndex))
        } else {
            cancelAutomaticPrefetch()
            chapterLoadCoordinator.cancelPrefetchLoads()
        }
        return generation
    }

    private func isCurrentChapterLoad(_ generation: UUID) -> Bool {
        chapterLoadGeneration == generation && !Task.isCancelled
    }

    @discardableResult
    private func syncChapterList(
        preferredChapterURL: String?,
        preferredChapterTitle: String?,
        forceRefresh: Bool = false,
        reason: ChapterListRefreshContext.Reason = .readerBackground,
        expectedLoadGeneration: UUID? = nil
    ) async -> Bool {
        if Task.isCancelled {
            return false
        }
        if let expectedLoadGeneration,
           !isCurrentChapterLoad(expectedLoadGeneration) {
            return false
        }
        let expectedBookID = bookID
        let expectedSourceID = currentChapter.sourceID
        guard let chapterListLoader else { return hasUsableCatalog }
        guard forceRefresh || initialCatalogNeedsRefresh || reason == .readerOpening
                || chapters.count <= 1 || preferredChapterURL != nil || preferredChapterTitle != nil else {
            catalogNotice = chapters.count > 1 ? nil : "目录暂未完整加载，可先继续阅读当前章节。"
            return hasUsableCatalog
        }

        do {
            if !forceRefresh, initialCatalogNeedsRefresh,
               reason == .readerBackground || reason == .readerOpening,
               let context = catalogBookContext, let tocURL = chapterListURL {
                let target = currentChapter
                if let prefix = try? await fetchChapterListUseCase.readerOpeningPrefix(
                    sourceID: target.sourceID, chapterListURL: context["tocUrl"] ?? tocURL, bookContext: context,
                    chapterURL: target.url, followingCount: ReaderPrefetchPolicy.normalForwardCount),
                   prefix.count > chapters.count,
                   let prefixCatalog = try? await ChapterCatalogSnapshot.prepare(chapters: prefix),
                   !Task.isCancelled, bookID == expectedBookID, currentChapter.sourceID == target.sourceID,
                   prefix.count > chapters.count,
                   expectedLoadGeneration.map({ isCurrentChapterLoad($0) }) != false,
                   let matched = prefix.first(where: { chaptersRepresentSameChapter($0, currentChapter) }) {
                    let visibleID = chapters.indices.contains(pageWindowCenterChapterIndex)
                        ? chapters[pageWindowCenterChapterIndex].id : currentChapter.id
                    catalogSnapshot = prefixCatalog
                    currentChapter = matched
                    reconcileChapterSlots(visibleChapterID: visibleID)
                    openingTrace?.mark("catalogNeighborPrefixReady", count: prefix.count)
                    catalogNotice = "当前章节已就绪，正在后台补全目录。"
                    schedulePrefetchIfNeeded(around: chapterIndex)
                }
            }
            try Task.checkCancellation()
            let refreshContext = makeChapterListRefreshContext(reason: reason)
            let loaded = try await chapterListLoader(forceRefresh, refreshContext)
            let loadedCatalog = try await ChapterCatalogSnapshot.prepare(chapters: loaded)
            try Task.checkCancellation()
            guard bookID == expectedBookID, currentChapter.sourceID == expectedSourceID else { return false }
            let visibleID = chapters.indices.contains(pageWindowCenterChapterIndex)
                ? chapters[pageWindowCenterChapterIndex].id : currentChapter.id
            if let expectedLoadGeneration,
               !isCurrentChapterLoad(expectedLoadGeneration) {
                return false
            }
            lastCatalogRefreshAt = Date()
            guard !loaded.isEmpty else {
                catalogNotice = "目录为空，先继续阅读当前章节，稍后可重试目录。"
                recordFailedOperation(.reloadCatalog)
                return false
            }
            if ChapterListPlausibility.collapsesToSingleChapter(existing: chapters, incoming: loaded) {
                catalogNotice = "刷新只返回了一章，已保留原目录，可稍后重试。"
                recordFailedOperation(.reloadCatalog)
                return false
            }

            // An old catalog may omit the chapter we just opened. Keep its
            // content and locator together rather than relabeling it as chapter 1.
            let matched = loaded.first {
                chaptersRepresentSameChapter($0, currentChapter) && isReadableChapterCandidate($0)
            } ?? loadedCatalog.legacyProgressURLMatch(currentChapter.url)
                .flatMap { isReadableChapterCandidate($0) ? $0 : nil }
            if isReadableChapterCandidate(currentChapter), matched == nil {
                catalogNotice = "新目录未找到当前章节，已保留阅读位置，可手动重试目录。"
                recordFailedOperation(.reloadCatalog)
                return false
            }
            let resolved = loadedCatalog.resolvedChapterListURL(requestedURL: chapterListURL ?? "")
            chapterListURL = resolved.isEmpty ? nil : resolved
            let preferred = loadedCatalog.firstURLMatch(preferredChapterURL ?? "")
                .flatMap { isReadableChapterCandidate($0) ? $0 : nil }
            let resolvedChapter = matched ?? preferred ?? ReaderCatalogCoordinator.matchingTitle(
                preferredChapterTitle, in: loaded, near: currentChapter.index, classifier: navigationClassifier
            ) ?? preferredCatalogFallbackChapter(in: loaded)
            catalogSnapshot = loadedCatalog
            currentChapter = resolvedChapter

            if initialCatalogNeedsRefresh, let context = catalogBookContext,
               let tocURL = context["tocUrl"] ?? chapterListURL {
                let complete = try? await fetchChapterListUseCase.readerOpeningCatalog(
                    sourceID: expectedSourceID, chapterListURL: tocURL, bookContext: context)
                try Task.checkCancellation()
                guard bookID == expectedBookID, currentChapter.sourceID == expectedSourceID else { return false }
                initialCatalogNeedsRefresh = complete?.isEmpty != false
            } else { initialCatalogNeedsRefresh = false }
            reconcileChapterSlots(visibleChapterID: visibleID)
            openingTrace?.mark("catalogReconciled", count: loaded.count)
            catalogNotice = initialCatalogNeedsRefresh ? "当前章节已就绪，目录尚未完整加载。" :
                (hasUsableCatalog ? nil : "目录暂未完整加载，可先继续阅读当前章节。")
            if hasUsableCatalog {
                lastFailedRecord = nil
                schedulePrefetchIfNeeded(around: chapterIndex)
            }
            return hasUsableCatalog
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled, bookID == expectedBookID,
                  currentChapter.sourceID == expectedSourceID else { return false }
            if let expectedLoadGeneration,
               !isCurrentChapterLoad(expectedLoadGeneration) {
                return false
            }
            lastCatalogRefreshAt = Date()
            catalogNotice = "目录加载失败：\(error.localizedDescription)"
            recordFailedOperation(.reloadCatalog)
            return false
        }
    }

    /// A prefix can acquire volume rows or lose duplicate URLs at finalization.
    /// Keep cached text attached to chapter identity when array positions move.
    private func reconcileChapterSlots(visibleChapterID: String) {
        let indices = catalogSnapshot.firstOffsetByID
        var remapped: [Int: ReaderChapterContentSlot] = [:]
        for slot in pageWindowSlots.values {
            guard let index = indices[slot.chapterID] else { continue }
            remapped[index] = makeContentSlot(for: chapters[index], content: slot.content)
        }
        pageWindowSlots = remapped
        if let content { currentChapterSlot = makeContentSlot(for: currentChapter, content: content) }
        pageWindowCenterChapterIndex = indices[visibleChapterID] ?? chapterIndex
        previousChapterSlot = remapped[chapterIndex - 1]
        nextChapterSlot = remapped[chapterIndex + 1]
        refreshAdjacentPageCandidates()
        refreshPageWindowCandidates()
        pruneChapterTextCaches()
    }

    private func makeChapterListRefreshContext(
        reason: ChapterListRefreshContext.Reason
    ) -> ChapterListRefreshContext {
        ChapterListRefreshContext(
            currentChapterIndex: chapterIndex,
            totalChapters: chapters.count,
            hasUsableCatalog: hasUsableCatalog,
            lastRefreshAt: lastCatalogRefreshAt,
            reason: reason,
            currentChapter: isReadableChapterCandidate(currentChapter) ? currentChapter : nil
        )
    }

    fileprivate enum CatalogSyncOutcome {
        case completed(Bool)
        case timedOut
    }

    private func forwardReadableChapterIndices(after index: Int, count: Int) -> [Int] {
        guard count > 0 else { return [] }
        var indices: [Int] = []
        var cursor = index
        while indices.count < count, let next = readableChapterIndex(after: cursor) {
            indices.append(next)
            cursor = next
        }
        return indices
    }

    private func chapterTextWindowIndices(around center: Int) -> Set<Int> {
        var indices = Set(forwardReadableChapterIndices(
            after: center, count: ReaderPrefetchPolicy.acceleratedForwardCount
        ))
        if chapters.indices.contains(center) { indices.insert(center) }
        var cursor = center
        for _ in 0..<ReaderPrefetchPolicy.previousCount {
            guard let previous = readableChapterIndex(before: cursor) else { break }
            indices.insert(previous)
            cursor = previous
        }
        return indices
    }

    private func chapterTextWindowKeys(around center: Int) -> Set<String> {
        Set(chapterTextWindowIndices(around: center).map { contentCacheKey(for: chapters[$0]) })
    }

    private func pruneChapterTextCaches() {
        let center = pageWindowCenterChapterIndex
        let allowedIndices = chapterTextWindowIndices(around: center)
        pageWindowSlots = pageWindowSlots.filter { allowedIndices.contains($0.key) }
        var textLength = pageWindowSlots.values.reduce(0) { $0 + $1.content.cleanContent.utf16.count }
        let removable = pageWindowSlots.keys.filter { $0 != center }
            .sorted { abs($0 - center) > abs($1 - center) }
        for index in removable {
            guard pageWindowSlots.count > ReaderPrefetchPolicy.memoryChapterCount
                || textLength > ReaderPrefetchPolicy.memoryTextBudget else { break }
            textLength -= pageWindowSlots[index]?.content.cleanContent.utf16.count ?? 0
            pageWindowSlots[index] = nil
        }
        chapterLoadCoordinator.prune(
            around: center,
            currentCacheKey: contentCacheKey(for: currentChapter),
            maxCount: ReaderPrefetchPolicy.memoryChapterCount,
            maxTextLength: ReaderPrefetchPolicy.memoryTextBudget,
            keepingCacheKeys: chapterTextWindowKeys(around: center)
        )
    }

    private func cancelAutomaticPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
        automaticPrefetchGeneration = UUID()
        automaticPrefetchAnchorIndex = nil
        automaticPrefetchAttemptedKeys.removeAll()
        automaticPrefetchCount = ReaderPrefetchPolicy.configuredForwardCount()
    }

    func resumeAutomaticChapterWork() {
        automaticChapterWorkPaused = false
        schedulePrefetchIfNeeded(around: pageWindowCenterChapterIndex)
        scheduleBackgroundCatalogSync(preferredChapterURL: currentChapter.url, preferredChapterTitle: currentChapter.title)
    }

    func handleEnergyPolicyChange() {
        guard !automaticChapterWorkPaused else { return }
        cancelAutomaticPrefetch()
        chapterLoadCoordinator.cancelPrefetchLoads()
        schedulePrefetchIfNeeded(around: pageWindowCenterChapterIndex)
    }

    func handleChapterCacheMemoryPressure() {
        cancelAutomaticPrefetch()
        chapterLoadCoordinator.cancelPrefetchLoads()
        let center = pageWindowCenterChapterIndex
        var keep = Set([center])
        if let previous = readableChapterIndex(before: center) { keep.insert(previous) }
        if let next = readableChapterIndex(after: center) { keep.insert(next) }
        pageWindowSlots = pageWindowSlots.filter { keep.contains($0.key) }
        if let previousChapterSlot, !keep.contains(previousChapterSlot.chapterIndex) {
            self.previousChapterSlot = nil
        }
        if let nextChapterSlot, !keep.contains(nextChapterSlot.chapterIndex) {
            self.nextChapterSlot = nil
        }
        chapterLoadCoordinator.prune(
            around: center,
            currentCacheKey: contentCacheKey(for: currentChapter),
            maxCount: 3,
            maxTextLength: ReaderPrefetchPolicy.memoryTextBudget,
            keepingCacheKeys: Set(keep.filter { chapters.indices.contains($0) }.map {
                contentCacheKey(for: chapters[$0])
            })
        )
        refreshAdjacentPageCandidates()
        refreshPageWindowCandidates()
        // Do not immediately refill what the system just asked us to release.
        // The next visible chapter or foreground transition starts a new window.
    }

    private func schedulePrefetchIfNeeded(around requestedIndex: Int? = nil, forwardCount: Int? = nil) {
        let anchor = requestedIndex ?? chapterIndex
        guard !automaticChapterWorkPaused else {
            openingTrace?.mark("prefetchPausedBackground")
            return
        }
        guard chapters.indices.contains(anchor),
              let anchorContent = contentForChapter(at: anchor) ?? (anchor == chapterIndex ? content : nil) else { return }
        guard ReaderPrefetchPolicy.shouldPrefetch(
                currentContentLength: anchorContent.cleanContent.count, chapterCount: chapters.count
              ) else {
            openingTrace?.mark("prefetchSkippedContentOrCatalog", count: chapters.count)
            return
        }
        guard ReaderEnergyPolicy.allowsAutomaticPrefetch() else {
            openingTrace?.mark("prefetchPausedThermal", count: ProcessInfo.processInfo.thermalState.rawValue)
            return
        }
        let expanded = ReaderEnergyPolicy.allowsExpandedPrefetch()
        if !expanded {
            openingTrace?.mark("prefetchReducedToNextChapter", count: ProcessInfo.processInfo.thermalState.rawValue)
        }
        let configuredCount = ReaderPrefetchPolicy.configuredForwardCount()
        if automaticPrefetchAnchorIndex != anchor {
            automaticPrefetchAnchorIndex = anchor
            automaticPrefetchCount = expanded ? configuredCount : 1
            automaticPrefetchAttemptedKeys.formIntersection(chapterTextWindowKeys(around: anchor))
        }
        if let forwardCount {
            automaticPrefetchCount = expanded
                ? min(configuredCount, max(automaticPrefetchCount, forwardCount)) : 1
        }
        chapterLoadCoordinator.cancelPrefetchLoads(keeping: chapterTextWindowKeys(around: anchor))
        guard prefetchTask == nil else { return }
        openingTrace?.mark("prefetchQueueStarted", count: automaticPrefetchCount)
        let generation = UUID()
        automaticPrefetchGeneration = generation
        prefetchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.automaticPrefetchGeneration == generation { self.prefetchTask = nil }
            }
            // One ordered automatic queue. Re-anchor the next iteration as the
            // visible chapter advances, without cancelling a useful download.
            while !Task.isCancelled, !self.automaticChapterWorkPaused,
                  ReaderEnergyPolicy.allowsAutomaticPrefetch(),
                  let center = self.automaticPrefetchAnchorIndex {
                let expands = ReaderEnergyPolicy.allowsExpandedPrefetch()
                let count = expands
                    ? min(self.automaticPrefetchCount, ReaderPrefetchPolicy.configuredForwardCount()) : 1
                let candidates = expands ? ReaderPrefetchPolicy.nearbyIndices(
                    around: center, chapters: self.chapters, count: count,
                    isReadable: self.isReadableChapterCandidate)
                    : self.forwardReadableChapterIndices(after: center, count: 1)
                guard let index = candidates.first(where: {
                    !self.automaticPrefetchAttemptedKeys.contains(self.contentCacheKey(for: self.chapters[$0]))
                }) else { break }
                let key = self.contentCacheKey(for: self.chapters[index])
                self.automaticPrefetchAttemptedKeys.insert(key)
                let started = Date()
                let result = await self.prefetchCandidateContent(candidateIndex: index, anchorIndex: center)
                guard !Task.isCancelled, self.automaticPrefetchGeneration == generation else { break }
                if let result { self.storePrefetchedSlot(result.output, for: result.chapter, anchorIndex: center) }
                let status = result.map { $0.wasCached ? "cached" : "loaded" } ?? "unavailable"
                let elapsed = Int(Date().timeIntervalSince(started) * 1000)
                readerPrefetchLogger.debug("center=\(center) target=\(index) ahead=\(count) result=\(status, privacy: .public) elapsedMs=\(elapsed)")
                self.openingTrace?.mark(result == nil ? "prefetchUnavailable" : "prefetchReady", count: index)
                await Task.yield()
            }
        }
    }

    func acceleratePrefetchForFastReading() {
        schedulePrefetchIfNeeded(
            around: pageWindowCenterChapterIndex,
            forwardCount: ReaderPrefetchPolicy.acceleratedForwardCount
        )
    }

    private func scheduleBackgroundCatalogSync(
        preferredChapterURL: String?,
        preferredChapterTitle: String?,
        firstOpening: Bool = false
    ) {
        guard chapterListLoader != nil else { return }
        guard firstOpening || initialCatalogNeedsRefresh || ReaderCatalogRefreshPolicy.shouldScheduleBackgroundSync(
            hasUsableCatalog: hasUsableCatalog,
            currentIndex: chapterIndex,
            totalChapters: chapters.count,
            lastRefreshAt: lastCatalogRefreshAt
        ) else { return }
        catalogSyncTask?.cancel()
        catalogSyncTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, !Task.isCancelled else { return }
            _ = await self.syncChapterList(
                preferredChapterURL: preferredChapterURL,
                preferredChapterTitle: preferredChapterTitle,
                reason: firstOpening ? .readerOpening : .readerBackground
            )
        }
    }

    private func openingChapter(from progress: ReadingProgressEntry) -> ChapterItem? {
        guard let url = Self.trimmedNonEmptyString(progress.chapterURL),
              !chapterURLMatches(currentChapter.url, url),
              shouldRestoreSavedProgress(chapterURL: url, chapterTitle: progress.chapterTitle) else { return nil }
        let locator = progress.locator
        if let source = Self.trimmedNonEmptyString(locator?.sourceID), source != currentChapter.sourceID {
            return nil
        }
        let index = chapterURLMatches(locator?.chapterURL, url)
            ? (locator?.chapterIndex ?? currentChapter.index) : currentChapter.index
        let chapter = ChapterItem(
            sourceID: currentChapter.sourceID, title: progress.chapterTitle, url: url,
            detailUrl: chapterListURL, bookUrl: currentChapter.bookUrl ?? bookDetailURL, index: index
        )
        return isReadableChapterCandidate(chapter) ? chapter : nil
    }

    private func shouldRestoreSavedProgress(chapterURL: String?, chapterTitle: String?) -> Bool {
        ReaderCatalogCoordinator.shouldRestoreSavedProgress(
            chapterURL: chapterURL,
            chapterTitle: chapterTitle,
            bookID: bookID
        )
    }

    private func chapterMatchesProgress(_ chapter: ChapterItem, progress: ReadingProgressEntry) -> Bool {
        if let locator = progress.locator,
           chapter.id == locator.chapterID || chapterURLMatches(chapter.url, locator.chapterURL) {
            return true
        }
        if let url = trimmedNonEmptyString(progress.chapterURL) {
            return chapterURLMatches(chapter.url, url)
        }
        let title = normalizedBookMatchText(progress.chapterTitle)
        return !title.isEmpty && title == normalizedBookMatchText(chapter.title)
    }

    private func restoreInitialPosition(from progress: ReadingProgressEntry) {
        initialOffset = restoredPageOffset(from: progress)
        let savedSnapshot = ReaderPageProgressStore.load(bookID: bookID)
        initialTextOffset = progress.locator?.textOffset ?? savedSnapshot?.textOffset ?? 0
        if let snapshot = savedSnapshot,
           snapshot.bookID == bookID,
           snapshot.chapterID == currentChapter.id || snapshot.chapterTitle == currentChapter.title,
           max(snapshot.textOffset ?? 0, 0) == max(initialTextOffset, 0) {
            restoredSublinePosition = ReaderScrollSublinePosition.normalized(
                lineOffsetFraction: snapshot.lineOffsetFraction,
                chapterHeaderOffset: snapshot.chapterHeaderOffset,
                layoutSignature: snapshot.layoutSignature
            )
        } else {
            restoredSublinePosition = nil
        }
        if let locator = progress.locator {
            lastProgressUpdate = ReaderProgressUpdate(
                pageIndex: locator.pageIndex,
                totalPages: locator.totalPages,
                paragraphIndex: locator.paragraphIndex,
                textOffset: locator.textOffset,
                scrollOffset: locator.scrollOffset,
                progressPercent: locator.progressPercent,
                fontSize: locator.fontSize,
                lineHeight: locator.lineHeight,
                screenSize: locator.screenSize,
                readingMode: locator.readingMode,
                lineOffsetFraction: restoredSublinePosition?.lineOffsetFraction,
                chapterHeaderOffset: restoredSublinePosition?.chapterHeaderOffset,
                layoutSignature: restoredSublinePosition?.layoutSignature
            )
        }
    }

    private func restoredPageOffset(from progress: ReadingProgressEntry) -> Double {
        if let locator = progress.locator,
           locator.chapterID == currentChapter.id || locator.chapterTitle == currentChapter.title {
            return Double(max(locator.pageIndex, 0))
        }
        guard let snapshot = ReaderPageProgressStore.load(bookID: bookID),
              snapshot.bookID == bookID,
              snapshot.chapterID == currentChapter.id || snapshot.chapterTitle == currentChapter.title else {
            return progress.offset
        }
        return Double(max(snapshot.pageIndex, 0))
    }

    private func fallbackProgressUpdate(pageIndex: Int, totalPages: Int) -> ReaderProgressUpdate {
        let safeTotalPages = max(totalPages, 1)
        return ReaderProgressUpdate(
            pageIndex: pageIndex,
            totalPages: safeTotalPages,
            paragraphIndex: lastProgressUpdate?.paragraphIndex ?? 0,
            textOffset: lastProgressUpdate?.textOffset ?? 0,
            scrollOffset: Double(max(pageIndex, 0)),
            progressPercent: ReaderProgressUpdate.progressPercent(pageIndex: pageIndex, totalPages: safeTotalPages),
            fontSize: lastProgressUpdate?.fontSize ?? 0,
            lineHeight: lastProgressUpdate?.lineHeight ?? 0,
            screenSize: lastProgressUpdate?.screenSize ?? .zero,
            readingMode: lastProgressUpdate?.readingMode ?? .paged
        )
    }

    private func makeProgressSaveSnapshot(offset: Double, update: ReaderProgressUpdate?) -> ReaderProgressSaveSnapshot {
        let resolvedUpdate = update ?? fallbackProgressUpdate(pageIndex: Int(offset.rounded()), totalPages: 1)
        let updatedAt = Date()
        let locator = ReaderLocator(
            bookID: bookID,
            sourceID: currentChapter.sourceID,
            chapterID: currentChapter.id,
            chapterURL: currentChapter.url,
            chapterTitle: currentChapter.title,
            chapterIndex: chapterIndex,
            paragraphIndex: max(resolvedUpdate.paragraphIndex, 0),
            textOffset: max(resolvedUpdate.textOffset, 0),
            scrollOffset: resolvedUpdate.scrollOffset,
            pageIndex: max(resolvedUpdate.pageIndex, 0),
            totalPages: max(resolvedUpdate.totalPages, 1),
            progressPercent: resolvedUpdate.progressPercent,
            fontSize: resolvedUpdate.fontSize,
            lineHeight: resolvedUpdate.lineHeight,
            screenSize: resolvedUpdate.screenSize,
            readingMode: resolvedUpdate.readingMode,
            updatedAt: updatedAt
        )
        return ReaderProgressSaveSnapshot(
            bookID: bookID,
            bookTitle: bookTitle,
            bookAuthor: bookAuthor,
            bookCoverURL: bookCoverURL,
            chapterURL: currentChapter.url,
            chapterTitle: currentChapter.title,
            offset: offset,
            locator: locator,
            updatedAt: updatedAt,
            lineOffsetFraction: resolvedUpdate.lineOffsetFraction,
            chapterHeaderOffset: resolvedUpdate.chapterHeaderOffset,
            layoutSignature: resolvedUpdate.layoutSignature
        )
    }

    private func makeProgressSaveSnapshot(
        chapterID: String,
        chapterURL: String,
        chapterTitle: String,
        chapterIndex: Int,
        sourceID: String,
        offset: Double,
        update: ReaderProgressUpdate
    ) -> ReaderProgressSaveSnapshot {
        let updatedAt = Date()
        let locator = ReaderLocator(
            bookID: bookID,
            sourceID: sourceID,
            chapterID: chapterID,
            chapterURL: chapterURL,
            chapterTitle: chapterTitle,
            chapterIndex: chapterIndex,
            paragraphIndex: max(update.paragraphIndex, 0),
            textOffset: max(update.textOffset, 0),
            scrollOffset: update.scrollOffset,
            pageIndex: max(update.pageIndex, 0),
            totalPages: max(update.totalPages, 1),
            progressPercent: update.progressPercent,
            fontSize: update.fontSize,
            lineHeight: update.lineHeight,
            screenSize: update.screenSize,
            readingMode: update.readingMode,
            updatedAt: updatedAt
        )
        return ReaderProgressSaveSnapshot(
            bookID: bookID,
            bookTitle: bookTitle,
            bookAuthor: bookAuthor,
            bookCoverURL: bookCoverURL,
            chapterURL: chapterURL,
            chapterTitle: chapterTitle,
            offset: offset,
            locator: locator,
            updatedAt: updatedAt,
            lineOffsetFraction: update.lineOffsetFraction,
            chapterHeaderOffset: update.chapterHeaderOffset,
            layoutSignature: update.layoutSignature
        )
    }

    private func isCurrentProgressSnapshot(_ snapshot: ReaderProgressSaveSnapshot) -> Bool {
        bookID == snapshot.bookID && currentChapter.id == snapshot.locator.chapterID
    }

    /// Blocks new progress saves and waits for in-flight ones before a switch
    /// commit runs. Must be paired with `resumeProgressSaves()` (defer-safe:
    /// both are synchronous). Covers autosave, manual flush, and debounce
    /// because every write funnels through `persist(snapshot:)`.
    private func suspendProgressSaves() {
        progressSavesSuspended = true
        debouncedProgressSaveTask?.cancel()
        debouncedProgressSaveTask = nil
    }

    private func resumeProgressSaves() {
        progressSavesSuspended = false
    }

    private func preferredCatalogFallbackChapter(in chapters: [ChapterItem]) -> ChapterItem {
        ReaderCatalogCoordinator.preferredCatalogFallbackChapter(
            in: chapters,
            bookTitle: bookTitle,
            bookID: bookID,
            currentChapter: currentChapter
        )
    }

    private var cachedNavigationClassifier: (bookID: String, value: ReaderCatalogCoordinator.NavigationClassifier)?

    private var navigationClassifier: ReaderCatalogCoordinator.NavigationClassifier {
        if let cachedNavigationClassifier, cachedNavigationClassifier.bookID == bookID {
            return cachedNavigationClassifier.value
        }
        let value = ReaderCatalogCoordinator.NavigationClassifier(bookID: bookID)
        cachedNavigationClassifier = (bookID, value)
        return value
    }

    private func isReadableChapterCandidate(_ chapter: ChapterItem) -> Bool {
        navigationClassifier.isReadable(chapter)
    }

    private func isLikelyReadableCatalogChapter(_ chapter: ChapterItem) -> Bool {
        ReaderCatalogCoordinator.isLikelyReadableCatalogChapter(
            chapter,
            bookTitle: bookTitle,
            bookID: bookID
        )
    }

    private func isCatalogNavigationChapter(_ chapter: ChapterItem) -> Bool {
        navigationClassifier.isNavigation(chapter)
    }

    private func chapterReviewCacheKey(for chapter: ChapterItem) -> String {
        "\(chapter.sourceID)::\(normalizedChapterURLMatchText(chapter.url))"
    }

    private func resetChapterReviews(for chapter: ChapterItem) {
        let key = chapterReviewCacheKey(for: chapter)
        guard chapterReviewsKey != key else { return }
        chapterReviewsTask?.cancel()
        chapterReviewsTask = nil
        chapterReviewsKey = nil
        chapterReviews = []
        isLoadingChapterReviews = false
        chapterReviewsMessage = nil
    }

    private func fetchContent(
        for chapter: ChapterItem,
        retry: Bool = false,
        mode: ReaderChapterContentLoadMode = .foreground
    ) async throws -> ChapterContentModel {
        let trimmedURL = chapter.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            throw ReaderError.invalidRequestInfo
        }
        let failureKey = chapterFailureKey(for: chapter)
        if !retry, chapterFailureTracker.shouldSuppressAutomaticLoad(key: failureKey) {
            throw ReaderError.storageFailure("该章节刚刚加载失败，已进入短暂冷却。")
        }
        let cacheKey = contentCacheKey(for: chapter)
        let request = ReaderChapterLoadRequest(
            bookID: bookID,
            chapter: chapter,
            chapterIndex: chapterCacheIndex(for: chapter),
            cacheKey: cacheKey,
            nextChapterURL: nextChapterURL(after: chapter),
            bookContext: readerBookContext(for: chapter),
            loadMode: mode,
            forceRefresh: retry,
            requestID: UUID()
        )
        let preparesVisibleWindow = mode == .foreground || abs(request.chapterIndex - pageWindowCenterChapterIndex) <= 1
        let checkpointDate = Date()
        let checkpointContext = catalogBookContext ?? request.bookContext
        let checkpointNext = chapters.first { $0.url == request.nextChapterURL && !$0.isVolume }
        let checkpointUseCase = fetchChapterListUseCase
        // 指纹取自加载开始时的规则，但查询与正文加载并发，只在后台落盘时才等待。
        let checkpointFingerprint: Task<String?, Never>? = mode == .foreground
            ? Task(priority: .utility) {
                (try? await checkpointUseCase.sourceRepositoryForOpeningSnapshot(chapter.sourceID))
                    .map(FetchChapterListUseCase.ruleFingerprint)
            } : nil
        let useCase = fetchChapterContentUseCase
        do {
            let output = try await chapterLoadCoordinator.load(request) { request in
                let chapterURL = request.chapter.url.trimmingCharacters(in: .whitespacesAndNewlines)
                do {
                    let (content, report) = try await useCase.execute(
                        sourceID: request.chapter.sourceID,
                        chapterURL: chapterURL,
                        nextChapterURL: request.nextChapterURL,
                        forceRefresh: request.forceRefresh,
                        chapterTitle: request.chapter.title,
                        bookContext: request.bookContext,
                        chapterVariables: request.chapter.ruleVariables,
                        prepareDisplayRichText: preparesVisibleWindow && ReaderRichTextPolicy.preparesDisplayAttributes
                    )
                    if report.runtimeEngine != "cache" {
                        await SourceHealthTracker.shared.recordOutcome(
                            sourceID: request.chapter.sourceID, success: report.success, latencyMs: report.elapsedMs
                        )
                    }
                    return content
                } catch {
                    if !Task.isCancelled, !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                        await SourceHealthTracker.shared.recordOutcome(sourceID: request.chapter.sourceID, success: false, latencyMs: nil)
                    }
                    throw error
                }
            }
            let displayOutput: ChapterContentModel
            if preparesVisibleWindow {
                if ReaderRichTextPolicy.preparesDisplayAttributes {
                    displayOutput = try await useCase.prepareForDisplay(output, chapterURL: request.chapter.url, bookURL: request.bookContext["bookUrl"], bookScope: ReaderFilterBookScope(sourceID: request.chapter.sourceID, context: request.bookContext))
                } else {
                    displayOutput = output
                }
                // Disk checkpointing must not postpone the visible body.
                if mode == .foreground {
                    if bookID == request.bookID { checkpointChapterID = request.chapter.id }
                    Task(priority: .utility) {
                    await checkpointUseCase.rememberReaderOpeningChapter(request.chapter,
                        nextChapter: checkpointNext, chapterListURL: request.bookContext["tocUrl"] ?? "",
                        bookContext: checkpointContext, expectingFingerprint: await checkpointFingerprint?.value, capturedAt: checkpointDate)
                } }
            } else { displayOutput = output }
            chapterFailureTracker.recordSuccess(key: failureKey)
            if bookID == request.bookID {
                refreshDetectedContentKind(from: displayOutput, chapter: request.chapter)
            }
            pruneChapterTextCaches()
            return displayOutput
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if bookID == request.bookID {
                refreshDetectedContentKind(from: nil, chapter: request.chapter)
            }
            if mode != .prefetch {
                chapterFailureTracker.recordFailure(
                    key: failureKey,
                    category: issueCategory(for: error).diagnosticName
                )
            }
            throw error
        }
    }

    private func prefetchCandidateContent(
        candidateIndex: Int,
        anchorIndex: Int
    ) async -> ReaderPrefetchCandidateResult? {
        guard !Task.isCancelled, !automaticChapterWorkPaused,
              chapters.indices.contains(candidateIndex) else { return nil }
        let chapter = chapters[candidateIndex]
        guard isReadableChapterCandidate(chapter) else { return nil }
        guard !chapterFailureTracker.shouldSuppressAutomaticLoad(key: chapterFailureKey(for: chapter)) else {
            return nil
        }
        let expectedBookID = bookID
        let wasCached = hasReadableOrLoadingContentCache(for: chapter)
        do {
            let output = try await fetchContent(for: chapter, mode: .prefetch)
            guard !Task.isCancelled, bookID == expectedBookID,
                  chapters.indices.contains(candidateIndex),
                  chapters[candidateIndex].id == chapter.id,
                  chapters[candidateIndex].sourceID == chapter.sourceID else { return nil }
            return ReaderPrefetchCandidateResult(
                chapter: chapter,
                output: output,
                wasCached: wasCached
            )
        } catch {
            return nil
        }
    }

    private func clearChapterContentMemoryCache() {
        cancelBackgroundChapterWork()
        chapterLoadCoordinator.clearAll()
        clearChapterSlots()
    }

    private func clearContentCache(for chapter: ChapterItem) {
        chapterLoadCoordinator.clearContent(cacheKey: contentCacheKey(for: chapter))
    }

    private func clearFailedTargetErrorCache() {
        guard let failure = lastChapterLoadFailure else { return }
        let matchingChapters = chapters.filter {
            $0.id == failure.chapterID || ($0.sourceID == failure.sourceID && $0.url == failure.url)
        }
        matchingChapters.forEach {
            chapterFailureTracker.clear(key: chapterFailureKey(for: $0))
        }
        chapterLoadCoordinator.clearFailure(
            cacheKey: failure.cacheKey,
            matchingChapters: matchingChapters,
            cacheKeyForChapter: contentCacheKey(for:)
        )
    }

    private func hasReadableOrLoadingContentCache(for chapter: ChapterItem) -> Bool {
        chapterLoadCoordinator.hasReadableOrLoadingContent(cacheKey: contentCacheKey(for: chapter))
    }

    private func chapterCacheIndex(for chapter: ChapterItem) -> Int {
        catalogSnapshot.firstOffsetByID[chapter.id] ?? chapter.index
    }

    private func contentCacheKey(for chapter: ChapterItem) -> String {
        // 过滤规则变了就换一把钥匙，旧规则下的结果不再被复用。
        "\(bookID)_\(chapter.id)_f\(ReaderContentFilterSnapshot.shared.currentRevision)"
    }

    private func chapterFailureKey(for chapter: ChapterItem) -> String {
        "\(chapter.sourceID)::\(normalizedChapterURLMatchText(chapter.url))"
    }

    private func nextChapterURL(after chapter: ChapterItem) -> String? {
        if chapters.count <= 1, openingSnapshot?.chapter.id == chapter.id {
            return openingSnapshot?.nextChapter?.url
        }
        let index = chapterCacheIndex(for: chapter)
        guard let nextIndex = readableChapterIndex(after: index) else { return nil }
        let nextURL = chapters[nextIndex].url.trimmingCharacters(in: .whitespacesAndNewlines)
        return nextURL.isEmpty ? nil : nextURL
    }

    private func readerBookContext(
        for chapter: ChapterItem,
        bookID overrideBookID: String? = nil,
        bookTitle overrideBookTitle: String? = nil,
        bookAuthor overrideBookAuthor: String? = nil,
        coverURL overrideCoverURL: String? = nil,
        bookDetailURL overrideBookDetailURL: String? = nil,
        chapterListURL overrideChapterListURL: String? = nil
    ) -> [String: String] {
        let activeBookID = overrideBookID ?? bookID
        let storedBookDetailURL = overrideBookID == nil
            ? Self.trimmedNonEmptyString(bookDetailURL)
            : nil
        let storedChapterListURL = overrideBookID == nil
            ? Self.trimmedNonEmptyString(chapterListURL)
            : nil
        let detailURL = Self.trimmedNonEmptyString(overrideBookDetailURL)
            ?? storedBookDetailURL
            ?? ReadingDataHealth.detailURL(from: activeBookID)
        let chapterListURL = Self.trimmedNonEmptyString(overrideChapterListURL)
            ?? storedChapterListURL
            ?? detailURL
            ?? Self.trimmedNonEmptyString(chapter.url)
            ?? ""
        let bookURL = detailURL ?? chapterListURL
        let title = Self.trimmedNonEmptyString(overrideBookTitle) ?? bookTitle
        var context = [
            "bookUrl": bookURL,
            "url": bookURL,
            "tocUrl": chapterListURL,
            "chapterListUrl": chapterListURL,
            "bookName": title,
            "name": title,
            "title": title
        ]
        if let chapterBase = Self.trimmedNonEmptyString(chapter.baseUrl) ?? Self.trimmedNonEmptyString(chapter.detailUrl) {
            context["chapterBaseUrl"] = chapterBase
        }
        if let chapterBookUrl = chapter.contentCacheBookURL(fallback: bookURL) {
            context["bookUrl"] = chapterBookUrl
        }
        if let author = Self.trimmedNonEmptyString(overrideBookAuthor) ?? Self.trimmedNonEmptyString(bookAuthor) {
            context["author"] = author
        }
        if let coverURL = Self.trimmedNonEmptyString(overrideCoverURL) ?? Self.trimmedNonEmptyString(bookCoverURL) {
            context["coverUrl"] = coverURL
            context["cover"] = coverURL
        }
        if let tocHtml = initialTocHTML ?? Self.trimmedNonEmptyString(context["tocHtml"]) {
            context["tocHtml"] = tocHtml
            context["infoHtml"] = context["infoHtml"] ?? tocHtml
        }
        if openingSnapshot?.chapter.id == chapter.id, let saved = openingSnapshot?.bookContext {
            context = saved.merging(context) { _, current in current }
        }
        return context.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func trimmedNonEmptyString(_ value: String?) -> String? {
        Self.trimmedNonEmptyString(value)
    }

    private static func trimmedNonEmptyString(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    func readableAdjacentChapter(
        direction: ReaderChapterDirection,
        from index: Int
    ) -> ReaderCatalogCoordinator.AdjacentChapterResolution {
        navigationClassifier.adjacentReadableChapter(direction: direction, from: index, in: chapters)
    }

    private func readableChapterIndex(before index: Int) -> Int? {
        readableAdjacentChapter(direction: .previous, from: index).index
    }

    func readableChapterIndex(after index: Int) -> Int? {
        readableAdjacentChapter(direction: .next, from: index).index
    }

    static func isOfflineError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain,
           [NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed].contains(nsError.code) {
            return true
        }
        let message = error.localizedDescription.lowercased()
        return message.contains("似乎已断开与互联网的连接")
            || message.contains("not connected to the internet")
            || message.contains("offline")
    }

    private func fetchContentWithTransientRetry(
        for chapter: ChapterItem,
        maxRetryCount: Int = 2,
        retryInitialFailure: Bool = false
    ) async throws -> ChapterContentModel {
        let operationStartedAt = Date()
        var attempt = 0
        while true {
            do {
                return try await fetchContent(
                    for: chapter,
                    retry: retryInitialFailure || attempt > 0
                )
            } catch {
                guard issueCategory(for: error) == .networkFailure,
                      !Self.isOfflineError(error),
                      Date().timeIntervalSince(operationStartedAt) < 25,
                      attempt < maxRetryCount else {
                    throw error
                }
                let delayNs = UInt64(Double(200_000_000) * pow(2.0, Double(attempt)))
                try await Task.sleep(nanoseconds: delayNs)
                attempt += 1
            }
        }
    }

    @discardableResult
    private func repairChapterFromCatalog(
        after error: Error,
        failedChapter: ChapterItem,
        preferredOffset: Double,
        loadGeneration: UUID? = nil
    ) async -> Bool {
        guard shouldAttemptCatalogRepair(for: error, failedChapter: failedChapter) else {
            return false
        }

        let synced = await syncChapterList(
            preferredChapterURL: failedChapter.url,
            preferredChapterTitle: failedChapter.title,
            reason: .readerRepair,
            expectedLoadGeneration: loadGeneration
        )
        if let loadGeneration, !isCurrentChapterLoad(loadGeneration) {
            return false
        }
        guard synced else {
            return false
        }

        let matchedChapter = chapters.first(where: {
            chaptersRepresentSameChapter($0, failedChapter) && isReadableChapterCandidate($0)
        })
        let candidate = isReadableChapterCandidate(matchedChapter ?? currentChapter)
            ? (matchedChapter ?? currentChapter)
            : preferredCatalogFallbackChapter(in: chapters)
        guard isReadableChapterCandidate(candidate) else {
            return false
        }

        do {
            let output = try await fetchContentWithTransientRetry(
                for: candidate,
                retryInitialFailure: true
            )
            if let loadGeneration, !isCurrentChapterLoad(loadGeneration) {
                return false
            }
            currentChapter = candidate
            resetChapterReviews(for: candidate)
            applyContent(output)
            initialOffset = chaptersRepresentSameChapter(candidate, failedChapter) ? preferredOffset : 0
            initialTextOffset = 0
            restoredSublinePosition = nil
            lastSavedOffset = initialOffset
            lastProgressUpdate = fallbackProgressUpdate(pageIndex: Int(initialOffset.rounded()), totalPages: 1)
            didBootstrapProgress = true
            lastFailedRecord = nil
            lastChapterLoadFailure = nil
            errorMessage = nil
            issue = nil
            schedulePrefetchIfNeeded()
            return true
        } catch {
            return false
        }
    }

    private func shouldAttemptCatalogRepair(for error: Error, failedChapter: ChapterItem) -> Bool {
        ReaderCatalogRepairPolicy.shouldAttempt(
            errorCategory: issueCategory(for: error).diagnosticName,
            failedChapterIsReadable: isReadableChapterCandidate(failedChapter),
            hasUsableCatalog: hasUsableCatalog,
            chapterCount: chapters.count,
            canLoadCatalog: chapterListLoader != nil
        )
    }

    @discardableResult
    private func transitionToChapter(
        _ targetChapter: ChapterItem,
        offset: Double,
        context: ReaderIssueContext,
        retry: Bool = false
    ) async -> Bool {
        if ReaderRepeatedFailurePolicy.shouldSuppress(
            activeFailedChapterID: lastChapterLoadFailure?.chapterID,
            activeFailedChapterURL: lastChapterLoadFailure?.url,
            targetChapter: targetChapter,
            context: context,
            retry: retry
        ) {
            return false
        }
        let previousChapter = currentChapter
        let previousContent = content
        let previousIndex = chapterIndex
        if !retry {
            // 用户主动导航（非恢复重试）：旧失败记录的代次失效。
            navigationGeneration &+= 1
        }
        if !retry, let slottedContent = slotContent(for: targetChapter) {
            let generation = beginChapterLoad(preservingPrefetchFor: targetChapter)
            // 槽内容已按当前过滤规则整理（规则变化会 clearChapterSlots）；富文本关闭时
            // 无需再回读磁盘行去恢复 rawContent，那只是为了给富文本准备原始 HTML。
            var visibleContent = slottedContent
            if ReaderRichTextPolicy.preparesDisplayAttributes {
                visibleContent = (try? await fetchChapterContentUseCase.prepareForDisplay(slottedContent,
                    chapterURL: targetChapter.url, bookURL: readerBookContext(for: targetChapter)["bookUrl"], bookScope: readerFilterBookScope)) ?? slottedContent
            }
            guard isCurrentChapterLoad(generation), !Task.isCancelled else { return false }
            isLoading = false
            currentChapter = targetChapter
            resetChapterReviews(for: targetChapter)
            applyContent(visibleContent)
            updateSlotsAfterTransition(
                from: previousChapter,
                previousContent: previousContent,
                previousIndex: previousIndex,
                to: targetChapter,
                targetContent: visibleContent
            )
            initialOffset = offset
            initialTextOffset = 0
            restoredSublinePosition = nil
            lastSavedOffset = offset
            lastProgressUpdate = fallbackProgressUpdate(pageIndex: Int(offset.rounded()), totalPages: 1)
            didBootstrapProgress = true
            lastFailedRecord = nil
            lastChapterLoadFailure = nil
            errorMessage = nil
            issue = nil
            schedulePrefetchIfNeeded()
            return true
        }
        let loadGeneration = beginChapterLoad(
            preservingPrefetchFor: retry ? nil : targetChapter
        )
        isLoading = true
        errorMessage = nil
        issue = nil
        defer {
            if chapterLoadGeneration == loadGeneration {
                isLoading = false
            }
        }

        if retry {
            clearContentCache(for: targetChapter)
            chapterFailureTracker.clear(key: chapterFailureKey(for: targetChapter))
        }

        do {
            let output = try await fetchContentWithTransientRetry(
                for: targetChapter,
                retryInitialFailure: retry
            )
            guard isCurrentChapterLoad(loadGeneration) else { return false }
            currentChapter = targetChapter
            resetChapterReviews(for: targetChapter)
            applyContent(output)
            updateSlotsAfterTransition(
                from: previousChapter,
                previousContent: previousContent,
                previousIndex: previousIndex,
                to: targetChapter,
                targetContent: output
            )
            initialOffset = offset
            initialTextOffset = 0
            restoredSublinePosition = nil
            lastSavedOffset = offset
            lastProgressUpdate = fallbackProgressUpdate(pageIndex: Int(offset.rounded()), totalPages: 1)
            didBootstrapProgress = true
            lastFailedRecord = nil
            lastChapterLoadFailure = nil
            errorMessage = nil
            issue = nil
            schedulePrefetchIfNeeded()
            return true
        } catch {
            guard isCurrentChapterLoad(loadGeneration) else { return false }
            automaticPrefetchAnchorIndex = nil
            schedulePrefetchIfNeeded(around: pageWindowCenterChapterIndex)
            presentIssue(
                error,
                context: context,
                failedChapter: targetChapter,
                hasFallbackContent: previousContent != nil,
                loadGeneration: loadGeneration
            )
            recordFailedOperation(.loadSpecificChapter(targetChapter, offset: offset, context: context))
            return false
        }
    }

    private func presentIssue(
        _ error: Error,
        context: ReaderIssueContext,
        failedChapter: ChapterItem,
        hasFallbackContent: Bool,
        loadGeneration: UUID? = nil
    ) {
        let failureSnapshot = makeFailureSnapshot(
            for: error,
            failedChapter: failedChapter,
            loadGeneration: loadGeneration,
            hasFallbackContent: hasFallbackContent
        )
        lastChapterLoadFailure = failureSnapshot
        let builtIssue = makeIssue(
            for: error,
            context: context,
            failedChapter: failedChapter,
            hasFallbackContent: hasFallbackContent,
            failureSnapshot: failureSnapshot
        )
        issue = builtIssue
        errorMessage = builtIssue.message
    }

    private func makeIssue(
        for error: Error,
        context: ReaderIssueContext,
        failedChapter: ChapterItem,
        hasFallbackContent: Bool,
        failureSnapshot: ReaderChapterLoadFailureSnapshot
    ) -> ReaderIssue {
        let category = issueCategory(for: error)
        var title: String
        var message: String
        var suggestion: String
        let presentation: ReaderIssue.Presentation
        var actions: [ReaderRecoveryAction] = [.retryFailedLoad]

        switch context {
        case .nextChapter:
            title = "下一章加载失败"
            message = "未能打开《\(failedChapter.title)》。当前章节内容已保留。"
            suggestion = "你可以重试这一章，或先打开目录换一章继续读。"
            presentation = hasFallbackContent ? .banner : .blocking
        case .previousChapter:
            title = "上一章加载失败"
            message = "未能打开《\(failedChapter.title)》。当前章节内容已保留。"
            suggestion = "你可以重试这一章，或先打开目录换一章继续读。"
            presentation = hasFallbackContent ? .banner : .blocking
        case .jumpChapter:
            title = "切换章节失败"
            message = "目录已跳转到《\(failedChapter.title)》，但正文暂时没能读出来。"
            suggestion = "先重试当前章节；如果仍失败，可以回到目录换一章继续。"
            presentation = hasFallbackContent ? .banner : .blocking
        case .catalogLoad:
            title = "目录加载失败"
            message = "暂时没能重新拉取章节目录。"
            suggestion = "可以先继续阅读当前章节，稍后再重试目录。"
            presentation = hasFallbackContent ? .banner : .blocking
        case .reloadCurrentChapter, .retryCurrentChapter:
            switch category {
            case .blocked:
                title = "书源需要登录或购买"
                message = "当前章节返回了登录或付费提示，暂时不能直接解析为正文。"
                suggestion = "完成登录或购买后再重试当前章节。"
            case .invalidChapter:
                title = "当前章节地址已失效"
                message = "《\(failedChapter.title)》的地址不完整，暂时无法继续读取。"
                suggestion = "你可以重试正文，或重新拉取目录后换一章继续。"
            case .sourceMissing:
                title = ""; message = ""; suggestion = ""
            case .parserFailure:
                title = "章节解析失败"
                message = "正文已返回，但没有成功解析出可读内容。"
                suggestion = "先重试正文；如果仍失败，可打开目录或考虑换源。"
            case .networkFailure:
                title = "章节内容加载失败"
                message = "《\(failedChapter.title)》暂时没有加载成功。"
                suggestion = "稍后重试通常可以恢复；如果一直失败，可回到目录换一章。"
            case .unknown:
                title = "当前章节暂时不可读"
                message = "《\(failedChapter.title)》加载时发生了异常。"
                suggestion = "你可以先重试正文，或打开目录切换章节。"
            }
            presentation = hasFallbackContent ? .banner : .blocking
        case .initialLoad:
            switch category {
            case .blocked:
                title = "书源需要登录或购买"
                message = "当前章节返回了登录或付费提示，暂时不能直接解析为正文。"
                suggestion = "先按提示完成登录或购买，再回来重试正文。"
            case .invalidChapter:
                title = "首次加载失败"
                message = "当前章节地址已失效，阅读器没能拿到可读正文。"
                suggestion = "先重试正文；如果目录能加载出来，可以从目录里换一章继续。"
            case .sourceMissing:
                title = ""; message = ""; suggestion = ""
            case .parserFailure:
                title = "正文解析失败"
                message = "当前章节返回了内容，但没有成功解析成正文。"
                suggestion = "你可以先刷新正文，再尝试目录或换源。"
            case .networkFailure:
                title = "章节内容加载失败"
                message = "网络或书源响应暂时异常，正文还没有成功加载。"
                suggestion = "稍后重试通常可以恢复；如果目录可用，也可以直接换一章。"
            case .unknown:
                title = "阅读器暂时不可用"
                message = "首次进入《\(failedChapter.title)》时发生了异常。"
                suggestion = "先重试正文；如果仍失败，可打开目录或返回上一级。"
            }
            presentation = .blocking
        }

        // Preserve the server's access reason in every navigation context,
        // including next/previous chapter banners with retained content.
        if case ReaderError.sourceAccessDenied(let failure) = error {
            switch failure.kind {
            case .authentication:
                title = "书源需要重新登录"
                suggestion = "完成书源登录后，重试这一章。"
            case .permission:
                title = "当前账号无法读取此章节"
                suggestion = "检查书源账号的权限或额度，再重试这一章。"
            case .siteRefused:
                title = "站点拒绝访问"
                suggestion = "这个站点暂时打不开，点「换源」换一个书源继续读。"
            }
            message = failure.message + (hasFallbackContent ? " 当前已加载的正文已保留。" : "")
        }

        if category == .sourceMissing {
            // 任何场景下都直接说清原因并引导换源；重试和重拉目录对已删除的书源无效。
            var sourceName = failedChapter.sourceID
            if case ReaderError.sourceNotFound(let id) = error { sourceName = id }
            title = "书源已不存在"
            message = "《\(bookTitle)》使用的书源「\(sourceName)」已被删除或不可用，无法读取内容。"
            suggestion = "点「换源」选择一个可用书源，阅读进度会尽量保留。"
            actions.removeAll { $0 == .retryFailedLoad }
            actions.insert(.switchSource, at: 0)
        }

        // 书源健康度 PR4：同一书源已经连续真实失败多次（非这一次孤立失败），
        // 在提示卡上主动给出「换源」按钮，不用等用户自己发现"一直不行"才去翻工具栏换源。
        if category == .networkFailure,
           SourceHealthTracker.shared.tier(for: failedChapter.sourceID) == .bad,
           !actions.contains(.switchSource) {
            suggestion += " 这个书源最近持续失败，也可以点「换源」试试其他书源。"
            actions.append(.switchSource)
        }

        if category == .blocked {
            let errorMsg = error.localizedDescription
            let requiresLogin: Bool
            if case ReaderError.sourceAccessDenied(let failure) = error {
                // 额度类拒绝（如「游客阅读已达上限，登录后可继续」）也给登录入口。
                requiresLogin = failure.kind == .authentication
                    || (failure.kind == .permission && failure.message.contains("登录"))
            } else {
                requiresLogin = errorMsg.contains("loginUrl=") || errorMsg.contains("401") || errorMsg.contains("403")
                    || errorMsg.contains("登录") || errorMsg.contains("登入")
            }
            if requiresLogin {
                actions.append(.openLogin)
            }
            if errorMsg.contains("payUrl=") {
                actions.append(.openPayment)
            }
        }

        if skipTargetChapter(after: failedChapter, context: context) != nil {
            actions.append(.skipFailedChapter)
        }
        if context == .catalogLoad || !hasUsableCatalog || catalogNotice != nil {
            actions.append(.reloadCatalog)
        }
        if hasUsableCatalog {
            actions.append(.openCatalog)
        }
        if !hasFallbackContent && hasUsableCatalog {
            actions.append(.recoverFirstChapter)
        }
        actions.append(.copyDiagnostics)
        actions.append(hasFallbackContent ? .dismiss : .closeReader)
        if category == .sourceMissing {
            actions.removeAll { [.skipFailedChapter, .reloadCatalog, .recoverFirstChapter].contains($0) }
        }

        return ReaderIssue(
            title: title,
            message: message,
            recoverySuggestion: suggestion,
            presentation: presentation,
            actions: deduplicated(actions),
            context: context,
            chapterTitle: failedChapter.title,
            failedChapterID: failureSnapshot.chapterID,
            failedChapterURL: failureSnapshot.url,
            errorCategory: failureSnapshot.errorCategory,
            underlyingMessage: error.localizedDescription
        )
    }

    private func makeFailureSnapshot(
        for error: Error,
        failedChapter: ChapterItem,
        loadGeneration: UUID?,
        hasFallbackContent: Bool
    ) -> ReaderChapterLoadFailureSnapshot {
        let category = issueCategory(for: error)
        return ReaderChapterLoadFailureSnapshot(
            bookID: bookID,
            sourceID: failedChapter.sourceID,
            chapterID: failedChapter.id,
            chapterIndex: chapterCacheIndex(for: failedChapter),
            title: failedChapter.title,
            url: failedChapter.url,
            cacheKey: contentCacheKey(for: failedChapter),
            loadGeneration: (loadGeneration ?? chapterLoadGeneration).uuidString,
            loadMode: ReaderChapterContentLoadMode.foreground.diagnosticName,
            errorCategory: category.diagnosticName,
            errorMessage: error.localizedDescription,
            catalogCount: chapters.count,
            contentRevision: contentRevision,
            hasFallbackContent: hasFallbackContent,
            timestamp: Date()
        )
    }

    private func skipTargetChapter(after failedChapter: ChapterItem, context: ReaderIssueContext) -> ChapterItem? {
        guard let failedIndex = chapters.firstIndex(where: {
            $0.id == failedChapter.id || ($0.sourceID == failedChapter.sourceID && $0.url == failedChapter.url)
        }) else {
            return nil
        }
        guard let targetIndex = ReaderFailedChapterSkipResolver.targetIndex(
            failedIndex: failedIndex,
            context: context,
            chapterCount: chapters.count,
            isReadable: { isReadableChapterCandidate(chapters[$0]) }
        ) else { return nil }
        return chapters[targetIndex]
    }

    private func issueCategory(for error: Error) -> ReaderIssueCategory {
        if let readerError = error as? ReaderError {
            switch readerError {
            case .parserFailure, .invalidJSON, .javaScriptExecutionFailed, .missingField:
                return .parserFailure
            case .sourceNotFound(_):
                return .sourceMissing
            case .invalidRequestInfo, .unsupportedScheme(_), .invalidSource(_):
                return .invalidChapter
            case .networkFailure(let msg):
                let lower = msg.lowercased()
                if lower.contains("401") || lower.contains("403") {
                    return .blocked
                }
                return .networkFailure
            case .sourceBlocked, .sourceAccessDenied:
                return .blocked
            default:
                return .unknown
            }
        }

        let message = error.localizedDescription.lowercased()
        if message.contains("401") || message.contains("403") || message.contains("需要登录") || message.contains("请登录") {
            return .blocked
        }
        if message.contains("解析") || message.contains("json") || message.contains("脚本") || message.contains("list") {
            return .parserFailure
        }
        if message.contains("url") || message.contains("失效") || message.contains("为空") || message.contains("invalid") {
            return .invalidChapter
        }
        if message.contains("http") || message.contains("网络") {
            return .networkFailure
        }
        return .unknown
    }

    private func deduplicated(_ actions: [ReaderRecoveryAction]) -> [ReaderRecoveryAction] {
        var seen = Set<String>()
        return actions.filter { action in
            seen.insert(action.rawValue).inserted
        }
    }
}

let catalogNavigationTitles: Set<String> = [
    "返回",
    "目录",
    "返回目录",
    "上一页",
    "下一页",
    "上一章",
    "下一章"
]

private actor CatalogSyncTimeoutLatch {
    private var continuation: CheckedContinuation<ReaderStore.CatalogSyncOutcome, Never>?

    init(continuation: CheckedContinuation<ReaderStore.CatalogSyncOutcome, Never>) {
        self.continuation = continuation
    }

    func resolve(_ outcome: ReaderStore.CatalogSyncOutcome) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(returning: outcome)
    }
}

private struct ReaderPageProgressSnapshot: Codable {
    let bookID: String
    let chapterID: String
    let chapterIndex: Int
    let chapterTitle: String
    let pageIndex: Int
    let currentPage: Int
    let totalPages: Int
    let textOffset: Int?
    let paragraphIndex: Int?
    var lineOffsetFraction: Double? = nil
    var chapterHeaderOffset: Double? = nil
    var layoutSignature: String? = nil
    let updatedAt: Date
}

private enum ReaderPageProgressStore {
    private static let keyPrefix = "reader.page.progress."

    static func save(
        bookID: String,
        chapterID: String,
        chapterIndex: Int,
        chapterTitle: String,
        pageIndex: Int,
        totalPages: Int,
        textOffset: Int,
        paragraphIndex: Int,
        lineOffsetFraction: Double? = nil,
        chapterHeaderOffset: Double? = nil,
        layoutSignature: String? = nil,
        updatedAt: Date = Date()
    ) {
        let clampedTotal = max(totalPages, 1)
        let clampedPage = min(max(pageIndex, 0), clampedTotal - 1)
        if let existing = load(bookID: bookID), existing.updatedAt > updatedAt {
            return
        }
        let subline = ReaderScrollSublinePosition.normalized(
            lineOffsetFraction: lineOffsetFraction,
            chapterHeaderOffset: chapterHeaderOffset,
            layoutSignature: layoutSignature
        )
        let snapshot = ReaderPageProgressSnapshot(
            bookID: bookID,
            chapterID: chapterID,
            chapterIndex: chapterIndex,
            chapterTitle: chapterTitle,
            pageIndex: clampedPage,
            currentPage: clampedPage + 1,
            totalPages: clampedTotal,
            textOffset: max(textOffset, 0),
            paragraphIndex: max(paragraphIndex, 0),
            lineOffsetFraction: subline?.lineOffsetFraction,
            chapterHeaderOffset: subline?.chapterHeaderOffset,
            layoutSignature: subline?.layoutSignature,
            updatedAt: updatedAt
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: key(for: bookID))
    }

    static func load(bookID: String) -> ReaderPageProgressSnapshot? {
        guard let data = UserDefaults.standard.data(forKey: key(for: bookID)) else { return nil }
        return try? JSONDecoder().decode(ReaderPageProgressSnapshot.self, from: data)
    }

    private static func key(for bookID: String) -> String {
        keyPrefix + bookID
    }
}
