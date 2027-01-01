//
//  FetchChapterContentUseCase.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation

/// Internal (not private) so tests can wait on `subscriberCount(for:)` instead of sleeping.
enum ChapterContentInFlightStore {
    static let shared = SharedAsyncRequestStore<(ChapterContentModel, SourceRunReport)>(failureTTL: 0)
    static let richText = SharedAsyncRequestStore<ReaderAttributedText>(failureTTL: 0)

    // 共享任务同时执行正文校验和落盘，只有策略相同的调用才能复用。
    static func key(sourceID: String, bookURL: String?, chapterURL: String,
                    generation: UInt64, policy: ChapterContentCachePolicy) -> String {
        let bookScope = bookURL.map { "\(normalizedChapterURLMatchText($0))::" } ?? ""
        return "\(sourceID)::\(bookScope)\(normalizedChapterURLMatchText(chapterURL))::gen=\(generation)::policy=\(policy.rawValue)"
    }
}

/// 章节正文持久化缓存策略：统一写入、读取与离线迁移三方的口径，避免媒体流与漫画缓存被误判。
enum ChapterContentCachePolicy: String, Sendable {
    case text
    case comic
    case ephemeralMedia

    var normalizesTextPresentation: Bool { self == .text }
    var persistsToDisk: Bool { self != .ephemeralMedia }

    func accepts(cleanContent: String, rawContent: String, chapterURL: String) -> Bool {
        switch self {
        case .text:
            return ReadingDataHealth.isReadableChapterContent(cleanContent: cleanContent, requestedURL: chapterURL)
        case .comic:
            return ReadingDataHealth.isValidComicCacheContent(cleanContent: cleanContent, rawContent: rawContent, chapterURL: chapterURL)
        case .ephemeralMedia:
            return false
        }
    }
}

struct FetchChapterContentUseCase {
    private let workflow: SourceReadingWorkflow
    private let sourceRepository: SourceRepositoryProtocol
    private let cacheRepository: CacheRepositoryProtocol
    private let contentCleaner: ContentCleaner
    private let logger: AppLogger?
    private let confirmedContentKindStore: ConfirmedBookContentKindStore?
    private let pathMonitor: NetworkPathGenerationMonitor
    private let inFlightStore: SharedAsyncRequestStore<(ChapterContentModel, SourceRunReport)>

    init(
        environment: AppEnvironment,
        sourceRepository: SourceRepositoryProtocol,
        cacheRepository: CacheRepositoryProtocol,
        runner: SourceActionRunning,
        contentCleaner: ContentCleaner,
        logger: AppLogger? = nil,
        confirmedContentKindStore: ConfirmedBookContentKindStore? = nil,
        pathMonitor: NetworkPathGenerationMonitor = .shared,
        inFlightStore: SharedAsyncRequestStore<(ChapterContentModel, SourceRunReport)> = ChapterContentInFlightStore.shared
    ) {
        self.workflow = SourceReadingWorkflow(runner: runner, environment: environment,
                                              cacheRepository: cacheRepository, contentCleaner: contentCleaner)
        self.sourceRepository = sourceRepository
        self.cacheRepository = cacheRepository
        self.contentCleaner = contentCleaner
        self.logger = logger
        self.confirmedContentKindStore = confirmedContentKindStore
        self.pathMonitor = pathMonitor
        self.inFlightStore = inFlightStore
    }

    func markExistingOfflineChapters(for requests: [ReaderChapterCacheRequest]) async -> Set<String> {
        struct Scope: Hashable {
            let sourceID: String
            let bookURL: String?
        }
        let groups = Dictionary(grouping: requests) {
            Scope(sourceID: $0.chapter.sourceID, bookURL: $0.bookContext["bookUrl"])
        }
        var cached: Set<String> = []
        for (scope, requests) in groups where !Task.isCancelled {
            let ids = try? await cacheRepository.markChaptersDownloaded(
                sourceID: scope.sourceID, chapters: requests.map(\.chapter), fallbackBookURL: scope.bookURL
            )
            if let ids { cached.formUnion(ids) }
        }
        return cached
    }

