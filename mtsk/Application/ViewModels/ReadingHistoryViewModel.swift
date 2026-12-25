//
//  ReadingHistoryViewModel.swift
//  mtsk
//
//  阅读足迹（阅读历史）：统一聚合在线书籍（含已在书架与未入书架试读、网文/漫画/听书/短剧）
//  与本地导入书籍的阅读记录，按最近阅读时间分组展示「读过哪本书」与「看到哪里」。
//

import Combine
import Foundation

enum ReadingHistoryFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case notInBookshelf
    case inBookshelf

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            return String(localized: "全部")
        case .notInBookshelf:
            return String(localized: "未入书架")
        case .inBookshelf:
            return String(localized: "已在书架")
        }
    }
}

enum ReadingHistoryBucket: Int, CaseIterable, Identifiable, Hashable, Sendable {
    case today
    case yesterday
    case lastSevenDays
    case earlier

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .today:
            return String(localized: "今天")
        case .yesterday:
            return String(localized: "昨天")
        case .lastSevenDays:
            return String(localized: "近 7 天")
        case .earlier:
            return String(localized: "更早")
        }
    }

    static func bucket(for date: Date, relativeTo now: Date = Date(), calendar: Calendar = .current) -> Self {
        if calendar.isDate(date, inSameDayAs: now) {
            return .today
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return .yesterday
        }
        let startOfToday = calendar.startOfDay(for: now)
        if let sevenDaysAgo = calendar.date(byAdding: .day, value: -6, to: startOfToday),
           date >= sevenDaysAgo {
            return .lastSevenDays
        }
        return .earlier
    }
}

struct ReadingHistorySection: Identifiable, Hashable, Sendable {
    let bucket: ReadingHistoryBucket
    let items: [ReadingHistoryItem]

    var id: ReadingHistoryBucket { bucket }
    var title: String { bucket.title }
}

struct ReadingHistoryItem: Identifiable, Hashable, Sendable, Codable {
    enum Origin: Hashable, Sendable, Codable {
        case online(
            bookID: String,
            sourceID: String,
            sourceName: String,
            detailURL: String?,
            chapterURL: String,
            chapterTitle: String,
            locator: ReaderLocator?
        )
        case local(bookID: String, format: LocalBook.Format)
    }

    let id: String
    let title: String
    let author: String
    let coverURL: String?
    let localCoverPath: String?
    let sourceType: String?
    let sourceLabel: String
    let isInBookshelf: Bool
    let isLocal: Bool
    let progressSummary: String
    let lastReadAt: Date
    let origin: Origin

    var canDeleteFootprint: Bool {
        !isLocal && !isInBookshelf
    }

    var canAddToBookshelf: Bool {
        !isLocal && !isInBookshelf
    }

    var onlineBookID: String? {
        if case .online(let bookID, _, _, _, _, _, _) = origin {
            return bookID
        }
        return nil
    }

    var localBookID: String? {
        if case .local(let bookID, _) = origin {
            return bookID
        }
        return nil
    }
}

@MainActor
final class ReadingHistoryViewModel: ObservableObject {
    @Published private(set) var items: [ReadingHistoryItem] = []
    @Published private(set) var isLoading = false
    @Published var filter: ReadingHistoryFilter = .all
    @Published var searchQuery = ""
    @Published var actionMessage: String?

    private let progressRepository: ReadingHistoryRepositoryProtocol
    private let sourceRepository: SourceRepositoryProtocol?
    private let localBookLibrary: LocalBookLibrary?
    private let promoteBookUseCase: PromoteBookToBookshelfUseCase
    private let nowProvider: () -> Date
    private let calendar: Calendar

    init(
        progressRepository: ReadingHistoryRepositoryProtocol,
        sourceRepository: SourceRepositoryProtocol? = nil,
        localBookLibrary: LocalBookLibrary? = nil,
        nowProvider: @escaping () -> Date = Date.init,
        calendar: Calendar = .current
    ) {
        self.progressRepository = progressRepository
        self.sourceRepository = sourceRepository
        self.localBookLibrary = localBookLibrary
        self.promoteBookUseCase = PromoteBookToBookshelfUseCase(progressRepository: progressRepository)
        self.nowProvider = nowProvider
        self.calendar = calendar
    }

