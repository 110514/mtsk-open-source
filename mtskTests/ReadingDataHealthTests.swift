import Testing
@testable import mtsk

@Suite("ReadingDataHealth book root URL classification")
struct ReadingDataHealthTests {
    @Test func chapterPathsAreNotClassifiedAsBookRootURLs() {
        let chapterURLs = [
            "https://example.com/123/456.html",
            "https://example.com/123/456",
            "https://example.com/chapter/123",
            "https://example.com/chap/456.html",
            "https://example.com/read/99",
            "https://example.com/section/12/34",
            "https://example.com/book/123/456"
        ]
        for url in chapterURLs {
            #expect(!ReadingDataHealth.looksLikeBookRootURL(url), "Expected chapter URL not to match book root: \(url)")
        }
    }

    @Test func bookRootAndCatalogURLsStillMatch() {
        let rootURLs = [
            "https://example.com/book/123",
            "https://example.com/novel/456.html",
            "https://example.com/read/book/123",
            "https://example.com/read/book/123/catalog",
            "https://example.com/123",
            "https://example.com/book/123/catalog",
            "https://www.example.com/123_456/index.html"
        ]
        for url in rootURLs {
            #expect(ReadingDataHealth.looksLikeBookRootURL(url), "Expected book root URL to match: \(url)")
        }
    }
}
