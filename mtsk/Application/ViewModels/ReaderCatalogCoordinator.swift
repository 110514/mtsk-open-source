import Foundation

enum ReaderCatalogCoordinator {
    enum AdjacentChapterResolution: Equatable, Sendable {
        case chapter(index: Int, chapter: ChapterItem)
        case boundary

        var index: Int? {
            switch self {
            case .chapter(let index, _):
                return index
            case .boundary:
                return nil
            }
        }

        var chapter: ChapterItem? {
            switch self {
            case .chapter(_, let chapter):
                return chapter
            case .boundary:
                return nil
            }
        }
    }

    struct ReadableNeighborhood: Equatable, Sendable {
        let centerIndex: Int
        let previous: AdjacentChapterResolution
        let next: AdjacentChapterResolution

        var previousIndex: Int? { previous.index }
        var nextIndex: Int? { next.index }
    }

    /// Resolve the book identity once for a catalog scan. Book IDs may contain
    /// several kilobytes of source JSON encoded as a data URL.
    struct NavigationClassifier {
        private let detailURLMatchText: String?

        init(bookID: String) {
            detailURLMatchText = ReadingDataHealth.detailURL(from: bookID)
                .map(ReadingDataHealth.normalizedURLMatchText)
        }

        func isNavigation(_ chapter: ChapterItem) -> Bool {
            if ReaderCatalogCoordinator.isUnreadableVolumeHeader(chapter, detailURLMatchText: detailURLMatchText)
                || ReaderCatalogCoordinator.isPlaceholderChapterURL(chapter.url) {
                return true
            }
            let trimmedTitle = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if catalogNavigationTitles.contains(trimmedTitle) || ChapterListPlausibility.isNavigationTitle(trimmedTitle) {
                return true
            }
            if chapter.ruleVariables[XBSKernelService.catalogPageChapterKey] == "1" {
                return false
            }
            // Legitimate chapter entries (like "第1页", "第1章", "1", etc.) are content,
            // even if their URL matches the book detail URL or looks like a book root URL
            // (common in "分页当章节" sources like 福书网 / 腐小说网 where page 1 is hosted at the book's root URL).
            if ReaderCatalogCoordinator.isLikelyReadableChapterTitle(trimmedTitle) {
                return false
            }
            let url = chapter.url.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = ReadingDataHealth.normalizedURLMatchText(url)
            // 不带 `/` 的纯编号（香色有声/视频源常把 `sound_id` 之类直接当章节地址，正文请求再拼成网址）
            // 不是「书籍根地址」：只在它就是本书详情编号时才算导航。
            if url.contains("/"), ReadingDataHealth.looksLikeBookRootURL(matchText: normalized) { return true }
            return !url.isEmpty && detailURLMatchText == normalized
        }

        func isReadable(_ chapter: ChapterItem) -> Bool {
            !chapter.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isNavigation(chapter)
        }

        func adjacentReadableChapter(
            direction: ReaderChapterDirection,
            from sourceIndex: Int,
            in chapters: [ChapterItem]
        ) -> AdjacentChapterResolution {
            guard !chapters.isEmpty else { return .boundary }
            switch direction {
            case .previous:
                guard sourceIndex > 0 else { return .boundary }
                var cursor = min(sourceIndex - 1, chapters.count - 1)
                while cursor >= 0 {
                    if isReadable(chapters[cursor]) {
                        return .chapter(index: cursor, chapter: chapters[cursor])
                    }
                    cursor -= 1
                }
                return .boundary
            case .next:
                guard sourceIndex < chapters.count - 1 else { return .boundary }
                var cursor = max(sourceIndex + 1, 0)
                while cursor < chapters.count {
                    if isReadable(chapters[cursor]) {
                        return .chapter(index: cursor, chapter: chapters[cursor])
                    }
                    cursor += 1
                }
                return .boundary
            }
        }

        func readableNeighborhood(
            around centerIndex: Int,
            in chapters: [ChapterItem]
        ) -> ReadableNeighborhood {
            guard !chapters.isEmpty else {
                return ReadableNeighborhood(centerIndex: 0, previous: .boundary, next: .boundary)
            }
            let clampedCenter = min(max(centerIndex, 0), chapters.count - 1)
            return ReadableNeighborhood(
                centerIndex: clampedCenter,
                previous: adjacentReadableChapter(direction: .previous, from: clampedCenter, in: chapters),
                next: adjacentReadableChapter(direction: .next, from: clampedCenter, in: chapters)
            )
        }

