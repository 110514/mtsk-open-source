//
//  BookshelfViewModel.swift
//  mtsk
//
//  Created by Codex on 2026/3/20.
//

import Foundation

@MainActor
final class BookshelfViewModel: ObservableObject {
    @Published private(set) var books: [BookshelfItemViewData] = [] {
        didSet { booksRevision &+= 1 }
    }
    private(set) var booksRevision: UInt64 = 0
    /// 仅在书架成员集合或书名/作者/详情地址实际变化时递增，供搜索页避免因翻页或后台目录补全重复重建键集。
    @Published private(set) var identityRevision: UInt64 = 0
    let displayCache = BookshelfDisplayCache()
    @Published private(set) var isLoading = false
    /// 第一次读书架完成前为 false：这时还不知道书架是不是空的，界面要显示占位而不是「书架还是空的」。
    @Published private(set) var hasLoadedOnce = false
    /// 是否持有完整成功加载后的书架快照；初次或最近一次全量加载失败时为 false，确保后续单书事件升级为全量重载恢复整架。
    private var hasLoadedSnapshot = false
    /// 首屏先显示的临时行（还没补全书源类型等）。期间点书要等补全后再打开，免得漫画落进文字阅读器。
    @Published private(set) var isShowingProvisionalBooks = false
    /// 正在进行的书架读取数。读取期间删掉的书要从这次读取的结果里剔掉：
    /// 结果来自删除之前的进度快照，直接发布会把刚删的书又放回书架。
    private var loadsInFlight = 0
    private var loadGeneration = 0
    /// 书架只带目录摘要；最近几本书的完整目录在后台补上，开书时直接用（见 `hydrateRecentCatalogs`）。
    private var catalogHydrationTask: Task<Void, Never>?
    static let hydratedCatalogCount = 3
    /// 目录到这么多章，开书前先在后台建好目录快照再交给阅读器：SE（iOS 15）上 2452 章的快照
    /// 在主线程建要 1.15 秒，开书时界面就停在那里。章数少的书建得很快，照旧直接打开。
    static let backgroundSnapshotChapterCount = 300
    /// 开书前在后台建好、还没交给阅读器的目录快照。只给同一本书、同一份目录（同一块数组存储）用，交出去就清掉。
    private(set) var preparedOpeningSnapshot: (bookID: String, snapshot: ChapterCatalogSnapshot)?
    /// 合并书架变更请求：退出阅读器时「加入书架」和「保存进度」常成串到达，
    /// 单书进度/资料更新走原地增量更新，大批量操作（备份/换源/云同步）走全量重载。
    private var reloadTask: Task<Void, Never>?
    private var reloadRequested = false
    private var pendingFullReload = false
    private var pendingPatchBookIDs: Set<String> = []
    private var pendingRemovedBookIDs: Set<String> = []
    private var pendingMembershipChange = false
    private var reloadCompletions: [@MainActor (Bool) -> Void] = []
    static let reloadCoalescingNanoseconds: UInt64 = 250_000_000
    /// 单次合并窗口内超过该数量的单书变更升级为一次全量重载，避免逐本串行查询。
    static let maxIncrementalPatchBatchSize = 5
    /// 完整加载的次数（诊断与测试用）。
    private(set) var loadCount = 0
    /// 增量单书刷新的次数（诊断与测试用）。
    private(set) var incrementalPatchCount = 0
    /// 按书记录局部变更代次（删书、移组、清组等），防止在途 `patchBook` 把旧快照写回 `books`。
    private var bookMutationRevision: [String: UInt64] = [:]
    /// 按书记录当前在途 `patchBook` 数量，用于移组/清组使旧 patch 失效后按需补排一次收敛刷新。
    private var inFlightPatchCounts: [String: Int] = [:]
    /// 按书记录增量刷新入队序号，防止挂起中的 `patchBook` 返回后误清期间到达的新增刷新请求。
    private var patchRequestSequence: [String: UInt64] = [:]
    private var removedDuringLoad: Set<String> = []
    private enum GroupMutationKind {
        case setGroup(bookIDs: Set<String>, groupID: String?)
        case clearGroup(String)
    }
    private struct RecordedGroupMutation {
        let recordedAtGeneration: Int
        let kind: GroupMutationKind
    }
    /// 记录在途 `load()` 期间提交成功的分组变更，防止在途全量快照覆盖刚写入 DB 的分组。
    private var groupMutationsDuringLoad: [RecordedGroupMutation] = []
    @Published private(set) var errorMessage: String?
    @Published var isEditing = false
    /// 下拉更新进行中的进度；nil 表示没在检查。
    @Published private(set) var catalogRefreshProgress: BookshelfRefreshProgress?
    /// 刷新由书架持有：SwiftUI 下拉回调被取消时，已发起的检查仍需完成并更新书架。
    private var catalogRefreshTask: Task<BookshelfRefreshSummary, Never>?
    private var lastCatalogRefreshAt: Date?

    private weak var appLogger: AppLogger?
    private let fetchBookshelfUseCase: FetchBookshelfUseCase
    private let searchBooksUseCase: SearchBooksUseCase
    private let fetchBookDetailUseCase: FetchBookDetailUseCase
    private let fetchChapterListUseCase: FetchChapterListUseCase
    private let fetchChapterContentUseCase: FetchChapterContentUseCase
    private let saveReadingProgressUseCase: SaveReadingProgressUseCase
    private let progressRepository: ProgressRepositoryProtocol
    private let bookExtraRepository: BookExtraRepositoryProtocol?
    private let removeBookFromBookshelfUseCase: RemoveBookFromBookshelfUseCase
    private let commitPreparedSourceSwitchUseCase: any CommitPreparedSourceSwitchUseCaseProtocol
    /// 打开前自动识别阅读类型时读书源规则用（判断目录是否声明 book.type）。
    private let sourceRepository: SourceRepositoryProtocol?

    init(
        fetchBookshelfUseCase: FetchBookshelfUseCase,
        searchBooksUseCase: SearchBooksUseCase,
        fetchBookDetailUseCase: FetchBookDetailUseCase,
        fetchChapterListUseCase: FetchChapterListUseCase,
        fetchChapterContentUseCase: FetchChapterContentUseCase,
        saveReadingProgressUseCase: SaveReadingProgressUseCase,
        progressRepository: ProgressRepositoryProtocol,
        removeBookFromBookshelfUseCase: RemoveBookFromBookshelfUseCase,
        commitPreparedSourceSwitchUseCase: any CommitPreparedSourceSwitchUseCaseProtocol,
        bookExtraRepository: BookExtraRepositoryProtocol? = nil,
        sourceRepository: SourceRepositoryProtocol? = nil,
        appLogger: AppLogger? = nil
    ) {
        self.fetchBookshelfUseCase = fetchBookshelfUseCase
        self.searchBooksUseCase = searchBooksUseCase
        self.fetchBookDetailUseCase = fetchBookDetailUseCase
        self.fetchChapterListUseCase = fetchChapterListUseCase
        self.fetchChapterContentUseCase = fetchChapterContentUseCase
        self.saveReadingProgressUseCase = saveReadingProgressUseCase
        self.progressRepository = progressRepository
        self.removeBookFromBookshelfUseCase = removeBookFromBookshelfUseCase
        self.commitPreparedSourceSwitchUseCase = commitPreparedSourceSwitchUseCase
        self.bookExtraRepository = bookExtraRepository
        self.sourceRepository = sourceRepository
        self.appLogger = appLogger
    }

