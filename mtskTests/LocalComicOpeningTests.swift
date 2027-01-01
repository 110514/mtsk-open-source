import Foundation
import Testing
@testable import mtsk

@Suite("Local comic opening")
struct LocalComicOpeningTests {
    @Test func openingChapterKeepsItsAnchorWhenEarlierPagesAreIndexed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let chapters = (0..<3).map { LocalBook.Chapter(path: "chapter\($0).xhtml", title: "第 \($0 + 1) 章") }
        let book = LocalBook(id: "local-comic-fixture", title: "漫画", author: "", format: .epub, chapters: chapters,
                             navigation: [], coverPath: nil, importedAt: Date())
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAAAAAC4HznGAAAAEElEQVR4nGNwaDjA4NBwAAALCAMBMi86bAAAAABJRU5ErkJggg=="))
        try png.write(to: root.appendingPathComponent("page.png"))
        for (index, chapter) in chapters.enumerated() {
            // Repeated image references still occupy distinct positions.
            let images = String(repeating: "<img src=\"page.png\"/>", count: index == 0 ? 1 : (index == 1 ? 0 : 2))
            try "<html><body>\(images)</body></html>".write(to: root.appendingPathComponent(chapter.path), atomically: true, encoding: .utf8)
        }

        let opening = LocalComicPages.openingIndex(book, root: root, chapter: 1)
        #expect(opening.scannedChapters == Set([1, 2]))
        #expect(opening.firstPages.map(\.anchor) == [.init(chapter: 2, image: 0), .init(chapter: 2, image: 1)])
        #expect(opening.firstPages.map(\.aspectRatio) == [1.5, 1.5])
        let anchor = try #require(opening.firstPages.last?.anchor)
        let indexed = LocalComicPages.pages(book, root: root, opening: opening)
        #expect(indexed.map(\.id) == [0, 1, 2])
        #expect(indexed.map(\.anchor) == [.init(chapter: 0, image: 0), .init(chapter: 2, image: 0), anchor])
        #expect(indexed[LocalComicPages.restoredPage(in: indexed, chapter: 2, progression: 1)].anchor == anchor)
        #expect(LocalComicPages.cachedPages(book, root: root) == indexed)

        var catalogChanged = book
        catalogChanged.chapters.reverse()
        #expect(LocalComicPages.cachedPages(catalogChanged, root: root) == nil)
    }

    @Test func displayBudgetFitsWidthAndCapsExtremeLongPages() {
        let portrait = LocalComicPages.displayPixelSize(width: 400, scale: 3, aspectRatio: 0.75)
        #expect(portrait.width == 1200)
        #expect(portrait.height == 1600)

        let long = LocalComicPages.displayPixelSize(width: 400, scale: 3, aspectRatio: 0.1)
        #expect(long.height == 4096)
        #expect(long.width == 409)
        let square = LocalComicPages.displayPixelSize(width: 1000, scale: 3, aspectRatio: 1)
        #expect(square.width == 2048)
        #expect(square.height == 2048)
    }
}