    /// Returns true for a disk hit. Network results reach this point after a complete save.
    func cacheForOfflineReading(_ request: ReaderChapterCacheRequest) async throws -> Bool {
        let (chapter, report) = try await execute(
            sourceID: request.chapter.sourceID, chapterURL: request.chapter.url,
            nextChapterURL: request.nextChapterURL, chapterTitle: request.chapter.title,
            bookContext: request.bookContext, chapterVariables: request.chapter.ruleVariables,
            prepareDisplayRichText: false
        )
        guard chapter.nextPageUrl == nil else { throw ReaderError.storageFailure("章节正文尚未取完整。") }
        let marked = try await cacheRepository.markChaptersDownloaded(
            sourceID: request.chapter.sourceID, chapters: [request.chapter], fallbackBookURL: request.bookContext["bookUrl"]
        )
        guard marked.contains(request.chapter.id) else {
            throw ReaderError.storageFailure("章节正文未能保存到磁盘。")
        }
        return report.runtimeEngine == "cache"
    }

    func executeReviews(
        sourceID: String,
        chapterURL: String,
        title: String? = nil,
        nextChapterURL: String? = nil,
        book: [String: String] = [:], chapterVariables: [String: String] = [:], chapterIndex: Int = 0
    ) async throws -> ([LegadoChapterReviewItem], SourceRunReport) {
        guard let source = try await sourceRepository.resolveBookSource(alias: sourceID) else {
            throw ReaderError.sourceNotFound(sourceID)
        }
        let request = SourceChapterRequest(url: chapterURL, next: nextChapterURL, title: title, book: book, variables: chapterVariables)
        return try await workflow.reviews(source: source, request: request, chapterIndex: chapterIndex)
    }

