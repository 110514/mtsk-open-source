import Foundation
import Testing
@testable import mtsk

@Suite("Reader page bookmarks")
struct ReaderPageBookmarkTests {
    @Test func bookmarkAndHighlightUseTheSameContextForRepeatedText() {
        let text = "🌙甲重复前文，乙重复后文"
        let expected = (text as NSString).range(of: "重复", options: .backwards)
        let anchor = BookmarkContentAnchor(utf16Offset: 0, quote: "重复", prefix: "乙", suffix: "后文")
        let note = BookAnnotationEntry(bookID: "a", utf16Location: 0, utf16Length: 2,
                                       quoteText: "重复", prefixContext: "乙", suffixContext: "后文")
        #expect(BookmarkAnchorResolver.resolve(anchor, in: text) == expected.location)
        #expect(BookAnnotationAnchorResolver.resolveRange(for: note, in: text) == expected)
        #expect(BookAnnotationAnchorResolver.resolveRange(for: note, in: "无匹配") == nil)
    }

    @Test func firstPageDoesNotOccupyOtherPages() {
        let chapter = "https://example.com/c1"
        let pages = [0, 30, 60].map { ReaderPageRange(location: $0, length: 30) }
        var entries: [BookmarkEntry] = []
        func match(_ page: Int) -> BookmarkEntry? {
            ReaderBookmarkController.entry(in: entries, chapterURL: chapter, pageIndex: page,
                                           pageRange: pages[page], currentChapterURL: chapter)
        }
        for page in 0...1 {
            #expect(match(page) == nil)
            let anchor = BookmarkAnchorResolver.capture(in: Self.bookmarkChapterText, utf16Offset: pages[page].location)
            entries.append(ReaderBookmarkController.makeEntry(bookID: "book", bookTitle: "书", chapterURL: chapter,
                                                               chapterTitle: "第一章", pageIndex: page, anchor: anchor))
            #expect(match(page)?.anchor.utf16Offset == pages[page].location)
        }
        #expect(entries[0].id != entries[1].id)
        #expect(match(2) == nil)
        entries.removeFirst()
        #expect(match(0) == nil)
        #expect(match(1) != nil)
    }

    private static let bookmarkChapterText = """
    第一章 风起
    山雨欲来风满楼。他站在檐下，看檐水成线。
    檐水连成一道帘子。他退了一步，鞋底踩到青苔。
    院子尽头，有人推门进来，带着一身的雨气。
    那人没有说话，只把一把伞靠在门边。
    """

