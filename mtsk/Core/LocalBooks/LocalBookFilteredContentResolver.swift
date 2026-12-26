import Foundation

enum LocalBookFilteredContentResolver {
    private struct LineSpan {
        let nextStart: Int
        let text: String
    }

    private final class CachedResult: NSObject {
        let value: ReaderContentFilter.FilteredTextResult
        init(_ value: ReaderContentFilter.FilteredTextResult) {
            self.value = value
        }
    }

    private static let resultCache: NSCache<NSString, CachedResult> = {
        let cache = NSCache<NSString, CachedResult>()
        cache.countLimit = 12
        return cache
    }()

    static func clearCache() {
        resultCache.removeAllObjects()
    }

    static func resolveCached(
        cacheKey: String,
        text: String,
        anchors: [String: Int],
        filter: ReaderContentFilter,
        allowsFilter: Bool,
        deduplicatingLeadingTitle: String? = nil
    ) -> ReaderContentFilter.FilteredTextResult {
        let key = cacheKey as NSString
        if let cached = resultCache.object(forKey: key) {
            return cached.value
        }
        let resolved = resolve(
            text: text,
            anchors: anchors,
            filter: filter,
            allowsFilter: allowsFilter,
            deduplicatingLeadingTitle: deduplicatingLeadingTitle
        )
        resultCache.setObject(CachedResult(resolved), forKey: key)
        return resolved
    }

    static func resolve(
        text: String,
        anchors: [String: Int],
        filter: ReaderContentFilter,
        allowsFilter: Bool,
        deduplicatingLeadingTitle: String? = nil
    ) -> ReaderContentFilter.FilteredTextResult {
        let baseResult: ReaderContentFilter.FilteredTextResult
        if allowsFilter, !text.isEmpty, filter.isActive {
            baseResult = filter.apply(to: text, mappingAnchors: anchors)
        } else {
            baseResult = ReaderContentFilter.FilteredTextResult(text: text, anchors: anchors)
        }
        if let title = deduplicatingLeadingTitle,
           let range = leadingTitleRange(in: baseResult.text, matching: title) {
            return baseResult.removing(utf16Range: range)
        }
        return baseResult
    }

    static func leadingTitleRange(in text: String, matching chapterTitle: String) -> NSRange? {
        let normalizedTitle = normalizedTitleText(chapterTitle)
        guard !normalizedTitle.isEmpty, !text.isEmpty else { return nil }

        let nsText = text as NSString
        var index = 0
        var deleteStart = 0
        var firstLine: LineSpan?

        // 跳过开头的空行与独立成行的插图/附件占位符，定位首个有效文字行。
        while let line = nextLine(in: nsText, from: index) {
            index = line.nextStart
            if line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                continue
            }
            if isStandaloneAttachmentPlaceholderLine(line.text) {
                deleteStart = line.nextStart
                continue
            }
            firstLine = line
            break
        }

        guard let firstLine, !containsInlineMedia(firstLine.text) else { return nil }

