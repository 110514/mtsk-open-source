//
//  SearchBookCoversUseCase.swift
//  mtsk
//
//  跨启用书源流式搜索候选封面、解码验证（过滤空链接与纯色占位图）并输出标准化 JPEG 封面数据。
//

import Foundation
#if canImport(UIKit)
import UIKit
#else
import ImageIO
#endif

enum RemoteCoverPayload: Sendable {
    case cachedFile(path: String, cacheSalt: String?)
    case data(Data, cacheSalt: String?)
}

/// 书源封面拉取与解密管线：供封面视图与选封用例共用，保证请求头、Referer、`data:` URL 与 `coverDecodeJs` 行为一致。
enum RemoteCoverPipeline {
    static func dataFromDataURL(_ text: String) -> Data? {
        guard let comma = text.range(of: ","),
              text[..<comma.lowerBound].lowercased().contains(";base64"),
              let data = Data(base64Encoded: String(text[comma.upperBound...])) else {
            return nil
        }
        return data
    }

    static func resolveCoverPayload(
        sourceID: String,
        rawCoverURL: String,
        sourceRepository: any SourceRepositoryProtocol,
        coverStore: CoverStore,
        legadoImageDecoder: LegadoImageDecoder?
    ) async -> RemoteCoverPayload? {
        let trimmed = rawCoverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let source = try? await sourceRepository.resolveBookSource(alias: sourceID)
        guard !Task.isCancelled else { return nil }

        let normalized = source?.normalized
        let hasDecodeScript = normalized.flatMap { legadoImageDecoder?.hasCoverDecodeScript(source: $0) } ?? false
        let cacheSalt = hasDecodeScript ? normalized.flatMap { legadoImageDecoder?.coverCacheSalt(for: $0) } : nil

        if let data = dataFromDataURL(trimmed) {
            let imageData: Data
            if hasDecodeScript, let normalized, let legadoImageDecoder,
               let decoded = await legadoImageDecoder.decodeCoverData(source: normalized, src: trimmed, data: data) {
                imageData = decoded
            } else {
                imageData = data
            }
            return .data(imageData, cacheSalt: cacheSalt)
        }

        let legado = source?.source.legadoSource
        let reference = CoverRequestReference.parse(
            trimmed,
            baseURL: legado?.bookSourceUrl ?? source?.bookSourceUrl,
            sourceHeaders: LegadoSourceAdapter.parseHeaders(legado?.header) ?? [:]
        )
        guard let reference else { return nil }

        let transformer: CoverStore.DataTransformer?
        if hasDecodeScript, let normalized, let legadoImageDecoder {
            transformer = { data in
                await legadoImageDecoder.decodeCoverData(source: normalized, src: trimmed, data: data)
            }
        } else {
            transformer = nil
        }

        guard let cachedPath = await coverStore.cacheCoverIfNeeded(
            remoteURLString: reference.url,
            cacheKeySalt: cacheSalt,
            requestHeaders: reference.headers,
            dataTransformer: transformer
        ) else {
            return nil
        }
        return .cachedFile(path: cachedPath, cacheSalt: cacheSalt)
    }
}

struct BookCoverCandidate: Identifiable, Hashable, Sendable {
    let id: String
    let item: SearchBookItem
    let sourceID: String
    let sourceName: String
    let sourceType: String?
    let bookName: String
    let author: String?
    let rawCoverURL: String
    let normalizedCoverURL: String
    let matchScore: Int
    let weight: Int
    let responseTimeMs: Int?
}

struct CoverCandidateSearchProgress: Equatable, Sendable {
    let completedSources: Int
    let totalSources: Int
}

struct CoverCandidateSearchUpdate: Sendable {
    let rawItems: [SearchBookItem]
    let responseTimes: [String: Int]
    let progress: CoverCandidateSearchProgress
}

enum SearchBookCoverError: LocalizedError, Equatable {
    case emptyKeyword
    case fetchFailed
    case invalidOrPlaceholderCover

    var errorDescription: String? {
        switch self {
        case .emptyKeyword:
            return String(localized: "请输入书名后再搜索封面。")
        case .fetchFailed:
            return String(localized: "无法下载该封面，请尝试其他书源结果。")
        case .invalidOrPlaceholderCover:
            return String(localized: "该封面图片无效或为占位图，请选择其他封面。")
        }
    }
}

struct SearchBookCoversUseCase: Sendable {
    static let maxCandidates = 120

    private let searchBooksUseCase: SearchBooksUseCase
    private let sourceRepository: any SourceRepositoryProtocol
    private let coverStore: CoverStore
    private let legadoImageDecoder: LegadoImageDecoder?