    /// 按事件语义合并书架变更：单书进度/资料更新或移除走原地增量更新，大批量操作走全量重载。
    /// `onLoaded` 参数表示本次变更是否可能影响书架成员集合或书名/作者键。
    func requestChange(
        _ event: BookshelfChangeEvent,
        onLoaded: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        if event.affectsMembershipOrIdentity {
            pendingMembershipChange = true
        }
        switch event {
        case .bulkReload:
            pendingFullReload = true
            pendingPatchBookIDs.removeAll()
            pendingRemovedBookIDs.removeAll()
        case .bookRemoved(let bookID):
            bumpBookMutationRevision(bookID)
            if loadsInFlight > 0 { removedDuringLoad.insert(bookID) }
            if !pendingFullReload {
                pendingPatchBookIDs.remove(bookID)
                pendingRemovedBookIDs.insert(bookID)
            }
        case .progressUpdated(let bookID), .bookUpserted(let bookID):
            if case .bookUpserted = event {
                removedDuringLoad.remove(bookID)
            }
            if !hasLoadedSnapshot || loadsInFlight > 0 {
                pendingFullReload = true
                pendingPatchBookIDs.removeAll()
                pendingRemovedBookIDs.removeAll()
            } else if !pendingFullReload {
                pendingRemovedBookIDs.remove(bookID)
                patchRequestSequence[bookID, default: 0] &+= 1
                pendingPatchBookIDs.insert(bookID)
                if pendingPatchBookIDs.count > Self.maxIncrementalPatchBatchSize {
                    pendingFullReload = true
                    pendingPatchBookIDs.removeAll()
                    pendingRemovedBookIDs.removeAll()
                }
            }
        }
        reloadRequested = true
        reloadCompletions.append(onLoaded)
        guard reloadTask == nil else { return }
        reloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.reloadCoalescingNanoseconds)
            while let self = self, self.reloadRequested {
                self.reloadRequested = false
                let needsFullReload = self.pendingFullReload || !self.hasLoadedSnapshot
                let patchIDs = self.pendingPatchBookIDs
                let removedIDs = self.pendingRemovedBookIDs
                var membershipChanged = self.pendingMembershipChange
                let completions = self.reloadCompletions
                self.pendingFullReload = false
                self.pendingPatchBookIDs.removeAll()
                self.pendingRemovedBookIDs.removeAll()
                self.pendingMembershipChange = false
                self.reloadCompletions = []
                if needsFullReload {
                    await self.load()
                    membershipChanged = true
                } else {
                    if !removedIDs.isEmpty {
                        let beforeCount = self.books.count
                        self.books.removeAll { removedIDs.contains($0.bookID) }
                        if self.books.count != beforeCount {
                            self.identityRevision &+= 1
                            membershipChanged = true
                        }
                    }
                    for bookID in patchIDs {
                        if await self.patchBook(bookID: bookID) {
                            membershipChanged = true
                        }
                    }
                }
                completions.forEach { $0(membershipChanged) }
            }
            self?.reloadTask = nil
        }
    }

    /// 请求重载书架（合并成串的请求）。`onLoaded` 在覆盖了这次请求的那次加载完成后调用。
    func requestReload(onLoaded: @escaping @MainActor () -> Void = {}) {
        requestChange(.bulkReload) { _ in onLoaded() }
    }

    private func bumpBookMutationRevision(_ bookID: String) {
        bookMutationRevision[bookID, default: 0] &+= 1
    }

    /// 增量刷新单本在架书籍。返回是否影响了书架成员集合或书名/作者键。
    @discardableResult
    func patchBook(bookID: String) async -> Bool {
        guard hasLoadedSnapshot, loadsInFlight == 0 else {
            await load()
            return true
        }
        let capturedGeneration = loadGeneration
        let capturedBookRevision = bookMutationRevision[bookID] ?? 0
        let capturedPatchSequence = patchRequestSequence[bookID] ?? 0
        inFlightPatchCounts[bookID, default: 0] += 1
        defer {
            if let remaining = inFlightPatchCounts[bookID], remaining > 1 {
                inFlightPatchCounts[bookID] = remaining - 1
            } else {
                inFlightPatchCounts.removeValue(forKey: bookID)
            }
        }
        incrementalPatchCount += 1
        let previous = books.first(where: { $0.bookID == bookID })
        do {
            let fetched = try await fetchBookshelfUseCase.item(forBookID: bookID)
            guard loadGeneration == capturedGeneration,
                  (bookMutationRevision[bookID] ?? 0) == capturedBookRevision,
                  !Task.isCancelled else { return false }
            if removedDuringLoad.contains(bookID) { return false }
            if (patchRequestSequence[bookID] ?? 0) == capturedPatchSequence {
                pendingPatchBookIDs.remove(bookID)
            }

            guard var updated = fetched else {
                guard previous != nil else { return false }
                books.removeAll { $0.bookID == bookID }
                identityRevision &+= 1
                return true
            }

            if let previous,
               let chapters = previous.cachedChapters,
               let revision = updated.cachedCatalogRevision,
               previous.cachedCatalogRevision == revision {
                updated.attachCachedChapters(chapters)
            }

            var nextBooks = books
            let needsReorder: Bool
            if let index = nextBooks.firstIndex(where: { $0.bookID == bookID }) {
                needsReorder = nextBooks[index].updatedAt != updated.updatedAt
                nextBooks[index] = updated
            } else {
                needsReorder = true
                nextBooks.append(updated)
            }
            if needsReorder {
                nextBooks.sort { lhs, rhs in
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                    return lhs.bookID < rhs.bookID
                }
            }
            books = nextBooks
            hydrateRecentCatalogs()

            let identityChanged: Bool
            if let previous {
                identityChanged = previous.title != updated.title
                    || previous.originalTitle != updated.originalTitle
                    || previous.author != updated.author
                    || previous.detailURL != updated.detailURL
            } else {
                identityChanged = true
            }
            if identityChanged {
                identityRevision &+= 1
            }
            return identityChanged
        } catch {
            guard loadGeneration == capturedGeneration, !Task.isCancelled else { return false }
            return false
        }
    }

    var latestReading: BookshelfItemViewData? {
        books.first
    }

    func load() async {
        loadCount += 1
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        errorMessage = nil
        loadsInFlight += 1
        defer {
            loadsInFlight -= 1
            isLoading = loadsInFlight > 0
            if loadsInFlight == 0 {
                removedDuringLoad.removeAll()
                groupMutationsDuringLoad.removeAll()
            }
        }

        let perfStart = ProcessInfo.processInfo.systemUptime
        do {
            // 只在书架还空着时先摆临时行；已有完整数据时重读，直接等新的完整结果，不让标签闪一下。
            var onProvisional: (@MainActor ([BookshelfItemViewData]) -> Void)?
            if books.isEmpty {
                onProvisional = { [weak self] provisional in
                    guard let self, self.loadGeneration == generation, self.books.isEmpty else { return }
                    let filtered = self.removedDuringLoad.isEmpty
                        ? provisional
                        : provisional.filter { !self.removedDuringLoad.contains($0.bookID) }
                    self.books = self.applyingGroupMutations(since: generation, to: filtered)
                    self.identityRevision &+= 1
                    self.isShowingProvisionalBooks = true
                    self.hasLoadedOnce = true
                    PerfTrace.markOnce("coldStart.bookshelfProvisional", "count=\(self.books.count) ms=\(PerfTrace.elapsedMs(since: perfStart))")
                }
            }
            let loaded = try await fetchBookshelfUseCase.execute(onProvisional: onProvisional)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            let filtered = removedDuringLoad.isEmpty ? loaded : loaded.filter { !removedDuringLoad.contains($0.bookID) }
            let kept = applyingGroupMutations(since: generation, to: filtered)
            books = Self.carryingHydratedCatalogs(from: books, into: kept)
            hasLoadedSnapshot = true
            identityRevision &+= 1
            hydrateRecentCatalogs()
            let fields = "count=\(books.count) ms=\(PerfTrace.elapsedMs(since: perfStart))"
            PerfTrace.markOnce("coldStart.bookshelfReady", fields)
            PerfTrace.mark("bookshelf.load", fields)
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
            books = []
            hasLoadedSnapshot = false
            identityRevision &+= 1
        }
        isShowingProvisionalBooks = false
        hasLoadedOnce = true
    }

    /// 重载书架时，摘要取自同一缓存行版本（地址 + 抓取时间）的行沿用已经补上的完整目录，
    /// 退出阅读器触发的重载就不必把最近几本书的目录再解码一遍。章数、标题相同但目录内容换过的不沿用。
    static func carryingHydratedCatalogs(
        from previous: [BookshelfItemViewData],
        into loaded: [BookshelfItemViewData]
    ) -> [BookshelfItemViewData] {
        let hydrated = Dictionary(
            previous.compactMap { item in item.cachedChapters.map { (item.bookID, (item, $0)) } },
            uniquingKeysWith: { first, _ in first }
        )
        guard !hydrated.isEmpty else { return loaded }
        return loaded.map { item in
            guard item.cachedChapters == nil,
                  let (old, chapters) = hydrated[item.bookID],
                  let revision = item.cachedCatalogRevision,
                  old.cachedCatalogRevision == revision else { return item }
            var carried = item
            carried.attachCachedChapters(chapters)
            return carried
        }
    }

    /// 后台低优先级补上最近几本书的完整目录：「继续阅读」打开时仍有现成目录，内存上限固定。
    /// 其余文字书打开时走阅读器已有的「无缓存目录」路径（按目录地址读缓存）。
    /// 漫画打开时直接用书架目录快照，没有快照会去实时拉取，所以书架上的漫画都补上（漫画目录通常很小）。
    private func hydrateRecentCatalogs() {
        catalogHydrationTask?.cancel()
        let targets = books.enumerated()
            .filter { index, item in
                return index < Self.hydratedCatalogCount || item.resolvedReadingDestinationKind() == .comic
                    || item.comicChapterFinished != nil
            }
            .map(\.element)
            .filter { $0.cachedChapters == nil && ($0.cachedChapterCount ?? 0) > 0 }
        guard !targets.isEmpty else { return }
        let useCase = fetchBookshelfUseCase
        catalogHydrationTask = Task(priority: .utility) { [weak self] in
            for target in targets {
                guard !Task.isCancelled else { return }
                guard let chapters = await useCase.cachedChapters(for: target) else { continue }
                guard let self, !Task.isCancelled,
                      let index = self.books.firstIndex(where: { $0.bookID == target.bookID }),
                      self.books[index].cachedChapters == nil,
                      self.books[index].cachedCatalogRevision == target.cachedCatalogRevision else { continue }
                self.books[index].attachCachedChapters(chapters)
            }
        }
    }

    /// 这本书的阅读类型还没被自动识别过，且默认会落到文字阅读器：打开前需先跑一次书源脚本类型探测。
    func needsMediaTypeResolution(for item: BookshelfItemViewData) -> Bool {
        guard sourceRepository != nil else { return false }
        let store = BookRuntimeKindStore.shared
        return item.cachedReadingSourceType(using: store) == nil
            && !store.wasChecked(sourceID: item.sourceID, urls: item.readingModeLookupURLs)
            && ReaderDestinationKind(sourceType: item.sourceType) == .text
    }

    /// 打开阅读器前补跑目录脚本的类型声明（聚合源里按书标成漫画 / 听书的书），与详情页「开始阅读」共用判定；
    /// 普通书源只查一次规则，不发请求。
    func resolveMediaTypeBeforeOpening(_ item: BookshelfItemViewData) async -> BookshelfItemViewData {
        guard needsMediaTypeResolution(for: item), let sourceRepository else { return item }
        let resolver = BookMediaTypeAutoResolver(sourceRepository: sourceRepository, fetchChapterListUseCase: fetchChapterListUseCase)
        guard await resolver.sourceDeclaresBookType(sourceID: item.sourceID) else { return item }
        var tocURL = (item.cachedChapterListURL ?? item.detailURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tocURL.isEmpty else { return item }
        var bookContext = scriptBookContext(item: item, detail: nil, tocURL: tocURL)
        var lookupURLs = item.readingModeLookupURLs
        if let detailURL = item.detailURL?.trimmingCharacters(in: .whitespacesAndNewlines), !detailURL.isEmpty,
           let (detail, _) = try? await fetchBookDetailUseCase.execute(sourceID: item.sourceID, detailURL: detailURL, book: bookContext) {
            let resolvedTOC = preferredChapterListURL(for: detail, fallback: detailURL)
            if !resolvedTOC.isEmpty { tocURL = resolvedTOC }
            bookContext = scriptBookContext(item: item, detail: detail, tocURL: tocURL)
            // 查类型时把详情给出的目录/详情地址也带上，保证脚本记下的键总能命中。
            lookupURLs = [item.detailURL, detail.chapterListUrl, detail.url, resolvedTOC, item.cachedChapterListURL]
        }
        await resolver.detectScriptDeclaredTypeIfNeeded(
            sourceID: item.sourceID, bookID: item.bookID, urls: lookupURLs, chapterListURL: tocURL, bookContext: bookContext
        )
        // 识别到的类型同步回书架行：角标 / 进度展示与后续开书共用这一份，不必每次重查。
        guard let resolved = BookRuntimeKindStore.shared.sourceType(
            sourceID: item.sourceID, bookID: item.bookID, urls: item.readingModeLookupURLs
        ), resolved != item.sourceType else { return item }
        if let index = books.firstIndex(where: { $0.bookID == item.bookID }) {
            books[index].sourceType = resolved
        }
        var updated = item
        updated.sourceType = resolved
        return updated
    }

    private func scriptBookContext(item: BookshelfItemViewData, detail: BookDetailModel?, tocURL: String) -> [String: String] {
        var book = ["bookUrl": detail?.url ?? item.detailURL ?? tocURL, "tocUrl": tocURL]
        for (key, raw) in [("author", detail?.author), ("infoHtml", detail?.infoHtml), ("tocHtml", detail?.tocHtml)] {
            if let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty { book[key] = value }
        }
        let title = (detail?.displayTitle ?? item.originalTitle ?? item.title).trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { for key in ["bookName", "name", "title"] { book[key] = title } }
        if let kind = detail?.category?.trimmingCharacters(in: .whitespacesAndNewlines), !kind.isEmpty { book["kind"] = kind; book["category"] = kind }
        return book.filter { !$0.value.isEmpty }
    }

    /// 打开前要不要先走 `itemReadyForOpening`：还没补上完整目录，或者目录长到该在后台建快照。
    func needsPreparationBeforeOpening(_ item: BookshelfItemViewData) -> Bool {
        guard let chapters = item.cachedChapters else { return (item.cachedChapterCount ?? 0) > 0 }
        return chapters.count >= Self.backgroundSnapshotChapterCount
    }

    /// 开书前补上完整目录：没在后台预载到的书，先从缓存读一份再打开。否则阅读器只拿到一章，
    /// 刷新策略会把它当成「目录不可用」去联网刷新，离线时只能看当前章。读到的目录也写回这一行。
    /// 目录长的书顺带在后台建好目录快照，阅读器就不必在主线程上建。
    func itemReadyForOpening(_ item: BookshelfItemViewData) async -> BookshelfItemViewData {
        var ready = item
        if item.cachedChapters == nil, (item.cachedChapterCount ?? 0) > 0 {
            let perfStart = ProcessInfo.processInfo.systemUptime
            if let chapters = await fetchBookshelfUseCase.cachedChapters(for: item) {
                PerfTrace.mark("bookshelf.openHydrate", "ms=\(PerfTrace.elapsedMs(since: perfStart)) chapters=\(chapters.count)")
                ready.attachCachedChapters(chapters)
                if let index = books.firstIndex(where: { $0.bookID == item.bookID }),
                   books[index].cachedChapters == nil,
                   books[index].cachedCatalogRevision == item.cachedCatalogRevision {
                    books[index].attachCachedChapters(chapters)
                }
            }
        }
        await prepareOpeningSnapshot(for: ready)
        return ready
    }

    private func prepareOpeningSnapshot(for item: BookshelfItemViewData) async {
        preparedOpeningSnapshot = nil
        guard let chapters = item.cachedChapters, chapters.count >= Self.backgroundSnapshotChapterCount else { return }
        let perfStart = ProcessInfo.processInfo.systemUptime
        guard let snapshot = try? await ChapterCatalogSnapshot.prepare(chapters: chapters) else { return }
        PerfTrace.mark("catalog.snapshotPrepared", "ms=\(PerfTrace.elapsedMs(since: perfStart)) chapters=\(chapters.count)")
        preparedOpeningSnapshot = (item.bookID, snapshot)
    }

    /// 交出开书前建好的快照：必须是这本书、用的是同一份目录数组，否则让阅读器自己建。
    private func takePreparedOpeningSnapshot(bookID: String, chapters: [ChapterItem]) -> ChapterCatalogSnapshot? {
        // 不管对不对得上都清掉：开的是别的书时，留着只会白占几 MB。
        guard let prepared = preparedOpeningSnapshot else { return nil }
        preparedOpeningSnapshot = nil
        guard prepared.bookID == bookID, prepared.snapshot.sharesChapterStorage(with: chapters) else { return nil }
        return prepared.snapshot
    }

    func makeReaderViewModel(for item: BookshelfItemViewData, isInBookshelf: Bool = true) -> ReaderViewModel {
        let perfStart = ProcessInfo.processInfo.systemUptime
        let seed = readerSeed(for: item)
        let chapter = seed.chapter
        // 优先用摘要里的目录地址（与按完整目录推出的是同一个）：没补上完整目录时，种子只有一章、
        // 它的 detailUrl 是详情地址，按它推会把详情页当成目录去请求，读不到已有的缓存目录。
        let cachedChapterListURL = item.cachedChapterListURL ?? seed.chapters.lazy
            .compactMap(Self.legacyChapterListURL(from:))
            .first
        let cachedChaptersFallback = seed.chapters
        let detailURL = Self.trimmedNonEmptyString(item.detailURL)
        let chapterListURL = cachedChapterListURL ?? detailURL
        let chapterListLoader: ReaderChapterListLoader = { [fetchBookDetailUseCase, fetchChapterListUseCase] forceRefresh, refreshContext in
            guard let chapterListURL else {
                return [chapter]
            }

            if let cachedChapterListURL {
                do {
                    let result = try await fetchChapterListUseCase.execute(
                        sourceID: item.sourceID,
                        chapterListURL: cachedChapterListURL,
                        forceRefresh: forceRefresh,
                        refreshContext: refreshContext,
                        bookContext: Self.legadoBookContext(
                            for: item,
                            chapterListURL: cachedChapterListURL
                        )
                    )
                    if !result.0.isEmpty,
                       !Self.isStaleCacheFallback(result.1) {
                        return result.0
                    }
                } catch {
                    // 缓存目录可能已经失效；继续刷新详情以取得最新目录地址。
                }
            }

            guard let detailURL else {
                return [chapter]
            }
            do {
                let detail = try await fetchBookDetailUseCase.execute(
                    sourceID: item.sourceID,
                    detailURL: detailURL,
                    book: Self.legadoBookContext(
                        for: item,
                        chapterListURL: chapterListURL
                    )
                ).0
                let resolvedChapterListURL = preferredChapterListURL(for: detail, fallback: chapterListURL)
                let chapters = try await fetchChapterListUseCase.execute(
                    sourceID: item.sourceID,
                    chapterListURL: resolvedChapterListURL,
                    forceRefresh: forceRefresh,
                    refreshContext: refreshContext,
                    bookContext: Self.legadoBookContext(
                        for: item,
                        chapterListURL: resolvedChapterListURL
                    )
                ).0
                return chapters.isEmpty ? [chapter] : chapters
            } catch {
                if cachedChapterListURL != nil {
                    return cachedChaptersFallback.isEmpty ? [chapter] : cachedChaptersFallback
                }
                // 详情页短暂失败时仍尝试旧数据使用的详情 URL 目录键。
                let chapters = try await fetchChapterListUseCase.execute(
                    sourceID: item.sourceID,
                    chapterListURL: chapterListURL,
                    forceRefresh: forceRefresh,
                    refreshContext: refreshContext,
                    bookContext: Self.legadoBookContext(
                        for: item,
                        chapterListURL: chapterListURL
                    )
                ).0
                return chapters.isEmpty ? [chapter] : chapters
            }
        }
        let preparedSnapshot = takePreparedOpeningSnapshot(bookID: item.bookID, chapters: seed.chapters)
        let reader = ReaderViewModel(
            bookID: item.bookID,
            bookTitle: item.originalTitle ?? item.title,
            bookAuthor: item.author,
            bookCoverURL: item.coverURL,
            bookCoverLocalPath: item.localCoverPath,
            bookDetailURL: item.detailURL,
            chapterListURL: chapterListURL,
            chapter: chapter,
            chapters: seed.chapters,
            initialCatalogSnapshot: preparedSnapshot,
            chapterListLoader: chapterListLoader,
            searchBooksUseCase: searchBooksUseCase,
            fetchBookDetailUseCase: fetchBookDetailUseCase,
            fetchChapterListUseCase: fetchChapterListUseCase,
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            saveReadingProgressUseCase: saveReadingProgressUseCase,
            progressRepository: progressRepository,
            bookExtraRepository: bookExtraRepository,
            isPersistedBookshelfEntry: isInBookshelf,
            commitPreparedSourceSwitchUseCase: commitPreparedSourceSwitchUseCase
        )
        // 这一步在主线程上（导航目的地求值时）：长目录记一笔，看开书时界面停了多久。
        if seed.chapters.count >= Self.backgroundSnapshotChapterCount {
            PerfTrace.mark(
                "reader.makeViewModel",
                "ms=\(PerfTrace.elapsedMs(since: perfStart)) chapters=\(seed.chapters.count) prepared=\(preparedSnapshot != nil)"
            )
        }
        return reader
    }

    func makeAudioPlayerViewModel(for item: BookshelfItemViewData, isInBookshelf: Bool = true) -> AudioBookPlayerViewModel {
        let seed = readerSeed(for: item)
        return AudioBookPlayerViewModel(
            bookID: item.bookID,
            bookTitle: item.originalTitle ?? item.title,
            bookAuthor: item.author,
            bookCoverURL: item.coverURL,
            bookCoverLocalPath: item.localCoverPath,
            bookDetailURL: item.detailURL,
            chapter: seed.chapter,
            chapters: seed.chapters,
            chapterListLoader: mediaChapterListLoader(for: item, fallback: seed.chapters),
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            saveReadingProgressUseCase: saveReadingProgressUseCase,
            progressRepository: progressRepository,
            isPersistedBookshelfEntry: isInBookshelf,
            diagnosticLogger: appLogger
        )
    }

    /// 有声、视频从书架打开：按详情重新取目录，取不到用书架快照。
    private func mediaChapterListLoader(
        for item: BookshelfItemViewData,
        fallback: [ChapterItem]
    ) -> () async throws -> [ChapterItem] {
        return { [self] in
            guard let detailURL = Self.trimmedNonEmptyString(item.detailURL) else {
                return fallback
            }
            let detail = try await self.fetchBookDetailUseCase.execute(
                sourceID: item.sourceID,
                detailURL: detailURL,
                book: Self.legadoBookContext(
                    for: item,
                    chapterListURL: detailURL
                )
            ).0
            let resolvedURL = preferredChapterListURL(for: detail, fallback: detailURL)
            let loaded = try await self.fetchChapterListUseCase.execute(
                sourceID: item.sourceID,
                chapterListURL: resolvedURL,
                forceRefresh: false,
                refreshContext: nil,
                bookContext: Self.legadoBookContext(
                    for: item,
                    chapterListURL: resolvedURL
                )
            ).0
            return loaded.isEmpty ? fallback : loaded
        }
    }

    func makeVideoPlayerViewModel(
        for item: BookshelfItemViewData,
        sourceRepository: SourceRepositoryProtocol,
        webFallback: VideoReaderRoute?,
        isInBookshelf: Bool = true
    ) -> VideoPlayerViewModel {
        let seed = readerSeed(for: item)
        let resolver = ResolveVideoStreamUseCase(
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            sourceRepository: sourceRepository
        )
        return VideoPlayerViewModel(
            bookID: item.bookID,
            bookTitle: item.originalTitle ?? item.title,
            bookAuthor: item.author,
            bookCoverURL: item.coverURL,
            bookDetailURL: item.detailURL,
            chapter: seed.chapter,
            chapters: seed.chapters,
            chapterListLoader: mediaChapterListLoader(for: item, fallback: seed.chapters),
            webFallback: webFallback,
            saveReadingProgressUseCase: saveReadingProgressUseCase,
            isPersistedBookshelfEntry: isInBookshelf,
            resolveStream: { chapter, next, context, refresh in
                try await resolver.execute(chapter: chapter, nextChapterURL: next, bookContext: context, forceRefresh: refresh)
            }
        )
    }

    private func readerSeed(for item: BookshelfItemViewData) -> (chapter: ChapterItem, chapters: [ChapterItem]) {
        // Sanitize old detail-as-chapter residue: a persisted chapter URL that
        // equals the detail URL (or looks like a book root) is not proof of a
        // readable chapter. Drop it so relocation falls back to title/index
        // matching inside cached chapters instead of re-feeding the detail
        // page into the content rule.
        let anchoredChapterURL = Self.anchoredProgressChapterURL(item.chapterURL, detailURL: item.detailURL)
        let fallbackChapter = ChapterItem(
            sourceID: item.sourceID,
            title: item.chapterTitle,
            url: anchoredChapterURL,
            detailUrl: item.detailURL,
            index: item.chapterIndex
        )
        guard let cachedChapters = item.cachedChapters, !cachedChapters.isEmpty else {
            return (fallbackChapter, [fallbackChapter])
        }

        if let matched = ReaderCatalogCoordinator.relocatedChapter(
            for: ReadingProgressEntry(
                bookID: item.bookID,
                bookTitle: item.originalTitle ?? item.title,
                author: item.author,
                coverURL: item.coverURL ?? "",
                coverLocalPath: item.localCoverPath ?? "",
                chapterURL: anchoredChapterURL,
                chapterTitle: item.chapterTitle,
                offset: 0,
                createdAt: item.createdAt,
                updatedAt: item.updatedAt,
                locator: ReaderLocator.legacy(
                    bookID: item.bookID,
                    sourceID: item.sourceID,
                    chapterID: "\(item.sourceID)::\(anchoredChapterURL)",
                    chapterURL: anchoredChapterURL,
                    chapterTitle: item.chapterTitle,
                    chapterIndex: item.chapterIndex,
                    offset: 0,
                    updatedAt: item.updatedAt
                )
            ),
            in: cachedChapters,
            fallbackIndex: item.chapterIndex
        ) {
            return (matched, cachedChapters)
        }
        return (fallbackChapter, cachedChapters)
    }

    /// Drops persisted chapter URLs that cannot be real chapters: book-root
    /// URLs, or URLs identical to the book-detail URL (residue of the old
    /// detail-as-chapter bug). Returns "" when unusable so callers fall back
    /// to title/index relocation instead of reusing the bogus anchor.
    private static func anchoredProgressChapterURL(_ url: String, detailURL: String?) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !ReadingDataHealth.looksLikeBookRootURL(trimmed),
              !chapterURLMatches(trimmed, detailURL)
        else {
            return ""
        }
        return trimmed
    }

    private static func legacyChapterListURL(from chapter: ChapterItem) -> String? {
        guard let candidate = ReadingDataHealth.trustedChapterListURL(chapter.detailUrl),
              !ReadingDataHealth.urlsMatch(candidate, chapter.url) else {
            return nil
        }
        return candidate
    }

    private static func isStaleCacheFallback(_ report: SourceRunReport) -> Bool {
        report.runtimeEngine == "cache"
            && report.message?.hasPrefix("stale-cache fallback after error:") == true
    }

    private static func legadoBookContext(
        for item: BookshelfItemViewData,
        chapterListURL: String
    ) -> [String: String] {
        let detailURL = trimmedNonEmptyString(item.detailURL) ?? chapterListURL
        let title = (item.originalTitle ?? item.title).trimmingCharacters(in: .whitespacesAndNewlines)
        var context = [
            "bookUrl": detailURL,
            "url": detailURL,
            "tocUrl": chapterListURL,
            "chapterListUrl": chapterListURL,
            "bookName": title,
            "name": title,
            "title": title
        ]
        if let author = trimmedNonEmptyString(item.author) {
            context["author"] = author
        }
        return context.filter { !$0.value.isEmpty }
    }

    private static func trimmedNonEmptyString(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 仅更新自定义封面，不改动原有或用户自定义书名。
    func updateCustomCover(bookID: String, coverData: Data) async throws {
        guard let bookExtraRepository else { throw LocalBookImportError.invalid(String(localized: "书籍资料存储不可用。")) }
        try await EditBookshelfBookUseCase(repository: bookExtraRepository)
            .execute(bookID: bookID, title: nil, coverData: coverData, removeCustomCover: false)
        await patchBook(bookID: bookID)
    }

    func move(bookID: String, toGroupID groupID: String?) async throws {
        guard let bookExtraRepository else { throw LocalBookImportError.invalid(String(localized: "书籍资料存储不可用。")) }
        try await bookExtraRepository.setGroupID(groupID, bookID: bookID)
        let normalizedGroupID = Self.trimmedNonEmptyString(groupID)
        applyLocalGroupMutation(.setGroup(bookIDs: [bookID], groupID: normalizedGroupID))
        if !books.contains(where: { $0.bookID == bookID }) {
            if loadsInFlight > 0 {
                requestReload()
            } else {
                await patchBook(bookID: bookID)
            }
        }
    }

    func move(bookIDs: [String], toGroupID groupID: String?) async -> Set<String> {
        guard !bookIDs.isEmpty, let bookExtraRepository else { return [] }
        do {
            let moved = try await bookExtraRepository.setGroupID(groupID, shelfBookIDs: bookIDs)
            if !moved.isEmpty {
                let normalizedGroupID = Self.trimmedNonEmptyString(groupID)
                applyLocalGroupMutation(.setGroup(bookIDs: moved, groupID: normalizedGroupID))
            }
            return moved
        } catch {
            errorMessage = String(localized: "移动失败：\(error.localizedDescription)")
            return []
        }
    }

    func clearGroupID(_ groupID: String) async throws {
        guard let bookExtraRepository else { return }
        try await bookExtraRepository.clearGroupID(groupID)
        applyLocalGroupMutation(.clearGroup(groupID))
    }

    /// 统一收敛局部移组/清空分组状态：
    /// 1) 立即原地更新 `books.groupID`；
    /// 2) 对受影响书籍递增 `bookMutationRevision`，阻断持有旧分组快照的在途 `patchBook` 回写；
    ///    若该书正有在途 `patchBook`（可能同时携带更新后的阅读进度），补排一次增量刷新使进度与分组共同收敛；
    /// 3) 若正有全量 `load()` 在途，按代次记录该变更供 `load()` 结束前重放，防止旧全量快照覆盖分组。
    private func applyLocalGroupMutation(_ kind: GroupMutationKind) {
        if loadsInFlight > 0 {
            groupMutationsDuringLoad.append(
                RecordedGroupMutation(recordedAtGeneration: loadGeneration, kind: kind)
            )
        }
        var affectedIDs = Set<String>()
        var changed = false
        var next = books
        switch kind {
        case .setGroup(let bookIDs, let groupID):
            affectedIDs = bookIDs
            for index in next.indices where bookIDs.contains(next[index].bookID) && next[index].groupID != groupID {
                next[index].groupID = groupID
                changed = true
            }
        case .clearGroup(let groupID):
            for index in next.indices where next[index].groupID == groupID {
                affectedIDs.insert(next[index].bookID)
                next[index].groupID = nil
                changed = true
            }
            // 清空分组可能影响到尚未载入当前数组或正在 patch 的书籍，一律纳入在途 patch 失效集合。
            affectedIDs.formUnion(inFlightPatchCounts.keys)
        }
        if changed {
            books = next
        }
        for bookID in affectedIDs {
            bumpBookMutationRevision(bookID)
            if (inFlightPatchCounts[bookID] ?? 0) > 0 {
                requestChange(.progressUpdated(bookID: bookID))
            }
        }
    }

    private func applyingGroupMutations(
        since generation: Int,
        to items: [BookshelfItemViewData]
    ) -> [BookshelfItemViewData] {
        let relevant = groupMutationsDuringLoad.filter { $0.recordedAtGeneration >= generation }
        guard !relevant.isEmpty, !items.isEmpty else { return items }
        var result = items
        for entry in relevant {
            switch entry.kind {
            case .setGroup(let bookIDs, let groupID):
                for index in result.indices where bookIDs.contains(result[index].bookID) {
                    result[index].groupID = groupID
                }
            case .clearGroup(let groupID):
                for index in result.indices where result[index].groupID == groupID {
                    result[index].groupID = nil
                }
            }
        }
        return result
    }

    @discardableResult
    func remove(bookID: String) async -> Bool {
        errorMessage = nil
        do {
            try await removeBookFromBookshelfUseCase.execute(bookID: bookID)
            bumpBookMutationRevision(bookID)
            pendingPatchBookIDs.remove(bookID)
            if loadsInFlight > 0 { removedDuringLoad.insert(bookID) }
            let beforeCount = books.count
            books.removeAll { $0.bookID == bookID }
            if books.count != beforeCount {
                identityRevision &+= 1
            }
            BookshelfChangeEvent.post(.bookRemoved(bookID: bookID))
            return true
        } catch {
            errorMessage = String(localized: "移除书籍失败：\(error.localizedDescription)")
            return false
        }
    }
}


