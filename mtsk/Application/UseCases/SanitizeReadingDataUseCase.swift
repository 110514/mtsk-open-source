//
//  SanitizeReadingDataUseCase.swift
//  mtsk
//
//  Created by Codex on 2026/4/18.
//

import Foundation

struct ReadingDataCleanupReport: Hashable {
    let repairedProgressCount: Int
    let repairedCacheCount: Int
    let removedCacheCount: Int

    var hasChanges: Bool {
        repairedProgressCount > 0 || repairedCacheCount > 0 || removedCacheCount > 0
    }

    var toastMessage: String? {
        guard hasChanges else { return nil }

        var parts: [String] = []
        if repairedProgressCount > 0 {
            parts.append("已修复 \(repairedProgressCount) 条阅读记录")
        }
        if repairedCacheCount > 0 {
            parts.append("已迁移 \(repairedCacheCount) 条章节缓存")
        }
        if removedCacheCount > 0 {
            parts.append("已清理 \(removedCacheCount) 条脏缓存")
        }
        return parts.joined(separator: "，")
    }
}

enum ReadingDataHealth {
    private static let maximumTrustedDataCatalogURLByteCount = 256 * 1_024
    /// 普通HTML页面正文的最低紧凑字符数
    private static let minimumReadableChapterCharacterCount = 120
    /// API/JSON端点返回的正文允许更短的紧凑长度（API响应通常结构化且简洁）
    private static let minimumAPIChapterCharacterCount = 40
    /// 普通HTML页面正文的最低纯文本字符数
    private static let minimumReadablePlainChapterCharacterCount = 220
    /// Long-form chapters that exceed this compact length get relaxed nav-keyword checks
    /// because legitimate Chinese novel sites frequently embed navigation chrome
    /// (home / bookshelf / ranking links) alongside actual body text.
    private static let longFormChapterThreshold = 500

    /// 判断请求URL是否为API类端点（而非传统HTML正文页）
    /// API端点的特征：路径含明确的正文 API 标记，或查询参数组合强烈指向结构化章节接口。
    static func looksLikeAPIContentEndpoint(_ url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let components = URLComponents(string: trimmed)
        let path = normalizedPath(from: trimmed, components: components)
        if path.contains("/api/content")
            || path.contains("/api/chapter")
            || path.contains("/api/book/content")
            || path.contains("/api/book/chapter")
            || path.contains("/bookapi/content")
            || path.contains("/bookapi/chapter")
            || path.contains("/getcontent")
            || path.contains("/chaptercontent")
            || path.contains("/getchapter") {
            return true
        }

        let queryNames = queryParameterNames(from: trimmed, components: components)
        if queryNames.contains("bid"), queryNames.contains("cid") {
            return true
        }
        if queryNames.contains("bookid"), queryNames.contains("chapterid") {
            return true
        }
        return false
    }

    private static func normalizedPath(from url: String, components: URLComponents?) -> String {
        if let path = components?.path, !path.isEmpty {
            return path.lowercased()
        }
        let withoutFragment = url.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let withoutQuery = withoutFragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return String(withoutQuery).lowercased()
    }

    private static func queryParameterNames(from url: String, components: URLComponents?) -> Set<String> {
        let rawQuery = components?.percentEncodedQuery
            ?? url.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
                .dropFirst()
                .first?
                .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
                .first
                .map(String.init)
        guard let rawQuery, !rawQuery.isEmpty else { return [] }
        return Set(rawQuery
            .split(separator: "&", omittingEmptySubsequences: true)
            .compactMap { pair -> String? in
                guard let name = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first else {
                    return nil
                }
                let normalized = (String(name).removingPercentEncoding ?? String(name))
                    .lowercased()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return normalized.isEmpty ? nil : normalized
            })
    }

    private static let chapterChromeKeywords: [String] = [
        "首页",
        "圈子",
        "排行榜",
        "文库",
        "完本",
        "账户",
        "我的收藏",
        "开始阅读",
        "书架",
        "下载",
        "漫画"
    ]

