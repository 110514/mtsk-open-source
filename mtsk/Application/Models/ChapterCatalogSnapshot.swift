import Foundation

/// One immutable projection per catalog replacement. Identity deliberately uses
/// ChapterItem.id verbatim: source/book scope, URL options and volume rows survive.
struct ChapterCatalogSnapshot: Sendable {
    struct Row: Sendable {
        let offset: Int
        let id: String
        let displayTitle: String
    }

    private(set) var generation: UUID
    let chapters: [ChapterItem]
    private(set) var rows: [Row]
    private(set) var hasFilteredTitles = false
    let firstOffsetByID: [String: Int]
    let chapterIDsBySource: [String: [String]]
    private let firstOffsetByURL: [String: Int]
    /// Legacy progress fallback: offset by options-stripped URL, only when
    /// exactly one chapter maps to that key (see firstProgressMatch).
    private let unambiguousLegacyOffsetByStrippedURL: [String: Int]
    private let firstOffsetByTitle: [String: Int]
    private let canonicalPromotion: String?
    let forwardOffsets: [Int]
    let reverseOffsets: [Int]

    init(chapters: [ChapterItem]) {
        let start = ProcessInfo.processInfo.systemUptime
        self = try! Self(chapters: chapters, checkCancellation: {})
        // 同步版会在调用方线程上建（打开阅读器时是主线程）：长目录记一笔，真机上看它占了多久。
        if chapters.count >= 500 {
            PerfTrace.mark("catalog.snapshotSync", "ms=\(PerfTrace.elapsedMs(since: start)) chapters=\(chapters.count) main=\(Thread.isMainThread)")
        }
    }

    private init(chapters: [ChapterItem], checkCancellation: () throws -> Void) throws {
        generation = UUID()
        self.chapters = chapters
        var rows: [Row] = []
        var ids: [String: Int] = [:]
        var urls: [String: Int] = [:]
        var legacyURLs: [String: Int] = [:]
        var ambiguousLegacyURLs: Set<String> = []
        var titles: [String: Int] = [:]
        var idsBySource: [String: [String]] = [:]
        rows.reserveCapacity(chapters.count)
        ids.reserveCapacity(chapters.count)
        urls.reserveCapacity(chapters.count)
        titles.reserveCapacity(chapters.count)
        for (offset, chapter) in chapters.enumerated() {
            if offset.isMultiple(of: 128) { try checkCancellation() }
            let id = chapter.id
            let url = normalizedChapterURLMatchText(chapter.url)
            if ids[id] == nil { ids[id] = offset }
            if urls[url] == nil { urls[url] = offset }
            let legacyURL = legacyStrippedChapterURLMatchText(chapter.url)
            if !legacyURL.isEmpty {
                if legacyURLs[legacyURL] == nil {
                    legacyURLs[legacyURL] = offset
                } else {
                    ambiguousLegacyURLs.insert(legacyURL)
                }
            }
            if titles[chapter.title] == nil { titles[chapter.title] = offset }
            idsBySource[chapter.sourceID, default: []].append(id)
            rows.append(Row(offset: offset, id: id, displayTitle: Self.displayTitle(chapter.title)))
        }
        self.rows = rows
        firstOffsetByID = ids
        firstOffsetByURL = urls
        unambiguousLegacyOffsetByStrippedURL = legacyURLs.filter { !ambiguousLegacyURLs.contains($0.key) }
        firstOffsetByTitle = titles
        chapterIDsBySource = idsBySource
        canonicalPromotion = try ChapterListURLResolver.promotedURL(chapters: chapters, contentURLKeys: Set(urls.keys.filter { !$0.isEmpty }), checkCancellation: checkCancellation)
        forwardOffsets = Array(chapters.indices)
        reverseOffsets = Array(chapters.indices.reversed())
    }