// MARK: - 下拉更新（批量检查目录）

/// 下拉更新进度，用于顶部"正在检查更新 3/8"。
struct BookshelfRefreshProgress: Equatable, Sendable {
    let completed: Int
    let total: Int
}

/// 一次下拉更新的结果；`toastMessage` 是给用户看的反馈文案。
struct BookshelfRefreshSummary: Equatable, Sendable {
    struct Update: Equatable, Sendable {
        let bookID: String
        let title: String
        let newChapters: Int
    }

    struct Failure: Equatable, Sendable {
        let bookID: String
        let title: String
        let reason: String
    }

    /// 参与检查的书（不含停更）。
    var eligibleCount = 0
    /// 成功拿到最新目录的书。
    var checkedCount = 0
    var updated: [Update] = []
    var failed: [Failure] = []
    var pausedCount = 0
    /// 因超时或书源连续失败而没检查的书。
    var skippedCount = 0
    var cancelledCount = 0
    var timedOut = false
    var throttled = false
    var alreadyRunning = false

    var toastMessage: String {
        if alreadyRunning { return String(localized: "正在检查更新，请稍候") }
        if throttled { return String(localized: "刚刚已检查过更新") }
        if eligibleCount == 0 {
            return pausedCount > 0
                ? String(localized: "没有需要检查的书（\(pausedCount) 本已停更）")
                : String(localized: "书架里没有可检查更新的网络书籍")
        }
        var parts: [String] = []
        if !updated.isEmpty {
            let names = updated.prefix(2)
                .map { String(localized: "《\($0.title)》+\($0.newChapters)") }
                .joined(separator: String(localized: "、", comment: "Separator between book names in a list"))
            parts.append(updated.count > 2
                ? String(localized: "\(updated.count) 本有新章节：\(names)等")
                : String(localized: "\(updated.count) 本有新章节：\(names)"))
        } else if failed.isEmpty && skippedCount == 0 && cancelledCount == 0 {
            parts.append(String(localized: "全部已是最新（共 \(checkedCount) 本）"))
        } else if checkedCount > 0 {
            parts.append(String(localized: "已检查 \(checkedCount) 本，暂无新章节"))
        }
        if !failed.isEmpty { parts.append(String(localized: "\(failed.count) 本检查失败")) }
        if skippedCount > 0 {
            parts.append(timedOut ? String(localized: "\(skippedCount) 本因超时未检查") : String(localized: "\(skippedCount) 本因书源连续失败已跳过"))
        }
        if cancelledCount > 0 { parts.append(String(localized: "\(cancelledCount) 本检查已取消")) }
        return parts.joined(separator: String(localized: "；", comment: "Separator between clauses of the update summary"))
    }
}