    init(
        searchBooksUseCase: SearchBooksUseCase,
        sourceRepository: any SourceRepositoryProtocol,
        coverStore: CoverStore,
        legadoImageDecoder: LegadoImageDecoder? = nil
    ) {
        self.searchBooksUseCase = searchBooksUseCase
        self.sourceRepository = sourceRepository
        self.coverStore = coverStore
        self.legadoImageDecoder = legadoImageDecoder
    }

    static func isUnknownAuthor(_ author: String?) -> Bool {
        let normalized = bookAuthorMatchText(author)
        if normalized.isEmpty { return true }
        return ["未知", "未知作者", "佚名", "无", "unknown", "none"].contains(normalized)
    }

    static func defaultIncludeDifferentAuthor(author: String?, sourceType: String?) -> Bool {
        if isUnknownAuthor(author) { return true }
        return BookSourceKind(stringValue: sourceType) == .audio
    }

    static func coverDeduplicationKey(sourceID: String, strippedURL: String) -> String {
        let lower = strippedURL.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("data:") {
            return "url::\(strippedURL)"
        }
        if lower.hasPrefix("//") {
            return "url::https:\(strippedURL)"
        }
        return "rel::\(sourceID)::\(strippedURL)"
    }

    /// 从多源原始搜索条目中筛选、打分、去重并排序有效封面候选。
    static func makeCoverCandidates(
        from items: [SearchBookItem],
        preferredTitle: String,
        preferredAuthor: String?,
        preferredSourceType: String? = nil,
        currentSourceID: String = "",
        currentCoverURL: String? = nil,
        includeDifferentAuthor: Bool,
        requiresCover: Bool = true,
        responseTimes: [String: Int] = [:],
        scoreStore: SourceScoreStore = .shared
    ) -> [BookCoverCandidate] {
        let normalizedTitle = normalizedBookMatchText(preferredTitle)
        let strippedTitle = bookTitleCoreMatchText(preferredTitle)
        let normalizedTargetAuthor = isUnknownAuthor(preferredAuthor) ? "" : bookAuthorMatchText(preferredAuthor)
        let preferredType = preferredSourceType?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let currentStrippedCover = currentCoverURL
            .map { CoverRequestReference.strippedURL($0) }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let currentCoverDedupeKey: String? = currentStrippedCover.isEmpty
            ? nil
            : coverDeduplicationKey(sourceID: currentSourceID, strippedURL: currentStrippedCover)

        struct RankedItem {
            let item: SearchBookItem
            let rawCover: String
            let normalizedCover: String
            let dedupeKey: String
            let matchScore: Int
            let sourceScore: Int
        }

        let ranked: [RankedItem] = items.compactMap { item in
            if !currentSourceID.isEmpty, item.sourceID == currentSourceID {
                return nil
            }
            let validCover: (raw: String, normalized: String)? = {
                guard let candidateRaw = item.cover?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !candidateRaw.isEmpty,
                      !AudiobookCoverView.isPlaceholderCoverURL(candidateRaw) else {
                    return nil
                }
                let candidateNormalized = CoverRequestReference.strippedURL(candidateRaw)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !candidateNormalized.isEmpty,
                      !AudiobookCoverView.isPlaceholderCoverURL(candidateNormalized) else {
                    return nil
                }
                return (candidateRaw, candidateNormalized)
            }()

            let rawCover: String
            let normalizedCover: String
            let dedupeKey: String
            if requiresCover {
                guard let validCover else { return nil }
                let coverKey = coverDeduplicationKey(sourceID: item.sourceID, strippedURL: validCover.normalized)
                if let currentCoverDedupeKey, coverKey == currentCoverDedupeKey {
                    return nil
                }
                rawCover = validCover.raw
                normalizedCover = validCover.normalized
                dedupeKey = coverKey
            } else {
                rawCover = validCover?.raw ?? ""
                normalizedCover = validCover?.normalized ?? ""
                dedupeKey = "book::\(item.sourceID)::\(item.detailUrl)"
            }

            let candidateTitle = normalizedBookMatchText(item.bookName)
            let candidateCoreTitle = bookTitleCoreMatchText(item.bookName)
            let titleScore: Int
            if !normalizedTitle.isEmpty, candidateTitle == normalizedTitle {
                titleScore = 40
            } else if !strippedTitle.isEmpty, candidateCoreTitle == strippedTitle {
                titleScore = 30
            } else if !strippedTitle.isEmpty,
                      !candidateCoreTitle.isEmpty,
                      min(candidateCoreTitle.count, strippedTitle.count) >= 2,
                      (candidateCoreTitle.contains(strippedTitle) || strippedTitle.contains(candidateCoreTitle)) {
                titleScore = 12
            } else {
                return nil
            }

            let candidateAuthor = isUnknownAuthor(item.author) ? "" : bookAuthorMatchText(item.author)
            let authorScore: Int
            if normalizedTargetAuthor.isEmpty || candidateAuthor.isEmpty {
                authorScore = 0
            } else if candidateAuthor == normalizedTargetAuthor {
                authorScore = 25
            } else if candidateAuthor.contains(normalizedTargetAuthor) || normalizedTargetAuthor.contains(candidateAuthor) {
                authorScore = 15
            } else if !includeDifferentAuthor {
                return nil
            } else {
                authorScore = -15
            }

            let itemType = item.sourceType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let typeScore = (preferredType?.isEmpty == false && itemType == preferredType) ? 5 : 0
            let introBonus = (!requiresCover && item.desc?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? 4 : 0
            let sourceScore = scoreStore.sourceScore(origin: item.sourceID)

            return RankedItem(
                item: item,
                rawCover: rawCover,
                normalizedCover: normalizedCover,
                dedupeKey: dedupeKey,
                matchScore: titleScore + authorScore + typeScore + introBonus,
                sourceScore: sourceScore
            )
        }
        .sorted { lhs, rhs in
            if lhs.matchScore != rhs.matchScore { return lhs.matchScore > rhs.matchScore }
            if lhs.sourceScore != rhs.sourceScore { return lhs.sourceScore > rhs.sourceScore }
            if lhs.item.weight != rhs.item.weight { return lhs.item.weight > rhs.item.weight }
            return lhs.item.sourceName < rhs.item.sourceName
        }

        var seenKeys = Set<String>()
        var output: [BookCoverCandidate] = []
        for entry in ranked {
            guard seenKeys.insert(entry.dedupeKey).inserted else { continue }
            let trimmedAuthor = entry.item.author?.trimmingCharacters(in: .whitespacesAndNewlines)
            output.append(
                BookCoverCandidate(
                    id: "\(entry.item.sourceID)::\(entry.dedupeKey)",
                    item: entry.item,
                    sourceID: entry.item.sourceID,
                    sourceName: entry.item.sourceName,
                    sourceType: entry.item.sourceType,
                    bookName: entry.item.bookName,
                    author: trimmedAuthor?.isEmpty == false ? trimmedAuthor : nil,
                    rawCoverURL: entry.rawCover,
                    normalizedCoverURL: entry.normalizedCover,
                    matchScore: entry.matchScore,
                    weight: entry.item.weight,
                    responseTimeMs: responseTimes[entry.item.sourceID]
                )
            )
            if output.count >= maxCandidates { break }
        }
        return output
    }

    func searchCandidates(
        keyword: String,
        currentSourceID: String,
        scope: SearchScope = .all,
        onUpdate: @escaping @Sendable (CoverCandidateSearchUpdate) async -> Void
    ) async throws -> CoverCandidateSearchUpdate {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SearchBookCoverError.emptyKeyword
        }

        let observer = CoverSearchObserver(onUpdate: onUpdate)

        let excluding: Set<String> = currentSourceID.isEmpty ? [] : [currentSourceID]
        let response = try await searchBooksUseCase.execute(
            keyword: trimmed,
            scope: scope,
            resultFilter: .noFilter,
            page: 1,
            observer: observer,
            excludingSourceIDs: excluding
        )

        let times = Self.extractResponseTimes(from: response.sourceReports)
        let targetCount = max(response.targetSourceCount, await observer.targetSourceCount)
        let completedCount = max(response.sourceReports.count, targetCount > 0 ? await observer.completedCount : 0)
        return CoverCandidateSearchUpdate(
            rawItems: response.rawItems,
            responseTimes: times,
            progress: CoverCandidateSearchProgress(completedSources: completedCount, totalSources: targetCount)
        )
    }