    var removableFootprintCount: Int {
        items.filter(\.canDeleteFootprint).count
    }

    var filteredItems: [ReadingHistoryItem] {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return items.filter { item in
            switch filter {
            case .all:
                break
            case .notInBookshelf:
                guard !item.isInBookshelf else { return false }
            case .inBookshelf:
                guard item.isInBookshelf else { return false }
            }
            guard !trimmedQuery.isEmpty else { return true }
            return item.title.lowercased().contains(trimmedQuery)
                || item.author.lowercased().contains(trimmedQuery)
                || item.progressSummary.lowercased().contains(trimmedQuery)
                || item.sourceLabel.lowercased().contains(trimmedQuery)
        }
    }

    var sections: [ReadingHistorySection] {
        let now = nowProvider()
        let grouped = Dictionary(grouping: filteredItems) {
            ReadingHistoryBucket.bucket(for: $0.lastReadAt, relativeTo: now, calendar: calendar)
        }
        return ReadingHistoryBucket.allCases.compactMap { bucket in
            guard let bucketItems = grouped[bucket], !bucketItems.isEmpty else { return nil }
            return ReadingHistorySection(bucket: bucket, items: bucketItems)
        }
    }

    private var loadRevision = 0
    private var coalescedReloadTask: Task<Void, Never>?
    static let reloadCoalescingNanoseconds: UInt64 = 150_000_000

