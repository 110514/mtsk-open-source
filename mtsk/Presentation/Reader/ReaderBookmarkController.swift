import Foundation

/// 正文定位不设超时。首次排版读取坐标，只有对应请求的目标章返回有效文本区间才确认落页。
struct ReaderTextNavigation {
    struct Request {
        let chapterID: String
        let offset: Int
        let anchor: BookmarkContentAnchor?
        let allowsBoundaryConfirmation: Bool

        func resolvedOffset(in text: String) -> Int {
            anchor.flatMap { ReaderBookmarkController.textOffset(for: $0, in: text) } ?? offset
        }
    }

    private(set) var pending: Request?
    private(set) var revision = 0

    mutating func begin(
        chapterID: String,
        offset: Int,
        anchor: BookmarkContentAnchor? = nil,
        allowsBoundaryConfirmation: Bool = false
    ) {
        revision += 1
        pending = Request(
            chapterID: chapterID,
            offset: offset,
            anchor: anchor,
            allowsBoundaryConfirmation: allowsBoundaryConfirmation
        )
    }

    mutating func cancel() {
        pending = nil
    }

    @discardableResult
    mutating func confirm(chapterID: String, renderedRevision: Int, offset: Int, ranges: [ReaderPageRange]) -> Int? {
        guard let pending, pending.chapterID == chapterID, revision == renderedRevision else { return nil }
        if let page = ranges.firstIndex(where: { $0.location <= offset && offset < $0.endLocation }) {
            self.pending = nil
            return page
        }
        if pending.allowsBoundaryConfirmation, !ranges.isEmpty {
            let fallbackPage = ranges.firstIndex(where: { $0.location > offset }) ?? (ranges.count - 1)
            self.pending = nil
            return fallbackPage
        }
        return nil
    }
}

/// 书签以「章 + 内容坐标」定位：记录的是页首字在章节正文里的 UTF-16 偏移（`BookmarkContentAnchor`），
/// 而不是第几页。页码只对当时的排版成立，偏移对重新分页免疫。
///
/// 右上角按钮的亮灭、以及点下去是「添加」还是「删除」，都要看**当前这一页的文本区间**里是否有书签锚点。
enum ReaderBookmarkController {
    enum TapAction: Equatable {
        case add
        case remove
    }

    struct Destination: Equatable {
        let pageIndex: Int
        let offset: Int
    }

    /// 与划线一样，拿到正文即可定位，无需等待分页。繁简转换后引文可能不同，坐标仍然有效。
    static func textOffset(for anchor: BookmarkContentAnchor, in text: String) -> Int? {
        guard anchor.isResolved, !text.isEmpty else { return nil }
        let offset = BookmarkAnchorResolver.resolve(anchor, in: text) ?? anchor.utf16Offset
        return min(max(0, offset), text.utf16.count - 1)
    }

    /// 页码只用于显示，导航始终传给阅读器正文坐标。旧书签先按原页码粗估。
    static func destination(for entry: BookmarkEntry, layout: ReaderBookmarkPageLayout, text: String) -> Destination? {
        guard !layout.chapterURL.isEmpty, layout.chapterURL == normalizedChapterURLMatchText(entry.chapterURL),
              !layout.pageRanges.isEmpty, !text.isEmpty else { return nil }
        if let offset = textOffset(for: entry.anchor, in: text) {
            return Destination(pageIndex: layout.page(containing: offset), offset: offset)
        }
        let page = min(max(entry.pageIndex, 0), layout.pageRanges.count - 1)
        guard let range = layout.range(at: page), range.length > 0, range.location < text.utf16.count else { return nil }
        return Destination(pageIndex: page, offset: range.location)
    }

    static func makeEntry(
        bookID: String,
        bookTitle: String,
        chapterURL: String,
        chapterTitle: String,
        pageIndex: Int,
        anchor: BookmarkContentAnchor
    ) -> BookmarkEntry {
        BookmarkEntry(
            bookID: bookID,
            bookTitle: bookTitle,
            chapterURL: chapterURL,
            chapterTitle: chapterTitle,
            pageIndex: pageIndex,
            createdAt: Date(),
            updatedAt: Date(),
            anchor: anchor
        )
    }

    /// 当前这一页（文本区间 `[pageStart, pageEnd)`）是否已经加了书签。
    ///
    /// - 已锚定的书签：偏移落在本页区间内即命中（重排后依然成立）；
    /// - 未锚定的旧书签：只有页码相等才算命中，回填前的行为与升级前一致。
    static func containsPage(
        _ entry: BookmarkEntry?,
        pageIndex: Int,
        pageRange: ReaderPageRange?
    ) -> Bool {
        guard let entry else { return false }
        if entry.anchor.isResolved, let pageRange, pageRange.length > 0 {
            return entry.anchor.utf16Offset >= pageRange.location
                && entry.anchor.utf16Offset < pageRange.endLocation
        }
        return max(entry.pageIndex, 0) == max(pageIndex, 0)
    }

    /// 在本章书签记录里挑出命中「正在显示的章节 + 当前页」的那条。
    ///
    /// - Parameters:
    ///   - chapterURL: 正在显示的章节 URL（`ReaderVisibleChapterContext.chapterURL`）。
    ///   - pageIndex: 正在显示的页码。
    ///   - pageRange: 当前页的文本区间；为空时退化为按页码判断。
    ///   - currentChapterURL: 视图模型当前章节 URL。翻到相邻章预览时它可能还停在上一章，
    ///     这时不能用它的书签记录来判断。
    static func entry(
        in bookmarks: [BookmarkEntry],
        chapterURL: String,
        pageIndex: Int,
        pageRange: ReaderPageRange?,
        currentChapterURL: String
    ) -> BookmarkEntry? {
        let key = normalizedChapterURLMatchText(chapterURL)
        guard !key.isEmpty else { return nil }
        let currentKey = normalizedChapterURLMatchText(currentChapterURL)
        // 显示的章节不是当前章节：视图模型的数据可能还是上一章的，按「这一页没有书签」处理，
        // 避免把上一章的已收藏状态显示到别的章节上。
        guard key == currentKey else { return nil }
        return visibleEntry(
            in: bookmarks,
            canonicalChapterURL: chapterURL,
            pageIndex: pageIndex,
            pageRange: pageRange
        )
    }

    static func visibleEntry(
        in bookmarks: [BookmarkEntry],
        canonicalChapterURL: String,
        alternateChapterURL: String? = nil,
        pageIndex: Int,
        pageRange: ReaderPageRange?
    ) -> BookmarkEntry? {
        var keys = Set<String>()
        let canonicalKey = normalizedChapterURLMatchText(canonicalChapterURL)
        if !canonicalKey.isEmpty {
            keys.insert(canonicalKey)
        }
        if let alternateChapterURL {
            let alternateKey = normalizedChapterURLMatchText(alternateChapterURL)
            if !alternateKey.isEmpty {
                keys.insert(alternateKey)
            }
        }
        guard !keys.isEmpty else { return nil }
        return bookmarks.first {
            keys.contains(normalizedChapterURLMatchText($0.chapterURL))
                && containsPage($0, pageIndex: pageIndex, pageRange: pageRange)
        }
    }

    static func toggleAction(isCurrentPageBookmarked: Bool) -> TapAction {
        isCurrentPageBookmarked ? .remove : .add
    }
}