    func execute(
        sourceID: String,
        chapterURL: String,
        nextChapterURL: String? = nil,
        forceRefresh: Bool = false,
        chapterTitle: String? = nil,
        bookContext: [String: String] = [:],
        chapterVariables: [String: String] = [:],
        cachePolicy: ChapterContentCachePolicy = .text,
        prepareDisplayRichText: Bool = ReaderRichTextPolicy.preparesDisplayAttributes
    ) async throws -> (ChapterContentModel, SourceRunReport) {
        try Task.checkCancellation()
        let trace = logger.map { ReaderOpeningTrace(logger: $0) }
        trace?.mark("contentCacheLookupStart")
        let request = SourceChapterRequest(url: chapterURL, next: nextChapterURL, title: chapterTitle,
                                           book: bookContext, variables: chapterVariables)
        let requestChapterURL = request.url
        let effectiveBookURL = request.bookURL
        let bookScope = ReaderFilterBookScope(sourceID: sourceID, context: bookContext)
        let cacheLookupURLs = Array(Set([chapterURL, requestChapterURL]))

        for cacheLookupURL in cacheLookupURLs where cachePolicy.persistsToDisk && !forceRefresh {
            guard let cached = try await cacheRepository.fetch(
                sourceID: sourceID,
                chapterURL: cacheLookupURL,
                bookURL: effectiveBookURL
            ) else {
                continue
            }
            let cachedContent = await displayContent(from: cached, chapterURL: cacheLookupURL, restoreParagraphs: cachePolicy.normalizesTextPresentation)
            if cachePolicy.accepts(cleanContent: cachedContent.cleanContent, rawContent: cachedContent.rawContent, chapterURL: cacheLookupURL) {
                trace?.mark("contentCacheLookupFinished", count: 1)
                await confirmDetectedContentKindIfNeeded(
                    content: cachedContent,
                    chapterURL: cacheLookupURL,
                    report: nil,
                    sourceID: sourceID,
                    bookContext: bookContext,
                    effectiveBookURL: effectiveBookURL,
                    forceDetect: false
                )
                let filteredCached = try await cacheRichTextApplyingFilter(
                    for: cachedContent, chapterURL: cacheLookupURL, trace: trace, bookScope: bookScope,
                    prepareRichText: prepareDisplayRichText, normalizeTextPresentation: cachePolicy.normalizesTextPresentation
                )
                return (
                    filteredCached,
                    SourceRunReport(
                        sourceID: sourceID,
                        sourceName: sourceID,
                        actionID: "chapterContent",
                        success: true,
                        runtimeEngine: "cache",
                        requestURL: cacheLookupURL,
                        executedRequestURL: cacheLookupURL,
                        finalResponseURL: cacheLookupURL,
                        resolvedSourceAlias: sourceID,
                        message: "cache-hit",
                        elapsedMs: 0
                    )
                )
            }
            if let effectiveBookURL {
                try? await cacheRepository.remove(sourceID: sourceID, chapterURL: cacheLookupURL, bookURL: effectiveBookURL)
            } else {
                try? await cacheRepository.remove(sourceID: sourceID, chapterURL: cacheLookupURL)
            }
        }

        trace?.mark("contentCacheLookupFinished", count: 0)
        try Task.checkCancellation()

        guard let source = try await sourceRepository.resolveBookSource(alias: sourceID) else {
            throw ReaderError.sourceNotFound(sourceID)
        }
        trace?.mark("contentSourceResolved")

        let operation: () async throws -> (ChapterContentModel, SourceRunReport) = {
            do {
                let response = try await workflow.chapter(source: source, request: request, sourceID: sourceID, trace: trace)
                let processedContent = response.content
                // 复用本次已获取的正文响应识别实际内容类型（零额外网络请求）；
                // 必须在文本可读性拒绝之前执行，以便误标为文本源的漫画/视频/音频书也能被及时识别。
                await confirmDetectedContentKindIfNeeded(
                    content: processedContent,
                    chapterURL: requestChapterURL,
                    report: response.report,
                    sourceID: sourceID,
                    bookContext: response.book,
                    effectiveBookURL: effectiveBookURL,
                    forceDetect: forceRefresh
                )
                if cachePolicy == .text, response.report.responseStatusCode != 401,
                   let rejection = response.textRejection {
                    throw ReaderError.parserFailure(
                        "返回内容更像站点导航或书籍详情页，未识别为可读正文"
                        + " [诊断: \(rejection)]"
                    )
                }
                if response.report.responseStatusCode != 401 {
                    SourceExecutionSignalsStore.shared.recordStageOutcome(
                        alias: sourceID,
                        stage: .content,
                        succeeded: response.report.success,
                        message: response.report.message
                    )
                }
                return (processedContent, response.report)
            } catch {
                if !(error is CancellationError), !Task.isCancelled {
                    SourceExecutionSignalsStore.shared.recordStageOutcome(
                        alias: sourceID,
                        stage: .content,
                        succeeded: false,
                        message: error.localizedDescription
                    )
                }
                throw error
            }
        }
        let result: (ChapterContentModel, SourceRunReport)
        let requestGeneration = pathMonitor.currentGeneration
        let inFlightKey = ChapterContentInFlightStore.key(
            sourceID: sourceID, bookURL: effectiveBookURL, chapterURL: requestChapterURL,
            generation: requestGeneration, policy: cachePolicy
        )
        // Only persist completed, policy-eligible content. Partial pages, ephemeral media streams,
        // and invalid payloads must not poison future disk cache hits.
        let persist: (ChapterContentModel) async throws -> Void = { content in
            guard cachePolicy.persistsToDisk,
                  content.nextPageUrl == nil,
                  cachePolicy.accepts(cleanContent: content.cleanContent, rawContent: content.rawContent, chapterURL: requestChapterURL) else {
                return
            }
            try Task.checkCancellation()
            guard requestGeneration == pathMonitor.currentGeneration else { return }
            trace?.mark("contentCacheSaveStart")
            try await cacheRepository.save(
                ChapterCacheEntry(
                    sourceID: sourceID,
                    chapterURL: requestChapterURL,
                    bookURL: effectiveBookURL,
                    title: content.title,
                    rawContent: content.rawContent,
                    cleanContent: content.cleanContent,
                    fetchedAt: Date(),
                    preservesSourceParagraphs: true
                )
            )
            trace?.mark("contentCacheSaveFinished")
        }
        if forceRefresh {
            result = try await ResponseLoadContext.withForceRefreshBypass(
                sourceID: sourceID,
                url: requestChapterURL
            ) {
                try await XBSRequestCacheContext.withBypassRead {
                    try await operation()
                }
            }
        } else {
            // The shared task persists once for all of its subscribers. Same key means
            // the same cache row id, so saving per subscriber only repeated the
            // encode, file write and SQLite upsert. Callers still receive the content
            // only after it has been persisted, and a failed save reaches every one of them.
            result = try await inFlightStore.value(
                for: inFlightKey,
                operation: {
                    let loaded = try await operation()
                    if loaded.1.responseStatusCode != 401 { try await persist(loaded.0) }
                    return loaded
                }
            )
        }
        try Task.checkCancellation()
        trace?.mark("sourceContentReady")
        // A source may present a public HTTP refusal as terminal text. On the next open
        // the server must be asked again, including after the reader signs in.
        if result.1.responseStatusCode == 401 {
            trace?.mark("contentDelivered")
            return result
        }
        let displayContent = try await cacheRichTextApplyingFilter(
            for: result.0, chapterURL: requestChapterURL, trace: trace, bookScope: bookScope,
            prepareRichText: prepareDisplayRichText, normalizeTextPresentation: cachePolicy.normalizesTextPresentation
        )

        if forceRefresh {
            // Not shared, so this call is the only one that can save it.
            try await persist(result.0)
        }
        try Task.checkCancellation()
        trace?.mark("contentDelivered")
        return (displayContent, result.1)
    }