    #if canImport(UIKit)
    func loadPreviewImage(
        for candidate: BookCoverCandidate,
        targetSize: CGSize,
        scale: CGFloat
    ) async -> UIImage? {
        guard !candidate.rawCoverURL.isEmpty else { return nil }
        guard let payload = await RemoteCoverPipeline.resolveCoverPayload(
            sourceID: candidate.sourceID,
            rawCoverURL: candidate.rawCoverURL,
            sourceRepository: sourceRepository,
            coverStore: coverStore,
            legadoImageDecoder: legadoImageDecoder
        ) else {
            return nil
        }
        switch payload {
        case .cachedFile(let path, let cacheSalt):
            return await DisplayImageDecoder.shared.image(
                contentsOfFile: path,
                identity: candidate.sourceID + "|" + (cacheSalt ?? ""),
                size: targetSize,
                scale: scale,
                rejectsPlaceholder: true
            )
        case .data(let data, let cacheSalt):
            return await DisplayImageDecoder.shared.image(
                data: data,
                identity: candidate.sourceID + "|" + (cacheSalt ?? ""),
                size: targetSize,
                scale: scale,
                rejectsPlaceholder: true
            )
        }
    }
    #endif

    /// 下载并校验图片有效性及「暂无封面」等低反差占位图，返回原始字节；JPEG 压缩交由写入路径的 `BookCoverImage.prepare` 执行一次。
    func downloadValidatedCoverData(for candidate: BookCoverCandidate) async throws -> Data {
        guard let payload = await RemoteCoverPipeline.resolveCoverPayload(
            sourceID: candidate.sourceID,
            rawCoverURL: candidate.rawCoverURL,
            sourceRepository: sourceRepository,
            coverStore: coverStore,
            legadoImageDecoder: legadoImageDecoder
        ) else {
            throw SearchBookCoverError.fetchFailed
        }

        let rawData: Data
        let cacheSalt: String?
        switch payload {
        case .cachedFile(let path, let salt):
            cacheSalt = salt
            do {
                rawData = try await Task.detached(priority: .userInitiated) {
                    try Data(contentsOf: URL(fileURLWithPath: path))
                }.value
            } catch {
                throw SearchBookCoverError.fetchFailed
            }
        case .data(let data, let salt):
            cacheSalt = salt
            rawData = data
        }

        guard rawData.count <= 20 * 1024 * 1024 else {
            throw SearchBookCoverError.invalidOrPlaceholderCover
        }

        #if canImport(UIKit)
        let validatedImage = await DisplayImageDecoder.shared.image(
            data: rawData,
            identity: "cover-validate:\(candidate.id)|\(cacheSalt ?? "")",
            size: CGSize(width: 240, height: 320),
            scale: 1,
            sizing: .fit,
            rejectsPlaceholder: true
        )
        guard validatedImage != nil else {
            throw SearchBookCoverError.invalidOrPlaceholderCover
        }
        #else
        guard CGImageSourceCreateWithData(rawData as CFData, nil) != nil else {
            throw SearchBookCoverError.invalidOrPlaceholderCover
        }
        #endif

        return rawData
    }

