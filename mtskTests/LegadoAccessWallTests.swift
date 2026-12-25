import Foundation
import XCTest
@testable import mtsk

final class LegadoAccessWallTests: XCTestCase {
    func testShortLoginNoticeIsStillBlocked() {
        let notice = "该站点需要登录后才能访问，请先完成登录验证。"
        XCTAssertEqual(
            LegadoContentPostProcessor.accessWallKind(in: notice, readableContent: notice),
            .login
        )
    }

    func testLongChapterMentioningLoginAfterIsNotBlocked() {
        // 复现：完整章节正文里出现「下次登录后存活」被误判登录墙。
        let chapter = "增加自己下次登录后存活的概率。" + String(repeating: "正文内容继续展开。", count: 80)
        XCTAssertNil(
            LegadoContentPostProcessor.accessWallKind(in: chapter, readableContent: chapter)
        )
    }

    func testLongChapterMentioningPaidChapterIsNotBlocked() {
        let chapter = "作者的话：后面是付费章节。" + String(repeating: "正文内容继续展开。", count: 80)
        XCTAssertNil(
            LegadoContentPostProcessor.accessWallKind(in: chapter, readableContent: chapter)
        )
    }

    func testShortPaymentNoticeIsStillBlocked() {
        let notice = "这是付费章节，请购买本章后继续阅读。"
        XCTAssertEqual(
            LegadoContentPostProcessor.accessWallKind(in: notice, readableContent: notice),
            .payment
        )
    }

    func testImageDataDoesNotInflateReadableLength() {
        // 短墙面后面挂一张大图（评论卡 SVG data URI）不能靠数据长度绕过拦截。
        let notice = "请登录后阅读。<img src=\"data:image/svg+xml;base64,"
            + String(repeating: "QUJD", count: 500)
            + "\">"
        XCTAssertEqual(
            LegadoContentPostProcessor.accessWallKind(in: notice, readableContent: notice),
            .login
        )
    }

    func testLongPreviewWithLoginPromptIsStillBlocked() {
        // 反例：长预览尾部独立提示仍判登录墙，保留入口且不缓存为完整章。
        let preview = String(repeating: "正文内容继续展开。", count: 80)
            + "\n请登录后继续阅读。"
        XCTAssertEqual(
            LegadoContentPostProcessor.accessWallKind(in: preview, readableContent: preview),
            .login
        )
    }

    func testLongPreviewWithPaymentPromptIsStillBlocked() {
        let preview = String(repeating: "正文内容继续展开。", count: 80)
            + "\n本章为付费章节，请购买本章后继续阅读。"
        XCTAssertEqual(
            LegadoContentPostProcessor.accessWallKind(in: preview, readableContent: preview),
            .payment
        )
    }

    func testLongPreviewPromptAppendedToLastParagraphIsBlocked() {
        // 提示与预览同段、只以句号分隔时同样命中。
        let preview = String(repeating: "正文内容继续展开。", count: 80)
            + "请登录后继续阅读。"
        XCTAssertEqual(
            LegadoContentPostProcessor.accessWallKind(in: preview, readableContent: preview),
            .login
        )
    }

    func testThresholdBoundary() {
        let threshold = LegadoContentPostProcessor.accessWallLongContentThreshold
        let justBelow = "登录后" + String(repeating: "字", count: threshold - 4)
        let atThreshold = "登录后" + String(repeating: "字", count: threshold - 3)
        XCTAssertEqual(
            LegadoContentPostProcessor.accessWallKind(in: justBelow, readableContent: justBelow),
            .login
        )
        XCTAssertNil(
            LegadoContentPostProcessor.accessWallKind(in: atThreshold, readableContent: atThreshold)
        )
    }
}

// MARK: - 登录后重新读取回归