    @Test func bookmarkOnlyMarksTheExactPageItWasAddedOn() {
        let text = Self.bookmarkChapterText
        let anchor = BookmarkAnchorResolver.capture(in: text, utf16Offset: 30)
        let entry = ReaderBookmarkController.makeEntry(
            bookID: "book-1", bookTitle: "书", chapterURL: "https://example.com/c2",
            chapterTitle: "第二章", pageIndex: 3, anchor: anchor
        )
        let page = ReaderPageRange(location: 30, length: 20)          // 区间 [30, 50]
        let otherPage = ReaderPageRange(location: 50, length: 20)     // 区间 [50, 70]

        // 同一章的其他页没有书签，右上角必须是「添加书签」。
        #expect(ReaderBookmarkController.containsPage(entry, pageIndex: 0, pageRange: page))
        #expect(!ReaderBookmarkController.containsPage(entry, pageIndex: 1, pageRange: otherPage))
        #expect(!ReaderBookmarkController.containsPage(nil, pageIndex: 0, pageRange: page))
        #expect(ReaderBookmarkController.toggleAction(isCurrentPageBookmarked: true) == .remove)
        #expect(ReaderBookmarkController.toggleAction(isCurrentPageBookmarked: false) == .add)

        let bookmarks = [entry]
        #expect(ReaderBookmarkController.entry(
            in: bookmarks, chapterURL: "https://example.com/c2", pageIndex: 0, pageRange: page,
            currentChapterURL: "https://example.com/c2"
        ) != nil)
        #expect(ReaderBookmarkController.entry(
            in: bookmarks, chapterURL: "https://example.com/c2", pageIndex: 1, pageRange: otherPage,
            currentChapterURL: "https://example.com/c2"
        ) == nil)
        // 别的章节不继承本章的已收藏状态。
        #expect(ReaderBookmarkController.entry(
            in: bookmarks, chapterURL: "https://example.com/c3", pageIndex: 0, pageRange: page,
            currentChapterURL: "https://example.com/c3"
        ) == nil)
    }

    /// 核心验收：同一锚点在不同排版（不同分页）下都落在「内容相同」的那一页。
    @Test func bookmarkAnchorSurvivesRepagination() {
        let text = Self.bookmarkChapterText
        let length = (text as NSString).length
        let anchor = BookmarkAnchorResolver.capture(in: text, utf16Offset: 42)

        // 三种完全不同的分页方式：等分 3 页、等分 7 页、以及一页装下全章。
        let layouts: [[ReaderPageRange]] = [
            Self.evenPages(length, count: 3),
            Self.evenPages(length, count: 7),
            [ReaderPageRange(location: 0, length: length)]
        ]
        for pages in layouts {
            guard let offset = BookmarkAnchorResolver.resolve(anchor, in: text) else {
                Issue.record("锚点解析失败")
                return
            }
            let page = pages.firstIndex { offset >= $0.location && offset < $0.endLocation }
            #expect(page != nil, "锚点必须落在某一页里")
            #expect(page == BookmarkPageResolver.page(containing: offset, in: pages))
            // 落在该页的内容与原锚点一致：说明定位到的是同一段文字，而不是某个页号。
            let restored = (text as NSString).substring(
                with: NSRange(location: offset, length: min(anchor.quote.utf16.count, length - offset))
            )
            #expect(restored == anchor.quote)
        }
    }

    @Test func bookmarkAnchorRelocatesAfterTextShift() {
        let text = Self.bookmarkChapterText
        let anchor = BookmarkAnchorResolver.capture(in: text, utf16Offset: 42)
        // 正文前插入了 3 个字符：偏移整体后移，精确偏移失效，靠引文 + 上下文找回。
        let shifted = "【序】" + text
        guard let resolved = BookmarkAnchorResolver.resolve(anchor, in: shifted) else {
            Issue.record("加入前缀后应能靠上下文重定位")
            return
        }
        let restored = (shifted as NSString).substring(
            with: NSRange(location: resolved, length: anchor.quote.utf16.count)
        )
        #expect(restored == anchor.quote)
        #expect(resolved == anchor.utf16Offset + 3)
    }

    @Test func bookmarkAnchorRejectsUnresolvedLegacyEntry() {
        // 迁移后的旧书签：只有页码，没有偏移，不能当成「已锚定」参与区间判定。
        let legacy = BookmarkEntry(
            bookID: "book-1", bookTitle: "书", chapterURL: "https://example.com/c1",
            chapterTitle: "第一章", pageIndex: 2, createdAt: Date(), updatedAt: Date()
        )
        #expect(!legacy.anchor.isResolved)
        #expect(BookmarkAnchorResolver.resolve(legacy.anchor, in: "任意正文") == nil)
        // 未锚定时退回页码判定：第 2 页命中，第 3 页不命中。
        let entry = ReaderBookmarkController.makeEntry(
            bookID: "book-1", bookTitle: "书", chapterURL: "https://example.com/c1",
            chapterTitle: "第一章", pageIndex: 2, anchor: .empty
        )
        #expect(ReaderBookmarkController.containsPage(entry, pageIndex: 2, pageRange: ReaderPageRange(location: 500, length: 10)))
        #expect(!ReaderBookmarkController.containsPage(entry, pageIndex: 3, pageRange: ReaderPageRange(location: 500, length: 10)))
    }

    @Test func bookmarkAnchorStaysOnGraphemeBoundary() {
        let text = "😀笑着走。" as NSString
        // 偏移 1 落在 emoji 的低位代理上，捕获时必须对齐到字素簇起点 0。
        let anchor = BookmarkAnchorResolver.capture(in: text as String, utf16Offset: 1)
        #expect(anchor.utf16Offset == 0)
        #expect(anchor.quote.hasPrefix("😀"))
    }

    @Test func bookmarkExistsAndRemoveAreScopedToPage() async throws {
        let db = Database(filename: "bookmarks-page-\(UUID().uuidString).sqlite")
        let repo = SQLiteBookmarkRepository(database: db)
        let text = Self.bookmarkChapterText
        let first = BookmarkAnchorResolver.capture(in: text, utf16Offset: 10)
        let second = BookmarkAnchorResolver.capture(in: text, utf16Offset: 80)
        try await repo.save(ReaderBookmarkController.makeEntry(
            bookID: "book-1", bookTitle: "书", chapterURL: "https://example.com/c1",
            chapterTitle: "第一章", pageIndex: 1, anchor: first
        ))
        // 同章另一页再存一条：内容坐标不同，两条必须并存。
        try await repo.save(ReaderBookmarkController.makeEntry(
            bookID: "book-1", bookTitle: "书", chapterURL: "https://example.com/c1",
            chapterTitle: "第一章", pageIndex: 4, anchor: second
        ))
        #expect(try await repo.fetch(bookID: "book-1").count == 2)

        // 删除别的页不该动这两条书签。
        try await repo.remove(bookID: "book-1", chapterURL: "https://example.com/c1", pageIndex: 2, utf16Offset: -1)
        #expect(try await repo.fetch(bookID: "book-1").count == 2)

        // 按偏移精确删除：只删第一条。
        try await repo.remove(bookID: "book-1", chapterURL: "https://example.com/c1", pageIndex: 3, utf16Offset: first.utf16Offset)
        let remaining = try await repo.fetch(bookID: "book-1")
        #expect(remaining.count == 1)
        #expect(remaining.first?.anchor.utf16Offset == second.utf16Offset)
    }

    @Test func upgradePreservesLegacyBookmarksAcrossReopen() async throws {
        let filename = "bookmark-upgrade-\(UUID().uuidString).sqlite"
        let original = Database(filename: filename)
        // 仅在独立测试库中还原 016 的书签表，保留已经执行的初始建库标记。
        try await original.execute("DELETE FROM schema_migrations WHERE id = '017_bookmark_content_anchor'")
        try await original.execute("DROP TABLE bookmarks")
        try await original.execute("""
            CREATE TABLE bookmarks (
                id TEXT PRIMARY KEY, book_id TEXT NOT NULL, book_title TEXT NOT NULL DEFAULT '',
                chapter_url TEXT NOT NULL, chapter_title TEXT NOT NULL DEFAULT '',
                page_index INTEGER NOT NULL DEFAULT 0, created_at REAL NOT NULL, updated_at REAL NOT NULL
            )
            """)
        try await original.execute("INSERT INTO bookmarks VALUES ('b::c','b','书','c','章',3,1,1)")
        let upgraded = SQLiteBookmarkRepository(database: Database(filename: filename))
        let old = try await upgraded.fetch(bookID: "b")
        #expect(old.count == 1)
        #expect(old.first?.pageIndex == 3)
        #expect(old.first?.anchor.utf16Offset == -1)
        try await upgraded.save(ReaderBookmarkController.makeEntry(
            bookID: "b", bookTitle: "书", chapterURL: "c", chapterTitle: "章", pageIndex: 0,
            anchor: BookmarkAnchorResolver.capture(in: Self.bookmarkChapterText, utf16Offset: 0)
        ))
        let reopened = SQLiteBookmarkRepository(database: Database(filename: filename))
        let records = try await reopened.fetch(bookID: "b")
        #expect(records.map { $0.anchor.utf16Offset }.sorted() == [-1, 0])
    }

    @Test func bookmarkListAndJumpFollowThirdPageIntoFourthPage() {
        let text = String(repeating: "春夏秋冬", count: 60)
        let entry = ReaderBookmarkController.makeEntry(
            bookID: "b", bookTitle: "书", chapterURL: "c", chapterTitle: "章", pageIndex: 2,
            anchor: BookmarkAnchorResolver.capture(in: text, utf16Offset: 120)
        )
        for (count, expected) in [(4, 2), (6, 3), (7, 3), (3, 1), (4, 2)] {
            let layout = ReaderBookmarkPageLayout(chapterURL: normalizedChapterURLMatchText("c"),
                                                  pageRanges: Self.evenPages(text.utf16.count, count: count))
            let target = ReaderBookmarkController.destination(for: entry, layout: layout, text: text)
            #expect(target?.pageIndex == expected)
            #expect(target?.offset == 120)
            #expect(ReaderBookmarkController.containsPage(entry, pageIndex: expected, pageRange: layout.range(at: expected)))
        }
    }

    @Test func bookmarkWaitsForTargetLayoutAndKeepsOffsetThroughConversion() {
        let text = String(repeating: "书", count: 240)
        let entry = ReaderBookmarkController.makeEntry(
            bookID: "b", bookTitle: "书", chapterURL: "c", chapterTitle: "章", pageIndex: 2,
            anchor: BookmarkAnchorResolver.capture(in: text, utf16Offset: 120)
        )
        let converted = String(repeating: "書", count: 240)
        let pages = Self.evenPages(240, count: 6)
        let key = normalizedChapterURLMatchText("c")
        let other = ReaderBookmarkPageLayout(chapterURL: "other", pageRanges: pages)
        let waiting = ReaderBookmarkPageLayout(chapterURL: key, pageRanges: [])
        let ready = ReaderBookmarkPageLayout(chapterURL: key, pageRanges: pages)
        #expect(ReaderBookmarkController.destination(for: entry, layout: other, text: converted) == nil)
        #expect(ReaderBookmarkController.destination(for: entry, layout: waiting, text: converted) == nil)
        let target = ReaderBookmarkController.destination(for: entry, layout: ready, text: converted)
        #expect(target?.pageIndex == 3)
        #expect(target?.offset == 120)
    }

    @Test func bookmarkJumpResolvesBeforePaginationAndMatchesListAfterTextShift() {
        let text = Self.bookmarkChapterText
        let anchor = BookmarkAnchorResolver.capture(in: text, utf16Offset: 30)
        let entry = ReaderBookmarkController.makeEntry(
            bookID: "b", bookTitle: "书", chapterURL: "c", chapterTitle: "章", pageIndex: 2, anchor: anchor
        )
        let prefix = "📖序言\n"
        let revised = prefix + text
        let offset = ReaderBookmarkController.textOffset(for: anchor, in: revised)
        #expect(offset == 30 + prefix.utf16.count)
        let layout = ReaderBookmarkPageLayout(chapterURL: normalizedChapterURLMatchText("c"),
                                              pageRanges: Self.evenPages(revised.utf16.count, count: 6))
        let displayed = ReaderBookmarkController.destination(for: entry, layout: layout, text: revised)
        #expect(displayed?.offset == offset)
        #expect(displayed?.pageIndex == layout.page(containing: 30 + prefix.utf16.count))
    }

    @Test func crossChapterBookmarkWaitsThreeSecondsForThirdPage() async throws {
        let text = String(repeating: "春夏秋冬", count: 60)
        let anchor = BookmarkAnchorResolver.capture(in: text, utf16Offset: 120)
        let pages = Self.evenPages(text.utf16.count, count: 4)
        var navigation = ReaderTextNavigation()
        navigation.begin(chapterID: "target", offset: anchor.utf16Offset, anchor: anchor)
        let revision = navigation.revision
        navigation.confirm(chapterID: "source", renderedRevision: revision, offset: 0, ranges: pages)
        navigation.confirm(chapterID: "target", renderedRevision: revision, offset: 120, ranges: [])

        // 模拟慢书源，目标章首次有效分页晚于原来的 15 × 120 ms 超时。
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let offset = navigation.pending?.resolvedOffset(in: text) ?? -1
        #expect(offset == 120)
        let page = navigation.confirm(chapterID: "target", renderedRevision: revision, offset: offset, ranges: pages)
        #expect(page == 2)
        #expect(navigation.pending == nil)
        let repeated = navigation.confirm(chapterID: "target", renderedRevision: revision, offset: offset, ranges: pages)
        #expect(repeated == nil)
    }

    @Test func latePaginationCannotConsumeNewerOrCancelledJump() {
        var navigation = ReaderTextNavigation()
        let pages = Self.evenPages(240, count: 4)
        navigation.begin(chapterID: "target", offset: 120)
        let old = navigation.revision
        navigation.begin(chapterID: "target", offset: 180)
        let latest = navigation.revision
        navigation.confirm(chapterID: "target", renderedRevision: old, offset: 120, ranges: pages)
        navigation.confirm(chapterID: "target", renderedRevision: latest, offset: 180, ranges: Array(pages.prefix(2)))
        #expect(navigation.pending?.offset == 180)
        navigation.cancel()
        let stale = navigation.confirm(chapterID: "target", renderedRevision: latest, offset: 180, ranges: pages)
        #expect(stale == nil)
        #expect(navigation.pending == nil)
    }

    @Test func visibleEntryMatchesSeamlessCrossChapterAndRedirectedURL() {
        let canonicalURL = "https://example.com/chapter-3"
        let finalURL = "https://cdn.example.com/redirect/chapter-3.html"
        let otherURL = "https://example.com/chapter-2"
        let pageRange = ReaderPageRange(location: 40, length: 30)
        let anchor = BookmarkAnchorResolver.capture(in: Self.bookmarkChapterText, utf16Offset: 42)
        let canonicalBookmark = ReaderBookmarkController.makeEntry(
            bookID: "book-1", bookTitle: "书", chapterURL: canonicalURL,
            chapterTitle: "第三章", pageIndex: 1, anchor: anchor
        )
        let redirectedBookmark = ReaderBookmarkController.makeEntry(
            bookID: "book-1", bookTitle: "书", chapterURL: finalURL,
            chapterTitle: "第三章", pageIndex: 1, anchor: anchor
        )

        // 旧方法在无缝跨章（currentChapterURL 仍停留在第二章）时会漏判返回 nil
        #expect(ReaderBookmarkController.entry(
            in: [canonicalBookmark], chapterURL: canonicalURL,
            pageIndex: 1, pageRange: pageRange, currentChapterURL: otherURL
        ) == nil)

        // 新方法按可见章规范 URL 与重定向 finalURL 均能准确命中，且不误命中其他章节
        #expect(ReaderBookmarkController.visibleEntry(
            in: [canonicalBookmark], canonicalChapterURL: canonicalURL,
            alternateChapterURL: finalURL, pageIndex: 1, pageRange: pageRange
        )?.id == canonicalBookmark.id)
        #expect(ReaderBookmarkController.visibleEntry(
            in: [redirectedBookmark], canonicalChapterURL: canonicalURL,
            alternateChapterURL: finalURL, pageIndex: 1, pageRange: pageRange
        )?.id == redirectedBookmark.id)
        #expect(ReaderBookmarkController.visibleEntry(
            in: [canonicalBookmark], canonicalChapterURL: otherURL,
            alternateChapterURL: nil, pageIndex: 1, pageRange: pageRange
        ) == nil)
    }

    private static func evenPages(_ length: Int, count: Int) -> [ReaderPageRange] {
        guard count > 0, length > 0 else { return [.empty] }
        let size = max(length / count, 1)
        var pages: [ReaderPageRange] = []
        var start = 0
        while start < length, pages.count < count {
            let end = pages.count == count - 1 ? length : min(start + size, length)
            pages.append(ReaderPageRange(location: start, length: end - start))
            start = end
        }
        return pages
    }
}
