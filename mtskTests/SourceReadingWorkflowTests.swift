import Foundation
import XCTest
@testable import mtsk

/// Isolated database. A scripted runner captures the inputs to each stage.
/// The format fixtures also run the real importer, router and parsers offline.
final class SourceReadingWorkflowTests: XCTestCase {
    @MainActor
    private func withSource(payload: String? = nil, _ exercise: (DependencyContainer, StoredSource) async throws -> Void) async throws {
        let file = "source-workflow-\(UUID().uuidString).sqlite"
        let dir = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
            .appendingPathComponent("mtsk")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(file + suffix))
            }
        }
        let container = DependencyContainer(databaseFilename: file)
        let json = """
        [{"bookSourceName":"离线样例","bookSourceUrl":"https://workflow.example","enabled":true,
          "searchUrl":"https://workflow.example/search?q={{key}}",
          "ruleSearch":{"bookList":".item","name":"a@text","bookUrl":"a@href"},
          "enabledExplore":true,"exploreUrl":"推荐::https://workflow.example/list",
          "ruleExplore":{"bookList":".item","name":"a@text","bookUrl":"a@href"},
          "ruleToc":{"chapterList":".item","chapterName":"a@text","chapterUrl":"a@href"},
          "ruleContent":{"content":".body@text"}}]
        """
        do {
            _ = try await container.importSourcesUseCase.execute(rawJSON: payload ?? json)
            let sources = try await container.sourceRepository.fetchAll()
            try await exercise(container, XCTUnwrap(sources.first))
        } catch {
            await container.database.closeForAppReset()
            throw error
        }
        await container.database.closeForAppReset()
    }

    @MainActor
    private func debug(_ key: String, container: DependencyContainer, source: StoredSource,
                       runner: SourceActionRunning) async throws -> [String] {
        let socket = WorkflowSocket()
        let session = LegadoSourceDebugSession(connection: socket, repository: container.sourceRepository,
                                               workflow: .init(runner: runner), logger: nil)
        let payload = try JSONEncoder().encode(["key": key, "tag": source.alias])
        session.handle(String(decoding: payload, as: UTF8.self))
        await fulfillment(of: [socket.closed], timeout: 5)
        return socket.messages
    }

    @MainActor
    func testSameChapterAndVariablesAcrossCheckReplayDebugAndReader() async throws {
        try await withSource { container, source in
            let runner = WorkflowRunner()
            let repo = container.sourceRepository
            let result = try await SourceCheckService(sourceRepository: repo, workflow: .init(runner: runner),
                                                      options: .init(mode: .reading)).check(source: source)
            XCTAssertEqual(result.outcome, .success)
            let replay = try await ReplaySourceWorkflowUseCase(sourceRepository: repo, workflow: .init(runner: runner))
                .execute(sourceAlias: source.alias, keyword: "样例")
            XCTAssertNil(replay.diagnostics.firstFailureStage)
            let messages = try await debug("样例", container: container, source: source, runner: runner)
            XCTAssertTrue(messages.contains { $0.contains("调试完成") })
            let fetch = FetchChapterContentUseCase(environment: .current, sourceRepository: repo,
                cacheRepository: container.cacheRepository, runner: runner, contentCleaner: ContentCleaner())
            _ = try await fetch.execute(sourceID: source.alias, chapterURL: WorkflowRunner.first,
                nextChapterURL: WorkflowRunner.second, chapterTitle: "第一章",
                bookContext: ["bookUrl": WorkflowRunner.book, "chapterBaseUrl": WorkflowRunner.base,
                              "tocHtml": "目录数据"], chapterVariables: ["value": "42"], prepareDisplayRichText: false)
            let calls = await runner.calls
            XCTAssertEqual(calls.count, 4)
            for call in calls {
                XCTAssertEqual(call.url, "https://workflow.example/c/1?q=%20")
                XCTAssertEqual(call.next, "https://workflow.example/c/2?q=%20")
                XCTAssertEqual(call.pages, AppEnvironment.current.maxChapterPageCount)
                XCTAssertEqual(call.variables, ["value": "42"])
                XCTAssertEqual(call.book["chapterBaseUrl"], WorkflowRunner.base)
                XCTAssertEqual(call.book["bookUrl"], WorkflowRunner.book)
                XCTAssertEqual(call.book["tocHtml"], "目录数据")
            }
            let detailRequests = await runner.detailRequests
            XCTAssertEqual(detailRequests, Array(repeating: WorkflowRunner.request, count: 3))
        }
    }

    @MainActor
    func testNonemptyNavigationIsNotAChapter() async throws {
        try await withSource { container, source in
            let runner = WorkflowRunner(body: "下一页", toc: WorkflowRunner.toc)
            let repo = container.sourceRepository
            let check = try await SourceCheckService(sourceRepository: repo, workflow: .init(runner: runner),
                                                     options: .init(mode: .reading)).check(source: source)
            XCTAssertEqual(check.outcome, .fail)
            let replay = try await ReplaySourceWorkflowUseCase(sourceRepository: repo, workflow: .init(runner: runner))
                .execute(sourceAlias: source.alias, keyword: "样例")
            XCTAssertEqual(replay.diagnostics.firstFailureStage, "content")
            let messages = try await debug("--" + WorkflowRunner.first, container: container, source: source, runner: runner)
            XCTAssertFalse(messages.contains { $0.contains("调试完成") })
            let fetch = FetchChapterContentUseCase(environment: .current, sourceRepository: repo,
                cacheRepository: container.cacheRepository, runner: runner, contentCleaner: ContentCleaner())
            do {
                _ = try await fetch.execute(sourceID: source.alias, chapterURL: WorkflowRunner.first)
                XCTFail("导航文案不能进入正文缓存")
            } catch ReaderError.parserFailure { }
        }
    }

    @MainActor
    func testQuickStopsAtSearchAndFullAlsoRunsDiscovery() async throws {
        try await withSource { container, source in
            let runner = WorkflowRunner()
            let repo = container.sourceRepository
            let quick = try await SourceCheckService(sourceRepository: repo, workflow: .init(runner: runner),
                                                     options: .init(mode: .quick)).check(source: source)
            XCTAssertEqual(quick.outcome, .success)
            let count = await runner.calls.count
            XCTAssertEqual(count, 0)
            let full = try await SourceCheckService(sourceRepository: repo, workflow: .init(runner: runner)).check(source: source)
            XCTAssertEqual(full.outcome, .success)
            let calls = await runner.calls
            XCTAssertEqual(calls.count, 2)
        }
    }

    @MainActor
    func testCancellationNeverDisablesOrRewritesSource() async throws {
        try await withSource { container, source in
            let repo = container.sourceRepository
            let workflow = SourceReadingWorkflow(runner: WorkflowRunner(cancelSearch: true))
            let check = await SourceCheckService(sourceRepository: repo, workflow: workflow)
                .checkAndUpdate(source: source, autoDisable: true)
            XCTAssertEqual(check.outcome, .cancelled)
            XCTAssertNil(check.failureGroup)
            let stored = try await repo.fetchSource(alias: source.alias)
            XCTAssertEqual(stored?.source.sourceGroup, source.source.sourceGroup)
            XCTAssertEqual(stored?.source.enable, source.source.enable)
            do {
                _ = try await ReplaySourceWorkflowUseCase(sourceRepository: repo, workflow: workflow)
                    .execute(sourceAlias: source.alias, keyword: "样例")
                XCTFail("回放取消不应生成书源失效报告")
            } catch is CancellationError { }
        }
    }

    @MainActor
    func testAccessRestrictionsDoNotDisableSourcesOrPassAsContent() async throws {
        try await withSource { container, source in
            let repo = container.sourceRepository
            for (action, status) in [("search", 401), ("detail", 403), ("list", 429), ("content", 401)] {
                let workflow = SourceReadingWorkflow(runner: WorkflowRunner(restriction: (action, status)))
                let check = await SourceCheckService(sourceRepository: repo, workflow: workflow)
                    .checkAndUpdate(source: source, autoDisable: true)
                XCTAssertEqual(check.outcome, .blocked, action)
                let stages = ["search": "search", "detail": "search.detail", "list": "search.chapterList",
                              "content": "search.chapterContent"]
                XCTAssertEqual(check.stages.last?.stage, stages[action])
                XCTAssertEqual(check.stages.last?.outcome, .blocked)
                XCTAssertEqual(check.failureGroup, "访问受限")
                XCTAssertNotEqual(check.didAutoDisable, true)
                let replay = try await ReplaySourceWorkflowUseCase(sourceRepository: repo, workflow: workflow)
                    .execute(sourceAlias: source.alias, keyword: "样例")
                XCTAssertEqual(replay.diagnostics.firstFailureStage, action)
                XCTAssertEqual(replay.diagnostics.firstFailureCategory, .externalBlocked)
                XCTAssertEqual(replay.overallOutcome, .blocked)
                XCTAssertEqual(replay.diagnostics.firstFailureGroup, "访问受限")
                XCTAssertEqual(replay.diagnostics.blockedStages, [action])
                XCTAssertEqual(replay.diagnostics.failedStages, [action])
                let later = replay.stages.drop(while: { $0.stage != action }).dropFirst()
                XCTAssertTrue(later.allSatisfy { $0.outcome == .skipped && $0.failureGroup == nil })
            }
            let stored = try await repo.fetchSource(alias: source.alias)
            XCTAssertEqual(stored?.source.sourceGroup, source.source.sourceGroup)
            XCTAssertEqual(stored?.source.enable, source.source.enable)
        }
    }

    @MainActor
    func testVolumeOnlyCatalogStopsBeforeContent() async throws {
        try await withSource { container, source in
            let runner = WorkflowRunner(onlyVolume: true)
            let workflow = SourceReadingWorkflow(runner: runner)
            let checker = SourceCheckService(sourceRepository: container.sourceRepository,
                                             workflow: workflow, options: .init(mode: .reading))
            let check = try await checker.check(source: source)
            XCTAssertEqual(check.outcome, .fail)
            XCTAssertEqual(check.stages.last?.stage, "search.chapterList")
            let replay = try await ReplaySourceWorkflowUseCase(sourceRepository: container.sourceRepository, workflow: workflow)
                .execute(sourceAlias: source.alias, keyword: "样例")
            XCTAssertEqual(replay.diagnostics.firstFailureStage, "list")
            XCTAssertEqual(replay.diagnostics.failedStages, ["list"])
            XCTAssertEqual(replay.stages.last?.outcome, .skipped)
            let messages = try await debug("++" + WorkflowRunner.toc, container: container, source: source, runner: runner)
            XCTAssertTrue(messages.contains { $0.contains("目录为空") })
            let calls = await runner.calls
            XCTAssertTrue(calls.isEmpty)
        }
    }

    func testLegadoDiscoveryResolvesMenuOnceAndPreservesDirectRequests() {
        let request = "https://[2001:db8::1]/explore?filter=a::b"
        let menu = "热门::https://workflow.example/hot\n推荐::\(request)"
        XCTAssertEqual(LegadoSourceAdapter.parseExploreKinds(exploreURL: menu)?.last?.url, request)
        XCTAssertEqual(LegadoSourceActionRunner.resolvedLineStyleExploreURL(menu, category: "推荐"), request)
        for url in [request, "https://workflow.example/explore?filter=a::b", "/explore?filter=a::b",
                    "@js:'https://workflow.example/list?q=a::b'"] {
            XCTAssertNil(LegadoSourceAdapter.parseExploreKinds(exploreURL: url))
            XCTAssertEqual(LegadoSourceActionRunner.resolvedLineStyleExploreURL(url, category: "推荐"), url)
        }
    }

    @MainActor
    func testDebugUsesConfiguredDiscoveryKeyAndPreservesColonsInDirectURLs() async throws {
        try await withSource { container, source in
            let runner = WorkflowRunner()
            let action = try XCTUnwrap(source.normalized.bookWorld.first)
            let commands = ["推荐::https://workflow.example/list",
                            "++https://workflow.example/toc?id=a::b",
                            "--https://workflow.example/page?id=x::y"]
            for command in commands {
                let messages = try await debug(command, container: container, source: source, runner: runner)
                XCTAssertTrue(messages.contains { $0.contains("调试完成") }, command)
            }
            let discovery = await runner.discoveryKeys
            XCTAssertEqual(discovery, [action.key])
            let catalogs = await runner.catalogURLs
            XCTAssertEqual(catalogs.last, "https://workflow.example/toc?id=a::b")
            let calls = await runner.calls
            XCTAssertEqual(calls.last?.url, "https://workflow.example/page?id=x::y")
        }
    }

    @MainActor
    func testDebugCanStartAtDiscoveryDetailCatalogOrContent() async throws {
        try await withSource { container, source in
            let runner = WorkflowRunner()
            for key in ["推荐::https://workflow.example/list", WorkflowRunner.book,
                        "++" + WorkflowRunner.toc, "--" + WorkflowRunner.first] {
                let messages = try await debug(key, container: container, source: source, runner: runner)
                XCTAssertTrue(messages.contains { $0.contains("调试完成") }, key)
            }
            let calls = await runner.calls
            XCTAssertEqual(calls.count, 4)
            for call in calls.dropLast() {
                XCTAssertEqual(call.variables, ["value": "42"])
                XCTAssertEqual(call.next, "https://workflow.example/c/2?q=%20")
            }
            let direct = try XCTUnwrap(calls.last)
            XCTAssertTrue(direct.variables.isEmpty)
            XCTAssertNil(direct.next)
            XCTAssertEqual(direct.url, "https://workflow.example/c/1?q=%20")
        }
    }

    // Exercise the production importer, source router and actual engines with fixed local data.
    @MainActor
    private func verifySource(_ json: String, keyword: String, expected: String) async throws {
        try await withSource(payload: json) { container, source in
            let checker = SourceCheckService(sourceRepository: container.sourceRepository,
                workflow: .init(runner: container.jsSourceAwareRunner, cacheRepository: container.cacheRepository),
                defaultKeyword: keyword, options: .init(mode: .reading))
            let result = try await checker.check(source: source)
            XCTAssertEqual(result.outcome, .success, "\(result.stages)")
            let report = try await container.replaySourceWorkflowUseCase.execute(sourceAlias: source.alias, keyword: keyword)
            XCTAssertNil(report.diagnostics.firstFailureStage, "\(report.stages.compactMap(\.message))")
            let messages = try await debug(keyword, container: container, source: source, runner: container.jsSourceAwareRunner)
            XCTAssertTrue(messages.contains { $0.contains("调试完成") }, "\(messages.last ?? "")")

            let cached = try await container.cacheRepository.fetchAll(limit: 1)
            XCTAssertTrue(cached.isEmpty, "检测及调试不能预先写入阅读缓存")
            let (books, searchRun) = try await container.searchBooksUseCase.executeSingleSource(
                sourceID: source.alias, keyword: keyword)
            XCTAssertEqual(searchRun.runtimeEngine, report.stages.first?.report?.runtimeEngine)

            // Enter from the actual detail screen model. This exercises UI context
            // construction independently of the book context assembled by probes.
            let detail = BookDetailViewModel(
                item: try XCTUnwrap(books.first),
                searchBooksUseCase: container.searchBooksUseCase,
                fetchBookDetailUseCase: container.fetchBookDetailUseCase,
                fetchChapterListUseCase: container.fetchChapterListUseCase,
                fetchChapterContentUseCase: container.fetchChapterContentUseCase,
                saveReadingProgressUseCase: container.saveReadingProgressUseCase,
                progressRepository: container.progressRepository,
                bookExtraRepository: container.bookExtraRepository,
                removeBookFromBookshelfUseCase: container.removeBookFromBookshelfUseCase,
                sourceRepository: container.sourceRepository,
                commitPreparedSourceSwitchUseCase: container.commitPreparedSourceSwitchUseCase
            )
            await detail.load()
            XCTAssertNotNil(detail.detail, detail.errorMessage ?? "")
            let opened = await detail.makeReaderViewModel()
            let reader = try XCTUnwrap(opened, detail.errorMessage ?? "")
            defer { reader.cancelReaderLoads() }
            await reader.load()
            let content = try XCTUnwrap(reader.content, reader.errorMessage ?? "")
            XCTAssertTrue(content.cleanContent.contains(expected))
            XCTAssertEqual(reader.currentChapter.url, report.stages.first { $0.stage == "list" }?.metrics?.firstURL)
            XCTAssertEqual(report.stages.last?.metrics?.contentLength,
                           content.cleanContent.trimmingCharacters(in: .whitespacesAndNewlines).count)
        }
    }

    #if DEBUG
    @MainActor
    func testJSParagraphFixtureSharesChapterContextAndLoadsOnDemand() async throws {
        try await withSource(payload: C15ReadingFlowFixture.jsParagraphSource) { container, source in
            let runner = container.jsSourceAwareRunner
            let provider = try XCTUnwrap(runner.paragraphProvider(source.normalized))
            let book = ["bookUrl":"https://c15-reading-flow.example/book"]
            let (chapters, _) = try await runner.runChapterList(source: source.normalized,
                inputURL: "https://c15-reading-flow.example/toc", book: book, runPreUpdateJs: true)
            let first = try XCTUnwrap(chapters.first)
            let chapter = ParagraphReviewChapter(url: first.url, title: first.title, index: first.index,
                                                book: book, variables: first.ruleVariables)
            let counts = try await provider.counts(for: chapter)
            XCTAssertEqual(counts, [.init(index: -1, count: 1, data: "chapter"), .init(index: 0, count: 2, data: "a:b")])
            let entry = ReaderParagraphSelection.summary(context: provider, chapter: chapter, count: try XCTUnwrap(counts.last))
            let paragraph = entry.mark.paragraph
            XCTAssertEqual(paragraph.data, "a:b")
            let firstPage = try await provider.reviews(for: chapter, paragraph: paragraph, text: "", page: 1)
            XCTAssertTrue(firstPage.hasMore)
            let review = try XCTUnwrap(firstPage.items.first)
            XCTAssertEqual(review.detail, "窗前有雨")
            XCTAssertTrue(provider.canExpand(review))
            let replies = try await provider.replies(to: review, chapter: chapter, paragraph: paragraph, text: "")
            XCTAssertEqual(replies.first?.detail, "也听见屋檐下的雨了")
            let secondPage = try await provider.reviews(for: chapter, paragraph: paragraph, text: "", page: 2)
            XCTAssertEqual(secondPage.items.first?.detail, "第二页短评")
            XCTAssertFalse(secondPage.hasMore)
            let (title, _) = try await container.fetchChapterContentUseCase.executeReviews(
                sourceID: source.alias, chapterURL: first.url, title: first.title, book: book, chapterVariables: first.ruleVariables
            )
            XCTAssertEqual(title.map(\.content), ["整章的短评"])
        }
    }

    @MainActor
    func testNativeXBSFixture() async throws {
        try await verifySource(C15ReadingFlowFixture.sourceJSON, keyword: "C15", expected: "第一章正文")
    }
    #endif

    private static let reviewScript = #"""
    var config = {bookSourceUrl:"https://reviews.example", bookSourceName:"段评测试"};
    function search() { return []; }
    function getChapters() { return []; }
    function getContent() { return "第一段\n第二段"; }
    function getReviewSummary(chapter, book) {
        if (chapter.title !== "第一章" || book.origin !== config.bookSourceUrl) throw Error("wrong context");
        return [{paraIndex:-1,count:7,paraData:"chapter-key"}, {paraIndex:2,count:3,paraData:"second"}];
    }
    function getReviewDetail(chapter, book, paraIndex, paraData, page) {
        if (paraIndex !== -1 || paraData !== "chapter-key" || page !== 1) throw Error("wrong arguments");
        return {items:[{id:"42",avatar:"../a.png",content:{text:"整章短评",time:"昨天"}}]};
    }
    """#

    @MainActor
    func testBodyOnlySummaryDoesNotFetchEveryParagraph() async throws {
        let script = Self.reviewScript.components(separatedBy: "function getReviewSummary")[0] + """
        function getReviewSummary() { return [{paraIndex:1,count:3},{paraIndex:5,count:2}]; }
        function getReviewDetail() { throw Error("eager detail"); }
        """
        try await withSource(payload: script) { container, source in
            let (items, report) = try await container.fetchChapterContentUseCase.executeReviews(
                sourceID: source.alias, chapterURL: "https://reviews.example/c"
            )
            XCTAssertTrue(items.isEmpty)
            XCTAssertTrue(report.success)
        }
    }

    @MainActor
    func testStandaloneJSChapterReviewActuallyExecutesSummaryAndDetail() async throws {
        try await withSource(payload: Self.reviewScript) { container, source in
            let (reviews, report) = try await container.fetchChapterContentUseCase.executeReviews(
                sourceID: source.alias, chapterURL: "https://reviews.example/c/1", title: "第一章"
            )
            XCTAssertEqual(reviews.map(\.content), ["整章短评"])
            XCTAssertEqual(reviews.first?.avatarURL, "https://reviews.example/a.png")
            XCTAssertEqual(reviews.first?.postTime, "昨天")
            XCTAssertTrue(report.success)
            XCTAssertEqual(report.runtimeEngine, "legado-js")
        }
    }

    @MainActor
    func testReviewScopesAreIsolatedAndNestedRepliesKeepOrder() async throws {
        let script = Self.reviewScript.components(separatedBy: "function getReviewSummary")[0] + #"""
        function getReviewSummary(chapter,book) {
            var key = chapter.getVariable("tag");
            if(!key || book.name !== "短篇" || Number(chapter.index)!==5) throw Error("missing state");
            chapter.putVariable("tag","modified");
            return [{paraIndex:0,count:99},{paraIndex:1,count:0},{paraIndex:2,count:1},
                    {paraIndex:"2",count:5,paraData:key},{paraIndex:"999999999999999999999",count:9},
                    {paraIndex:7,count:true},{paraIndex:-1,count:1}];
        }
        function getReviewDetail(chapter, book, i, key, page) {
            if (chapter.getVariable("tag") !== key || i!==2) throw Error("scope collision");
            return JSON.stringify({items:[
              {id:"A",name:"松",content:JSON.stringify({text:key,img:"/p.png",audio:"//cdn.example/v.mp3",
               likeCount:5,replyCount:3}),replies:[{id:"r",content:"一",replies:[{id:"rr",content:"二"}]}]},
              {id:"B",content:{text:"无链接",img:"javascript:void(0)",audio:"file:///invalid"}},
              {id:"C",content:{img:"/other.png"}}
            ]});
        }
        function getReviewReplies(c,b,i,key,id,page) {
            if(id!=="A" || i!==2 || c.getVariable("tag")!==key || page!==1) throw Error("arguments");
            return {items:[{id:"r",content:"一"},{id:"rrr",content:"三"}]};
        }
        """#
        try await withSource(payload: script) { container, source in
            let provider = try XCTUnwrap(container.jsSourceAwareRunner.paragraphProvider(source.normalized))
            let url = "https://reviews.example/c/1"
            let key = "https://reviews.example::chapter::" + url
            let runtime = container.javaScriptRuntime
            runtime.replaceLegadoVariables(sourceKey: key, values: ["tag": "正文"])
            defer { runtime.resetLegadoVariableScope(sourceKey: key) }
            let token = "key  '\" %@page \\ \n  "
            let chapter = ParagraphReviewChapter(url: url, title: "一", index: 5,
                book: ["bookName":"短篇","bookUrl":"https://reviews.example/b"], variables: ["tag":token])
            let counts = try await provider.counts(for: chapter)
            XCTAssertEqual(counts, [.init(index: -1, count: 1), .init(index: 1, count: 5, data: token)])
            let second = try XCTUnwrap(counts.last)
            let page = try await provider.reviews(for: chapter, paragraph: second, text: "", page: 1)
            XCTAssertEqual(page.items.count, 3)
            let item = try XCTUnwrap(page.items.first)
            XCTAssertEqual(item.detail, token.trimmingCharacters(in: .whitespacesAndNewlines))
            XCTAssertEqual(item.score, "5")
            XCTAssertEqual(item.imageURL?.absoluteString, "https://reviews.example/p.png")
            XCTAssertEqual(item.audioURL?.absoluteString, "https://cdn.example/v.mp3")
            XCTAssertNil(page.items.dropFirst().first?.imageURL)
            XCTAssertNil(page.items.dropFirst().first?.audioURL)
            XCTAssertEqual(page.items.last?.imageURL?.absoluteString, "https://reviews.example/other.png")
            XCTAssertEqual(item.replies.compactMap(\.detail), ["一","二"])
            let replies = try await provider.replies(to: item, chapter: chapter, paragraph: second, text: "")
            XCTAssertEqual(replies.compactMap(\.detail), ["一","二","三"])
            XCTAssertEqual(runtime.legadoVariableSnapshot(sourceKey: key), ["tag": "正文"])
        }
    }

    @MainActor
    func testJSMissingAndMalformedReviewsAreNotReportedAsSuccessfulEmptyResponses() async throws {
        let plain = Self.reviewScript.components(separatedBy: "function getReviewSummary")[0]
        try await withSource(payload: plain) { container, source in
            XCTAssertNil(container.jsSourceAwareRunner.paragraphProvider(source.normalized))
            let (_, report) = try await container.jsSourceAwareRunner.runChapterReviews(
                source: source.normalized, chapterURL: "https://reviews.example/c", title: nil, nextChapterURL: nil
            )
            XCTAssertFalse(report.success)
        }
        let script = plain + """
        function getReviewSummary() { return [{paraIndex:-1,count:1}]; }
        function getReviewDetail(c,b,i,data) { if (data!=="-1") throw Error("missing fallback"); return {items:[{}]}; }
        """
        try await withSource(payload: script) { container, source in
            do {
                _ = try await container.fetchChapterContentUseCase.executeReviews(
                    sourceID: source.alias, chapterURL: "https://reviews.example/c"
                )
                XCTFail("非空但无法展示的列表应报告解析错误")
            } catch ReaderError.parserFailure(let reason) {
                XCTAssertTrue(reason.contains("getReviewDetail"))
            }
        }
    }

    @MainActor
    func testStandaloneJSComicArrayResolvesRelativePagesAndPerPageHeaders() async throws {
        let script = #"""
        var config = {bookSourceUrl:"https://jscomic.example",bookSourceName:"漫画样例",bookSourceType:2};
        function search() {return [];}
        function getChapters() {return [];}
        function getContent() {
          return ["/page1.jpg",{url:"./page2.jpg?sig=A%2FB",headers:{Referer:"https://jscomic.example/"}}];
        }
        """#
        try await withSource(payload: script) { container, source in
            let url = "https://jscomic.example/book/chapter"
            let (content, report) = try await container.jsSourceAwareRunner.runChapterContent(
                source: source.normalized, inputURL: url, maxPageCount: 1, nextChapterURL: nil,
                chapterTitle: "第一话", book: [:]
            )
            XCTAssertTrue(SourceChapterResponse.isReadable(content, report: report, chapterURL: url, expectedKind: "comic"))
            let pages = try ComicImageListExtractor.extract(from: content.rawContent, chapterURL: url).get()
            XCTAssertEqual(pages.map(\.resolvedURL), ["https://jscomic.example/page1.jpg","https://jscomic.example/book/page2.jpg?sig=A%2FB"])
            XCTAssertTrue(pages.last?.originalReference.contains("Referer") == true)
        }
    }

    @MainActor
    func testStandaloneJSFixture() async throws {
        let script = """
        var config = {bookSourceUrl:"https://js-workflow.example", bookSourceName:"单文件样例", enabled:true};
        function search(key, page) {
          return [{name:"样例", author:"作者", bookUrl:"https://js-workflow.example/book"}];
        }
        function getBookInfo(book) {
          return {name:"样例", tocUrl:"https://js-workflow.example/contents"};
        }
        function getChapters(book) {
          return [{title:"第一章",url:"/chapters/1"}, {title:"第二章",url:"/chapters/2"}];
        }
        function getContent(chapter, book, nextChapterUrl) {
          if (!nextChapterUrl || nextChapterUrl.indexOf("/chapters/2") < 0) throw Error("missing next chapter");
          return "第一章正文 " + "夜色渐深，灯火在窗外依次亮起。".repeat(15);
        }
        """
        try await verifySource(script, keyword: "样例", expected: "第一章正文")
    }

    @MainActor
    func testLegadoJSONFixture() async throws {
        try await verifyJSONFixture(usingJavaScriptObjects: false)
    }

    @MainActor
    func testLegadoJavaScriptObjectFixture() async throws {
        try await verifyJSONFixture(usingJavaScriptObjects: true)
    }

    @MainActor
    private func verifyJSONFixture(usingJavaScriptObjects: Bool) async throws {
        func url(_ object: Any) throws -> String {
            "data:application/json;base64," + (try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])).base64EncodedString()
        }
        let text = "第一章正文 " + String(repeating: "长街尽头，传来几声悠远的钟声。", count: 16)
        let chapter = try url(["body": text])
        let entry = ["title": "第一章", "link": chapter]
        let toc = usingJavaScriptObjects
            ? try url(["items": [["meta": entry]]])
            : try url(["items": [entry]])
        let detail = try url(["title": "样例", "toc": toc])
        let search = try url(["items": [["title": "样例", "link": detail]]])
        var rule: [String: Any] = [
            "bookSourceName": "离线阅读样例", "bookSourceUrl": "https://legado-workflow.example",
            "searchUrl": search, "enabled": true,
            "ruleSearch": ["bookList": "$.items", "name": "$.title", "bookUrl": "$.link"],
            "ruleBookInfo": ["name": "$.title", "tocUrl": "$.toc"],
            "ruleToc": ["chapterList": "$.items", "chapterName": "$.title", "chapterUrl": "$.link"],
            "ruleContent": ["content": "$.body"]
        ]
        if usingJavaScriptObjects {
            rule["ruleSearch"] = ["bookList": "@js:JSON.parse(result).items", "name": "$.title",
                                  "bookUrl": "@js:result.link"]
            // No fallback title/link keys. A chapter-scoped value produced
            // by the JS item rule must survive through the reader request.
            rule["ruleToc"] = [
                "chapterList": "@js:JSON.parse(result).items",
                "chapterName": "@js:java.put('fixtureTitle', result.meta.title); result.meta.title",
                "chapterUrl": "@json:$.meta.link"
            ]
            rule["ruleContent"] = [
                "content": "@js:java.get('fixtureTitle') == '第一章' ? java.getString('$.body', JSON.parse(result)) : ''"
            ]
        }
        let payload = try JSONSerialization.data(withJSONObject: [rule], options: [.sortedKeys])
        try await verifySource(String(decoding: payload, as: UTF8.self), keyword: "样例", expected: "第一章正文")
    }

    func testXBSBookDetailUsesCanonicalInputURLAfterCatalogURLOverride() async throws {
        let object: [String: Any] = [
            "sourceName": "酷我样例",
            "sourceUrl": "https://xbs-detail.example",
            "sourceType": "text",
            "bookDetail": [
                "actionID": "bookDetail",
                "parserID": "DOM",
                "validConfig": true,
                "requestInfo": "%@result",
                "responseFormatType": "json",
                "cachePolicy": 1,
                "desc": "$.desc",
                "detailUrl": "$.tocUrl"
            ],
            "chapterList": [
                "actionID": "chapterList",
                "parserID": "DOM",
                "validConfig": true,
                "requestInfo": "%@result",
                "responseFormatType": "json",
                "list": "$.chapters",
                "title": "$.title",
                "url": "$.url"
            ]
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        let source = try XCTUnwrap(XBSSource(rawJSON: json))
        let book = try LegadoSourceAdapter.decodeBookSource(from: XBSImportCompatibility.decodableCopy(of: object))
        let normalized = SourceNormalizer().normalize(alias: "kuwo-fixture", source: book)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let loader = DetailOverrideHTTP()
        let store = XBSBookInfoStore(directory: root)
        let detailURL = "https://xbs-detail.example/book/1"
        store.remember(["bookName": "灭运图录", "detailUrl": detailURL], alias: normalized.alias, detailURL: detailURL)
        let kernel = XBSKernelService(
            transport: XBSTransport(loader: loader, cache: XBSResponseCache(directory: root)),
            bookInfo: store,
            fileRoot: root
        )

        let first = try await kernel.bookDetail(source: source, normalized: normalized, inputURL: detailURL, book: [:]).0
        XCTAssertEqual(first.desc, "修真，去假存真")

        // 二次打开详情页时（如正文更多 → 书籍详情），即使 XBSBookInfoStore 已被上次合并写入目录地址，
        // bookDetail 仍必须请求原始详情地址，避免打到目录接口后返回 HTTP 错误。
        let second = try await kernel.bookDetail(source: source, normalized: normalized, inputURL: detailURL, book: [:]).0
        XCTAssertEqual(second.desc, "修真，去假存真")

        // 目录请求仍使用 bookDetail 合并进去的目录地址，且章节归属的 bookUrl 保持书籍详情地址。
        let chapters = try await kernel.chapterList(source: source, normalized: normalized, inputURL: detailURL, book: [:]).0
        XCTAssertEqual(chapters.count, 1)
        XCTAssertEqual(chapters.first?.bookUrl, detailURL)

        let requested = await loader.requests
        XCTAssertEqual(requested, [
            "https://xbs-detail.example/book/1",
            "https://xbs-detail.example/book/1",
            "https://xbs-detail.example/toc/1"
        ])
    }

    func testXBSTransportHTTPStatusIncludesCodeAndPreservesConfigError() {
        XCTAssertEqual(XBSTransportError.httpStatusConfigError, "无内容1")
        XCTAssertEqual(XBSTransportError.httpStatus(404).errorDescription, "书源请求失败（HTTP 404）")
        XCTAssertEqual(XBSTransportError.httpStatus(404).failureReason, "HTTP 404")
        XCTAssertEqual(XBSTransportError.comicRetryAfter(status: 429, seconds: 5).errorDescription, "书源请求限流（HTTP 429），请稍后重试")
        XCTAssertEqual(XBSTransportError.comicRetryAfter(status: 429, seconds: 5).failureReason, "HTTP 429")
    }

    @MainActor
    func testBookDetailSuppressesNonAuthErrorOnlyForCachedSnapshotRefresh() async throws {
        try await withSource { container, source in
            let item = SearchBookItem(
                sourceID: source.alias,
                sourceName: source.normalized.sourceName,
                sourceType: "text",
                weight: 0,
                bookName: "灭运图录",
                author: "爱潜水的乌贼",
                detailUrl: WorkflowRunner.book,
                url: WorkflowRunner.book,
                cover: nil,
                desc: nil,
                category: nil,
                status: nil,
                lastChapterTitle: nil,
                wordCount: nil
            )
            let bookID = item.id

            @MainActor
            func makeViewModel(detailError: Error) -> BookDetailViewModel {
                let runner = WorkflowRunner(detailError: detailError)
                return BookDetailViewModel(
                    item: item,
                    searchBooksUseCase: container.searchBooksUseCase,
                    fetchBookDetailUseCase: FetchBookDetailUseCase(sourceRepository: container.sourceRepository, runner: runner),
                    fetchChapterListUseCase: FetchChapterListUseCase(
                        sourceRepository: container.sourceRepository,
                        cacheRepository: container.cacheRepository,
                        runner: runner
                    ),
                    fetchChapterContentUseCase: container.fetchChapterContentUseCase,
                    saveReadingProgressUseCase: container.saveReadingProgressUseCase,
                    progressRepository: container.progressRepository,
                    bookExtraRepository: container.bookExtraRepository,
                    removeBookFromBookshelfUseCase: container.removeBookFromBookshelfUseCase,
                    sourceRepository: container.sourceRepository,
                    commitPreparedSourceSwitchUseCase: container.commitPreparedSourceSwitchUseCase
                )
            }

            // 未入架、无本地快照时，非鉴权 HTTP 错误必须正常提示且带有状态码。
            let unshelved = makeViewModel(detailError: XBSTransportError.httpStatus(404))
            await unshelved.load()
            XCTAssertEqual(unshelved.errorMessage, "书源请求失败（HTTP 404）")

            // 写入书架详情快照后：后台静默刷新遇非鉴权错误保留快照且不弹提示。
            _ = try await container.bookExtraRepository.update(bookID: bookID) { entry in
                entry.detailSnapshot = BookDetailModel(
                    sourceID: source.alias,
                    sourceName: source.normalized.sourceName,
                    title: "灭运图录",
                    bookName: "灭运图录",
                    author: "爱潜水的乌贼",
                    desc: "缓存简介",
                    chapterListUrl: WorkflowRunner.book,
                    url: WorkflowRunner.book
                ).displaySnapshot
            }

            let cachedNonAuth = makeViewModel(detailError: XBSTransportError.httpStatus(500))
            await cachedNonAuth.load()
            XCTAssertEqual(cachedNonAuth.detail?.desc, "缓存简介")
            XCTAssertNil(cachedNonAuth.errorMessage)

            // 显式重试（如登录后恢复或手动点击重试）仍须暴露错误。
            await cachedNonAuth.load(suppressCachedRefreshError: false)
            XCTAssertEqual(cachedNonAuth.errorMessage, "书源请求失败（HTTP 500）")

            // 鉴权失效（401）即使已有缓存快照也必须提示，保留「登录后重试」入口。
            let authError = ReaderError.sourceAccessDenied(
                SourceAccessFailure(kind: .authentication, statusCode: 401, message: "登录凭证已失效")
            )
            let cachedAuth = makeViewModel(detailError: authError)
            await cachedAuth.load()
            XCTAssertEqual(cachedAuth.detail?.desc, "缓存简介")
            XCTAssertEqual(cachedAuth.errorMessage, "登录凭证已失效")
            XCTAssertEqual(cachedAuth.accessFailure?.kind, .authentication)
        }
    }

    @MainActor
    func testAutoAddToBookshelfPreservesShelfAndEventOnceWhenCoverSaveFailsThenRetries() async throws {
        try await withSource { container, source in
            let validPNG = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAADwAAABUCAAAAAD7MAuZAAAALElEQVR4nO3LoQEAAAwCIP9/2n1gXYFOMnXaV5ZlWZZlWZZlWZZlWZbl/ucD45nOsHai4toAAAAASUVORK5CYII="))
            let item = SearchBookItem(
                sourceID: source.alias,
                sourceName: source.normalized.sourceName,
                sourceType: "text",
                weight: 0,
                bookName: "换封重试测试书",
                author: "作者",
                detailUrl: WorkflowRunner.book,
                url: WorkflowRunner.book,
                cover: nil,
                desc: nil,
                category: nil,
                status: nil,
                lastChapterTitle: nil,
                wordCount: nil
            )
            let bookID = item.id
            let runner = WorkflowRunner()
            let extraRepo = FailingCoverSaveBookExtraRepository(
                base: container.bookExtraRepository,
                coverSaveError: ReaderError.storageFailure("磁盘写入失败")
            )
            let viewModel = BookDetailViewModel(
                item: item,
                searchBooksUseCase: container.searchBooksUseCase,
                fetchBookDetailUseCase: FetchBookDetailUseCase(sourceRepository: container.sourceRepository, runner: runner),
                fetchChapterListUseCase: FetchChapterListUseCase(
                    sourceRepository: container.sourceRepository,
                    cacheRepository: container.cacheRepository,
                    runner: runner
                ),
                fetchChapterContentUseCase: container.fetchChapterContentUseCase,
                saveReadingProgressUseCase: container.saveReadingProgressUseCase,
                progressRepository: container.progressRepository,
                bookExtraRepository: extraRepo,
                removeBookFromBookshelfUseCase: container.removeBookFromBookshelfUseCase,
                sourceRepository: container.sourceRepository,
                commitPreparedSourceSwitchUseCase: container.commitPreparedSourceSwitchUseCase
            )
            var createdCoverURL: URL?
            defer {
                if let createdCoverURL {
                    try? FileManager.default.removeItem(at: createdCoverURL)
                }
            }

            await viewModel.load()
            XCTAssertNotNil(viewModel.detail)
            XCTAssertFalse(viewModel.isInBookshelf)

            var addedEventCount = 0
            // 1. 首次自动入架成功但封面保存失败：保留在架状态，仅触发一次入架事件，明确提示“已加入书架，封面未更新”。
            let failedFirst = await viewModel.updateCustomCover(validPNG) {
                addedEventCount += 1
            }
            XCTAssertTrue(failedFirst.addedToBookshelf)
            XCTAssertFalse(failedFirst.didUpdateCover)
            XCTAssertNotNil(failedFirst.coverError)
            XCTAssertTrue(failedFirst.userFacingErrorMessage?.contains("已加入书架，封面未更新") == true)
            XCTAssertEqual(addedEventCount, 1)
            XCTAssertTrue(viewModel.isInBookshelf)
            XCTAssertNil(viewModel.bookExtra?.customCover)
            let persistedProgress = try await container.progressRepository.fetch(bookID: bookID)
            XCTAssertEqual(persistedProgress?.isInBookshelf, true)
            let persistedExtraAfterFail = try await container.bookExtraRepository.fetch(bookID: bookID)
            XCTAssertNil(persistedExtraAfterFail?.customCover)

            // 2. 解除失败注入后重试：已在架，不重复发入架事件，封面成功落盘并更新状态。
            await extraRepo.setCoverSaveError(nil)
            let retried = await viewModel.updateCustomCover(validPNG) {
                addedEventCount += 1
            }
            XCTAssertFalse(retried.addedToBookshelf)
            XCTAssertTrue(retried.didUpdateCover)
            XCTAssertNil(retried.coverError)
            XCTAssertEqual(addedEventCount, 1)
            let savedCover = try XCTUnwrap(viewModel.bookExtra?.customCover)
            let savedURL = try XCTUnwrap(BookCustomCoverFiles.url(for: savedCover))
            createdCoverURL = savedURL
            XCTAssertTrue(FileManager.default.fileExists(atPath: savedURL.path))

            // 3. 已在架且已有自定义封面时再次保存失败：不误提示“已加入书架”，旧封面文件与记录完好保留。
            await extraRepo.setCoverSaveError(ReaderError.storageFailure("磁盘写入失败"))
            let failedReplace = await viewModel.updateCustomCover(validPNG) {
                addedEventCount += 1
            }
            XCTAssertFalse(failedReplace.addedToBookshelf)
            XCTAssertFalse(failedReplace.didUpdateCover)
            XCTAssertNotNil(failedReplace.coverError)
            XCTAssertFalse(failedReplace.userFacingErrorMessage?.contains("已加入书架") == true)
            XCTAssertEqual(addedEventCount, 1)
            XCTAssertEqual(viewModel.bookExtra?.customCover, savedCover)
            XCTAssertTrue(FileManager.default.fileExists(atPath: savedURL.path))
        }
    }

    private func makeXBSCacheFixture(
        name: String = "缓存测试源",
        host: String = "https://stale-cache.example",
        sourceType: String = "text",
        chapterContentExtra: [String: Any] = [:]
    ) throws -> (source: XBSSource, config: XBSActionConfig, normalized: NormalizedBookSource, owner: String, payload: String) {
        var chapterContent: [String: Any] = [
            "actionID": "chapterContent", "parserID": "DOM", "responseFormatType": "html",
            "requestInfo": "%@result", "content": "//div[@class='body']", "validConfig": ""
        ]
        for (k, v) in chapterContentExtra { chapterContent[k] = v }
        let object: [String: Any] = [
            "sourceName": name, "sourceUrl": host, "sourceType": sourceType, "enable": 1,
            "searchBook": ["actionID": "searchBook", "parserID": "DOM"],
            "bookDetail": ["actionID": "bookDetail", "parserID": "DOM"],
            "chapterList": ["actionID": "chapterList", "parserID": "DOM"],
            "chapterContent": chapterContent
        ]
        let rawJSON = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        let payload = String(decoding: try JSONSerialization.data(withJSONObject: [name: object]), as: UTF8.self)
        let source = try XCTUnwrap(XBSSource(rawJSON: rawJSON))
        let config = try XCTUnwrap(source.action(.chapterContent))
        let book = try LegadoSourceAdapter.decodeBookSource(from: XBSImportCompatibility.decodableCopy(of: object))
        let normalized = SourceNormalizer().normalize(alias: name, source: book)
        let owner = XBSSourcePartition.cookieKey(sourceUrl: normalized.sourceUrl, alias: normalized.alias)
        return (source, config, normalized, owner, payload)
    }

    func testXBSRequestDefaultCacheTimeDisablesLongCacheForAudioAndVideoChapterContent() throws {
        XCTAssertEqual(XBSRequest.defaultCacheTime(for: .chapterContent, sourceType: "audio"), 0)
        XCTAssertEqual(XBSRequest.defaultCacheTime(for: .chapterContent, sourceType: "video"), 0)
        XCTAssertEqual(XBSRequest.defaultCacheTime(for: .chapterContent, sourceType: "text"), 86_400_000)
        XCTAssertEqual(XBSRequest.defaultCacheTime(for: .chapterContent, sourceType: "comic"), 86_400_000)
        XCTAssertEqual(XBSRequest.defaultCacheTime(for: .chapterContent), 86_400_000)

        let audio = try makeXBSCacheFixture(name: "音频缓存源", host: "https://audio-cache.example", sourceType: "audio")
        guard case .fetch(let defaultRequest) = try XBSRequest.prepare(.url("/ep/1.html"), config: audio.config, source: audio.source),
              case .fetch(let explicitRequest) = try XBSRequest.prepare(.dictionary(["url": "/ep/1.html", "cacheTime": 120]), config: audio.config, source: audio.source) else {
            return XCTFail("expected fetch requests")
        }
        XCTAssertEqual(defaultRequest.cacheTime, 0)
        XCTAssertEqual(explicitRequest.cacheTime, 120)
    }

    func testXBSActionPipelineInvalidatesAndRecoversStalePoisonedChapterCache() async throws {
        let fixture = try makeXBSCacheFixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let loader = ScriptedXBSHTTP(bodies: [
            "<html><body></body></html>",
            "<html><body><div class='body'>恢复后的有效正文</div></body></html>",
            "<html><body></body></html>",
            "<html><body><div class='body'>二次网络正文</div></body></html>"
        ])
        let transport = XBSTransport(loader: loader, cache: XBSResponseCache(directory: root))
        let kernel = XBSKernelService(transport: transport, fileRoot: root)

        // 1. 预埋一条空壳 HTML 到磁盘缓存，命中后应自动清缓存并重拉一次网络自愈，再读命中新缓存。
        let chapter1 = "https://stale-cache.example/c/1.html"
        guard case .fetch(let seedReq) = try XBSRequest.prepare(.url(chapter1), config: fixture.config, source: fixture.source) else {
            return XCTFail("expected fetch request")
        }
        let seeded = try await transport.fetch(seedReq, cookieOwnerKey: fixture.owner)
        XCTAssertFalse(seeded.isFromCache)

        let recovered = try await kernel.chapterContent(
            source: fixture.source, normalized: fixture.normalized, inputURL: chapter1,
            chapterTitle: "第一章", maxPageCount: 1, book: [:], chapterVariables: [:]
        ).0
        XCTAssertEqual(recovered.rawContent, "恢复后的有效正文")
        var calls = await loader.callCount
        XCTAssertEqual(calls, 2)

        let cachedGood = try await kernel.chapterContent(
            source: fixture.source, normalized: fixture.normalized, inputURL: chapter1,
            chapterTitle: "第一章", maxPageCount: 1, book: [:], chapterVariables: [:]
        ).0
        XCTAssertEqual(cachedGood.rawContent, "恢复后的有效正文")
        calls = await loader.callCount
        XCTAssertEqual(calls, 2)

        // 2. 新章首次拉网为空时报错且不留脏缓存，下次打开继续拉网并成功。
        let chapter2 = "https://stale-cache.example/c/2.html"
        do {
            _ = try await kernel.chapterContent(
                source: fixture.source, normalized: fixture.normalized, inputURL: chapter2,
                chapterTitle: "第二章", maxPageCount: 1, book: [:], chapterVariables: [:]
            )
            XCTFail("expected invalidResponse")
        } catch let error as XBSActionError {
            XCTAssertEqual(error, .invalidResponse("正文为空"))
        }
        let chapter2Recovered = try await kernel.chapterContent(
            source: fixture.source, normalized: fixture.normalized, inputURL: chapter2,
            chapterTitle: "第二章", maxPageCount: 1, book: [:], chapterVariables: [:]
        ).0
        XCTAssertEqual(chapter2Recovered.rawContent, "二次网络正文")
        calls = await loader.callCount
        XCTAssertEqual(calls, 4)

        // 3. cachePolicy == .cacheOnly 命中脏缓存：只清缓存并报错，绝不越权发网。
        let cacheOnly = try makeXBSCacheFixture(chapterContentExtra: ["cachePolicy": 3])
        let chapter3 = "https://stale-cache.example/c/3.html"
        await loader.enqueue("<html><body></body></html>")
        guard case .fetch(let seedCacheOnly) = try XBSRequest.prepare(.url(chapter3), config: fixture.config, source: fixture.source) else {
            return XCTFail("expected fetch request")
        }
        _ = try await transport.fetch(seedCacheOnly, cookieOwnerKey: fixture.owner)
        let beforeCacheOnly = await loader.callCount
        do {
            _ = try await kernel.chapterContent(
                source: cacheOnly.source, normalized: fixture.normalized, inputURL: chapter3,
                chapterTitle: "第三章", maxPageCount: 1, book: [:], chapterVariables: [:]
            )
            XCTFail("expected invalidResponse for cacheOnly")
        } catch let error as XBSActionError {
            XCTAssertEqual(error, .invalidResponse("正文为空"))
        }
        calls = await loader.callCount
        XCTAssertEqual(calls, beforeCacheOnly)
    }

    @MainActor
    func testXBSTransportSkipsCachingProvisionalFailureWebViewFallback() async throws {
        let fixture = try makeXBSCacheFixture(name: "WebView兜底源", host: "https://wv-fallback.example")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let url = "https://wv-fallback.example/c/1.html"
        let webView = ScriptedXBSWebView(responses: [
            XBSWebViewResponse(data: Data("<html><body></body></html>".utf8), finalURL: url, isProvisionalFailureFallback: true),
            XBSWebViewResponse(data: Data("<html><body><div class='body'>正常页</div></body></html>".utf8), finalURL: url)
        ])
        let transport = XBSTransport(loader: ScriptedXBSHTTP(bodies: []), cache: XBSResponseCache(directory: root), webView: webView)
        guard case .fetch(let request) = try XBSRequest.prepare(.dictionary(["url": url, "webView": ""]), config: fixture.config, source: fixture.source) else {
            return XCTFail("expected webView request")
        }

        let first = try await transport.fetch(request, cookieOwnerKey: "wv-owner")
        XCTAssertFalse(first.isFromCache)
        XCTAssertEqual(webView.callCount, 1)
        let second = try await transport.fetch(request, cookieOwnerKey: "wv-owner")
        XCTAssertFalse(second.isFromCache)
        XCTAssertEqual(webView.callCount, 2)
        let third = try await transport.fetch(request, cookieOwnerKey: "wv-owner")
        XCTAssertTrue(third.isFromCache)
        XCTAssertEqual(webView.callCount, 2)
    }

    func testXBSWebViewContentRulesAndDOMReadyTimingPolicies() {
        // 普通页（sniff=false）启用黑名单 skipURLs 子资源拦截，忽略白名单 skipURLsUnless 以免误拦页面自身脚本。
        let pageBlacklist = XBSWebViewOptions(
            script: nil, scriptDelay: 2, sourceRegex: nil, sniff: false,
            skipURLs: ["sdk.51.la", "hm.baidu.com"], skipURLsUnless: [], contentRules: XBSWebViewOptions.defaultContentRules
        )
        let pageBlacklistRules = XBSWebViewContentRules.compiledRules(for: pageBlacklist)
        XCTAssertEqual(pageBlacklistRules.count, 2)
        XCTAssertTrue(pageBlacklistRules[1].contains(#"sdk\\.51\\.la"#))

        let pageWhitelist = XBSWebViewOptions(
            script: nil, scriptDelay: 2, sourceRegex: nil, sniff: false,
            skipURLs: [], skipURLsUnless: ["cdn.example"], contentRules: XBSWebViewOptions.defaultContentRules
        )
        XCTAssertEqual(XBSWebViewContentRules.compiledRules(for: pageWhitelist).count, 1)

        let sniffWhitelist = XBSWebViewOptions(
            script: nil, scriptDelay: 2, sourceRegex: "\\.m3u8", sniff: true,
            skipURLs: [], skipURLsUnless: ["cdn.example"], contentRules: nil
        )
        let sniffRules = XBSWebViewContentRules.compiledRules(for: sniffWhitelist)
        XCTAssertEqual(sniffRules.count, 1)
        XCTAssertTrue(sniffRules[0].contains("ignore-previous-rules"))

        XCTAssertEqual(XBSWebViewTiming.domReadyFallbackDelay(scriptDelay: 2), XBSWebViewTiming.afterDOMContentLoaded + 2)
        XCTAssertEqual(XBSWebViewTiming.domReadyFallbackDelay(scriptDelay: -1), XBSWebViewTiming.afterDOMContentLoaded)
        XCTAssertEqual(XBSWebViewTiming.domReadyFallbackDelay(scriptDelay: .nan), XBSWebViewTiming.afterDOMContentLoaded)
        XCTAssertTrue(XBSWebViewScripts.domReadyReporter(handler: "xbsMsg1").contains(#"messageHandlers["xbsMsg1"].postMessage(1)"#))
    }

    func testXBSRuleEvaluatorPreservesExplicitScriptCDATAButStripsInlineAdScriptInChapterContent() throws {
        let html = """
        <html><body>
          <div id="content"><p>第一段</p><script>ad();</script><p>第二段</p></div>
          <script>self.__next_f.push([1,"{\\"audioUrl\\":\\"https://api.example/audio?kw=1\\u0026t=2\\"}"])</script>
        </body></html>
        """
        guard let document = XBSHTMLDocument(html: html) else {
            return XCTFail("expected XBSHTMLDocument")
        }
        let context = XBSRuleContext(
            actionID: XBSActionID.chapterContent.rawValue,
            config: [:],
            params: [:],
            removeHtmlRegex: nil,
            js: XBSJavaScriptCoreRunner()
        )

        // 1. 显式选中 <script> 或 <script>/text() 不被 libxml2 CDATA + <[^>]*> 清空。
        let scriptText = try XBSRuleEvaluator.value(
            of: "//script[contains(.,'audioUrl')]",
            in: document,
            ruleKey: "content",
            removeHtml: true,
            context: context
        ) as? String
        XCTAssertTrue(scriptText?.contains("https://api.example/audio?kw=1") == true)

        let scriptChildText = try XBSRuleEvaluator.value(
            of: "//script[contains(text(),'audioUrl')]/text()",
            in: document,
            ruleKey: "content",
            removeHtml: true,
            context: context
        ) as? String
        XCTAssertTrue(scriptChildText?.contains("https://api.example/audio?kw=1") == true)

        let extractedURL = try XBSRuleEvaluator.value(
            of: #"//audio/@src || //script[contains(.,'audioUrl')] ||@js:var m = String(result||'').match(/https?:\/\/[^"\s<>]+/); return m ? m[0].replace(/\\u0026/g, '&').replace(/\\+$/, '') : '';"#,
            in: document,
            ruleKey: "content",
            removeHtml: true,
            context: context
        ) as? String
        XCTAssertEqual(extractedURL, "https://api.example/audio?kw=1&t=2")

        // 2. 普通小说容器规则（div、div//text()、div/*）继续屏蔽内嵌 <script> 广告，保留段落换行。
        for novelRule in ["//div[@id='content']", "//div[@id='content']//text()", "//div[@id='content']/*"] {
            let novelText = try XBSRuleEvaluator.value(
                of: novelRule,
                in: document,
                ruleKey: "content",
                removeHtml: true,
                context: context
            ) as? String
            XCTAssertTrue(novelText?.contains("第一段") == true, "rule=\(novelRule)")
            XCTAssertTrue(novelText?.contains("第二段") == true, "rule=\(novelRule)")
            XCTAssertFalse(novelText?.contains("ad()") == true, "rule=\(novelRule)")
        }

        // 3. XPath 谓词内含 URL 斜杠或 self::script 时判定准确。
        XCTAssertTrue(XBSRuleEvaluator.explicitlyTargetsRawTextElement("//script[contains(.,'https://a.example')]/text()"))
        XCTAssertTrue(XBSRuleEvaluator.explicitlyTargetsRawTextElement("(//script[contains(.,'audioUrl')])[1]"))
        XCTAssertFalse(XBSRuleEvaluator.explicitlyTargetsRawTextElement("//div[@id='content']/node()[not(self::script)]"))
        XCTAssertFalse(XBSRuleEvaluator.explicitlyTargetsRawTextElement("//div[@class='script']//text()"))
    }

    @MainActor
    func testFetchChapterContentForceRefreshBypassesXBSResponseCache() async throws {
        let fixture = try makeXBSCacheFixture(name: "强制刷新测试源", host: "https://force-refresh-xbs.example")
        try await withSource(payload: fixture.payload) { container, source in
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let loader = ScriptedXBSHTTP(bodies: [
                "<html><body><div class='body'>第一版正文</div></body></html>",
                "<html><body><div class='body'>刷新后新正文</div></body></html>"
            ])
            let kernel = XBSKernelService(transport: XBSTransport(loader: loader, cache: XBSResponseCache(directory: root)), fileRoot: root)
            let runner = XBSSourceActionRunner(
                base: WorkflowRunner(), rollout: .current,
                registry: XBSSourceRegistry(lookup: XBSRepositorySourceLookup(repository: container.sourceRepository)),
                kernel: kernel, logger: nil
            )
            let useCase = FetchChapterContentUseCase(
                environment: .current, sourceRepository: container.sourceRepository,
                cacheRepository: container.cacheRepository, runner: runner, contentCleaner: ContentCleaner()
            )
            let url = "https://force-refresh-xbs.example/c/1.html"

            let first = try await useCase.execute(sourceID: source.alias, chapterURL: url, forceRefresh: false, cachePolicy: .ephemeralMedia, prepareDisplayRichText: false).0
            XCTAssertEqual(first.rawContent, "第一版正文")
            let cached = try await useCase.execute(sourceID: source.alias, chapterURL: url, forceRefresh: false, cachePolicy: .ephemeralMedia, prepareDisplayRichText: false).0
            XCTAssertEqual(cached.rawContent, "第一版正文")
            var calls = await loader.callCount
            XCTAssertEqual(calls, 1)

            let refreshed = try await useCase.execute(sourceID: source.alias, chapterURL: url, forceRefresh: true, cachePolicy: .ephemeralMedia, prepareDisplayRichText: false).0
            XCTAssertEqual(refreshed.rawContent, "刷新后新正文")
            calls = await loader.callCount
            XCTAssertEqual(calls, 2)
        }
    }

    @MainActor
    func testSourceMutationAndClearCacheInvalidateXBSResponseCache() async throws {
        let fixture = try makeXBSCacheFixture(name: "清理联动源", host: "https://cleanup-xbs.example", sourceType: "audio")
        try await withSource(payload: fixture.payload) { container, source in
            var mutatedAliases: [String] = []
            let importer = ImportSourcesUseCase(
                validator: SourceValidator(environment: .current), normalizer: SourceNormalizer(),
                repository: container.sourceRepository, logger: container.logger,
                xbsDecoder: XBSDecoder(), onSourceMutated: { mutatedAliases.append($0.alias) }
            )
            _ = try await importer.execute(rawJSON: fixture.payload)
            XCTAssertTrue(mutatedAliases.isEmpty)

            let updated = try makeXBSCacheFixture(name: "清理联动源", host: "https://cleanup-xbs.example", sourceType: "audio", chapterContentExtra: ["content": "//audio/@src"])
            _ = try await importer.execute(rawJSON: updated.payload)
            XCTAssertEqual(mutatedAliases, [source.alias])

            var deletedAliases: [String] = []
            let libraryVM = SourceLibraryViewModel(
                importSourcesUseCase: importer, sourceRepository: container.sourceRepository, logger: container.logger,
                fetchSourceBookWorldUseCase: container.fetchSourceBookWorldUseCase,
                replaySourceWorkflowUseCase: container.replaySourceWorkflowUseCase,
                discoverEntryResolver: container.discoverEntryResolver,
                sourceCheckService: container.sourceCheckService, checkCoordinator: container.sourceCheckCoordinator,
                onInvalidateXBSResponseCache: { deletedAliases.append(contentsOf: $0.map(\.alias)) }
            )
            await libraryVM.deleteSource(source)
            XCTAssertEqual(deletedAliases, [source.alias])

            var clearCount = 0
            let meVM = MeViewModel(
                sourceRepository: container.sourceRepository, cacheRepository: container.cacheRepository,
                progressRepository: container.progressRepository, coverStore: container.coverStore,
                fetchSearchHistoryUseCase: container.fetchSearchHistoryUseCase, saveSearchHistoryUseCase: container.saveSearchHistoryUseCase,
                fetchBookDetailUseCase: container.fetchBookDetailUseCase, fetchChapterListUseCase: container.fetchChapterListUseCase,
                fetchChapterContentUseCase: container.fetchChapterContentUseCase, onClearXBSResponseCache: { clearCount += 1 }
            )
            await meVM.clearChapterCache()
            await meVM.clearAllCache()
            XCTAssertEqual(clearCount, 2)
        }
    }

    @MainActor
    func testInFlightStaleResponseDoesNotRepopulateClearedOrReimportedXBSResponseCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = XBSResponseCache(directory: root)
        let loader = GatedXBSHTTP()
        let transport = XBSTransport(loader: loader, cache: cache)

        let fixtureA = try makeXBSCacheFixture(name: "在途源A", host: "https://inflight-a.example")
        let ownerA = fixtureA.owner
        let ownerB = XBSSourcePartition.cookieKey(sourceUrl: "https://inflight-b.example", alias: "inflight-b")
        func makeRequest(url: String, cachePolicy: XBSCachePolicy = .normal, cacheTime: TimeInterval = 3600) -> XBSRequest {
            XBSRequest(
                url: url,
                isPOST: false,
                httpParams: nil,
                headers: [:],
                requestParamsEncode: 0,
                responseEncode: 0,
                responseFormatType: "html",
                responseDecryptType: nil,
                forbidCookie: false,
                requestDelay: 0,
                tryCount: 1,
                cacheTime: cacheTime,
                cacheKey: XBSDigest.md5(url),
                cachePolicy: cachePolicy,
                sendsRawBody: false,
                webView: nil
            )
        }
        let reqA = makeRequest(url: "https://inflight-a.example/c/1.html")
        let reqB1 = makeRequest(url: "https://inflight-b.example/c/1.html")
        let reqB2 = makeRequest(url: "https://inflight-b.example/c/2.html")

        func assertCacheMiss(url: String, owner: String, file: StaticString = #filePath, line: UInt = #line) async {
            do {
                _ = try await transport.fetch(
                    makeRequest(url: url, cachePolicy: .cacheOnly),
                    cookieOwnerKey: owner
                )
                XCTFail("期望盘缓存未重建，但命中了旧条目: \(url)", file: file, line: line)
            } catch let error as XBSTransportError {
                XCTAssertEqual(error, .cacheMiss, file: file, line: line)
            } catch {
                XCTFail("期望 cacheMiss，实际错误: \(error)", file: file, line: line)
            }
        }

        try await withSource(payload: fixtureA.payload) { container, _ in
            var mutatedOwners: [String] = []
            let importer = ImportSourcesUseCase(
                validator: SourceValidator(environment: .current), normalizer: SourceNormalizer(),
                repository: container.sourceRepository, logger: container.logger,
                xbsDecoder: XBSDecoder(),
                onSourceMutated: { stored in
                    mutatedOwners.append(stored.cookiePartitionKey)
                    cache.removeAll(forOwnerKey: stored.cookiePartitionKey)
                }
            )

            // 1. 启动 A 与 B 两个分区的在途请求并挂起在 loader。
            let taskA1 = Task { try await transport.fetch(reqA, cookieOwnerKey: ownerA) }
            let taskB1 = Task { try await transport.fetch(reqB1, cookieOwnerKey: ownerB) }
            await loader.waitUntilSuspended(url: reqA.url)
            await loader.waitUntilSuspended(url: reqB1.url)

            // 2. 期间覆盖重导源 A（正文规则变化），触发 A 分区失效（含代际递增）。
            let updatedA = try makeXBSCacheFixture(
                name: "在途源A", host: "https://inflight-a.example",
                chapterContentExtra: ["content": "//div[@class='article']"]
            )
            _ = try await importer.execute(rawJSON: updatedA.payload)
            XCTAssertEqual(mutatedOwners, [ownerA])

            // 3. 放行 A 与 B 的旧响应：A 不得重新落盘，B（不同分区）应正常落盘。
            await loader.release(url: reqA.url, body: "旧响应A")
            await loader.release(url: reqB1.url, body: "正常响应B1")
            let resA1 = try await taskA1.value
            let resB1 = try await taskB1.value
            XCTAssertEqual(String(data: resA1.data, encoding: .utf8), "旧响应A")
            XCTAssertFalse(resA1.isFromCache)
            XCTAssertEqual(String(data: resB1.data, encoding: .utf8), "正常响应B1")

            await assertCacheMiss(url: reqA.url, owner: ownerA)

            // 分区 B 未受影响，二次读取应直接命中盘缓存。
            let resB1Cached = try await transport.fetch(reqB1, cookieOwnerKey: ownerB)
            XCTAssertTrue(resB1Cached.isFromCache)
            XCTAssertEqual(String(data: resB1Cached.data, encoding: .utf8), "正常响应B1")

            // 4. 分区 A 清理后发起的新请求应正常写入并命中盘缓存。
            await loader.enqueueImmediate(url: reqA.url, body: "新响应A")
            let resA2 = try await transport.fetch(reqA, cookieOwnerKey: ownerA)
            XCTAssertFalse(resA2.isFromCache)
            XCTAssertEqual(String(data: resA2.data, encoding: .utf8), "新响应A")
            let resA3 = try await transport.fetch(reqA, cookieOwnerKey: ownerA)
            XCTAssertTrue(resA3.isFromCache)
            XCTAssertEqual(String(data: resA3.data, encoding: .utf8), "新响应A")

            // 5. 全量清理（removeAll）同样拦截在途旧响应，但清理后的新请求仍正常落盘。
            let taskB2 = Task { try await transport.fetch(reqB2, cookieOwnerKey: ownerB) }
            await loader.waitUntilSuspended(url: reqB2.url)
            cache.removeAll()
            await loader.release(url: reqB2.url, body: "全量清理前旧响应B2")
            let resB2Old = try await taskB2.value
            XCTAssertEqual(String(data: resB2Old.data, encoding: .utf8), "全量清理前旧响应B2")
            await assertCacheMiss(url: reqB2.url, owner: ownerB)

            await loader.enqueueImmediate(url: reqB2.url, body: "全量清理后新响应B2")
            let resB2Fresh = try await transport.fetch(reqB2, cookieOwnerKey: ownerB)
            XCTAssertFalse(resB2Fresh.isFromCache)
            XCTAssertEqual(String(data: resB2Fresh.data, encoding: .utf8), "全量清理后新响应B2")
            let resB2Cached = try await transport.fetch(reqB2, cookieOwnerKey: ownerB)
            XCTAssertTrue(resB2Cached.isFromCache)
            XCTAssertEqual(String(data: resB2Cached.data, encoding: .utf8), "全量清理后新响应B2")
        }
    }

}

private actor FailingCoverSaveBookExtraRepository: BookExtraRepositoryProtocol {
    private let base: any BookExtraRepositoryProtocol
    private var coverSaveError: ReaderError?

    init(base: any BookExtraRepositoryProtocol, coverSaveError: ReaderError? = nil) {
        self.base = base
        self.coverSaveError = coverSaveError
    }

    func setCoverSaveError(_ error: ReaderError?) {
        coverSaveError = error
    }

    nonisolated func fetch(bookID: String) async throws -> BookExtraEntry? {
        try await base.fetch(bookID: bookID)
    }

    nonisolated func fetchAll() async throws -> [BookExtraEntry] {
        try await base.fetchAll()
    }

    nonisolated func save(_ entry: BookExtraEntry) async throws {
        try await base.save(entry)
    }

    @discardableResult
    func update(bookID: String, _ mutation: @Sendable (inout BookExtraEntry) throws -> Void) async throws -> BookExtraEntry {
        let injectedError = coverSaveError
        return try await base.update(bookID: bookID) { current in
            let previousCover = current.customCover
            try mutation(&current)
            if let injectedError, current.customCover != previousCover {
                throw injectedError
            }
        }
    }

    nonisolated func remove(bookID: String) async throws {
        try await base.remove(bookID: bookID)
    }

    nonisolated func setGroupID(_ groupID: String?, bookID: String) async throws {
        try await base.setGroupID(groupID, bookID: bookID)
    }

    nonisolated func setGroupID(_ groupID: String?, shelfBookIDs: [String]) async throws -> Set<String> {
        try await base.setGroupID(groupID, shelfBookIDs: shelfBookIDs)
    }

    nonisolated func clearGroupID(_ groupID: String) async throws {
        try await base.clearGroupID(groupID)
    }

    nonisolated func isCustomCoverReferenced(_ fileName: String) async throws -> Bool {
        try await base.isCustomCoverReferenced(fileName)
    }
}

private actor DetailOverrideHTTP: XBSHTTPLoading {
    private(set) var requests: [String] = []

    func load(_ request: RequestDescriptor) async throws -> LoadedResponse {
        requests.append(request.url)
        switch request.url {
        case "https://xbs-detail.example/book/1":
            let payload = #"{"desc":"修真，去假存真","tocUrl":"https://xbs-detail.example/toc/1"}"#
            return LoadedResponse(
                finalURL: request.url, statusCode: 200,
                headers: ["Content-Type": "application/json"],
                rawData: Data(payload.utf8), text: payload, runtimeEngine: .http
            )
        case "https://xbs-detail.example/toc/1":
            let payload = #"{"chapters":[{"title":"第一章","url":"https://xbs-detail.example/ch/1"}]}"#
            return LoadedResponse(
                finalURL: request.url, statusCode: 200,
                headers: ["Content-Type": "application/json"],
                rawData: Data(payload.utf8), text: payload, runtimeEngine: .http
            )
        default:
            return LoadedResponse(
                finalURL: request.url, statusCode: 404,
                headers: ["Content-Type": "text/plain"],
                rawData: Data(), text: "", runtimeEngine: .http
            )
        }
    }
}

private final class WorkflowSocket: LegadoWebSocketConnectionProtocol, @unchecked Sendable {
    let path: String? = "/bookSourceDebug"
    let isOpen = true
    let closed = XCTestExpectation(description: "debug closed")
    private let lock = NSLock()
    private var lines: [String] = []
    var messages: [String] { lock.withLock { lines } }
    func sendText(_ text: String) { lock.withLock { lines.append(text) } }
    func sendPing() {}
    func close(code: UInt16, reason: String) { closed.fulfill() }
}

private actor WorkflowRunner: SourceActionRunning, LegadoChapterRuleVariableCarrying {
    static let book = "https://workflow.example/book/1"
    static let request = book + #",{"method":"POST"}"#
    static let toc = "https://workflow.example/toc/1"
    static let base = "https://workflow.example/c/"
    static let first = base + "1?q=%2520"
    static let second = base + "2?q=%2520"
    struct Call {
        let url: String
        let next: String?
        let pages: Int
        let book: [String: String]
        let variables: [String: String]
    }
    private(set) var calls: [Call] = []
    private(set) var detailRequests: [String] = []
    private(set) var discoveryKeys: [String] = []
    private(set) var catalogURLs: [String] = []
    private let body: String
    private let tocURL: String?
    private let onlyVolume: Bool
    private let cancelSearch: Bool
    private let restriction: (String, Int)?
    private let detailError: Error?

    init(body: String = String(repeating: "雨落在窗台上，远处传来了清脆的钟声。", count: 15), toc: String? = nil,
         onlyVolume: Bool = false, cancelSearch: Bool = false, restriction: (String, Int)? = nil,
         detailError: Error? = nil) {
        self.onlyVolume = onlyVolume
        self.cancelSearch = cancelSearch
        self.restriction = restriction
        self.body = body
        self.tocURL = toc
        self.detailError = detailError
    }

    private func report(_ action: String) -> SourceRunReport {
        var result = SourceRunReport(sourceID: "fixture", sourceName: "样例", actionID: action, success: true,
                        runtimeEngine: "fixture", requestURL: nil, message: nil, elapsedMs: 0)
        if restriction?.0 == action { result.responseStatusCode = restriction?.1 }
        return result
    }
    func runSearch(source: NormalizedBookSource, keyword: String, page: Int) async throws -> ([SearchBookItem], SourceRunReport) {
        if cancelSearch { throw CancellationError() }
        let item = SearchBookItem(sourceID: source.alias, sourceName: source.sourceName, sourceType: "text",
            weight: 0, bookName: "样例", author: "作者", detailUrl: Self.book, detailRequestUrl: Self.request,
            url: nil, cover: nil, desc: nil, category: nil, status: nil, lastChapterTitle: nil, wordCount: "123")
        return ([item], report("search"))
    }
    func runBookWorld(source: NormalizedBookSource, category: String, filterKey: String?, filterValue: String?,
                      extraFilters: [String: String], actionOverride: NormalizedSourceAction?,
                      pageIndex: Int) async throws -> ([SearchBookItem], SourceRunReport) {
        discoveryKeys.append(category)
        return try await runSearch(source: source, keyword: category, page: pageIndex)
    }
    func runBookDetail(source: NormalizedBookSource, inputURL: String,
                       book: [String: String]) async throws -> (BookDetailModel, SourceRunReport) {
        if let detailError { throw detailError }
        detailRequests.append(book["detailRequestUrl"] ?? "")
        return (BookDetailModel(sourceID: source.alias, sourceName: source.sourceName, title: "样例",
                chapterListUrl: tocURL, url: Self.book, tocHtml: "目录数据"), report("detail"))
    }
    func runChapterList(source: NormalizedBookSource, inputURL: String, book: [String: String],
                        runPreUpdateJs: Bool) async throws -> ([ChapterItem], SourceRunReport) {
        catalogURLs.append(inputURL)
        let items = [
            ChapterItem(sourceID: source.alias, title: "卷一", url: "", index: 0, isVolume: true),
            ChapterItem(sourceID: source.alias, title: "第一章", url: Self.first, baseUrl: Self.base,
                        bookUrl: Self.book, index: 1, ruleVariables: ["value": "42"]),
            ChapterItem(sourceID: source.alias, title: "第二章", url: Self.second, index: 2)
        ]
        return (onlyVolume ? Array(items.prefix(1)) : items, report("list"))
    }
    func runChapterContent(source: NormalizedBookSource, inputURL: String, maxPageCount: Int, nextChapterURL: String?,
                           chapterTitle: String?, book: [String: String]) async throws -> (ChapterContentModel, SourceRunReport) {
        throw ReaderError.storageFailure("未传入章节变量")
    }
    func runChapterContent(source: NormalizedBookSource, inputURL: String, maxPageCount: Int, nextChapterURL: String?,
                           chapterTitle: String?, book: [String: String],
                           chapterVariables: [String: String]) async throws -> (ChapterContentModel, SourceRunReport) {
        calls.append(Call(url: inputURL, next: nextChapterURL, pages: maxPageCount, book: book, variables: chapterVariables))
        return (ChapterContentModel(sourceID: source.alias, title: chapterTitle, rawContent: body, cleanContent: body,
                                    nextPageUrl: nil, finalURL: inputURL), report("content"))
    }
    func runChapterReviews(source: NormalizedBookSource, chapterURL: String, title: String?,
                           nextChapterURL: String?) async throws -> ([LegadoChapterReviewItem], SourceRunReport) {
        throw ReaderError.storageFailure("unexpected review")
    }
}

private actor ScriptedXBSHTTP: XBSHTTPLoading {
    private var bodies: [String]
    private(set) var callCount = 0

    init(bodies: [String]) {
        self.bodies = bodies
    }

    func enqueue(_ body: String) {
        bodies.append(body)
    }

    func load(_ request: RequestDescriptor) async throws -> LoadedResponse {
        callCount += 1
        let body = bodies.isEmpty ? "" : bodies.removeFirst()
        return LoadedResponse(
            finalURL: request.url,
            statusCode: 200,
            headers: ["Content-Type": "text/html; charset=utf-8"],
            rawData: Data(body.utf8),
            text: body,
            runtimeEngine: .http
        )
    }
}

@MainActor
private final class ScriptedXBSWebView: XBSWebViewLoading {
    private var responses: [XBSWebViewResponse]
    private(set) var callCount = 0

    init(responses: [XBSWebViewResponse]) {
        self.responses = responses
    }

    func load(_ request: XBSWebViewRequest) async throws -> XBSWebViewResponse {
        callCount += 1
        if responses.isEmpty {
            return XBSWebViewResponse(data: Data(), finalURL: request.url)
        }
        return responses.removeFirst()
    }
}

private actor GatedXBSHTTP: XBSHTTPLoading {
    private var pendingByURL: [String: CheckedContinuation<String, Never>] = [:]
    private var suspendedWaiters: [String: CheckedContinuation<Void, Never>] = [:]
    private var immediateBodies: [String: [String]] = [:]

    func enqueueImmediate(url: String, body: String) {
        immediateBodies[url, default: []].append(body)
    }

    func waitUntilSuspended(url: String) async {
        if pendingByURL[url] != nil { return }
        await withCheckedContinuation { continuation in
            suspendedWaiters[url] = continuation
        }
    }

    func release(url: String, body: String) {
        if let continuation = pendingByURL.removeValue(forKey: url) {
            continuation.resume(returning: body)
        }
    }

    func load(_ request: RequestDescriptor) async throws -> LoadedResponse {
        let body: String
        if var queued = immediateBodies[request.url], !queued.isEmpty {
            body = queued.removeFirst()
            immediateBodies[request.url] = queued
        } else {
            body = await withCheckedContinuation { continuation in
                pendingByURL[request.url] = continuation
                if let waiter = suspendedWaiters.removeValue(forKey: request.url) {
                    waiter.resume()
                }
            }
        }
        return LoadedResponse(
            finalURL: request.url,
            statusCode: 200,
            headers: ["Content-Type": "text/html; charset=utf-8"],
            rawData: Data(body.utf8),
            text: body,
            runtimeEngine: .http
        )
    }
}
