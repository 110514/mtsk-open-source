import Foundation
import XCTest
@testable import mtsk

/// 覆盖聚合源目录解析取消、按需前缀发布、无 jsLib JSContext 池化复用与发现页并发合并的回归测试。
final class AggregationSourcePerformanceRegressionTests: XCTestCase {

    // MARK: - 1. ReaderCatalogSessionStore: 取消与按需前缀发布

    func testCatalogSessionCancelsAfterFullWaiterCancelsEvenWhenPrefixDelivered() async throws {
        let store = ReaderCatalogSessionStore()
        let firstGate = AsyncTestGate()
        let chapters = makeChapters(count: 5)
        let buildCount = LockedCounter()

        // 让完整目录请求先持有会话，等前缀订阅实际加入后才发布。
        // 两个并发 Task 的创建顺序不能保证它们进入 actor 的顺序。
        let started = AsyncTestGate()
        let fullTask = Task {
            try await store.value(for: "agg::book1", target: nil) { channel in
                await started.releaseAll()
                let joined = await self.waitUntil { channel.needsPrefix }
                guard joined else { throw ReaderError.storageFailure("前缀请求未加入会话") }
                await channel.publishIfNeeded(chapterCount: 3) {
                    buildCount.increment()
                    return Array(chapters.prefix(3))
                }
                // 满足唯一前缀等待者后再次调用应跳过 buildPrefix
                await channel.publishIfNeeded(chapterCount: 4) {
                    buildCount.increment()
                    return Array(chapters.prefix(4))
                }
                try await firstGate.enterAndWait()
                return (chapters, Self.stubReport(actionID: "chapterList"))
            }
        }
        try await started.enterAndWait()
        let prefixTask = Task {
            try await store.value(
                for: "agg::book1",
                target: .init(chapterURL: chapters[0].url, chapterIndex: 0, followingCount: 1)
            ) { _ in
                XCTFail("prefix waiter should coalesce onto active catalog session")
                return ([], Self.stubReport(actionID: "chapterList"))
            }
        }

        let prefixOutput = try await prefixTask.value
        XCTAssertEqual(prefixOutput.0.count, 3)
        await firstGate.waitUntilEntered(count: 1)
        XCTAssertEqual(buildCount.value, 1)

        // 完整目录等待者取消后，即使此前已 deliveredPrefix 也必须终止后台解析并移除会话
        fullTask.cancel()
        do {
            _ = try await fullTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError { }

        let cancelled = await waitUntil { await firstGate.cancelledCount >= 1 }
        XCTAssertTrue(cancelled)

        // 重入同 key 应开启全新会话而非挂靠已终止任务
        let restarts = LockedCounter()
        let fresh = try await store.value(for: "agg::book1", target: nil) { _ in
            restarts.increment()
            return (chapters, Self.stubReport(actionID: "chapterList"))
        }
        XCTAssertEqual(restarts.value, 1)
        XCTAssertEqual(fresh.0.count, 5)
    }

    func testCatalogSessionPublishesPrefixOnlyWhilePrefixWaiterIsActive() async throws {
        let store = ReaderCatalogSessionStore()
        let startedGate = AsyncTestGate()
        let midGate = AsyncTestGate()
        let finishGate = AsyncTestGate()
        let chapters = makeChapters(count: 6)
        let buildCalls = LockedCounter()

        // 仅详情页预取（target == nil）时，buildPrefix 不应执行
        let fullTask = Task {
            try await store.value(for: "agg::book2", target: nil) { channel in
                await channel.publishIfNeeded(chapterCount: 2) {
                    buildCalls.increment()
                    return Array(chapters.prefix(2))
                }
                await startedGate.releaseAll()
                try await midGate.enterAndWait()
                // 中途有阅读器带 openingTarget 加入后应立刻发布一次
                await channel.publishIfNeeded(chapterCount: 3) {
                    buildCalls.increment()
                    return Array(chapters.prefix(3))
                }
                // 满足后再调应继续跳过
                await channel.publishIfNeeded(chapterCount: 4) {
                    buildCalls.increment()
                    return Array(chapters.prefix(4))
                }
                try await finishGate.enterAndWait()
                return (chapters, Self.stubReport(actionID: "chapterList"))
            }
        }

        try await startedGate.enterAndWait()
        XCTAssertEqual(buildCalls.value, 0)

        let prefixTask = Task {
            try await store.value(
                for: "agg::book2",
                target: .init(chapterURL: chapters[0].url, chapterIndex: 0, followingCount: 1)
            ) { _ in
                XCTFail("prefix waiter should join active session")
                return ([], Self.stubReport(actionID: "chapterList"))
            }
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        await midGate.releaseAll()

        let prefix = try await prefixTask.value
        XCTAssertEqual(prefix.0.count, 3)
        await finishGate.releaseAll()
        let full = try await fullTask.value
        XCTAssertEqual(full.0.count, 6)
        XCTAssertEqual(buildCalls.value, 1)
    }

    // MARK: - 2. ChapterListViewModel: 取消传播、重试与交错竞态保护

    @MainActor
    func testChapterListViewModelCancelPropagationRetryAndInterleavedLoadIsolation() async throws {
        let (container, cleanup) = try makeTempContainer(prefix: "chapterlist-cancel")
        defer { cleanup() }

        let source = try await importLegadoSource(into: container, name: "测试目录源", url: "https://toc-cancel.example")
        let gate = AsyncTestGate()
        let runner = ConfigurableStubRunner(
            chapters: makeChapters(count: 4, sourceID: source.alias),
            onChapterList: { try await gate.enterAndWait() }
        )
        let fetchUseCase = FetchChapterListUseCase(
            sourceRepository: container.sourceRepository,
            cacheRepository: container.cacheRepository,
            runner: runner
        )
        let detail = BookDetailModel(
            sourceID: source.alias,
            sourceName: source.source.sourceName,
            title: "测试书",
            author: "作者",
            chapterListUrl: "https://toc-cancel.example/book/1/toc",
            url: "https://toc-cancel.example/book/1"
        )
        let viewModel = ChapterListViewModel(
            detail: detail,
            bookID: "\(source.alias)::https://toc-cancel.example/book/1",
            fetchChapterListUseCase: fetchUseCase,
            searchBooksUseCase: container.searchBooksUseCase,
            fetchBookDetailUseCase: container.fetchBookDetailUseCase,
            fetchChapterContentUseCase: container.fetchChapterContentUseCase,
            saveReadingProgressUseCase: container.saveReadingProgressUseCase,
            progressRepository: container.progressRepository,
            commitPreparedSourceSwitchUseCase: container.commitPreparedSourceSwitchUseCase
        )

        // 1. 单等待者取消必须传导至底层抓取并重置 didAttemptInitialLoad，允许后续重新加载
        let prefetch = Task { @MainActor in await viewModel.loadIfNeeded() }
        await gate.waitUntilEntered(count: 1)
        prefetch.cancel()
        await prefetch.value
        let didCancel = await waitUntil { await gate.cancelledCount >= 1 }
        XCTAssertTrue(didCancel)
        XCTAssertTrue(viewModel.chapters.isEmpty)
        XCTAssertFalse(viewModel.isLoading)

        // 2. 取消后立即重开新加载：新加载进行中时 isLoading 保持 true，不因旧任务收尾被误清
        await gate.reset()
        let firstFinished = LockedCounter()
        let secondLoad = Task { @MainActor in
            await viewModel.loadIfNeeded()
            firstFinished.increment()
        }
        await gate.waitUntilEntered(count: 1)
        XCTAssertTrue(viewModel.isLoading)

        // 3. 双等待者只取消其一：被取消方立即返回且不取消底层任务，另一等待者仍拿到完整目录
        let secondWaiter = Task { @MainActor in await viewModel.load() }
        let bothJoined = await waitUntil(timeoutSeconds: 1.0) { viewModel.activeLoadWaiterCount == 2 }
        XCTAssertTrue(bothJoined)
        secondLoad.cancel()
        let firstReturned = await waitUntil(timeoutSeconds: 1.0) { firstFinished.value == 1 }
        XCTAssertTrue(firstReturned, "Cancelled waiter must return promptly without waiting for surviving waiter")
        await secondLoad.value
        let cancelledDuringShared = await gate.cancelledCount
        XCTAssertEqual(cancelledDuringShared, 0)
        XCTAssertEqual(viewModel.activeLoadWaiterCount, 1)
        XCTAssertTrue(viewModel.isLoading)

        await gate.releaseAll()
        await secondWaiter.value
        XCTAssertEqual(viewModel.chapters.count, 4)
        XCTAssertFalse(viewModel.isLoading)
        XCTAssertEqual(viewModel.activeLoadWaiterCount, 0)
    }

    // MARK: - 3. JSRuntime / LegadoRuleAnalyzer: 无 jsLib 池化复用、隔离与内存回收

    func testJSRuntimeReusesPooledContextWithHooksIsolatesGlobalsAndReleasesUnderPressure() throws {
        let runtime = JSRuntime(environment: .current, cryptoBridge: CryptoBridge())
        let analyzer = LegadoRuleAnalyzer(
            htmlXPathParser: HTMLXPathParser(),
            jsonPathParser: JSONPathParser(),
            javaScriptRuntime: runtime,
            urlNormalizer: URLNormalizer()
        )
        let source = try JSONDecoder().decode(
            LegadoBookSource.self,
            from: Data(#"{"bookSourceName":"无JSLib聚合源","bookSourceUrl":"https://agg-toc.example","enabled":true}"#.utf8)
        )
        let chapterURLScript = """
        var m = String(baseUrl || "").match(/bookId=(\\d+)/);
        var data = JSON.stringify({ BookID: m ? m[1] : "", ChapterSeqNo: [Number(result)] });
        "https://novel.example/ads-read," + JSON.stringify({ method: "POST", body: data });
        """

        for index in 1...20 {
            let params = LegadoRuntimeParams(
                key: nil, page: 1, baseURL: "https://novel.example/all-chapter?bookId=1140314678",
                book: [:], chapter: [:], filters: [:], source: source
            )
            let url = try XCTUnwrap(analyzer.evaluateLegadoJS(script: chapterURLScript, result: "\(index)", params: params) as? String)
            // 请求 body 本身是 JSON 字符串。分层解析，验证实际提交的章节参数。
            let parts = url.split(separator: ",", maxSplits: 1)
            XCTAssertEqual(parts.first, "https://novel.example/ads-read")
            let options = try XCTUnwrap(parts.dropFirst().first)
            let request = try JSONDecoder().decode([String: String].self, from: Data(options.utf8))
            XCTAssertEqual(request["method"], "POST")
            let body = try XCTUnwrap(request["body"])
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
            XCTAssertEqual(payload["BookID"] as? String, "1140314678")
            XCTAssertEqual(payload["ChapterSeqNo"] as? [Int], [index])
        }
        XCTAssertEqual(runtime.reusableContextMissCount, 1)
        XCTAssertEqual(runtime.reusableContextPoolCount, 1)

        // 写入非基线全局并覆写 java 后，下一次 hooks == nil 求值必须见到干净基线
        let dirtyParams = LegadoRuntimeParams(
            key: nil, page: 1, baseURL: "https://novel.example/all-chapter?bookId=99",
            book: [:], chapter: [:], filters: [:], source: source
        )
        for title in ["第一本", "第二本"] {
            let parsed = try analyzer.evaluateLegadoJS(
                script: "org.jsoup.Jsoup.parse(result).select('h1').text();",
                result: "<h1>\(title)</h1>",
                params: dirtyParams
            )
            XCTAssertEqual(parsed as? String, title)
        }
        _ = try analyzer.evaluateLegadoJS(
            script: "this.leakedMarker = 'dirty'; this.java = { custom: true }; 'ok';",
            result: "1",
            params: dirtyParams
        )
        let baseline = try runtime.evaluateSync(
            script: "return JSON.stringify({ leaked: typeof leakedMarker, hasLog: typeof java.log, custom: java.custom === true });",
            config: ["bookSourceUrl": "https://plain.example"],
            params: [:], result: nil, hooks: nil
        ) as? String
        XCTAssertEqual(baseline, #"{"leaked":"undefined","hasLog":"function","custom":false}"#)
        XCTAssertEqual(runtime.reusableContextMissCount, 1)

        // 不可删除全局污染必须丢弃上下文不回池
        _ = try analyzer.evaluateLegadoJS(
            script: "Object.defineProperty(this, 'pinnedLeak', { value: 42, configurable: false }); 'polluted';",
            result: "1",
            params: dirtyParams
        )
        XCTAssertEqual(runtime.reusableContextPoolCount, 0)
        let clean = try runtime.evaluateSync(
            script: "return typeof pinnedLeak;",
            config: ["bookSourceUrl": "https://plain.example"],
            params: [:], result: nil, hooks: nil
        ) as? String
        XCTAssertEqual(clean, "undefined")
        XCTAssertEqual(runtime.reusableContextMissCount, 2)
        XCTAssertEqual(runtime.reusableContextPoolCount, 1)

        // 内存告警时必须清空闲置池化上下文
        runtime.releaseCachesUnderPressure()
        XCTAssertEqual(runtime.reusableContextPoolCount, 0)
    }

    // MARK: - 4. DiscoverViewModel: loadEntry 与 page(of:) 并发去重

    @MainActor
    func testDiscoverViewModelCoalescesConcurrentLoadEntryAndPageRequests() async throws {
        let (container, cleanup) = try makeTempContainer(prefix: "discover-coalesce")
        defer { cleanup() }

        let suiteName = "discover-coalesce-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let source = try await importLegadoSource(
            into: container,
            name: "测试聚合发现源",
            url: "https://discover-agg.example",
            exploreURL: "男频·都市::https://discover-agg.example/rank?groupid=1505&start={{page}}"
        )
        let gate = AsyncTestGate()
        let runner = ConfigurableStubRunner(onBookWorld: { try await gate.enterAndWait() })
        let viewModel = DiscoverViewModel(
            sourceRepository: container.sourceRepository,
            fetchSourceBookWorldUseCase: FetchSourceBookWorldUseCase(sourceRepository: container.sourceRepository, runner: runner),
            discoverEntryResolver: container.discoverEntryResolver,
            userDefaults: defaults
        )

        await viewModel.load(loadFirstEntry: false)
        await viewModel.switchSource(source)
        let firstEntry = try XCTUnwrap(viewModel.selectedEntry)

        let entryTask = Task { @MainActor in
            await viewModel.loadEntry(firstEntry, allowAutoFallback: false, autoAdvanceFromEmpty: false)
        }
        await gate.waitUntilEntered(count: 1)
        let pageTask = Task { @MainActor in
            try await viewModel.page(of: firstEntry, pageIndex: 1, priority: .interactive)
        }
        try await Task.sleep(nanoseconds: 40_000_000)

        await gate.releaseAll()
        await entryTask.value
        let page = try await pageTask.value

        let requests = await gate.enteredCount
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(viewModel.items.map(\.bookName), ["并发合并样本书"])
        XCTAssertEqual(page.items.map(\.bookName), ["并发合并样本书"])
    }

    // MARK: - Helpers

    @MainActor
    private func makeTempContainer(prefix: String) throws -> (DependencyContainer, () -> Void) {
        let filename = "\(prefix)-\(UUID().uuidString).sqlite"
        let directory = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
            .appendingPathComponent("mtsk")
        let container = DependencyContainer(databaseFilename: filename)
        return (container, {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(filename + suffix))
            }
        })
    }

    private func importLegadoSource(
        into container: DependencyContainer,
        name: String,
        url: String,
        exploreURL: String = ""
    ) async throws -> StoredSource {
        let rawJSON = """
        [{"bookSourceName":"\(name)","bookSourceUrl":"\(url)","enabled":true,"enabledExplore":\(!exploreURL.isEmpty),"exploreUrl":"\(exploreURL.replacingOccurrences(of: "\n", with: "\\n"))","ruleExplore":{"bookList":".item","name":".title@text","bookUrl":".title@href"},"ruleToc":{"chapterList":".chapter","chapterName":"a@text","chapterUrl":"a@href"}}]
        """
        _ = try await container.importSourcesUseCase.execute(rawJSON: rawJSON)
        let all = try await container.sourceRepository.fetchAll()
        return try XCTUnwrap(all.first { $0.source.sourceName == name })
    }

    private func makeChapters(count: Int, sourceID: String = "agg") -> [ChapterItem] {
        (0..<count).map { idx in
            ChapterItem(sourceID: sourceID, title: "第\(idx + 1)章", url: "https://agg.example/chapter/\(idx + 1)", index: idx)
        }
    }

    private static func stubReport(actionID: String, sourceID: String = "agg") -> SourceRunReport {
        SourceRunReport(sourceID: sourceID, sourceName: sourceID, actionID: actionID, success: true,
                        runtimeEngine: "legado", requestURL: "https://agg.example/\(actionID)", message: nil, elapsedMs: 1)
    }

    private func waitUntil(timeoutSeconds: TimeInterval = 1.0, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return await condition()
    }
}

// MARK: - Shared Test Doubles

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    func increment() {
        lock.lock()
        _value += 1
        lock.unlock()
    }
}