    /// 合并短时间内的书架变更广播，并在直接触发 `load()` 时自动取消排队中的重复重载。
    func requestReload(limit: Int = 5_000) {
        coalescedReloadTask?.cancel()
        coalescedReloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.reloadCoalescingNanoseconds)
            guard !Task.isCancelled, let self else { return }
            self.coalescedReloadTask = nil
            await self.load(limit: limit)
        }
    }

    func load(limit: Int = 5_000) async {
        coalescedReloadTask?.cancel()
        coalescedReloadTask = nil
        loadRevision += 1
        let revision = loadRevision
        isLoading = true
        defer { if revision == loadRevision { isLoading = false } }

        do {
            async let snapshotsTask = progressRepository.fetchAllProgress(limit: limit)
            async let sourcesTask: [SourceSummary] = {
                guard let sourceRepository else { return [] }
                return (try? await sourceRepository.fetchSummaries()) ?? []
            }()

            let snapshots = try await snapshotsTask
            let sources = await sourcesTask
            guard revision == loadRevision else { return }

            let sourceMap = Dictionary(sources.map { ($0.alias, $0) }, uniquingKeysWith: { first, _ in first })

            var combined: [ReadingHistoryItem] = snapshots.compactMap { snapshot in
                makeOnlineItem(snapshot: snapshot, sourceMap: sourceMap)
            }

            if let localBooks = localBookLibrary?.books {
                for book in localBooks where book.lastReadAt != nil {
                    combined.append(makeLocalItem(book: book))
                }
            }

            combined.sort { lhs, rhs in
                if lhs.lastReadAt != rhs.lastReadAt {
                    return lhs.lastReadAt > rhs.lastReadAt
                }
                return lhs.title < rhs.title
            }
            items = combined
        } catch {
            guard revision == loadRevision, !Task.isCancelled else { return }
            actionMessage = String(localized: "加载阅读足迹失败：\(error.localizedDescription)")
        }
    }

    func addToBookshelf(_ item: ReadingHistoryItem) async {
        guard item.canAddToBookshelf,
              case .online(let bookID, _, _, _, let chapterURL, let chapterTitle, _) = item.origin else {
            return
        }
        do {
            try await promoteBookUseCase.execute(
                bookID: bookID,
                bookTitle: item.title,
                author: item.author,
                coverURL: item.coverURL ?? "",
                coverLocalPath: item.localCoverPath,
                listenChapterURL: chapterURL,
                listenChapterTitle: chapterTitle,
                updatedAt: nowProvider()
            )
            await load()
            actionMessage = String(localized: "已将《\(item.title)》加入书架。")
        } catch {
            actionMessage = String(localized: "加入书架失败：\(error.localizedDescription)")
        }
    }

    func removeFootprint(_ item: ReadingHistoryItem) async {
        guard item.canDeleteFootprint, let bookID = item.onlineBookID else {
            return
        }
        do {
            _ = try await progressRepository.removeTrialFootprints(bookIDs: [bookID])
            await load()
        } catch {
            actionMessage = String(localized: "删除足迹失败：\(error.localizedDescription)")
        }
    }

    /// 仅清空「未入书架」的阅读足迹，绝对不误删书架里的书与书架阅读进度。
    func clearRemovableFootprints() async {
        let targets = items.filter(\.canDeleteFootprint).compactMap(\.onlineBookID)
        guard !targets.isEmpty else { return }
        do {
            let removed = try await progressRepository.removeTrialFootprints(bookIDs: targets)
            await load()
            actionMessage = String(localized: "已清空 \(removed) 条未入书架的阅读足迹。")
        } catch {
            actionMessage = String(localized: "删除足迹失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Formatting Helpers

    static func onlineProgressSummary(entry: ReadingProgressEntry, comic: BookshelfProgressSnapshot.ComicPosition?) -> String {
        let detailURL = ReadingDataHealth.detailURL(from: entry.bookID)
        let rawChapterTitle = entry.chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let usableChapterTitle: String? = {
            guard !rawChapterTitle.isEmpty,
                  !rawChapterTitle.lowercased().hasPrefix("http://"),
                  !rawChapterTitle.lowercased().hasPrefix("https://") else {
                return nil
            }
            if ReadingDataHealth.urlsMatch(entry.chapterURL, detailURL)
                || ReadingDataHealth.looksLikeBookRootURL(entry.chapterURL),
               !ReaderCatalogCoordinator.isLikelyReadableChapterTitle(rawChapterTitle) {
                return nil
            }
            return rawChapterTitle
        }()

        if let comic, comic.pageCount > 0 {
            let pageNumber = min(max(comic.pageIndex + 1, 1), comic.pageCount)
            let chapterLabel = usableChapterTitle ?? String(localized: "第 \(max(comic.chapterIndex + 1, 1)) 话")
            return String(localized: "看到：\(chapterLabel) · 第 \(pageNumber)/\(comic.pageCount) 页")
        }

        if let usableChapterTitle {
            let rawPercent: Double? = {
                if let locator = entry.locator,
                   locator.progressPercent > 0,
                   (locator.totalPages > 1 || locator.progressPercent >= 0.01) {
                    return locator.progressPercent
                }
                return (entry.offset > 0 && entry.offset <= 1) ? entry.offset : nil
            }()
            if let rawPercent {
                let pct = Int((min(max(rawPercent, 0), 1) * 100).rounded())
                if pct > 0, pct < 100 {
                    return String(localized: "看到：\(usableChapterTitle) · \(pct)%")
                }
            }
            return String(localized: "看到：\(usableChapterTitle)")
        }

        if let locator = entry.locator, locator.chapterIndex > 0 {
            return String(localized: "看到：第 \(locator.chapterIndex + 1) 章")
        }
        return String(localized: "已打开阅读，点击继续")
    }

    static func localProgressSummary(book: LocalBook) -> String {
        let clampedIndex = min(max(book.chapterIndex, 0), max(book.chapters.count - 1, 0))
        let chapterTitle: String
        if book.chapters.indices.contains(clampedIndex) {
            let raw = book.chapters[clampedIndex].title.trimmingCharacters(in: .whitespacesAndNewlines)
            chapterTitle = raw.isEmpty
                ? (book.format == .pdf ? String(localized: "第 \(clampedIndex + 1) 页") : String(localized: "第 \(clampedIndex + 1) 章"))
                : raw
        } else if book.format == .pdf {
            chapterTitle = String(localized: "第 \(max(book.chapterIndex + 1, 1)) 页")
        } else {
            chapterTitle = String(localized: "第 \(max(book.chapterIndex + 1, 1)) 章")
        }

        let prog = book.storedWholeBookProgress
        let pct = Int((prog * 100).rounded())
        if pct > 0 && pct < 100 {
            return String(localized: "看到：\(chapterTitle) · \(pct)%")
        }
        return String(localized: "看到：\(chapterTitle)")
    }

    static func formattedReadTime(_ date: Date, relativeTo now: Date = Date(), calendar: Calendar = .current) -> String {
        let interval = now.timeIntervalSince(date)
        if interval >= 0 && interval < 60 {
            return String(localized: "刚刚")
        }
        if interval >= 60 && interval < 3600 {
            let minutes = max(1, Int(interval / 60))
            return String(localized: "\(minutes) 分钟前")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        if calendar.isDate(date, inSameDayAs: now) {
            formatter.dateFormat = "HH:mm"
            return String(localized: "今天 \(formatter.string(from: date))")
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            formatter.dateFormat = "HH:mm"
            return String(localized: "昨天 \(formatter.string(from: date))")
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            formatter.dateFormat = "MM-dd HH:mm"
            return formatter.string(from: date)
        }
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    // MARK: - Private Builders

    private func makeOnlineItem(
        snapshot: BookshelfProgressSnapshot,
        sourceMap: [String: SourceSummary]
    ) -> ReadingHistoryItem? {
        let entry = snapshot.entry
        let sourceID = ReadingDataHealth.sourceID(from: entry.bookID)
        let detailURL = ReadingDataHealth.detailURL(from: entry.bookID)
        let storedSource = sourceMap[sourceID]

        let customTitle = snapshot.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTitle = entry.bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = (customTitle?.isEmpty == false ? customTitle : nil)
            ?? (rawTitle.isEmpty ? String(localized: "未命名书籍") : rawTitle)

        let author = entry.author.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayAuthor = author.isEmpty ? String(localized: "未知作者") : author

        let sourceName = storedSource?.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSourceName = (sourceName?.isEmpty == false ? sourceName : nil)
            ?? (sourceID.isEmpty ? String(localized: "在线书源") : sourceID)

        let runtimeKind = BookRuntimeKindStore.shared.resolvedSourceType(
            sourceID: sourceID,
            bookID: entry.bookID,
            urls: [detailURL, entry.chapterURL],
            fallbackSourceType: storedSource?.sourceType
        )
        let resolvedSourceType = runtimeKind
        let customCoverPath: String? = {
            guard let name = snapshot.customCover,
                  let url = BookCustomCoverFiles.url(for: name),
                  FileManager.default.fileExists(atPath: url.path) else {
                return nil
            }
            return url.path
        }()
        let resolvedLocalCover = customCoverPath
            ?? (entry.coverLocalPath.isEmpty ? nil : entry.coverLocalPath)
        let resolvedCoverURL = entry.coverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil : entry.coverURL
        let lastReadAt = max(entry.updatedAt, snapshot.comic?.updatedAt ?? .distantPast)

        return ReadingHistoryItem(
            id: "online:\(entry.bookID)",
            title: displayTitle,
            author: displayAuthor,
            coverURL: resolvedCoverURL,
            localCoverPath: resolvedLocalCover,
            sourceType: resolvedSourceType,
            sourceLabel: resolvedSourceName,
            isInBookshelf: entry.isInBookshelf,
            isLocal: false,
            progressSummary: Self.onlineProgressSummary(entry: entry, comic: snapshot.comic),
            lastReadAt: lastReadAt,
            origin: .online(
                bookID: entry.bookID,
                sourceID: sourceID,
                sourceName: resolvedSourceName,
                detailURL: detailURL,
                chapterURL: entry.chapterURL,
                chapterTitle: entry.chapterTitle,
                locator: entry.locator
            )
        )
    }

    private func makeLocalItem(book: LocalBook) -> ReadingHistoryItem {
        let displayAuthor = book.author.trimmingCharacters(in: .whitespacesAndNewlines)
        let directory = (localBookLibrary?.rootURL ?? LocalBookFiles.root).appendingPathComponent(book.id, isDirectory: true)
        return ReadingHistoryItem(
            id: "local:\(book.id)",
            title: book.title,
            author: displayAuthor.isEmpty ? String(localized: "本地导入") : displayAuthor,
            coverURL: nil,
            localCoverPath: book.effectiveCoverPath.flatMap {
                try? LocalBookFiles.resource($0, in: directory).path
            },
            sourceType: "text",
            sourceLabel: String(localized: "本地 \(book.format.rawValue.uppercased())"),
            isInBookshelf: true,
            isLocal: true,
            progressSummary: Self.localProgressSummary(book: book),
            lastReadAt: book.lastReadAt ?? book.importedAt,
            origin: .local(bookID: book.id, format: book.format)
        )
    }
}