    /// A disk-only prefetch can be promoted without another network request.
    /// Build attributes only when that chapter is about to be displayed.
    func prepareForDisplay(_ content: ChapterContentModel, chapterURL: String, bookURL: String? = nil, bookScope: ReaderFilterBookScope? = nil) async throws -> ChapterContentModel {
        try Task.checkCancellation()
        // Page slots keep only clean text. Recover markup from the book-scoped
        // disk row when promoting a distant chapter; no network request needed.
        if content.rawContent.isEmpty,
           let cached = try await cacheRepository.fetch(sourceID: content.sourceID, chapterURL: chapterURL, bookURL: bookURL) {
            let original = await displayContent(from: cached, chapterURL: content.finalURL ?? chapterURL, nextPageURL: content.nextPageUrl, restoreParagraphs: true)
            return try await cacheRichTextApplyingFilter(for: original, chapterURL: chapterURL, trace: nil, bookScope: bookScope)
        }
        // Coordinator content is already filtered. Do not apply text replacement
        // rules twice when a prefetch is promoted to the visible window.
        guard ChapterContentManifestOptions.decodeInlineImages,
              ContentCleaner.containsHTMLMarkup(content.rawContent) else { return content }
        let snapshot = ReaderContentFilterSnapshot.shared.snapshot
        let key = ReaderRichTextKey.make(sourceID: content.sourceID,
            chapterURL: content.finalURL ?? chapterURL, cleanContent: content.cleanContent)
        let preparationKey = ReaderContentFingerprint.make(for: content.rawContent) + "|filter=\(snapshot.revision)|\(bookScope?.key ?? "")"
        if await RichTextCache.shared.get(key, preparationKey: preparationKey) != nil { return content }
        do {
            let prepared = try await ChapterContentInFlightStore.richText.value(for: key + "|" + preparationKey) {
                let parsed = try await contentCleaner.cleanToAttributedStringAsync(html: content.rawContent)
                let filtered = snapshot.filter.isActive ? snapshot.filter.forBook(bookScope).apply(to: parsed) : parsed
                return ReaderAttributedText(alignedRichText(filtered, cleanContent: content.cleanContent))
            }
            try Task.checkCancellation()
            await RichTextCache.shared.set(key, prepared, preparationKey: preparationKey)
        } catch is CancellationError { throw CancellationError() }
        catch { /* Optional style failure must not hide readable text. */ }
        return content
    }