private enum BookshelfRefreshOutcome: Sendable {
    case unchanged(BookshelfItemViewData)
    case updated(BookshelfItemViewData, newChapters: Int, latestTitle: String?)
    case failed(BookshelfItemViewData, reason: String)
    case skipped(timedOut: Bool)
    case cancelled
}

private enum BookshelfRefreshError: LocalizedError {
    case timedOut
    case noCatalogURL
    case emptyCatalog
    case staleCatalog
    case incompleteCatalog
    case missingCurrentChapter

    var errorDescription: String? {
        switch self {
        case .timedOut: return String(localized: "请求超时")
        case .noCatalogURL: return String(localized: "缺少目录地址")
        case .emptyCatalog: return String(localized: "目录为空")
        case .staleCatalog: return String(localized: "书源暂时无法访问")
        case .incompleteCatalog: return String(localized: "本次目录不完整，已保留原目录")
        case .missingCurrentChapter: return String(localized: "新目录里找不到正在读的章节，已保留原目录")
        }
    }
}

extension BookshelfViewModel {
    /// 节流参数。批量请求必须温和：有的聚合源给普通用户限速（如 4 次/300 秒），
    /// 超限会封号，所以同一书源串行、加间隔，连续失败就停止该书源。
    private enum RefreshTuning {
        static let maxConcurrentSources = 3
        static let sameSourceGapNanoseconds: UInt64 = 400_000_000
        static let perBookTimeout: TimeInterval = 15
        static let overallBudget: TimeInterval = 30
        static let consecutiveFailureFuse = 2
        static let repeatWindow: TimeInterval = 60
    }