    static func prepare(chapters: [ChapterItem]) async throws -> Self {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let snapshot = try Self(chapters: chapters, checkCancellation: { try Task.checkCancellation() })
            try Task.checkCancellation()
            return snapshot
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func applyingTitleFilter(_ filter: ReaderContentFilter) async throws -> Self {
        guard filter.hasTitleRules else { return self }
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) {
            var timedOut: Set<UUID> = []
            let projectedRows = try rows.map { row in
                try Task.checkCancellation()
                let filtered = filter.applyToTitle(chapters[row.offset].title, skippingTimedOut: &timedOut)
                return Row(offset: row.offset, id: row.id, displayTitle: Self.displayTitle(filtered))
            }
            // Only the display projection changes. URLs, offsets and progress
            // matching still address the canonical chapter records.
            var result = self
            result.generation = UUID()
            result.rows = projectedRows
            result.hasFilteredTitles = true
            return result
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func resolvedChapterListURL(requestedURL: String) -> String {
        canonicalPromotion ?? requestedURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The immutable snapshot retains its Array storage. Comparing live buffers
    /// only within both scoped accesses is an O(1) reuse check; a different
    /// allocation simply rebuilds the projection, even if its values are equal.
    func sharesChapterStorage(with other: [ChapterItem]) -> Bool {
        guard chapters.count == other.count else { return false }
        return chapters.withUnsafeBufferPointer { stored in
            other.withUnsafeBufferPointer { supplied in stored.baseAddress == supplied.baseAddress }
        }
    }

    /// Preserve `chapters.first { normalizedURL == progressURL || title == progressTitle }`.
    /// A title match earlier in the array must win over a later URL match.
    /// Pass `includingEmptyURL: false` so volume headers or placeholders with `url == ""`
    /// never hijack title-based relocation.
    func firstProgressMatch(url: String?, title: String, includingEmptyURL: Bool = true) -> ChapterItem? {
        let urlKey = normalizedChapterURLMatchText(url)
        var urlOffset = (!includingEmptyURL && urlKey.isEmpty) ? nil : firstOffsetByURL[urlKey]
        if urlOffset == nil, !urlKey.isEmpty, !chapterURLHasURLOptions(url) {
            // Legacy progress may have lost the `,{"type":...}` options
            // suffix when persisted. Fall back to the stripped identity
            // only when the saved URL itself has no options left and the
            // stripped key names exactly one chapter. A saved URL that
            // retains complete options but fails strict matching is a
            // different request, not legacy progress: it must not match
            // a same-path chapter via the stripped key, so the caller's
            // keep-current-position protection still applies.
            urlOffset = unambiguousLegacyOffsetByStrippedURL[legacyStrippedChapterURLMatchText(url)]
        }
        let titleOffset = (!includingEmptyURL && title.isEmpty) ? nil : firstOffsetByTitle[title]
        let offset: Int?
        if let urlOffset, let titleOffset { offset = min(urlOffset, titleOffset) }
        else { offset = urlOffset ?? titleOffset }
        return offset.map { chapters[$0] }
    }

    /// Unambiguous legacy-progress URL match (options suffix stripped when
    /// persisted). Nil when strict identity already differs for multiple
    /// same-path chapters. Progress/restore entry points only.
    func legacyProgressURLMatch(_ url: String?) -> ChapterItem? {
        // Only progress that actually lost its options suffix may use
        // the stripped key; retained options mean strict identity only.
        guard !chapterURLHasURLOptions(url) else { return nil }
        let key = legacyStrippedChapterURLMatchText(url)
        guard !key.isEmpty, let offset = unambiguousLegacyOffsetByStrippedURL[key] else { return nil }
        return chapters[offset]
    }

    func firstURLMatch(_ url: String?, includingEmpty: Bool = false) -> ChapterItem? {
        let key = normalizedChapterURLMatchText(url)
        guard includingEmpty || !key.isEmpty, let offset = firstOffsetByURL[key] else { return nil }
        return chapters[offset]
    }

    /// Unified display filtering using continuous 1-based numbering over readable chapters.
    /// Keeps volume headers unnumbered and leaves `ChapterItem.index`, IDs, URLs, and persisted data untouched.
    func displayOffsets(
        keyword: String,
        reversed: Bool,
        numbering: CatalogContinuousNumbering
    ) -> [Int] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return reversed ? reverseOffsets : forwardOffsets }
        let offsets = forwardOffsets.filter { offset in
            if chapters[offset].title.localizedCaseInsensitiveContains(trimmed) {
                return true
            }
            if hasFilteredTitles && rows[offset].displayTitle.localizedCaseInsensitiveContains(trimmed) {
                return true
            }
            let numberText = numbering.numberSearchText(atOffset: offset)
            return !numberText.isEmpty && numberText.contains(trimmed)
        }
        return reversed ? Array(offsets.reversed()) : offsets
    }

    private static let leadingNumber = try! NSRegularExpression(pattern: #"^\d+\s*[\.\、,，]\s*"#)

    static func displayTitle(_ title: String) -> String {
        let original = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = leadingNumber.firstMatch(in: original, range: NSRange(original.startIndex..., in: original)),
           let range = Range(match.range, in: original) {
            let stripped = String(original[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty { return stripped }
        }
        return original
    }
}

enum ReaderCatalogOrder {
    static func normalize(_ chapters: [ChapterItem]) -> [ChapterItem] {
        let ordered = ChapterListOrderNormalizer.normalize(chapters)
        guard ordered.count >= 5,
              let introduction = ordered.last,
              hasChapterNumber(0, title: introduction.title),
              ordered.prefix(4).enumerated().allSatisfy({ hasChapterNumber($0.offset + 1, title: $0.element.title) }),
              !ordered.contains(where: \.isVolume),
              !ordered.dropLast().contains(where: { hasChapterNumber(0, title: $0.title) })
        else { return ordered }

        // An explicit chapter zero is the introduction to this numbered catalog.
        // Repair existing cached orders too, keeping URL identity and parsed rule data.
        return ChapterListOrderNormalizer.reindexed([introduction] + ordered.dropLast())
    }

    private static func hasChapterNumber(_ number: Int, title: String) -> Bool {
        let chapter = ChapterCatalogSnapshot.displayTitle(title).precomposedStringWithCompatibilityMapping
        let ordinal = number == 0 ? "[0零〇]" : "\(number)"
        return chapter.range(of: #"^第\s*"# + ordinal + #"\s*[章回话話节節]"#,
                             options: .regularExpression) != nil
    }
}

/// Continuous 1-based display numbering over clickable/readable (non-volume) chapters in original
/// unreversed, unfiltered catalog order. Built once per catalog generation without modifying
/// `ChapterItem.index`, IDs, URLs, or progress semantics.
struct CatalogContinuousNumbering: Equatable, Sendable {
    /// Parallel to the catalog's original `chapters` array by offset:
    /// `nil` for volume headers, `1...readableChapterCount` for readable chapters (including openable EPUB image pages).
    let numbersByOffset: [Int?]
    let readableChapterCount: Int

    init(chapters: [ChapterItem]) {
        var numbers: [Int?] = []
        numbers.reserveCapacity(chapters.count)
        var nextNumber = 0
        for chapter in chapters {
            if chapter.isVolume {
                numbers.append(nil)
            } else {
                nextNumber += 1
                numbers.append(nextNumber)
            }
        }
        self.numbersByOffset = numbers
        self.readableChapterCount = nextNumber
    }

    func displayNumber(atOffset offset: Int) -> Int? {
        guard numbersByOffset.indices.contains(offset) else { return nil }
        return numbersByOffset[offset]
    }

    func numberSearchText(atOffset offset: Int) -> String {
        guard let number = displayNumber(atOffset: offset) else { return "" }
        return "\(number)"
    }
}
