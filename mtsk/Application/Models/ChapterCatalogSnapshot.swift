import Foundation

/// One immutable projection per catalog replacement. Identity deliberately uses
/// ChapterItem.id verbatim: source/book scope, URL options and volume rows survive.
struct ChapterCatalogSnapshot: Sendable {
    struct Row: Equatable, Sendable {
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

    init(chapters: [ChapterItem], structure: CatalogVolumeStructure) {
        let readableOffsets = Set(structure.groups.flatMap { group in
            group.items.map(\.row.offset)
        })
        var numbers: [Int?] = []
        numbers.reserveCapacity(chapters.count)
        var nextNumber = 0
        for (offset, chapter) in chapters.enumerated() {
            if chapter.isVolume || !readableOffsets.contains(offset) {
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

/// One visual section in the catalog table.
/// - `header == nil`: ungrouped chapters (volume-less books or leading preface before volume 1), always expanded.
/// - `header != nil`: a collapsible volume section with sticky section header metadata.
struct CatalogDisplaySection: Equatable, Sendable {
    struct Header: Equatable, Sendable {
        let id: String
        let title: String
        let sourceOffset: Int?
        let totalChapterCount: Int
        /// Non-nil while search filtering is active.
        let matchedChapterCount: Int?
        let containsCurrentChapter: Bool
    }

    struct Item: Equatable, Sendable {
        let row: ChapterCatalogSnapshot.Row
        /// Cleaned chapter title when a redundant volume prefix (e.g. "第一卷 崛起 · ") is stripped inside its volume section.
        let strippedTitle: String?
    }

    let header: Header?
    let items: [Item]
    let isExpanded: Bool

    var visibleItemCount: Int {
        (header == nil || isExpanded) ? items.count : 0
    }
}

/// Immutable, per-catalog-generation volume hierarchy used to project collapsible sticky sections.
/// Supports three structure-first layers in priority order (aligned with Legado / Readest):
/// 1. Explicit `ChapterItem.isVolume == true` headers (online sources).
/// 2. Explicit `ChapterItem.volumeTitle` metadata (EPUB nested TOC / TXT imports).
/// 3. Deterministic structural fallback: non-readable placeholder volume dividers and legacy
///    local TXT `" · "` volume prefixes. Flat clickable online chapters are never heuristically split.
struct CatalogVolumeStructure: Sendable {
    struct Group: Equatable, Sendable {
        let header: CatalogDisplaySection.Header?
        let items: [CatalogDisplaySection.Item]
    }

    let groups: [Group]
    let hasCollapsibleVolumes: Bool
    let volumeIDs: [String]
    private let volumeIDByChapterID: [String: String]

    init(chapters: [ChapterItem], rows: [ChapterCatalogSnapshot.Row], usesSnapshotDisplayTitles: Bool = true) {
        let builtGroups: [Group]
        if chapters.contains(where: \.isVolume) {
            builtGroups = Self.buildFromExplicitVolumeRows(chapters: chapters, rows: rows, usesSnapshotDisplayTitles: usesSnapshotDisplayTitles)
        } else if chapters.contains(where: { !($0.volumeTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }) {
            builtGroups = Self.buildFromExplicitVolumeTitles(chapters: chapters, rows: rows, usesSnapshotDisplayTitles: usesSnapshotDisplayTitles)
        } else {
            builtGroups = Self.buildFromStructuralFallback(chapters: chapters, rows: rows, usesSnapshotDisplayTitles: usesSnapshotDisplayTitles)
        }

        self.groups = builtGroups
        var ids: [String] = []
        var chapterToVolume: [String: String] = [:]
        for group in builtGroups {
            if let header = group.header {
                ids.append(header.id)
                for item in group.items where chapterToVolume[item.row.id] == nil {
                    chapterToVolume[item.row.id] = header.id
                }
            }
        }
        self.volumeIDs = ids
        self.hasCollapsibleVolumes = !ids.isEmpty
        self.volumeIDByChapterID = chapterToVolume
    }

    func volumeID(containingChapterID chapterID: String?) -> String? {
        guard let chapterID else { return nil }
        return volumeIDByChapterID[chapterID]
    }

    /// Default expansion rule: expand only the volume containing the active reading chapter;
    /// when there is no progress (or progress is in ungrouped preface), expand the first volume.
    func defaultExpandedVolumeIDs(currentChapterID: String?) -> Set<String> {
        guard hasCollapsibleVolumes else { return [] }
        if let activeVolume = volumeID(containingChapterID: currentChapterID) {
            return [activeVolume]
        }
        if let first = volumeIDs.first {
            return [first]
        }
        return []
    }

    func sections(
        chapters: [ChapterItem],
        numbering: CatalogContinuousNumbering,
        keyword: String,
        reversed: Bool,
        conversionMode: Int,
        expandedVolumeIDs: Set<String>,
        currentChapterID: String?,
        hasFilteredTitles: Bool
    ) -> [CatalogDisplaySection] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeVolumeID = volumeID(containingChapterID: currentChapterID)
        let orderedGroups = reversed ? Array(groups.reversed()) : groups

        if trimmed.isEmpty {
            return orderedGroups.map { group in
                let orderedItems = reversed ? Array(group.items.reversed()) : group.items
                guard let baseHeader = group.header else {
                    return CatalogDisplaySection(header: nil, items: orderedItems, isExpanded: true)
                }
                let header = CatalogDisplaySection.Header(
                    id: baseHeader.id,
                    title: baseHeader.title,
                    sourceOffset: baseHeader.sourceOffset,
                    totalChapterCount: baseHeader.totalChapterCount,
                    matchedChapterCount: nil,
                    containsCurrentChapter: activeVolumeID == baseHeader.id
                )
                return CatalogDisplaySection(
                    header: header,
                    items: orderedItems,
                    isExpanded: expandedVolumeIDs.contains(baseHeader.id)
                )
            }
        }

        // Search active: auto-expand matching sections without mutating saved user fold state.
        var result: [CatalogDisplaySection] = []
        result.reserveCapacity(orderedGroups.count)
        for group in orderedGroups {
            let headerMatches = group.header.map {
                Self.matches($0.title, number: "", keyword: trimmed, conversionMode: conversionMode)
            } ?? false
            let matchedItems: [CatalogDisplaySection.Item]
            if headerMatches {
                matchedItems = group.items
            } else {
                matchedItems = group.items.filter { item in
                    let numberText = numbering.numberSearchText(atOffset: item.row.offset)
                    let rawTitle = chapters[item.row.offset].title
                    if Self.matches(rawTitle, number: numberText, keyword: trimmed, conversionMode: conversionMode) {
                        return true
                    }
                    if hasFilteredTitles, Self.matches(item.row.displayTitle, number: "", keyword: trimmed, conversionMode: conversionMode) {
                        return true
                    }
                    if let stripped = item.strippedTitle,
                       Self.matches(stripped, number: "", keyword: trimmed, conversionMode: conversionMode) {
                        return true
                    }
                    return false
                }
            }
            guard !matchedItems.isEmpty else { continue }
            let orderedItems = reversed ? Array(matchedItems.reversed()) : matchedItems
            if let baseHeader = group.header {
                let header = CatalogDisplaySection.Header(
                    id: baseHeader.id,
                    title: baseHeader.title,
                    sourceOffset: baseHeader.sourceOffset,
                    totalChapterCount: baseHeader.totalChapterCount,
                    matchedChapterCount: orderedItems.count,
                    containsCurrentChapter: activeVolumeID == baseHeader.id
                )
                result.append(CatalogDisplaySection(header: header, items: orderedItems, isExpanded: true))
            } else {
                result.append(CatalogDisplaySection(header: nil, items: orderedItems, isExpanded: true))
            }
        }
        return result
    }

    private static func matches(_ title: String, number: String, keyword: String, conversionMode: Int) -> Bool {
        title.localizedCaseInsensitiveContains(keyword)
            || (!number.isEmpty && number.contains(keyword))
            || (conversionMode != 0 && ChineseConverter.convert(title, mode: conversionMode).localizedCaseInsensitiveContains(keyword))
    }

    private static func displayTitle(for row: ChapterCatalogSnapshot.Row, chapter: ChapterItem, usesSnapshotDisplayTitles: Bool) -> String {
        usesSnapshotDisplayTitles ? row.displayTitle : ChapterCatalogSnapshot.displayTitle(chapter.title)
    }

    // MARK: - Layer 1: Explicit `isVolume == true`

    private static func buildFromExplicitVolumeRows(
        chapters: [ChapterItem],
        rows: [ChapterCatalogSnapshot.Row],
        usesSnapshotDisplayTitles: Bool
    ) -> [Group] {
        var result: [Group] = []
        var pendingHeader: (id: String, title: String, sourceOffset: Int)?
        var currentItems: [CatalogDisplaySection.Item] = []
        var idOccurrences: [String: Int] = [:]

        func flush() {
            if let header = pendingHeader {
                result.append(Group(
                    header: .init(
                        id: header.id,
                        title: header.title,
                        sourceOffset: header.sourceOffset,
                        totalChapterCount: currentItems.count,
                        matchedChapterCount: nil,
                        containsCurrentChapter: false
                    ),
                    items: currentItems
                ))
            } else if !currentItems.isEmpty {
                result.append(Group(header: nil, items: currentItems))
            }
            pendingHeader = nil
            currentItems = []
        }

        for row in rows {
            let chapter = chapters[row.offset]
            if chapter.isVolume {
                flush()
                let title = displayTitle(for: row, chapter: chapter, usesSnapshotDisplayTitles: usesSnapshotDisplayTitles)
                let baseID = "vol:\(row.id)"
                let occurrence = idOccurrences[baseID, default: 0]
                idOccurrences[baseID] = occurrence + 1
                let uniqueID = occurrence == 0 ? baseID : "\(baseID)#\(occurrence)"
                pendingHeader = (id: uniqueID, title: title.isEmpty ? chapter.title : title, sourceOffset: row.offset)
            } else {
                currentItems.append(.init(row: row, strippedTitle: nil))
            }
        }
        flush()
        return result
    }

    // MARK: - Layer 2: Explicit `chapter.volumeTitle` (EPUB / TXT)

    private static func buildFromExplicitVolumeTitles(
        chapters: [ChapterItem],
        rows: [ChapterCatalogSnapshot.Row],
        usesSnapshotDisplayTitles: Bool
    ) -> [Group] {
        var result: [Group] = []
        var currentVolumeTitle: String?
        var currentItems: [CatalogDisplaySection.Item] = []
        var titleOccurrences: [String: Int] = [:]

        func flush() {
            guard !currentItems.isEmpty else {
                currentVolumeTitle = nil
                return
            }
            if let title = currentVolumeTitle {
                let occurrence = titleOccurrences[title, default: 0]
                titleOccurrences[title] = occurrence + 1
                let id = "vol-title:\(title)#\(occurrence)"
                result.append(Group(
                    header: .init(
                        id: id,
                        title: title,
                        sourceOffset: nil,
                        totalChapterCount: currentItems.count,
                        matchedChapterCount: nil,
                        containsCurrentChapter: false
                    ),
                    items: currentItems
                ))
            } else {
                result.append(Group(header: nil, items: currentItems))
            }
            currentVolumeTitle = nil
            currentItems = []
        }

        for row in rows {
            let chapter = chapters[row.offset]
            let rawVol = chapter.volumeTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let vol = (rawVol?.isEmpty == false) ? rawVol : nil
            if vol != currentVolumeTitle {
                flush()
                currentVolumeTitle = vol
            }
            let title = displayTitle(for: row, chapter: chapter, usesSnapshotDisplayTitles: usesSnapshotDisplayTitles)
            let stripped = vol.flatMap { CatalogVolumeTitleParser.stripRedundantVolumePrefix(title, volumeTitle: $0) }
            currentItems.append(.init(row: row, strippedTitle: stripped))
        }
        flush()
        return result
    }

    // MARK: - Layer 3: Deterministic Structural Fallback (Placeholder Dividers & Legacy Local TXT)

    private static func buildFromStructuralFallback(
        chapters: [ChapterItem],
        rows: [ChapterCatalogSnapshot.Row],
        usesSnapshotDisplayTitles: Bool
    ) -> [Group] {
        guard !rows.isEmpty else { return [] }
        var built: [Group] = []
        var currentVolumeTitle: String?
        var currentSourceOffset: Int?
        var currentItems: [CatalogDisplaySection.Item] = []
        var titleOccurrences: [String: Int] = [:]
        var nonVolumeChildCount = 0

        func flush() {
            if let title = currentVolumeTitle {
                let occurrence = titleOccurrences[title, default: 0]
                titleOccurrences[title] = occurrence + 1
                built.append(Group(
                    header: .init(
                        id: "vol-fallback:\(title)#\(occurrence)",
                        title: title,
                        sourceOffset: currentSourceOffset,
                        totalChapterCount: currentItems.count,
                        matchedChapterCount: nil,
                        containsCurrentChapter: false
                    ),
                    items: currentItems
                ))
            } else if !currentItems.isEmpty {
                built.append(Group(header: nil, items: currentItems))
            }
            currentVolumeTitle = nil
            currentSourceOffset = nil
            currentItems = []
        }

        for row in rows {
            let chapter = chapters[row.offset]
            let title = displayTitle(for: row, chapter: chapter, usesSnapshotDisplayTitles: usesSnapshotDisplayTitles)
            if isNonReadableVolumeDivider(chapter),
               CatalogVolumeTitleParser.isStandaloneVolumeTitle(title) {
                flush()
                currentVolumeTitle = CatalogVolumeTitleParser.unwrapMatchingBrackets(title)
                currentSourceOffset = row.offset
            } else if chapter.sourceID == "local",
                      let extracted = CatalogVolumeTitleParser.extractLegacyLocalTXTVolumePrefix(title) {
                nonVolumeChildCount += 1
                if currentVolumeTitle != extracted.volume {
                    flush()
                    currentVolumeTitle = extracted.volume
                    currentSourceOffset = nil
                }
                currentItems.append(.init(row: row, strippedTitle: extracted.chapterTitle))
            } else {
                nonVolumeChildCount += 1
                currentItems.append(.init(row: row, strippedTitle: nil))
            }
        }
        flush()

        let volumeGroups = built.filter { $0.header != nil }
        let hasValidGrouping: Bool = {
            guard !volumeGroups.isEmpty, nonVolumeChildCount >= 2 else { return false }
            if volumeGroups.count == 1 {
                return volumeGroups[0].items.count >= 2
            }
            return volumeGroups.contains { !$0.items.isEmpty }
        }()

        guard hasValidGrouping else {
            return [Group(header: nil, items: rows.map { .init(row: $0, strippedTitle: nil) })]
        }
        return built
    }

    private static func isNonReadableVolumeDivider(_ chapter: ChapterItem) -> Bool {
        ReaderCatalogCoordinator.isNonReadableVolumeDividerURL(chapter)
    }
}