        /// 计算从锚点到候选索引之间需要跨越的可读章节跳数（忽略分卷、空链与导航项）。
        func logicalReadableDistance(
            from anchorIndex: Int,
            to candidateIndex: Int,
            in chapters: [ChapterItem]
        ) -> Int {
            guard !chapters.isEmpty else { return 0 }
            let clampedAnchor = min(max(anchorIndex, 0), chapters.count - 1)
            let clampedCandidate = min(max(candidateIndex, 0), chapters.count - 1)
            if clampedAnchor == clampedCandidate { return 0 }
            let range = clampedCandidate > clampedAnchor
                ? (clampedAnchor + 1)...clampedCandidate
                : clampedCandidate...(clampedAnchor - 1)
            var count = 0
            for index in range where isReadable(chapters[index]) {
                count += 1
            }
            return count
        }
    }

    static func shouldRestoreSavedProgress(
        chapterURL: String?,
        chapterTitle: String?,
        bookID: String
    ) -> Bool {
        if isVolumeSentinel(url: chapterURL, title: chapterTitle) { return false }
        let trimmedURL = chapterURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedTitle = chapterTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedURL.isEmpty, isPlaceholderChapterURL(trimmedURL) {
            return false
        }
        if !trimmedTitle.isEmpty,
           catalogNavigationTitles.contains(trimmedTitle) || ChapterListPlausibility.isNavigationTitle(trimmedTitle) {
            return false
        }

        let detailURL = ReadingDataHealth.detailURL(from: bookID)
        if !trimmedURL.isEmpty,
           !trimmedTitle.isEmpty,
           CatalogVolumeTitleParser.isStandaloneVolumeTitle(ChapterCatalogSnapshot.displayTitle(trimmedTitle)),
           let detailURL,
           ReadingDataHealth.urlsMatch(trimmedURL, detailURL) {
            return false
        }

        if !trimmedTitle.isEmpty,
           isLikelyReadableChapterTitle(trimmedTitle) {
            return true
        }

        if !trimmedURL.isEmpty {
            if ReadingDataHealth.looksLikeBookRootURL(trimmedURL) {
                return false
            }

            if let detailURL,
               ReadingDataHealth.urlsMatch(trimmedURL, detailURL) {
                return false
            }
        }

        return true
    }