extension LegadoAccessWallTests {
    /// 长预览判墙抛错后不落缓存；登录后重新读取取到完整正文
    /// （含叙述句「登录后存活」）并缓存，再开走缓存不再请求。
    func testBlockedLongPreviewIsNotCachedAndRereadAfterLoginFetchesFullChapter() async throws {
        let alias = "accesswall-reread-test"
        let chapterURL = "https://accesswall.example/chapter/348"
        let runner = AccessWallRunnerStub()
        let cache = AccessWallCacheStub()
        let useCase = FetchChapterContentUseCase(
            environment: .current,
            sourceRepository: AccessWallSourceRepoStub(source: Self.makeAccessWallSource(alias: alias)),
            cacheRepository: cache,
            runner: runner,
            contentCleaner: ContentCleaner()
        )

        // 未登录：长预览尾部有登录提示，判墙抛错，预览不缓存。
        do {
            _ = try await useCase.execute(
                sourceID: alias, chapterURL: chapterURL, prepareDisplayRichText: false
            )
            XCTFail("长预览应判登录墙抛错")
        } catch let error as ReaderError {
            guard case .sourceBlocked = error else {
                XCTFail("应为 sourceBlocked，实际 \(error)")
                return
            }
        }
        let savedAfterBlocked = await cache.savedCount
        XCTAssertEqual(savedAfterBlocked, 0, "预览不得作为完整章节缓存")

        // 登录后重新读取：服务端给完整正文，叙述句不再误判，并落缓存。
        await runner.setLoggedIn(true)
        let (full, _) = try await useCase.execute(
            sourceID: alias, chapterURL: chapterURL, prepareDisplayRichText: false
        )
        XCTAssertTrue(full.cleanContent.contains("下次登录后存活"))
        let savedAfterLogin = await cache.savedCount
        XCTAssertEqual(savedAfterLogin, 1)

        // 再开命中完整正文缓存，不再请求服务端。
        let (cached, report) = try await useCase.execute(
            sourceID: alias, chapterURL: chapterURL, prepareDisplayRichText: false
        )
        XCTAssertEqual(report.runtimeEngine, "cache")
        XCTAssertTrue(cached.cleanContent.contains("下次登录后存活"))
        let calls = await runner.contentCalls
        XCTAssertEqual(calls, 2, "缓存命中不应再请求")
    }

    private static func makeAccessWallSource(alias: String) -> StoredSource {
        let action = SourceAction(
            actionID: "chapterContent", parserID: "Legado", host: nil, httpHeaders: nil, validConfig: nil,
            responseFormatType: "json", responseDecryptType: nil, jsParser: nil, requestInfo: "",
            list: nil, bookName: nil, title: nil, detailUrl: nil, url: nil, author: nil, cover: nil,
            desc: nil, cat: nil, status: nil, lastChapterTitle: nil, updateTime: nil, chapterListUrl: nil,
            content: nil, nextPageUrl: nil, moreKeys: nil
        )
        let normalizedAction = NormalizedSourceAction(
            actionID: "chapterContent", parserID: "Legado", host: "", httpHeaders: [:], validConfig: nil,
            responseFormatType: "json", responseDecryptType: nil, jsParser: nil, requestInfo: "",
            list: nil, bookName: nil, title: nil, detailUrl: nil, url: nil, author: nil, cover: nil,
            desc: nil, cat: nil, status: nil, lastChapterTitle: nil, updateTime: nil, chapterListUrl: nil,
            content: nil, nextPageUrl: nil, moreKeys: [:]
        )
        let bookSource = BookSource(
            sourceName: "登录墙测试源", sourceUrl: "https://accesswall.example", sourceGroup: nil,
            sourceType: "text", enable: 1, weight: "0", miniAppVersion: nil, lastModifyTime: nil,
            httpHeaders: nil, searchBook: action, bookDetail: action, chapterList: action,
            chapterContent: action, bookWorld: nil, legadoSource: nil, loginUrl: nil
        )
        let normalized = NormalizedBookSource(
            alias: alias, sourceName: "登录墙测试源", sourceUrl: "https://accesswall.example",
            sourceType: "text", isEnabled: true, weight: 0, miniAppVersion: nil, lastModifyTime: nil,
            httpHeaders: [:], searchBook: normalizedAction, bookDetail: normalizedAction,
            chapterList: normalizedAction, chapterContent: normalizedAction, bookWorld: [:],
            ruleEngine: "legado", legadoSource: nil
        )
        return StoredSource(
            alias: alias, rawJSON: "{}", importedAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000), source: bookSource, normalized: normalized
        )
    }
}

