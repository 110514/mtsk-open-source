import Foundation

/// 书签以「章 + 内容坐标」定位：记录的是页首字在章节正文里的 UTF-16 偏移（`BookmarkContentAnchor`），
/// 而不是第几页。页码只对当时的排版成立，偏移对重新分页免疫。
///
/// 右上角按钮的亮灭、以及点下去是「添加」还是「删除」，都要看**当前这一页的文本区间**里是否有书签锚点。
enum ReaderBookmarkController {
    enum TapAction: Equatable {
        case add
        case remove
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
        return bookmarks.first {
            normalizedChapterURLMatchText($0.chapterURL) == key
                && containsPage($0, pageIndex: pageIndex, pageRange: pageRange)
        }
    }

    static func toggleAction(isCurrentPageBookmarked: Bool) -> TapAction {
        isCurrentPageBookmarked ? .remove : .add
    }
}