    private static let shortChapterFailureKeywords: [String] = [
        "章节目录",
        "上一章",
        "下一章",
        "返回目录",
        "请收藏",
        "加入书签",
        "最新网址",
        "内容加载失败",
        "正在手打",
        "请稍后",
        "404",
        "笔趣阁"
    ]

    static func detailURL(from bookID: String) -> String? {
        guard let separatorRange = bookID.range(of: "::") else {
            return nil
        }
        let rawDetailURL = String(bookID[separatorRange.upperBound...])
        let detailURL = sanitizedLegacyMultilineURL(rawDetailURL) ?? rawDetailURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return detailURL.isEmpty ? nil : detailURL
    }

    static func sourceID(from bookID: String) -> String {
        bookID.components(separatedBy: "::").first ?? ""
    }

    /// 旧缓存中的目录地址只能提升为远端网页，或兼容受控且有界的 Legado data bridge。
    static func trustedChapterListURL(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }

        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("data:") {
            guard trimmed.utf8.count <= maximumTrustedDataCatalogURLByteCount,
                  !trimmed.contains("\r"),
                  !trimmed.contains("\n"),
                  let comma = lowered.firstIndex(of: ",") else {
                return nil
            }
            let metadata = lowered[..<comma]
            if metadata == "data:catalogurl;base64" {
                // Shushan carries the catalog parameters in an inline JSON
                // payload. Only its binary-response option is allowed here.
                let remainder = trimmed[trimmed.index(after: comma)...]
                guard let optionStart = remainder.firstIndex(of: ","),
                      remainder[remainder.index(after: optionStart)...] == #"{"type":"susan"}"#,
                      let data = Data(base64Encoded: String(remainder[..<optionStart])),
                      let catalog = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      catalog["book_id"] is String || catalog["book_id"] is NSNumber,
                      let source = catalog["source"] as? String, !source.isEmpty else { return nil }
                return trimmed
            }
            let allowedMediaType = metadata.hasPrefix("data:;")
                || metadata.hasPrefix("data:application/json;")
                || metadata.hasPrefix("data:text/plain;")
            guard allowedMediaType, metadata.hasSuffix(";base64") else {
                return nil
            }
            return trimmed
        }

        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              components.host?.isEmpty == false else {
            return nil
        }
        return trimmed
    }

    static func progressText(chapterURL: String, chapterTitle: String, detailURL: String?) -> String {
        let trimmedTitle = chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if (urlsMatch(chapterURL, detailURL) || looksLikeBookRootURL(chapterURL)),
           !ReaderCatalogCoordinator.isLikelyReadableChapterTitle(trimmedTitle) {
            return String(localized: "继续阅读")
        }
        return trimmedTitle.isEmpty ? String(localized: "继续阅读") : trimmedTitle
    }

    static func needsProgressRepair(_ entry: ReadingProgressEntry, cachedEntry: ChapterCacheEntry?) -> Bool {
        if let sanitized = sanitizedProgressEntry(for: entry), sanitized != entry {
            return true
        }

        if looksLikeBookRootURL(entry.chapterURL),
           !ReaderCatalogCoordinator.isLikelyReadableChapterTitle(entry.chapterTitle) {
            return true
        }

        if let cachedEntry,
           !isReadableChapterContent(cleanContent: cachedEntry.cleanContent, requestedURL: cachedEntry.chapterURL) {
            return true
        }

        return false
    }

    static func repairedProgressEntry(for entry: ReadingProgressEntry) -> ReadingProgressEntry? {
        if let sanitized = sanitizedProgressEntry(for: entry), sanitized != entry {
            return sanitized
        }

        guard let detailURL = detailURL(from: entry.bookID) else {
            return nil
        }

        let fallbackTitle = entry.bookTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "继续阅读"
            : entry.bookTitle

        return ReadingProgressEntry(
            bookID: entry.bookID,
            bookTitle: entry.bookTitle,
            author: entry.author,
            coverURL: entry.coverURL,
            coverLocalPath: entry.coverLocalPath,
            chapterURL: detailURL,
            chapterTitle: fallbackTitle,
            offset: 0,
            createdAt: entry.createdAt,
            updatedAt: entry.updatedAt,
            isInBookshelf: entry.isInBookshelf
        )
    }

    static func sanitizedProgressEntry(for entry: ReadingProgressEntry) -> ReadingProgressEntry? {
        let sanitizedBookID = sanitizedBookID(entry.bookID)
        let sanitizedChapterURL = sanitizedLegacyMultilineURL(entry.chapterURL) ?? entry.chapterURL
        let sanitizedLocator: ReaderLocator?
        if let locator = entry.locator {
            sanitizedLocator = self.sanitizedLocator(locator, fallbackBookID: sanitizedBookID)
        } else {
            sanitizedLocator = nil
        }

        guard sanitizedBookID != entry.bookID
            || sanitizedChapterURL != entry.chapterURL
            || sanitizedLocator != entry.locator else {
            return nil
        }

        return ReadingProgressEntry(
            bookID: sanitizedBookID,
            bookTitle: entry.bookTitle,
            author: entry.author,
            coverURL: entry.coverURL,
            coverLocalPath: entry.coverLocalPath,
            chapterURL: sanitizedChapterURL,
            chapterTitle: entry.chapterTitle,
            offset: entry.offset,
            createdAt: entry.createdAt,
            updatedAt: entry.updatedAt,
            locator: sanitizedLocator,
            isInBookshelf: entry.isInBookshelf
        )
    }

    static func sanitizedBookID(_ rawBookID: String) -> String {
        let trimmed = rawBookID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separatorRange = trimmed.range(of: "::") else {
            return sanitizedLegacyMultilineURL(trimmed) ?? trimmed
        }
        let sourceID = String(trimmed[..<separatorRange.lowerBound])
        let rawDetailURL = String(trimmed[separatorRange.upperBound...])
        let detailURL = sanitizedLegacyMultilineURL(rawDetailURL) ?? rawDetailURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sourceID.isEmpty, !detailURL.isEmpty else {
            return trimmed
        }
        return "\(sourceID)::\(detailURL)"
    }

    static func sanitizedLegacyMultilineURL(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return URLNormalizer().canonicalURLCandidate(trimmed) ?? trimmed
    }

    private static func sanitizedLocator(_ locator: ReaderLocator, fallbackBookID: String) -> ReaderLocator {
        let sanitizedChapterURL = sanitizedLegacyMultilineURL(locator.chapterURL) ?? locator.chapterURL
        let sanitizedLocatorBookID = sanitizedBookID(locator.bookID)
        let resolvedBookID = sanitizedLocatorBookID.isEmpty ? fallbackBookID : sanitizedLocatorBookID
        let resolvedSourceID = locator.sourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? sourceID(from: resolvedBookID)
            : locator.sourceID
        let sanitizedChapterID = sanitizedChapterID(locator.chapterID, fallbackSourceID: resolvedSourceID)
        return ReaderLocator(
            bookID: resolvedBookID,
            sourceID: resolvedSourceID,
            chapterID: sanitizedChapterID,
            chapterURL: sanitizedChapterURL,
            chapterTitle: locator.chapterTitle,
            chapterIndex: locator.chapterIndex,
            paragraphIndex: locator.paragraphIndex,
            textOffset: locator.textOffset,
            scrollOffset: locator.scrollOffset,
            pageIndex: locator.pageIndex,
            totalPages: locator.totalPages,
            progressPercent: locator.progressPercent,
            fontSize: locator.fontSize,
            lineHeight: locator.lineHeight,
            screenSize: locator.screenSize,
            readingMode: locator.readingMode,
            updatedAt: locator.updatedAt
        )
    }

    private static func sanitizedChapterID(_ raw: String, fallbackSourceID: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separatorRange = trimmed.range(of: "::") else {
            return sanitizedLegacyMultilineURL(trimmed) ?? trimmed
        }
        let sourceID = String(trimmed[..<separatorRange.lowerBound])
        let rawURL = String(trimmed[separatorRange.upperBound...])
        let url = sanitizedLegacyMultilineURL(rawURL) ?? rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSourceID = sourceID.isEmpty ? fallbackSourceID : sourceID
        guard !resolvedSourceID.isEmpty, !url.isEmpty else {
            return trimmed
        }
        return "\(resolvedSourceID)::\(url)"
    }

    static func isReadableChapterContent(_ content: ChapterContentModel, requestedURL: String) -> Bool {
        isReadableChapterContent(cleanContent: content.cleanContent, requestedURL: requestedURL)
    }

    /// Diagnostic companion — returns `nil` when content passes, or a human-readable
    /// explanation of **why** it was rejected.  Callers should log the string so
    /// future source debugging does not require guesswork.
    static func chapterContentRejectionReason(
        cleanContent: String,
        requestedURL: String
    ) -> String? {
        let trimmedContent = cleanContent.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedContent.isEmpty { return "cleanContent 为空" }

        let compactContent = trimmedContent.replacingOccurrences(
            of: "\\s+",
            with: "",
            options: .regularExpression
        )
        let isAPIContentEndpoint = looksLikeAPIContentEndpoint(requestedURL)
        let effectiveMinimum = isAPIContentEndpoint
            ? minimumAPIChapterCharacterCount
            : minimumReadableChapterCharacterCount
        if compactContent.count < effectiveMinimum {
            // 很短的返回往往就是书源给的原因（如「请先登录」「VIP 章节」），原样带出来给用户看。
            let excerpt = String(trimmedContent.prefix(60))
                .replacingOccurrences(of: #"(?i)(token|key|cookie|password)\s*[:=]\s*[^\s,;]+"#,
                                      with: "$1=[已隐藏]", options: .regularExpression)
                .components(separatedBy: .newlines).joined(separator: " ")
            return "紧凑内容长度 \(compactContent.count) < 阈值 \(effectiveMinimum)，书源返回：「\(excerpt)」"
        }
        if isAPIContentEndpoint {
            return nil
        }
        let isLongForm = compactContent.count >= longFormChapterThreshold
        if !isLongForm, looksLikeIncompleteChapterContent(trimmedContent) {
            return "命中未完标记（本章未完/下一页继续等）"
        }

        let sample = trimmedContent
            .components(separatedBy: .newlines)
            .prefix(18)
            .joined(separator: "\n")

        if compactContent.count < minimumReadablePlainChapterCharacterCount,
           let hit = shortChapterFailureKeywords.first(where: { sample.contains($0) || compactContent.contains($0) }) {
            return "短内容命中失败关键词「\(hit)」"
        }

        let navigationHits = chapterChromeKeywords.reduce(into: 0) { partial, keyword in
            if sample.contains(keyword) { partial += 1 }
        }
        let matchedNavKeywords = chapterChromeKeywords.filter { sample.contains($0) }

        let looksLikeBookMeta = sample.contains("开始阅读")
            || sample.contains("人收藏")
            || sample.contains("次推荐")
            || sample.contains("万字")
            || sample.contains("已完结")
            || sample.contains("已动画化")

        let navThreshold = isLongForm ? 9 : 7

        if navigationHits >= navThreshold {
            return "导航关键词命中 \(navigationHits)/\(chapterChromeKeywords.count) (阈值\(navThreshold)，长文=\(isLongForm))，匹配：\(matchedNavKeywords)"
        }

        if looksLikeBookRootURL(requestedURL) && (navigationHits >= 2 || looksLikeBookMeta) {
            return "URL 匹配书籍根路径 + 导航命中\(navigationHits)/元数据=\(looksLikeBookMeta)"
        }

        return nil
    }

    static func isReadableChapterContent(cleanContent: String, requestedURL: String) -> Bool {
        chapterContentRejectionReason(cleanContent: cleanContent, requestedURL: requestedURL) == nil
    }

    private static func looksLikeIncompleteChapterContent(_ content: String) -> Bool {
        let sample = content
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(1600)
        let markers = [
            "本章未完",
            "下一页继续阅读",
            "点击下一页继续阅读",
            "请点击下一页",
            "未完待续"
        ]
        return markers.contains { sample.contains($0) }
    }

    static func looksLikeBookRootURL(_ url: String) -> Bool {
        looksLikeBookRootURL(matchText: normalizedURLMatchText(url))
    }

    private static let explicitBookRootURLPattern = try! NSRegularExpression(pattern: [
        #"/novel/\d+(\.html)?$"#,
        #"(^|/)(book|novel)/\d+(\.html)?$"#,
        #"(^|/)(api/)?(book|novel|comic|manga)/detail/\d+(\.html?)?$"#,
        #"(^|/)detail/\d+(\.html?)?$"#,
        #"(^|/)\d+/index([_-]\d+)?\.html$"#,
        #"(^|/)\d+_\d+/index([_-]\d+)?\.html$"#
    ].map { "(?:\($0))" }.joined(separator: "|"))

    private static let chapterPathURLPattern = try! NSRegularExpression(pattern: [
        #"(^|/)(chapter|chap|read|section)(/|$)"#,
        #"/\d+/\d+(\.html?)?$"#
    ].map { "(?:\($0))" }.joined(separator: "|"))

    private static let genericNumericBookRootURLPattern = try! NSRegularExpression(pattern: [
        #"^(?:[^/]+/)?\d+$"#,
        #"(^|/)\d+_\d+$"#
    ].map { "(?:\($0))" }.joined(separator: "|"))

    static func looksLikeBookRootURL(matchText: String) -> Bool {
        let range = NSRange(matchText.startIndex..., in: matchText)
        if matchText.hasSuffix("/catalog")
            || explicitBookRootURLPattern.firstMatch(in: matchText, range: range) != nil {
            return true
        }
        if chapterPathURLPattern.firstMatch(in: matchText, range: range) != nil {
            return false
        }
        return genericNumericBookRootURLPattern.firstMatch(in: matchText, range: range) != nil
    }

    static func urlsMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs = lhs?.trimmingCharacters(in: .whitespacesAndNewlines),
              let rhs = rhs?.trimmingCharacters(in: .whitespacesAndNewlines),
              !lhs.isEmpty,
              !rhs.isEmpty else {
            return false
        }
        return normalizedURLMatchText(lhs) == normalizedURLMatchText(rhs)
    }

    static func normalizedURLMatchText(_ url: String) -> String {
        guard var components = URLComponents(string: url.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return url
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }

        components.scheme = nil
        components.fragment = nil
        let host = (components.host ?? "")
            .lowercased()
            .replacingOccurrences(of: #"^www\."#, with: "", options: .regularExpression)
        let path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let query = components.percentEncodedQuery.map { "?\($0)" } ?? ""
        return "\(host)/\(path)\(query)"
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

struct SanitizeReadingDataUseCase {
    private let cacheRepository: CacheMaintenanceRepositoryProtocol
    private let progressRepository: ProgressRepositoryProtocol
    private let logger: AppLogger

    init(
        cacheRepository: CacheMaintenanceRepositoryProtocol,
        progressRepository: ProgressRepositoryProtocol,
        logger: AppLogger
    ) {
        self.cacheRepository = cacheRepository
        self.progressRepository = progressRepository
        self.logger = logger
    }

    /// Repairs identity fields that the bookshelf and reader consume during
    /// bootstrap. This intentionally avoids scanning chapter cache content so
    /// startup is not blocked by a potentially large cache cleanup.
    func executeCriticalProgressRepairs() async -> Int {
        do {
            let progressLimit = max(try await progressRepository.count(), 1)
            let progressEntries = try await progressRepository.fetchAll(limit: progressLimit)
            var repairedCount = 0

            for entry in progressEntries {
                guard let repairedEntry = ReadingDataHealth.sanitizedProgressEntry(for: entry),
                      repairedEntry != entry else {
                    continue
                }
                try await progressRepository.save(repairedEntry)
                if repairedEntry.bookID != entry.bookID {
                    try await progressRepository.remove(bookID: entry.bookID)
                }
                repairedCount += 1
            }
            return repairedCount
        } catch {
            await MainActor.run {
                logger.log(
                    "critical reading progress repair failed: \(error.localizedDescription)",
                    category: "storage"
                )
            }
            return 0
        }
    }

    func execute() async -> ReadingDataCleanupReport {
        do {
            let progressLimit = max(try await progressRepository.count(), 1)
            let cacheLimit = max(try await cacheRepository.count(), 1)
            let progressEntries = try await progressRepository.fetchAll(limit: progressLimit)
            let cacheEntries = try await cacheRepository.fetchAll(limit: cacheLimit)

            var removedCacheIDs: Set<String> = []
            var repairedCacheCount = 0
            var removedDirtyCacheCount = 0
            for entry in cacheEntries {
                guard ReadingDataHealth.isReadableChapterContent(
                    cleanContent: entry.cleanContent,
                    requestedURL: entry.chapterURL
                ) else {
                    removedCacheIDs.formUnion(cacheIDs(for: entry))
                    removedDirtyCacheCount += 1
                    continue
                }

                let sanitizedChapterURL = ReadingDataHealth.sanitizedLegacyMultilineURL(entry.chapterURL) ?? entry.chapterURL
                guard sanitizedChapterURL != entry.chapterURL else { continue }

                let repairedEntry = ChapterCacheEntry(
                    sourceID: entry.sourceID,
                    chapterURL: sanitizedChapterURL,
                    bookURL: entry.bookURL,
                    title: entry.title,
                    rawContent: entry.rawContent,
                    cleanContent: entry.cleanContent,
                    fetchedAt: entry.fetchedAt
                )
                try await cacheRepository.save(repairedEntry)
                // Normalization may retain the same key. Do not delete the row just saved.
                removedCacheIDs.formUnion(cacheIDs(for: entry).subtracting([repairedEntry.id]))
                repairedCacheCount += 1
            }
            if !removedCacheIDs.isEmpty {
                try await cacheRepository.remove(ids: Array(removedCacheIDs))
            }

            // 修复阶段可能让多条缓存落到同一 id（URL 规整后撞键）；uniqueKeysWithValues 遇重复会直接崩溃，保留最新一条。
            let cacheByID = Dictionary(cacheEntries.map {
                (ChapterCacheEntry.id(sourceID: $0.sourceID, chapterURL: $0.chapterURL, bookURL: $0.bookURL), $0)
            }, uniquingKeysWith: { first, next in first.fetchedAt >= next.fetchedAt ? first : next })
            var repairedProgressCount = 0

            for entry in progressEntries {
                let cacheID = ChapterCacheEntry.id(sourceID: ReadingDataHealth.sourceID(from: entry.bookID),
                    chapterURL: entry.chapterURL, bookURL: ReadingDataHealth.detailURL(from: entry.bookID))
                let cachedEntry = cacheByID[cacheID]
                guard ReadingDataHealth.needsProgressRepair(entry, cachedEntry: cachedEntry),
                      let repairedEntry = ReadingDataHealth.repairedProgressEntry(for: entry) else {
                    continue
                }

                try await progressRepository.save(repairedEntry)
                if repairedEntry.bookID != entry.bookID {
                    try await progressRepository.remove(bookID: entry.bookID)
                }
                repairedProgressCount += 1
            }

            let report = ReadingDataCleanupReport(
                repairedProgressCount: repairedProgressCount,
                repairedCacheCount: repairedCacheCount,
                removedCacheCount: removedDirtyCacheCount
            )

            if report.hasChanges {
                let sanitizedProgressCount = repairedProgressCount
                let sanitizedCacheCount = removedCacheIDs.count
                await MainActor.run {
                    logger.log(
                        "reading data sanitized: progress=\(sanitizedProgressCount), cache=\(sanitizedCacheCount)",
                        category: "storage"
                    )
                }
            }

            return report
        } catch {
            await MainActor.run {
                logger.log("reading data sanitize failed: \(error.localizedDescription)", category: "storage")
            }
            return ReadingDataCleanupReport(repairedProgressCount: 0, repairedCacheCount: 0, removedCacheCount: 0)
        }
    }

    private func cacheIDs(for entry: ChapterCacheEntry) -> Set<String> {
        // SQLite restores the actual persisted key, including legacy spelling.
        // An unscoped alias may belong to another record and must not be guessed here.
        [entry.id]
    }
}