/// 模拟 LegadoSourceActionRunner 的判墙抛错：源带登录入口时，
/// accessWallKind 命中即抛 sourceBlocked，正文不交付。
private actor AccessWallRunnerStub: SourceActionRunning {
    private var loggedIn = false
    private(set) var contentCalls = 0

    func setLoggedIn(_ value: Bool) { loggedIn = value }

    func runChapterContent(
        source: NormalizedBookSource, inputURL: String, maxPageCount: Int,
        nextChapterURL: String?, chapterTitle: String?, book: [String: String]
    ) async throws -> (ChapterContentModel, SourceRunReport) {
        contentCalls += 1
        let body: String
        // 各段不同，避免正文去重将长章节压缩成单行。
        let paragraphs = (1...30).map { "第\($0)段，少年沿着长街缓步前行，雾气在巷口慢慢散开，远处传来钟楼的报时声。" }.joined(separator: "\n")
        if loggedIn {
            body = "增加自己下次登录后存活的概率。\n" + paragraphs
        } else {
            body = paragraphs
                + "\n请登录后继续阅读。"
        }
        if LegadoContentPostProcessor.accessWallKind(in: body, readableContent: body) != nil {
            throw ReaderError.sourceBlocked("需要登录后才能读取。loginUrl=https://accesswall.example/login，loginUi=available")
        }
        let content = ChapterContentModel(
            sourceID: source.alias, title: "第348章", rawContent: body,
            cleanContent: body, nextPageUrl: nil, finalURL: inputURL
        )
        let report = SourceRunReport(
            sourceID: source.alias, sourceName: source.sourceName, actionID: "chapterContent",
            success: true, runtimeEngine: "legado", requestURL: inputURL, message: nil, elapsedMs: 5
        )
        return (content, report)
    }

    func runSearch(source: NormalizedBookSource, keyword: String, page: Int) async throws -> ([SearchBookItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runBookWorld(
        source: NormalizedBookSource, category: String, filterKey: String?, filterValue: String?,
        extraFilters: [String: String], actionOverride: NormalizedSourceAction?, pageIndex: Int
    ) async throws -> ([SearchBookItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runBookDetail(source: NormalizedBookSource, inputURL: String, book: [String: String]) async throws -> (BookDetailModel, SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runChapterList(source: NormalizedBookSource, inputURL: String, book: [String: String], runPreUpdateJs: Bool) async throws -> ([ChapterItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runChapterReviews(source: NormalizedBookSource, chapterURL: String, title: String?, nextChapterURL: String?) async throws -> ([LegadoChapterReviewItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }
}

private actor AccessWallCacheStub: CacheRepositoryProtocol {
    private var entries: [String: ChapterCacheEntry] = [:]
    private(set) var savedCount = 0

    func fetch(sourceID: String, chapterURL: String) async throws -> ChapterCacheEntry? {
        entries["\(sourceID)::\(chapterURL)"]
    }

    func cachedChapterIDs(sourceID: String, chapterIDs: [String]) async throws -> Set<String> { [] }

    func save(_ entry: ChapterCacheEntry) async throws {
        savedCount += 1
        entries["\(entry.sourceID)::\(entry.chapterURL)"] = entry
    }

    func remove(sourceID: String, chapterURL: String) async throws {
        entries.removeValue(forKey: "\(sourceID)::\(chapterURL)")
    }

    func fetchChapterList(sourceID: String, chapterListURL: String) async throws -> ChapterListCacheEntry? { nil }

    func saveChapterList(_ entry: ChapterListCacheEntry) async throws {}
}

private actor AccessWallSourceRepoStub: SourceRepositoryProtocol {
    private let source: StoredSource
    init(source: StoredSource) { self.source = source }

    func upsert(_ storedSource: StoredSource) async throws -> Bool { true }
    func fetchAll() async throws -> [StoredSource] { [source] }
    func fetchEnabled() async throws -> [StoredSource] { [source] }
    func fetchEnabledForExecution() async throws -> [StoredSource] { [source] }
    func fetchSource(alias: String) async throws -> StoredSource? {
        alias == source.alias ? source : nil
    }
    func resolveExecutionSource(alias: String) async throws -> StoredSource? {
        alias == source.alias ? source : nil
    }
    func disableSource(_ alias: String) async throws {}
    func deleteSource(_ alias: String) async throws {}
}