    private static func extractResponseTimes(from reports: [SourceRunReport]) -> [String: Int] {
        var times: [String: Int] = [:]
        times.reserveCapacity(reports.count)
        for report in reports where report.success && report.elapsedMs > 0 {
            times[report.sourceID] = report.elapsedMs
        }
        return times
    }

    private actor CoverSearchObserver: SearchProgressObserver {
        private let onUpdate: @Sendable (CoverCandidateSearchUpdate) async -> Void

        private(set) var targetSourceCount = 0
        private(set) var completedCount = 0

        init(onUpdate: @escaping @Sendable (CoverCandidateSearchUpdate) async -> Void) {
            self.onUpdate = onUpdate
        }

        func searchStarted(targetSourceCount: Int) async {
            self.targetSourceCount = targetSourceCount
            await onUpdate(
                CoverCandidateSearchUpdate(
                    rawItems: [],
                    responseTimes: [:],
                    progress: CoverCandidateSearchProgress(completedSources: 0, totalSources: targetSourceCount)
                )
            )
        }

        func searchProgressUpdated(_ items: [SearchBookItem], reports: [SourceRunReport]) async {
            await searchProgressUpdated(items, rawItems: items, reports: reports)
        }

        func searchProgressUpdated(_ items: [SearchBookItem], rawItems: [SearchBookItem], reports: [SourceRunReport]) async {
            completedCount = reports.count
            let times = SearchBookCoversUseCase.extractResponseTimes(from: reports)
            await onUpdate(
                CoverCandidateSearchUpdate(
                    rawItems: rawItems,
                    responseTimes: times,
                    progress: CoverCandidateSearchProgress(completedSources: reports.count, totalSources: targetSourceCount)
                )
            )
        }

        func searchFinished(isEmpty: Bool, hasMore: Bool) async {}
        func searchCancelled(reason: String?) async {}
    }
}