    /// Determines whether a title looks like a genuine chapter or page title
    /// (e.g. "第1页", "第1章", "第一话", "序章", "1", "01", etc.).
    /// Genuine chapter titles are content entries, never navigation links.
    static func isLikelyReadableChapterTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if catalogNavigationTitles.contains(trimmed) || ChapterListPlausibility.isNavigationTitle(trimmed) {
            return false
        }
        if matchesReadableChapterHeading(trimmed) {
            return true
        }
        if CatalogVolumeTitleParser.containsChapterMarker(trimmed) {
            return true
        }
        return false
    }

    private static func matchesReadableChapterHeading(_ trimmed: String) -> Bool {
        if trimmed.range(
            of: #"^第\s*[0-9０-９一二三四五六七八九十百千万亿零〇两\d]+\s*[章节话幕回卷页集部篇]"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        if trimmed.range(
            of: #"^(序章|序幕|契子|楔子|引子|前言|终章|尾声|后记|番外|prologue|epilogue)"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return true
        }
        if trimmed.range(
            of: #"^(chapter\s*\d+|\d+(\.\d+)?\s*(?:页|章|话|回|集)|\d+(\.\d+)?$)"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return true
        }
        return false
    }

    static func preferredCatalogFallbackChapter(
        in chapters: [ChapterItem],
        bookTitle: String,
        bookID: String,
        currentChapter: ChapterItem
    ) -> ChapterItem {
        if let preferred = chapters.first(where: {
            isLikelyReadableCatalogChapter($0, bookTitle: bookTitle, bookID: bookID)
        }) {
            return preferred
        }

        if let nonNavigation = chapters.first(where: { !isCatalogNavigationChapter($0, bookID: bookID) }) {
            return nonNavigation
        }

        return chapters.first ?? currentChapter
    }

    static func isReadableChapterCandidate(_ chapter: ChapterItem, bookID: String) -> Bool {
        NavigationClassifier(bookID: bookID).isReadable(chapter)
    }

    static func isLikelyReadableCatalogChapter(
        _ chapter: ChapterItem,
        bookTitle: String,
        bookID: String
    ) -> Bool {
        guard !isCatalogNavigationChapter(chapter, bookID: bookID) else { return false }
        if chapter.ruleVariables[XBSKernelService.catalogPageChapterKey] == "1" { return true }

        let trimmedTitle = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return false }
        guard !trimmedTitle.localizedCaseInsensitiveContains("插图") else { return false }

        let normalizedTitle = normalizedBookMatchText(trimmedTitle)
        let normalizedBookTitle = normalizedBookMatchText(bookTitle)
        if normalizedTitle == normalizedBookTitle {
            return false
        }

        if normalizedTitle.hasPrefix(normalizedBookTitle) {
            let suffix = String(normalizedTitle.dropFirst(normalizedBookTitle.count))
            if suffix.range(
                of: #"^(\d+|第[0-9一二三四五六七八九十百千]+[卷册部篇])$"#,
                options: .regularExpression
            ) != nil {
                return false
            }
        }

        return trimmedTitle.range(
            of: #"(第.{0,8}[章节话幕回卷页]|序章|序幕|终章|尾声|后记|番外|prologue|epilogue)"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    static func isCatalogNavigationChapter(_ chapter: ChapterItem, bookID: String) -> Bool {
        NavigationClassifier(bookID: bookID).isNavigation(chapter)
    }

    static func isPlaceholderChapterURL(_ rawURL: String?) -> Bool {
        let trimmed = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty
            || trimmed.hasPrefix("#")
            || trimmed.lowercased().hasPrefix("javascript:")
    }

    static func isNonReadableVolumeDividerURL(
        _ chapter: ChapterItem,
        detailURLMatchText: String? = nil
    ) -> Bool {
        if isPlaceholderChapterURL(chapter.url)
            || isVolumeSentinel(url: chapter.url, title: chapter.title) {
            return true
        }
        guard chapter.sourceID != "local",
              chapter.ruleVariables[XBSKernelService.catalogPageChapterKey] != "1" else {
            return false
        }
        let trimmedURL = chapter.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = normalizedChapterURLMatchText(trimmedURL)
        if !normalized.isEmpty {
            // 香色 XBS 书源的 chapter.detailUrl 存的是章节自身正文 URL，不可当成书籍详情页父级。
            for parentURL in [chapter.baseUrl, chapter.bookUrl] {
                if let parentURL,
                   !parentURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   normalizedChapterURLMatchText(parentURL) == normalized {
                    return true
                }
            }
        }
        if let detailURLMatchText, !detailURLMatchText.isEmpty,
           ReadingDataHealth.normalizedURLMatchText(trimmedURL) == detailURLMatchText {
            return true
        }
        return false
    }

    static func isUnreadableVolumeHeader(
        _ chapter: ChapterItem,
        detailURLMatchText: String? = nil
    ) -> Bool {
        if chapter.isVolume || isVolumeSentinel(url: chapter.url, title: chapter.title) {
            return true
        }
        if CatalogVolumeTitleParser.isStandaloneVolumeTitle(ChapterCatalogSnapshot.displayTitle(chapter.title)) {
            return isNonReadableVolumeDividerURL(chapter, detailURLMatchText: detailURLMatchText)
        }
        return false
    }

    /// Legado gives a volume without a URL the identity `title + nodeIndex`.
    /// Older saved progress has no isVolume flag, so recognize that exact
    /// identity too. A real relative or absolute chapter link stays readable.
    static func isVolumeSentinel(url: String?, title: String?) -> Bool {
        guard let url = trimmedNonEmptyString(url), let title = trimmedNonEmptyString(title),
              url.hasPrefix(title),
              title.range(of: #"第.{0,12}[卷册部篇]"#, options: .regularExpression) != nil else { return false }
        let suffix = String(url.dropFirst(title.count))
        return !suffix.isEmpty && suffix.allSatisfy { $0.isASCII && $0.isNumber }
    }

    static func relocatedChapter(
        for progress: ReadingProgressEntry,
        in chapters: [ChapterItem],
        fallbackIndex: Int
    ) -> ChapterItem? {
        guard !chapters.isEmpty else { return nil }
        let classifier = NavigationClassifier(bookID: progress.bookID)

        if let locator = progress.locator {
            if !locator.chapterID.isEmpty,
               let exactID = chapters.first(where: { $0.id == locator.chapterID && classifier.isReadable($0) }) {
                return exactID
            }
            if let exactLocatorURL = chapters.first(where: { chapterURLMatches($0.url, locator.chapterURL) && classifier.isReadable($0) }) {
                return exactLocatorURL
            }
        }

        if let exactProgressURL = chapters.first(where: { chapterURLMatches($0.url, progress.chapterURL) && classifier.isReadable($0) }) {
            return exactProgressURL
        }

        let targetTitle = progress.locator?.chapterTitle ?? progress.chapterTitle
        if let matched = matchingTitle(targetTitle, in: chapters, near: fallbackIndex, classifier: classifier) {
            return matched
        }

        let normalizedTargetTitle = normalizedRelocationTitle(targetTitle)
        if !normalizedTargetTitle.isEmpty {
            let scored = chapters.lazy.filter { classifier.isReadable($0) }
                .map { chapter in
                    (chapter: chapter, score: titleSimilarity(normalizedRelocationTitle(chapter.title), normalizedTargetTitle))
                }
                .filter { $0.score >= 0.68 }
                .sorted { lhs, rhs in
                    if lhs.score == rhs.score {
                        return abs(lhs.chapter.index - fallbackIndex) < abs(rhs.chapter.index - fallbackIndex)
                    }
                    return lhs.score > rhs.score
                }
            if let best = scored.first?.chapter {
                return best
            }
        }

        if let number = chapterSerialNumber(from: targetTitle) {
            let numbered = chapters.lazy.filter {
                classifier.isReadable($0) && chapterSerialNumber(from: $0.title) == number
            }.prefix(2)
            if numbered.count == 1 { return numbered.first }
        }

        if chapters.indices.contains(fallbackIndex) {
            let fallback = chapters[fallbackIndex]
            if classifier.isReadable(fallback) {
                return fallback
            }
        }
        return nearestReadableChapter(to: fallbackIndex, in: chapters, classifier: classifier)
    }

    static func matchingTitle(
        _ title: String?,
        in chapters: [ChapterItem],
        near index: Int?,
        classifier: NavigationClassifier
    ) -> ChapterItem? {
        let normalized = normalizedBookMatchText(title)
        guard !normalized.isEmpty else { return nil }
        let matches = chapters.lazy.filter {
            normalizedBookMatchText($0.title) == normalized && classifier.isReadable($0)
        }
        if let index, let indexed = matches.first(where: { $0.index == index }) {
            return indexed
        }
        let candidates = matches.prefix(2)
        return candidates.count == 1 ? candidates.first : nil
    }

    private static func nearestReadableChapter(to fallbackIndex: Int, in chapters: [ChapterItem], classifier: NavigationClassifier) -> ChapterItem? {
        guard !chapters.isEmpty else { return nil }
        for distance in 0..<chapters.count {
            let lower = fallbackIndex - distance
            if chapters.indices.contains(lower), classifier.isReadable(chapters[lower]) {
                return chapters[lower]
            }
            let upper = fallbackIndex + distance
            if chapters.indices.contains(upper), classifier.isReadable(chapters[upper]) {
                return chapters[upper]
            }
        }
        return chapters.first(where: classifier.isReadable)
    }

    private static func normalizedRelocationTitle(_ title: String?) -> String {
        normalizedBookMatchText(title)
            .replacingOccurrences(
                of: #"^\d{1,6}"#,
                with: "",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: #"^第[0-9一二三四五六七八九十百千万零〇两]+[章节话卷回幕页]"#,
                with: "",
                options: .regularExpression
            )
    }

    private static func titleSimilarity(_ lhs: String, _ rhs: String) -> Double {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        if lhs == rhs { return 1 }
        let lhsSet = Set(lhs.map(String.init))
        let rhsSet = Set(rhs.map(String.init))
        let intersection = lhsSet.intersection(rhsSet).count
        let union = lhsSet.union(rhsSet).count
        guard union > 0 else { return 0 }
        return Double(intersection) / Double(union)
    }
}