private actor AsyncTestGate {
    private(set) var enteredCount = 0
    private(set) var cancelledCount = 0
    private var released = false
    private var enterWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var suspended: [UUID: CheckedContinuation<Void, Error>] = [:]

    func reset() {
        enteredCount = 0
        cancelledCount = 0
        released = false
    }

    func waitUntilEntered(count: Int) async {
        if enteredCount >= count { return }
        await withCheckedContinuation { enterWaiters.append((count, $0)) }
    }

    func enterAndWait() async throws {
        enteredCount += 1
        let ready = enterWaiters.filter { enteredCount >= $0.0 }
        enterWaiters.removeAll { enteredCount >= $0.0 }
        for item in ready { item.1.resume() }
        if released { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                if released { continuation.resume(); return }
                suspended[id] = continuation
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func releaseAll() {
        released = true
        let pending = suspended.values
        suspended.removeAll()
        pending.forEach { $0.resume() }
    }

    private func cancel(_ id: UUID) {
        guard let waiter = suspended.removeValue(forKey: id) else { return }
        cancelledCount += 1
        waiter.resume(throwing: CancellationError())
    }
}

private struct ConfigurableStubRunner: SourceActionRunning {
    var chapters: [ChapterItem] = []
    var onBookWorld: (@Sendable () async throws -> Void)? = nil
    var onChapterList: (@Sendable () async throws -> Void)? = nil

    func runSearch(source: NormalizedBookSource, keyword: String, page: Int) async throws -> ([SearchBookItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runBookWorld(
        source: NormalizedBookSource, category: String, filterKey: String?, filterValue: String?,
        extraFilters: [String: String], actionOverride: NormalizedSourceAction?, pageIndex: Int
    ) async throws -> ([SearchBookItem], SourceRunReport) {
        try await onBookWorld?()
        let item = SearchBookItem(
            sourceID: source.alias, sourceName: source.sourceName, sourceType: source.sourceType,
            weight: source.weight, bookName: "并发合并样本书", author: "测试作者",
            detailUrl: "\(source.sourceUrl)/book/\(pageIndex)", url: "\(source.sourceUrl)/book/\(pageIndex)",
            cover: nil, desc: nil, category: category, status: nil, lastChapterTitle: nil, wordCount: nil
        )
        let report = SourceRunReport(sourceID: source.alias, sourceName: source.sourceName, actionID: "bookWorld",
                                     success: true, runtimeEngine: "legado", requestURL: "\(source.sourceUrl)/rank",
                                     message: nil, elapsedMs: 1)
        return ([item], report)
    }

    func runBookDetail(source: NormalizedBookSource, inputURL: String, book: [String: String]) async throws -> (BookDetailModel, SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runChapterList(source: NormalizedBookSource, inputURL: String, book: [String: String], runPreUpdateJs: Bool) async throws -> ([ChapterItem], SourceRunReport) {
        try await onChapterList?()
        let report = SourceRunReport(sourceID: source.alias, sourceName: source.sourceName, actionID: "chapterList",
                                     success: true, runtimeEngine: "legado", requestURL: inputURL, message: nil, elapsedMs: 1)
        return (chapters, report)
    }

    func runChapterContent(source: NormalizedBookSource, inputURL: String, maxPageCount: Int, nextChapterURL: String?, chapterTitle: String?, book: [String: String]) async throws -> (ChapterContentModel, SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runChapterReviews(source: NormalizedBookSource, chapterURL: String, title: String?, nextChapterURL: String?) async throws -> ([LegadoChapterReviewItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }
}