    /// 书架下拉更新：强制刷新每本网络书的目录，记下章数，返回汇总。
    /// 不弹任何登录页：需要登录/被拦的书只计入失败。停更的书跳过。
    /// `bookIDs` 非 nil 时仅刷新该集合中的书（用于按当前书架分组刷新）。
    func refreshAllCatalogs(force: Bool = false, bookIDs: Set<String>? = nil) async -> BookshelfRefreshSummary {
        guard catalogRefreshTask == nil else {
            var summary = BookshelfRefreshSummary()
            summary.alreadyRunning = true
            return summary
        }
        if !force, let last = lastCatalogRefreshAt,
           Date().timeIntervalSince(last) < RefreshTuning.repeatWindow {
            var summary = BookshelfRefreshSummary()
            summary.throttled = true
            return summary
        }
        // 非结构化任务不会继承调用方的取消状态；仍然 await 结果，让刷新控件等到检查结束。
        // 在首次挂起前保存句柄，后续下拉只能得到 alreadyRunning，不会重复请求。
        let task = Task { await self.performCatalogRefresh(bookIDs: bookIDs) }
        catalogRefreshTask = task
        return await task.value
    }

    func cancelCatalogRefresh() {
        catalogRefreshTask?.cancel()
    }

    private func performCatalogRefresh(bookIDs: Set<String>? = nil) async -> BookshelfRefreshSummary {
        defer {
            catalogRefreshTask = nil
            catalogRefreshProgress = nil
        }

        var summary = BookshelfRefreshSummary()
        let snapshot = if let bookIDs {
            books.filter { bookIDs.contains($0.bookID) }
        } else {
            books
        }
        summary.pausedCount = snapshot.filter(\.isUpdatePaused).count
        let eligible = snapshot.filter { !$0.isUpdatePaused }
        summary.eligibleCount = eligible.count
        guard !eligible.isEmpty else { return summary }

        catalogRefreshProgress = BookshelfRefreshProgress(completed: 0, total: eligible.count)
        let deadline = Date().addingTimeInterval(RefreshTuning.overallBudget)
        let groups = Dictionary(grouping: eligible, by: \.sourceID).values.sorted { $0.count > $1.count }

        var outcomes: [BookshelfRefreshOutcome] = []
        await withTaskGroup(of: [BookshelfRefreshOutcome].self) { group in
            var next = 0
            while next < groups.count, next < RefreshTuning.maxConcurrentSources {
                let items = groups[next]
                next += 1
                group.addTask { await self.refreshSourceGroup(items, deadline: deadline) }
            }
            for await result in group {
                outcomes.append(contentsOf: result)
                if next < groups.count {
                    let items = groups[next]
                    next += 1
                    group.addTask { await self.refreshSourceGroup(items, deadline: deadline) }
                }
            }
        }

        for outcome in outcomes {
            switch outcome {
            case .unchanged:
                summary.checkedCount += 1
            case .updated(let item, let newChapters, let latestTitle):
                summary.checkedCount += 1
                summary.updated.append(.init(bookID: item.bookID, title: item.title, newChapters: newChapters))
                // 追更提醒 PR1：手动下拉和后台任务（BookshelfBackgroundRefreshScheduler）都走这里，
                // 只在设置里打开了「更新提醒」时才真的发系统通知；角标（unreadChapterCount）不受这个开关影响。
                if UserDefaults.standard.bool(forKey: "bs_notifyOnUpdate") {
                    BookshelfUpdateNotificationService.shared.notifyNewChapters(
                        bookID: item.bookID, sourceID: item.sourceID, title: item.title,
                        newChapters: newChapters, latestChapterTitle: latestTitle
                    )
                }
            case .failed(let item, let reason):
                summary.failed.append(.init(bookID: item.bookID, title: item.title, reason: reason))
            case .skipped(let timedOut):
                summary.skippedCount += 1
                if timedOut { summary.timedOut = true }
            case .cancelled:
                summary.cancelledCount += 1
            }
        }
        summary.updated.sort { $0.newChapters > $1.newChapters }

        if summary.checkedCount > 0 {
            lastCatalogRefreshAt = Date()
            // 目录缓存和章数已更新，重读书架让未读数跟着变。
            await load()
        }
        return summary
    }

