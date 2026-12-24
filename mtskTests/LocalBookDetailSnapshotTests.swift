import Foundation
import Testing
import UIKit
@testable import mtsk

@Suite("Local book detail snapshot")
struct LocalBookDetailSnapshotTests {
    private func makeBook(format: LocalBook.Format = .txt) -> LocalBook {
        LocalBook(
            id: "local-detail-test",
            title: "本地书",
            author: "作者",
            format: format,
            chapters: [
                .init(path: "chapters/0.html", title: "第一章"),
                .init(path: "chapters/1.html", title: "第二章")
            ],
            navigation: [],
            coverPath: nil,
            importedAt: Date(timeIntervalSince1970: 0)
        )
    }

    @Test func detailModelUsesLocalSourceMetadata() {
        let detail = makeBook().detailModel
        #expect(detail.sourceID == LocalBook.detailSourceID)
        #expect(detail.sourceName == "本地书籍")
        #expect(detail.displayTitle == "本地书")
        #expect(detail.author == "作者")
        #expect(detail.category == "TXT")
        #expect(detail.lastChapterTitle == "第二章")
    }

    @Test func matchedInfoUpdatesAuthorTagsIntroductionAndDetailModel() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let book = makeBook()
        try JSONEncoder().encode([book]).write(to: root.appendingPathComponent("library.json"))

        let worker = LocalBookLibraryWorker(rootURL: root)
        let updated = try await worker.updateInfo(
            id: book.id,
            author: "匹配作者",
            tags: ["玄幻", "冒险", "玄幻", " "],
            introduction: "匹配到的简介"
        )
        let saved = try #require(updated.first)
        #expect(saved.author == "匹配作者")
        #expect(saved.tags == ["玄幻", "冒险"])
        #expect(saved.introduction == "匹配到的简介")
        #expect(saved.detailModel.author == "匹配作者")
        #expect(saved.detailModel.desc == "匹配到的简介")
        #expect(saved.detailModel.category == "玄幻 · 冒险")