    /// 用户过滤规则只作用于“出库”的内容：缓存和内存里的 in-flight 结果始终是原文，
    /// 改规则后重新读取即可生效。富文本（行内图片）按同样的编辑同步处理，
    /// 并以过滤后的正文为键写入缓存，阅读器据此取到对齐的富文本。
    private func cacheRichTextApplyingFilter(
        for content: ChapterContentModel,
        chapterURL: String,
        trace: ReaderOpeningTrace?,
        bookScope: ReaderFilterBookScope?,
        prepareRichText: Bool = true,
        normalizeTextPresentation: Bool = true
    ) async throws -> ChapterContentModel {
        try Task.checkCancellation()
        trace?.mark("contentFilterStart")
        let snapshot = ReaderContentFilterSnapshot.shared.snapshot
        let filter = snapshot.filter.forBook(bookScope)
        let displayText = normalizeTextPresentation
            ? ReaderInlineMedia.restoringParagraphBubbles(in: Self.prepareReadableText(content.cleanContent), from: content.rawContent)
            : content.cleanContent
        let filteredClean = filter.isActive ? filter.apply(to: displayText) : displayText
        let filtered = filteredClean == content.cleanContent ? content : ChapterContentModel(
            sourceID: content.sourceID,
            title: content.title,
            rawContent: content.rawContent,
            cleanContent: filteredClean,
            nextPageUrl: content.nextPageUrl,
            finalURL: content.finalURL
        )
        trace?.mark("contentFilterFinished")
        guard prepareRichText, ChapterContentManifestOptions.decodeInlineImages else { return filtered }
        let key = ReaderRichTextKey.make(
            sourceID: filtered.sourceID,
            chapterURL: filtered.finalURL ?? chapterURL,
            cleanContent: filtered.cleanContent
        )
        guard ContentCleaner.containsHTMLMarkup(content.rawContent) else {
            // The authoritative clean text is already ready for pagination. Do
            // not normalize it again or start WebKit just to create no attributes.
            await RichTextCache.shared.remove(key)
            trace?.mark("richTextPlainText")
            try Task.checkCancellation()
            return filtered
        }
        let preparationKey = ReaderContentFingerprint.make(for: content.rawContent) + "|filter=\(snapshot.revision)|\(bookScope?.key ?? "")"
        if await RichTextCache.shared.get(key, preparationKey: preparationKey) != nil {
            trace?.mark("richTextCacheHit")
            try Task.checkCancellation()
            return filtered
        }
        trace?.mark("richTextStart")
        do {
            let prepared = try await ChapterContentInFlightStore.richText.value(for: key + "|" + preparationKey) {
                let parsed = try await contentCleaner.cleanToAttributedStringAsync(html: content.rawContent)
                try Task.checkCancellation()
                let aligned = alignedRichText(parsed, cleanContent: displayText)
                return ReaderAttributedText(filter.isActive ? filter.apply(to: aligned) : aligned)
            }
            try Task.checkCancellation()
            await RichTextCache.shared.set(key, prepared, preparationKey: preparationKey)
            trace?.mark("richTextFinished")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A failed optional style import must not hide otherwise readable
            // chapter text. Raw markup is retained for media and a later retry.
            trace?.mark("richTextFallback")
            await RichTextCache.shared.remove(key)
        }
        try Task.checkCancellation()
        return filtered
    }

    private static let detachedFullStop = try! NSRegularExpression(
        pattern: #"([\p{L}\p{N}。！？])(?:[\t \u3000]*\R(?:[\t \u3000]*\R)*[\t \u3000]*。[\t \u3000]*(?=\R|$))+"#
    )