    /// 同一书源的书按顺序检查：每本之间留间隔，连续失败就停下。
    private func refreshSourceGroup(
        _ items: [BookshelfItemViewData],
        deadline: Date
    ) async -> [BookshelfRefreshOutcome] {
        var outcomes: [BookshelfRefreshOutcome] = []
        var consecutiveFailures = 0
        for (offset, item) in items.enumerated() {
            if Task.isCancelled {
                outcomes.append(contentsOf: items[offset...].map { _ in .cancelled })
                break
            }
            if Date() >= deadline {
                outcomes.append(contentsOf: items[offset...].map { _ in .skipped(timedOut: true) })
                break
            }
            if consecutiveFailures >= RefreshTuning.consecutiveFailureFuse {
                outcomes.append(contentsOf: items[offset...].map { _ in .skipped(timedOut: false) })
                break
            }
            do {
                if offset > 0 {
                    try await Task.sleep(nanoseconds: RefreshTuning.sameSourceGapNanoseconds)
                }
                try Task.checkCancellation()
                if Date() >= deadline {
                    outcomes.append(contentsOf: items[offset...].map { _ in .skipped(timedOut: true) })
                    break
                }
                let result = try await Self.withTimeout(RefreshTuning.perBookTimeout) { [self] in
                    try await self.refreshCatalog(of: item)
                }
                consecutiveFailures = 0
                outcomes.append(result.count > 0
                    ? .updated(item, newChapters: result.count, latestTitle: result.latestTitle)
                    : .unchanged(item))
            } catch is CancellationError {
                outcomes.append(contentsOf: items[offset...].map { _ in .cancelled })
                break
            } catch {
                consecutiveFailures += 1
                outcomes.append(.failed(item, reason: Self.refreshFailureReason(error)))
            }
            advanceRefreshProgress()
        }
        return outcomes
    }