        let cleared = try await worker.updateInfo(id: book.id, author: "匹配作者", tags: nil, introduction: " \n")
        let clearedBook = try #require(cleared.first)
        #expect(clearedBook.tags == nil)
        #expect(clearedBook.introduction == nil)
        #expect(clearedBook.detailModel.category == "TXT")
    }

    @Test func updateInfoUpdatesTitleAndRejectsBlankTitle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let book = makeBook()
        try JSONEncoder().encode([book]).write(to: root.appendingPathComponent("library.json"))

        let worker = LocalBookLibraryWorker(rootURL: root)
        let updated = try await worker.updateInfo(
            id: book.id,
            title: "  新书名  ",
            author: "  新作者  ",
            tags: ["仙侠", "仙侠", " 完结 "],
            introduction: "手动填写的简介"
        )
        let saved = try #require(updated.first)
        #expect(saved.title == "新书名")
        #expect(saved.author == "新作者")
        #expect(saved.tags == ["仙侠", "完结"])
        #expect(saved.introduction == "手动填写的简介")

        do {
            _ = try await worker.updateInfo(id: book.id, title: "   ", author: "新作者", tags: nil, introduction: nil)
            Issue.record("Expected blank title to throw")
        } catch {
            #expect(error.localizedDescription.contains("书名不能为空"))
        }

        let cleared = try await worker.updateInfo(id: book.id, title: "新书名", author: "", tags: nil, introduction: " \n")
        let clearedBook = try #require(cleared.first)
        #expect(clearedBook.title == "新书名")
        #expect(clearedBook.author == "")
        #expect(clearedBook.tags == nil)
        #expect(clearedBook.introduction == nil)
    }

    @Test func infoEditorPreservesUntouchedMultiWordTagsAndAllowsPunctuationEditing() async throws {
        let original = ["Science Fiction", "科幻"]
        let initial = original.joined(separator: "、")
        #expect(LocalBookInfoEditorSheet.resolvedTags(input: initial, initialInput: initial, original: original) == original)
        #expect(LocalBookInfoEditorSheet.resolvedTags(input: "\(initial)、悬疑", initialInput: initial, original: original) == ["Science Fiction", "科幻", "悬疑"])
        #expect(LocalBookInfoEditorSheet.resolvedTags(input: "   ", initialInput: initial, original: original) == nil)

        var book = makeBook()
        book.tags = original
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try JSONEncoder().encode([book]).write(to: root.appendingPathComponent("library.json"))

        let worker = LocalBookLibraryWorker(rootURL: root)
        let keptTags = LocalBookInfoEditorSheet.resolvedTags(input: initial, initialInput: initial, original: book.tags)
        let updated = try await worker.updateInfo(id: book.id, title: "仅改书名", author: book.author, tags: keptTags, introduction: book.introduction)
        let saved = try #require(updated.first)
        #expect(saved.title == "仅改书名")
        #expect(saved.tags == ["Science Fiction", "科幻"])
    }

    @Test @MainActor func coverMatchSavesTogetherAndKeepsMissingFields() async throws {
        var book = makeBook()
        book.introduction = "原简介"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent(book.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try JSONEncoder().encode([book]).write(to: root.appendingPathComponent("library.json"))
        let cover = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 160)).pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 160))
        }
        #expect(LocalBookMatchedInfo(author: nil, category: " ", introduction: "") == nil)
        let info = try #require(LocalBookMatchedInfo(title: " 匹配书名 ", author: "新作者", category: "玄幻、冒险|玄幻", introduction: " "))
        let worker = LocalBookLibraryWorker(rootURL: root)
        _ = try await worker.edit(id: book.id, title: book.title, coverData: cover, removeCustomCover: false, matchedInfo: info)
        let reopened = try await LocalBookLibraryWorker(rootURL: root).load()
        let saved = try #require(reopened.first)
        let path = try #require(saved.customCoverPath)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(path).path))
        #expect(saved.title == "匹配书名")
        #expect(saved.author == "新作者")
        #expect(saved.tags == ["玄幻", "冒险"])
        #expect(saved.introduction == "原简介")
    }

    @Test func infoCandidatesKeepCoverlessItemsAndPrioritizeIntroductions() {
        let coverlessWithIntro = SearchBookItem(
            sourceID: "src-a", sourceName: "书源 A", sourceType: "text", weight: 0,
            bookName: "示例小说", author: "张三", detailUrl: "https://a.example/1",
            url: nil, cover: nil, desc: "这是一段完整的书源简介。", category: "玄幻",
            status: nil, lastChapterTitle: nil, wordCount: nil
        )
        let coverlessNoIntro = SearchBookItem(
            sourceID: "src-b", sourceName: "书源 B", sourceType: "text", weight: 0,
            bookName: "示例小说", author: "张三", detailUrl: "https://b.example/1",
            url: nil, cover: nil, desc: nil, category: "玄幻",
            status: nil, lastChapterTitle: nil, wordCount: nil
        )
        let coverOnly = SearchBookItem(
            sourceID: "src-c", sourceName: "书源 C", sourceType: "text", weight: 0,
            bookName: "示例小说", author: "张三", detailUrl: "https://c.example/1",
            url: nil, cover: "https://c.example/cover.jpg", desc: nil, category: "玄幻",
            status: nil, lastChapterTitle: nil, wordCount: nil
        )
        let coverMode = SearchBookCoversUseCase.makeCoverCandidates(
            from: [coverlessWithIntro, coverlessNoIntro, coverOnly],
            preferredTitle: "示例小说",
            preferredAuthor: "张三",
            includeDifferentAuthor: false,
            requiresCover: true
        )
        #expect(coverMode.map(\.sourceID) == ["src-c"])

        let infoMode = SearchBookCoversUseCase.makeCoverCandidates(
            from: [coverlessNoIntro, coverlessWithIntro, coverOnly],
            preferredTitle: "示例小说",
            preferredAuthor: "张三",
            includeDifferentAuthor: false,
            requiresCover: false
        )
        #expect(infoMode.count == 3)
        #expect(infoMode.first?.sourceID == "src-a")
        #expect(infoMode.first?.rawCoverURL == "")
    }

    @Test func introductionSurvivesReloadAndCanBeCleared() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var book = makeBook()
        book.chapterIndex = 1
        book.customCoverPath = "custom-cover-test.jpg"
        let legacy = try JSONEncoder().encode([book])
        #expect(!String(decoding: legacy, as: UTF8.self).contains("\"introduction\""))
        try legacy.write(to: root.appendingPathComponent("library.json"))

        let worker = LocalBookLibraryWorker(rootURL: root)
        let text = "　　第一段。\n\n第二段📖"
        _ = try await worker.updateIntroduction(id: book.id, text: text)
        let reopened = LocalBookLibraryWorker(rootURL: root)
        let books = try await reopened.load()
        let saved = try #require(books.first)
        #expect(saved.detailModel.desc == text)
        #expect(SearchBookItem.localBook(saved).desc == text)
        let cleared = try await reopened.updateIntroduction(id: book.id, text: " \n　")
        #expect(cleared == [book])
    }

    @Test func detailChaptersKeepReaderOrderAndPaths() {
        let chapters = makeBook().detailChapters
        #expect(chapters.count == 2)
        #expect(chapters.map(\.url) == ["chapters/0.html", "chapters/1.html"])
        #expect(chapters.map(\.index) == [0, 1])
    }

    @Test func epubProgressPrefersExactAnchorThenFirstLinkInDocument() {
        var book = makeBook(format: .epub)
        book.navigation = [.init(path: "chapters/1.html#a", title: "上篇"),
                           .init(path: "chapters/1.html#b", title: "下篇")]
        book.chapterIndex = 1
        book.lastResourcePath = "chapters/1.html#b"
        #expect(book.detailProgressEntry?.chapterTitle == "下篇")
        #expect(book.detailProgressEntry?.chapterURL == "chapters/1.html#b")
        book.lastResourcePath = nil
        #expect(book.detailProgressEntry?.chapterURL == "chapters/1.html#a")
    }

    @Test @MainActor func pdfCatalogUsesOriginalFileWhenImportedChaptersAreEmpty() throws {
        var book = makeBook(format: .pdf)
        book.chapters = []
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(LocalBookReaderView.pdfCatalog(for: book, in: root) == nil)
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 100, height: 100))
        try renderer.writePDF(to: root.appendingPathComponent("original.pdf")) { context in
            context.beginPage()
            context.beginPage()
        }
        let pages = try #require(LocalBookReaderView.pdfCatalog(for: book, in: root))
        #expect(pages.map(\.index) == [0, 1])
        #expect(pages.map(\.url) == ["pdf-page-0", "pdf-page-1"])
        book.chapterIndex = 1
        #expect(book.detailProgressEntry?.chapterURL == pages.last?.url)
    }

    @Test func unreadLocalBookHasNoProgressEntry() {
        let book = makeBook()
        #expect(book.detailProgressEntry == nil)
    }

    @Test func detailProgressUsesCurrentChapterAndLocalBookID() {
        var book = makeBook()
        book.chapterIndex = 1
        book.progression = 0.5
        book.lastReadAt = Date(timeIntervalSince1970: 100)

        let progress = book.detailProgressEntry
        #expect(progress?.bookID == "local-book::local-detail-test")
        #expect(progress?.chapterURL == "chapters/1.html")
        #expect(progress?.chapterTitle == "第二章")
        #expect(progress?.offset == 0.5)
        #expect(progress?.isInBookshelf == true)
    }

    @Test func localSearchItemCarriesTitleAuthorAndFormat() {
        let item = SearchBookItem.localBook(makeBook())
        #expect(item.sourceID == LocalBook.detailSourceID)
        #expect(item.bookName == "本地书")
        #expect(item.author == "作者")
        #expect(item.category == "TXT")
    }
}