        let matchedEnd: Int
        if normalizedTitleText(firstLine.text) == normalizedTitle {
            matchedEnd = firstLine.nextStart
        } else {
            // 仅跨空白行取第二个有效文字行，避免删除夹在标题两行之间的附件。
            var secondLine: LineSpan?
            var probe = firstLine.nextStart
            while let line = nextLine(in: nsText, from: probe) {
                probe = line.nextStart
                if line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue
                }
                secondLine = line
                break
            }
            guard let secondLine,
                  !containsInlineMedia(secondLine.text),
                  normalizedTitleText(firstLine.text + secondLine.text) == normalizedTitle else {
                return nil
            }
            matchedEnd = secondLine.nextStart
        }

        var bodyStart = matchedEnd
        while let line = nextLine(in: nsText, from: bodyStart) {
            if !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return NSRange(location: deleteStart, length: bodyStart - deleteStart)
            }
            bodyStart = line.nextStart
        }
        return nil
    }

    private static func nextLine(in nsText: NSString, from start: Int) -> LineSpan? {
        let totalLength = nsText.length
        guard start < totalLength else { return nil }
        var end = start
        while end < totalLength {
            let unit = nsText.character(at: end)
            if unit == 0x000A || unit == 0x000D { break }
            end += 1
        }
        let text = nsText.substring(with: NSRange(location: start, length: end - start))
        let nextStart = advancePastLineBreak(in: nsText, from: end)
        return LineSpan(nextStart: nextStart, text: text)
    }

    private static func isStandaloneAttachmentPlaceholderLine(_ line: String) -> Bool {
        var hasPlaceholder = false
        for scalar in line.unicodeScalars {
            if scalar.value == 0xFFFC {
                hasPlaceholder = true
            } else if !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return false
            }
        }
        return hasPlaceholder
    }

    private static func containsInlineMedia(_ line: String) -> Bool {
        line.utf16.contains(0xFFFC) || line.range(of: "<img", options: .caseInsensitive) != nil
    }

    private static func normalizedTitleText(_ raw: String) -> String {
        raw.precomposedStringWithCompatibilityMapping
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
            .lowercased()
    }

    private static func advancePastLineBreak(in nsText: NSString, from index: Int) -> Int {
        guard index < nsText.length else { return index }
        let unit = nsText.character(at: index)
        if unit == 0x000D {
            if index + 1 < nsText.length, nsText.character(at: index + 1) == 0x000A {
                return index + 2
            }
            return index + 1
        }
        if unit == 0x000A {
            return index + 1
        }
        return index
    }

    static func anchorOffset(
        forFragment fragment: String,
        in resolved: ReaderContentFilter.FilteredTextResult
    ) -> Int? {
        if let direct = resolved.anchors[fragment] {
            return direct
        }
        if let decoded = fragment.removingPercentEncoding,
           let mapped = resolved.anchors[decoded] {
            return mapped
        }
        return nil
    }

    static func shouldClearTargetPath(
        fragment: String,
        in resolved: ReaderContentFilter.FilteredTextResult,
        visiblePageOffset: Int,
        visiblePageUTF16Length: Int
    ) -> Bool {
        guard let anchor = anchorOffset(forFragment: fragment, in: resolved) else {
            return false
        }
        let span = max(1, visiblePageUTF16Length)
        return visiblePageOffset <= anchor && anchor < visiblePageOffset + span
    }

    /// 退出时用视口顶行重新确定锚点，避免把上一帧路径配给新的源偏移。
    static func immediatePosition(
        baseChapterPath: String?, catalogPaths: [String],
        in resolved: ReaderContentFilter.FilteredTextResult, displayOffset: Int
    ) -> (resourcePath: String?, sourceOffset: Int) {
        let path = resolveVisibleResourcePath(
            baseChapterPath: baseChapterPath, catalogPaths: catalogPaths, in: resolved,
            visiblePageOffset: displayOffset, visiblePageUTF16Length: 1,
            pendingTargetPath: nil, currentResourcePath: nil
        )
        return (path, resolved.sourceOffset(forDisplayOffset: displayOffset))
    }

    static func resolveVisibleResourcePath(
        baseChapterPath: String?,
        catalogPaths: [String],
        in resolved: ReaderContentFilter.FilteredTextResult?,
        visiblePageOffset: Int,
        visiblePageUTF16Length: Int,
        pendingTargetPath: String?,
        currentResourcePath: String?
    ) -> String? {
        guard let baseChapterPath else { return currentResourcePath }
        let baseDoc = LocalBookFiles.documentPath(baseChapterPath)
        let visStart = max(0, visiblePageOffset)
        let safeSpan = max(1, visiblePageUTF16Length)
        let visEnd = visStart + safeSpan

        func sameDocumentFragment(_ path: String?) -> String? {
            guard let path,
                  LocalBookFiles.documentPath(path) == baseDoc,
                  let hashIndex = path.firstIndex(of: "#") else { return nil }
            let fragment = path[path.index(after: hashIndex)...]
            return fragment.isEmpty ? nil : String(fragment)
        }

        if let resolved {
            if let fragment = sameDocumentFragment(pendingTargetPath),
               shouldClearTargetPath(fragment: fragment, in: resolved, visiblePageOffset: visStart, visiblePageUTF16Length: safeSpan) {
                return pendingTargetPath
            }
            if let fragment = sameDocumentFragment(currentResourcePath),
               shouldClearTargetPath(fragment: fragment, in: resolved, visiblePageOffset: visStart, visiblePageUTF16Length: safeSpan) {
                return currentResourcePath
            }
            let anchoredCatalog: [(path: String, offset: Int)] = catalogPaths.compactMap { path in
                guard let fragment = sameDocumentFragment(path),
                      let offset = anchorOffset(forFragment: fragment, in: resolved) else {
                    return nil
                }
                return (path: path, offset: offset)
            }.sorted { $0.offset < $1.offset }
            if let active = anchoredCatalog.last(where: { $0.offset <= visStart }) {
                return active.path
            }
            if let firstVisible = anchoredCatalog.first(where: { visStart <= $0.offset && $0.offset < visEnd }) {
                return firstVisible.path
            }
        } else if sameDocumentFragment(currentResourcePath) != nil {
            return currentResourcePath
        }
        return baseChapterPath
    }
}