    private func advanceRefreshProgress() {
        guard let current = catalogRefreshProgress else { return }
        catalogRefreshProgress = BookshelfRefreshProgress(
            completed: min(current.completed + 1, current.total),
            total: current.total
        )
    }

    /// 刷新一本书的目录并记下章数，返回比上次多出的章数（没有历史章数时为 0，只当作基线）。
    private func refreshCatalog(of item: BookshelfItemViewData) async throws -> (count: Int, latestTitle: String?) {
        let chapters = try await fetchFreshChapters(for: item)
        try Task.checkCancellation()

        var entry = BookExtraEntry(bookID: item.bookID)
        if let repository = bookExtraRepository,
           let existing = try? await repository.fetch(bookID: item.bookID) {
            entry = existing
        }
        let previousTotal = max(entry.totalChapterNum, item.cachedChapterCount ?? item.cachedChapters?.count ?? 0)
        if let repository = bookExtraRepository {
            // 章数落库失败不影响本次检查结果：目录缓存已经更新，书架仍会按缓存算未读。
            _ = try? await repository.update(bookID: item.bookID) { current in
                current.totalChapterNum = chapters.count
                current.lastCheckTime = Date()
            }
        }
        let count = previousTotal > 0 ? max(chapters.count - previousTotal, 0) : 0
        return (count, chapters.last(where: { !$0.isVolume })?.title)
    }