    /// Normalize display copies so older cached chapters and newly fetched text use
    /// the same paragraph rules and inline-media slots.
    static func prepareReadableText(_ cleanText: String) -> String {
        #if canImport(UIKit)
        let text = ReaderInlineMedia.preservingNativeComments(in: cleanText)
        #else
        let text = cleanText
        #endif
        guard text.contains("。"), text.rangeOfCharacter(from: .newlines) != nil else { return text }
        let source = text as NSString
        let matches = detachedFullStop.matches(in: text, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            let preceding = source.substring(with: match.range(at: 1))
            let suffix = "。！？".contains(preceding) ? "" : "。"
            result.replaceCharacters(in: match.range, with: preceding + suffix)
        }
        return result as String
    }

    private func confirmDetectedContentKindIfNeeded(
        content: ChapterContentModel,
        chapterURL: String,
        report: SourceRunReport?,
        sourceID: String,
        bookContext: [String: String],
        effectiveBookURL: String?,
        forceDetect: Bool
    ) async {
        let identifiers: [String?] = [
            bookContext["bookID"],
            bookContext["bookId"],
            effectiveBookURL,
            bookContext["chapterListUrl"],
            bookContext["tocUrl"]
        ]
        let hasIdentifier = identifiers.contains {
            guard let value = $0?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
            return !value.isEmpty
        }
        guard hasIdentifier else { return }

        let customStore = confirmedContentKindStore
        if !forceDetect {
            let alreadyConfirmed = await MainActor.run {
                let store = customStore ?? .shared
                return store.kind(sourceID: sourceID, urls: identifiers) != nil
            }
            if alreadyConfirmed { return }
        }

        guard let detected = BookContentModeDetector.detect(
            content: content,
            chapterURL: chapterURL,
            report: report
        ) else {
            return
        }

        await MainActor.run {
            let store = customStore ?? .shared
            store.recordIfConfirmed(detected, sourceID: sourceID, identifiers: identifiers)
        }
    }

    private func displayContent(from cached: ChapterCacheEntry, chapterURL: String, nextPageURL: String? = nil, restoreParagraphs: Bool) async -> ChapterContentModel {
        var clean = cached.cleanContent
        if restoreParagraphs, cached.preservesSourceParagraphs != true,
           let restored = workflow.contentProcessor.restoredSourceParagraphs(raw: cached.rawContent, cached: clean),
           let source = try? await sourceRepository.resolveBookSource(alias: cached.sourceID),
           source.normalized.legadoSource == nil, source.source.legadoSource == nil {
            clean = restored
        }
        return ChapterContentModel(sourceID: cached.sourceID, title: cached.title, rawContent: cached.rawContent,
                                   cleanContent: clean, nextPageUrl: nextPageURL, finalURL: chapterURL)
    }

    private func alignedRichText(
        _ parsed: NSAttributedString,
        cleanContent: String
    ) -> NSAttributedString {
        if parsed.string == cleanContent {
            return parsed
        }

        let parsedNSString = parsed.string as NSString
        let cleanNSString = cleanContent as NSString
        let exactRange = parsedNSString.range(of: cleanContent)
        if exactRange.location != NSNotFound {
            return parsed.attributedSubstring(from: exactRange)
        }

        if richTextComparisonKey(parsed.string) == richTextComparisonKey(cleanContent),
           parsedNSString.length == cleanNSString.length {
            return replacingTextPreservingAttributes(parsed, with: cleanContent)
        }

        return NSAttributedString(string: cleanContent)
    }

    private func replacingTextPreservingAttributes(
        _ attributed: NSAttributedString,
        with text: String
    ) -> NSAttributedString {
        let mutable = NSMutableAttributedString(attributedString: attributed)
        let source = attributed.string as NSString
        let target = text as NSString
        guard source.length == target.length else {
            return NSAttributedString(string: text)
        }
        guard source.length > 0 else {
            return NSAttributedString(string: text)
        }
        for index in stride(from: source.length - 1, through: 0, by: -1) {
            guard source.character(at: index) != target.character(at: index) else { continue }
            mutable.replaceCharacters(
                in: NSRange(location: index, length: 1),
                with: target.substring(with: NSRange(location: index, length: 1))
            )
        }
        return mutable.copy() as? NSAttributedString ?? NSAttributedString(attributedString: mutable)
    }

    private func richTextComparisonKey(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{3000}", with: " ")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
    }
}