    /// 与阅读器 `chapterListLoader` 同一套地址解析，但批量场景更保守：缓存目录地址请求失败时
    /// 不再回退去请求详情页，避免对已经限速的书源多打两次请求。
    private func fetchFreshChapters(for item: BookshelfItemViewData) async throws -> [ChapterItem] {
        let cachedListURL = item.cachedChapters?.lazy
            .compactMap(Self.legacyChapterListURL(from:))
            .first ?? item.cachedChapterListURL
        let detailURL = Self.trimmedNonEmptyString(item.detailURL)
        // 与阅读器同一条规则：新目录里没有正在读的章节时不写缓存（`FetchChapterListUseCase` 看 `currentChapter`），
        // 否则下次打开书会拿着缺章的目录定位，跳回开头。
        let refreshContext = Self.shelfRefreshContext(for: item)

        if let cachedListURL {
            let result = try await fetchChapterListUseCase.execute(
                sourceID: item.sourceID,
                chapterListURL: cachedListURL,
                forceRefresh: true,
                refreshContext: refreshContext,
                bookContext: Self.legadoBookContext(for: item, chapterListURL: cachedListURL)
            )
            let chapters = try Self.validateShelfRefresh(result, context: refreshContext)
            if !chapters.isEmpty { return chapters }
            // 目录为空：目录地址可能变了，继续走详情页重新解析。
        }

        guard let detailURL else { throw BookshelfRefreshError.noCatalogURL }
        let detail = try await fetchBookDetailUseCase.execute(
            sourceID: item.sourceID,
            detailURL: detailURL,
            book: Self.legadoBookContext(for: item, chapterListURL: cachedListURL ?? detailURL)
        ).0
        let resolvedURL = preferredChapterListURL(for: detail, fallback: cachedListURL ?? detailURL)
        let result = try await fetchChapterListUseCase.execute(
            sourceID: item.sourceID,
            chapterListURL: resolvedURL,
            forceRefresh: true,
            refreshContext: refreshContext,
            bookContext: Self.legadoBookContext(for: item, chapterListURL: resolvedURL)
        )
        let chapters = try Self.validateShelfRefresh(result, context: refreshContext)
        guard !chapters.isEmpty else { throw BookshelfRefreshError.emptyCatalog }
        return chapters
    }

    private static func validateShelfRefresh(
        _ result: ([ChapterItem], SourceRunReport), context: ChapterListRefreshContext
    ) throws -> [ChapterItem] {
        if isStaleCacheFallback(result.1) { throw BookshelfRefreshError.staleCatalog }
        if result.1.runtimeEngine == "cache" { throw BookshelfRefreshError.incompleteCatalog }
        guard !result.0.isEmpty else { return [] }
        return try requireCurrentChapter(result.0, context: context)
    }

    /// Even an unread book can have a known catalog that a stale response must not shorten.
    static func shelfRefreshContext(for item: BookshelfItemViewData) -> ChapterListRefreshContext {
        let url = item.chapterURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = url.isEmpty ? nil : ChapterItem(sourceID: item.sourceID, title: item.chapterTitle,
            url: url, detailUrl: nil, index: max(item.chapterIndex, 0))
        return ChapterListRefreshContext(
            currentChapterIndex: max(item.chapterIndex, 0),
            totalChapters: item.cachedChapterCount ?? item.cachedChapters?.count ?? 0,
            hasUsableCatalog: (item.cachedChapterCount ?? item.cachedChapters?.count ?? 0) > 0,
            lastRefreshAt: nil,
            reason: .bookshelfRefresh,
            currentChapter: current
        )
    }

    /// 缺当前章节的目录不算刷新成功：缓存没更新，按它算出来的「新章节数」也不可信。
    static func requireCurrentChapter(_ chapters: [ChapterItem], context: ChapterListRefreshContext?) throws -> [ChapterItem] {
        guard let current = context?.currentChapter else { return chapters }
        guard chapters.contains(where: { chaptersRepresentSameChapter($0, current) }) else {
            throw BookshelfRefreshError.missingCurrentChapter
        }
        return chapters
    }

    private static func refreshFailureReason(_ error: Error) -> String {
        let text = ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > 60 ? String(text.prefix(60)) + "…" : text
    }

    private static func withTimeout<T: Sendable>(
        _ seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw BookshelfRefreshError.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }
}
