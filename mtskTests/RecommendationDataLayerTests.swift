import XCTest
@testable import mtsk

/// 推荐数据层纯逻辑：feed 快照、搜索缓存、健康分、镜像去重、分组轮换、画像指纹。
final class RecommendationDataLayerTests: XCTestCase {
    private func makeBook(
        _ index: Int,
        sourceID: String = "src-a",
        bookName: String? = nil,
        author: String? = "作者甲"
    ) -> RecommendedBook {
        RecommendedBook(
            item: SearchBookItem(
                sourceID: sourceID,
                sourceName: "测试书源",
                sourceType: "text",
                weight: 10,
                bookName: bookName ?? "测试书 \(index)",
                author: author,
                detailUrl: "https://example.test/book/\(index)",
                detailRequestUrl: "https://example.test/book/\(index)?token=secret",
                url: nil,
                cover: "https://example.test/cover/\(index).jpg",
                desc: String(repeating: "简介", count: 200),
                category: "玄幻",
                status: "连载",
                lastChapterTitle: nil,
                wordCount: nil,
                origins: [sourceID],
                infoHtml: "<html>正文</html>"
            ),
            score: Double(100 - index),
            reason: "热门推荐",
            genre: "玄幻",
            mediaKind: .text
        )
    }

    // MARK: - feed 快照

    func testSnapshotRoundTripDropsSensitiveFieldsAndTruncatesDesc() {
        let snapshot = RecommendationFeedSnapshot(
            feed: [makeBook(0), makeBook(1)],
            lanes: [:], personalized: true,
            savedAt: Date(timeIntervalSince1970: 1_000_000)
        )
        let data = try! JSONEncoder().encode(snapshot)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("token=secret"))
        XCTAssertFalse(text.contains("infoHtml"))
        let decoded = try! JSONDecoder().decode(RecommendationFeedSnapshot.self, from: data)
        XCTAssertEqual(decoded.entries.count, 2)
        XCTAssertEqual(decoded.entries[0].desc?.count, 240)
        XCTAssertEqual(decoded.entries[0].recommendedBook.item.bookName, "测试书 0")
        XCTAssertNil(decoded.entries[0].item.detailRequestUrl)
        XCTAssertNil(decoded.entries[0].item.infoHtml)
    }

    func testSnapshotStaleAfterSixHours() {
        let savedAt = Date(timeIntervalSince1970: 1_000_000)
        let snapshot = RecommendationFeedSnapshot(
            feed: [makeBook(0)], lanes: [:], personalized: false, savedAt: savedAt
        )
        XCTAssertFalse(snapshot.isStale(now: savedAt.addingTimeInterval(5 * 3600)))
        XCTAssertTrue(snapshot.isStale(now: savedAt.addingTimeInterval(7 * 3600)))
    }

    func testSnapshotFilteredDropsDeletedDismissedAndExcluded() {
        let books = [
            makeBook(0, sourceID: "alive"),
            makeBook(1, sourceID: "deleted"),
            makeBook(2, sourceID: "alive", bookName: "被否的书"),
            makeBook(3, sourceID: "alive", bookName: "已读的书")
        ]
        let snapshot = RecommendationFeedSnapshot(
            feed: books, lanes: [:], personalized: false
        )
        let filtered = snapshot.filtered(
            validSourceIDs: ["alive"],
            dismissedIDs: [BookRankingEngine.normalized("被否的书")],
            excludedTitles: [BookRankingEngine.normalized("已读的书")]
        )
        XCTAssertEqual(filtered.entries.map(\.bookName), ["测试书 0"])
        // validSourceIDs 为 nil（未知）时不按书源过滤。
        let unknown = snapshot.filtered(validSourceIDs: nil, dismissedIDs: [], excludedTitles: [])
        XCTAssertEqual(unknown.entries.count, 4)
    }

    func testSnapshotStoreCorruptDataSelfHeals() {
        let suite = "RecommendationDataLayerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("not-json".utf8), forKey: "bs_recommendationFeedSnapshot.v1")
        XCTAssertNil(RecommendationFeedSnapshotStore.load(defaults: defaults))
        XCTAssertNil(defaults.data(forKey: "bs_recommendationFeedSnapshot.v1"))

        let snapshot = RecommendationFeedSnapshot(
            feed: [makeBook(0)], lanes: [:], personalized: false
        )
        RecommendationFeedSnapshotStore.save(snapshot, defaults: defaults)
        XCTAssertEqual(
            RecommendationFeedSnapshotStore.load(defaults: defaults)?.entries.count, 1
        )
        RecommendationFeedSnapshotStore.clear(defaults: defaults)
        XCTAssertNil(RecommendationFeedSnapshotStore.load(defaults: defaults))
    }

    // MARK: - 搜索结果缓存

    func testSearchResultCacheTTLAndFingerprintInvalidation() {
        let cache = RecommendationSearchResultCache(ttl: 600)
        let now = Date(timeIntervalSince1970: 1_000_000)
        let items = [makeBook(0).item]
        cache.store(items, keyword: "斗破", alias: "src-a", fingerprint: "fp1", now: now)
        // TTL 带 ±20% 确定性抖动：0.8 倍内必命中，1.2 倍后必过期。
        XCTAssertEqual(
            cache.value(keyword: "斗破", alias: "src-a", fingerprint: "fp1",
                        now: now.addingTimeInterval(479))?.count, 1
        )
        XCTAssertNil(cache.value(keyword: "斗破", alias: "src-a", fingerprint: "fp1",
                                 now: now.addingTimeInterval(721)))
        // 书源变更（指纹不同）失效。
        cache.store(items, keyword: "斗破", alias: "src-a", fingerprint: "fp1", now: now)
        XCTAssertNil(cache.value(keyword: "斗破", alias: "src-a", fingerprint: "fp2", now: now))
        // 关键词/书源不同不串。
        cache.store(items, keyword: "斗破", alias: "src-a", fingerprint: "fp1", now: now)
        XCTAssertNil(cache.value(keyword: "完美", alias: "src-a", fingerprint: "fp1", now: now))
        XCTAssertNil(cache.value(keyword: "斗破", alias: "src-b", fingerprint: "fp1", now: now))
    }

    // MARK: - 健康分

    func testHealthScoreOrdering() {
        let fastReliable = SourceHealthScore.score(
            consecutiveFailures: 0, successRate: 0.95, sampleCount: 20, latencyMs: 600
        )
        let unknown = SourceHealthScore.score(
            consecutiveFailures: 0, successRate: nil, sampleCount: 0, latencyMs: nil
        )
        let slow = SourceHealthScore.score(
            consecutiveFailures: 0, successRate: 0.9, sampleCount: 20, latencyMs: 9_000
        )
        let failing = SourceHealthScore.score(
            consecutiveFailures: 4, successRate: 0.2, sampleCount: 20, latencyMs: nil
        )
        XCTAssertGreaterThan(fastReliable, unknown)
        XCTAssertGreaterThan(unknown, failing)
        XCTAssertGreaterThan(fastReliable, slow)
        XCTAssertTrue(SourceHealthScore.isDead(
            consecutiveFailures: SourceSearchHealthStore.flagThreshold
        ))
        XCTAssertFalse(SourceHealthScore.isDead(consecutiveFailures: 1))
    }

    func testHealthStoreTotalsExcludeCachedHits() {
        let suite = "RecommendationDataLayerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SourceSearchHealthStore(defaults: defaults)
        func report(success: Bool, message: String? = nil) -> SourceRunReport {
            SourceRunReport(
                sourceID: "src-a", sourceName: "源", actionID: "search",
                success: success, runtimeEngine: "http", requestURL: nil,
                resolvedSourceAlias: "src-a", message: message, elapsedMs: 100
            )
        }
        store.record(reports: [report(success: true)])
        store.record(reports: [report(success: false, message: "[fail] 超时")])
        store.record(reports: [report(success: true, message: "[cached]")])
        let health = store.healthByAlias()["src-a"]
        XCTAssertEqual(health?.successCount, 1)
        XCTAssertEqual(health?.failureCount, 1)
        XCTAssertEqual(health?.successRate, 0.5)
        XCTAssertEqual(health?.consecutiveFailures, 1)
        store.reset(aliases: ["src-a"])
        XCTAssertNil(store.healthByAlias()["src-a"])
    }

    // MARK: - 镜像去重与分组轮换

    func testMirrorKeyIsConservative() {
        XCTAssertNotNil(RecommendationSourceSampling.mirrorKey(
            host: "a.example.com", searchActionID: "search", ruleEngine: "legado", sourceType: "text"
        ))
        XCTAssertNil(RecommendationSourceSampling.mirrorKey(
            host: nil, searchActionID: "search", ruleEngine: nil, sourceType: "text"
        ))
        XCTAssertNil(RecommendationSourceSampling.mirrorKey(
            host: "a.example.com", searchActionID: "", ruleEngine: nil, sourceType: "text"
        ))
        XCTAssertEqual(RecommendationSourceSampling.host(of: "https://A.Example.com/path?q=1"), "a.example.com")
        XCTAssertEqual(RecommendationSourceSampling.host(of: "a.example.com:8080/path"), "a.example.com")
        XCTAssertNil(RecommendationSourceSampling.host(of: ""))
    }

    func testDedupeMirrorsKeepsFirstRepresentative() {
        // (alias, mirrorKey)
        let ranked: [(String, String?)] = [
            ("a1", "host-x"), ("a2", "host-x"), ("b1", nil), ("b2", nil), ("c1", "host-y")
        ]
        let deduped = RecommendationSourceSampling.dedupeMirrors(
            ranked, alias: { $0.0 }, mirrorKey: { $0.1 },
            mirrorGroups: [["b1", "b2"]]
        )
        XCTAssertEqual(deduped.map(\.0), ["a1", "b1", "c1"])
    }

    func testInterleaveByGroupSpreadsSameHost() {
        let ranked = ["x1", "x2", "x3", "y1", "z1"]
        let interleaved = RecommendationSourceSampling.interleaveByGroup(ranked) {
            String($0.prefix(1))
        }
        XCTAssertEqual(interleaved, ["x1", "y1", "z1", "x2", "x3"])
    }

    func testSelectSkipsDeadWhenAliveEnoughAndCapsWindow() {
        let ranked = Array(0..<300)
        let picked = RecommendationSourceSampling.select(
            ranked, limit: 60, offset: 0,
            alias: { "src-\($0)" },
            mirrorKey: { _ in nil },
            mirrorGroups: [],
            groupKey: { "host-\($0)" },
            healthScore: { _ in 0.5 },
            isDead: { $0 >= 200 },
            isWebView: { _ in false }
        )
        // 窗口不超 limit：58 活源 + 2 个半开探测死源，其余死源跳过。
        XCTAssertEqual(picked.count, 60)
        XCTAssertEqual(picked.filter { $0 >= 200 }.count, 2)
    }

    func testSelectDeadOnlyViaHalfOpenProbesWhenAliveInsufficient() {
        // 活源 30 个不足 60 窗口也不拿死源填满：死源只走 2 个探测名额，
        // 避免每轮把整批死源照打一遍；探测成功后健康记账恢复其活源身份。
        let ranked = Array(0..<200)
        let picked = RecommendationSourceSampling.select(
            ranked, limit: 60, offset: 0,
            alias: { "src-\($0)" },
            mirrorKey: { _ in nil },
            mirrorGroups: [],
            groupKey: { "host-\($0)" },
            healthScore: { _ in 0.5 },
            isDead: { $0 >= 30 },
            isWebView: { _ in false }
        )
        XCTAssertEqual(picked.count, 32)
        XCTAssertEqual(picked.filter { $0 < 30 }.count, 30)
        XCTAssertEqual(picked.filter { $0 >= 30 }.count, 2)
    }

    func testSelectSmallPoolFullRunAndRotation() {
        // 全池标死（无活源替代）保留全跑覆盖，不让推荐空转。
        let few = Array(0..<80)
        let full = RecommendationSourceSampling.select(
            few, limit: 60, offset: 0,
            alias: { "src-\($0)" }, mirrorKey: { _ in nil }, mirrorGroups: [],
            groupKey: { "host-\($0)" }, healthScore: { _ in 0.5 },
            isDead: { _ in true }, isWebView: { _ in false }
        )
        XCTAssertEqual(full, few)
        // 小源池有活源时同样跳过死源：活源全跑 + 2 个探测，不再全跑照打。
        let mixed = RecommendationSourceSampling.select(
            few, limit: 60, offset: 0,
            alias: { "src-\($0)" }, mirrorKey: { _ in nil }, mirrorGroups: [],
            groupKey: { "host-\($0)" }, healthScore: { _ in 0.5 },
            isDead: { $0 >= 50 }, isWebView: { _ in false }
        )
        XCTAssertEqual(mixed.count, 52)
        XCTAssertEqual(mixed.filter { $0 >= 50 }.count, 2)

        let many = Array(0..<1000)
        func window(offset: Int) -> [Int] {
            RecommendationSourceSampling.select(
                many, limit: 60, offset: offset,
                alias: { "src-\($0)" }, mirrorKey: { _ in nil }, mirrorGroups: [],
                groupKey: { "host-\($0)" }, healthScore: { _ in 0.5 },
                isDead: { _ in false }, isWebView: { _ in false }
            )
        }
        XCTAssertEqual(window(offset: 0).count, 60)
        XCTAssertNotEqual(Set(window(offset: 0)), Set(window(offset: 60)))
    }

    func testSelectHealthBucketPrioritizesFastReliable() {
        let ranked = Array(0..<300)
        let picked = RecommendationSourceSampling.select(
            ranked, limit: 60, offset: 0,
            alias: { "src-\($0)" }, mirrorKey: { _ in nil }, mirrorGroups: [],
            groupKey: { "host-\($0)" },
            healthScore: { $0 >= 240 ? 0.95 : 0.2 },
            isDead: { _ in false }, isWebView: { _ in false }
        )
        // 健康分高的 60 个（240...299）整体优先于排序靠前的低健康源。
        XCTAssertEqual(Set(picked), Set(240..<300))
    }

    // MARK: - 画像指纹

    func testProfileFingerprintStabilityAndSensitivity() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func entry(title: String = "书甲", progress: String = "已读 10%") -> RecommendationProfileFingerprint.HistoryEntry {
            .init(title: title, author: "作者", lastReadAt: now,
                  isInBookshelf: true, progressSummary: progress)
        }
        let base = RecommendationProfileFingerprint.make(
            history: [entry()], engagement: ["书甲": 0.3],
            localCategories: ["书甲": "玄幻"], now: now
        )
        XCTAssertEqual(base, RecommendationProfileFingerprint.make(
            history: [entry()], engagement: ["书甲": 0.3],
            localCategories: ["书甲": "玄幻"], now: now
        ))
        XCTAssertNotEqual(base, RecommendationProfileFingerprint.make(
            history: [entry(progress: "已读 80%")], engagement: ["书甲": 0.3],
            localCategories: ["书甲": "玄幻"], now: now
        ))
        XCTAssertNotEqual(base, RecommendationProfileFingerprint.make(
            history: [entry()], engagement: ["书甲": 0.9],
            localCategories: ["书甲": "玄幻"], now: now
        ))
        XCTAssertNotEqual(base, RecommendationProfileFingerprint.make(
            history: [entry()], engagement: ["书甲": 0.3],
            localCategories: ["书甲": "仙侠"], now: now
        ))
        // 日期桶：跨天指纹变化，时间衰减至多滞后一天。
        XCTAssertNotEqual(base, RecommendationProfileFingerprint.make(
            history: [entry()], engagement: ["书甲": 0.3],
            localCategories: ["书甲": "玄幻"], now: now.addingTimeInterval(2 * 86_400)
        ))
    }
    // MARK: - 空闲预取条件

    func testPrefetchPolicyConservativeMatrix() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func decide(
            enabled: Bool = true, running: Bool = false, loaded: Bool = false,
            snapshotAge: TimeInterval? = 3600, attemptAge: TimeInterval? = nil,
            network: RecommendationPrefetchNetwork = .wifiOrWired
        ) -> RecommendationPrefetchPolicy.Decision {
            RecommendationPrefetchPolicy.decide(
                personalizationEnabled: enabled,
                pipelineRunning: running,
                alreadyLoaded: loaded,
                snapshotSavedAt: snapshotAge.map { now.addingTimeInterval(-$0) },
                lastAttemptAt: attemptAge.map { now.addingTimeInterval(-$0) },
                network: network,
                now: now
            )
        }
        XCTAssertEqual(decide(), .prefetch)
        XCTAssertEqual(decide(snapshotAge: nil), .prefetch)
        XCTAssertEqual(decide(enabled: false), .skipPersonalizationDisabled)
        XCTAssertEqual(decide(running: true), .skipPipelineRunning)
        XCTAssertEqual(decide(loaded: true), .skipAlreadyLoaded)
        // 30 分钟间隔下限：快照或上次尝试任一太新都不预取，恰好 30 分钟放行。
        XCTAssertEqual(decide(snapshotAge: 29 * 60), .skipTooRecent)
        XCTAssertEqual(decide(snapshotAge: 30 * 60), .prefetch)
        XCTAssertEqual(decide(attemptAge: 60), .skipTooRecent)
        for network in [RecommendationPrefetchNetwork.cellular, .expensive, .offline, .unknown] {
            XCTAssertEqual(decide(network: network), .skipNetwork, "\(network)")
        }
    }

    func testPrefetchNetworkMapping() {
        typealias Policy = RecommendationPrefetchPolicy
        XCTAssertEqual(Policy.network(isSatisfied: true, interfaceMask: 1, isExpensive: false), .wifiOrWired)
        XCTAssertEqual(Policy.network(isSatisfied: true, interfaceMask: 4, isExpensive: false), .wifiOrWired)
        // 蜂窝在场（哪怕同时有 Wi-Fi 接口）按蜂窝处理，不预取。
        XCTAssertEqual(Policy.network(isSatisfied: true, interfaceMask: 1 | 2, isExpensive: false), .cellular)
        XCTAssertEqual(Policy.network(isSatisfied: true, interfaceMask: 2, isExpensive: false), .cellular)
        XCTAssertEqual(Policy.network(isSatisfied: true, interfaceMask: 1, isExpensive: true), .expensive)
        XCTAssertEqual(Policy.network(isSatisfied: false, interfaceMask: 1, isExpensive: false), .offline)
        XCTAssertEqual(Policy.network(isSatisfied: nil, interfaceMask: nil, isExpensive: false), .unknown)
        XCTAssertEqual(Policy.network(isSatisfied: true, interfaceMask: 8, isExpensive: false), .unknown)
    }

    // MARK: - 后台排序发布代次

    func testPublishGateOnlyLatestGenerationAccepted() {
        var gate = RecommendationPublishGate()
        let first = gate.begin()
        XCTAssertTrue(gate.accepts(first))
        let second = gate.begin()
        XCTAssertFalse(gate.accepts(first), "过期计算结果不得上屏")
        XCTAssertTrue(gate.accepts(second))
        XCTAssertFalse(gate.accepts(second + 1))
    }

    // MARK: - explore 榜单召回选源与配额

    func testRankingRecallSelectsCappedRotatedEligibleSources() {
        func candidate(_ alias: String, weight: Int, eligible: Bool = true, webView: Bool = false)
            -> RecommendationRankingRecall.Candidate {
            .init(alias: alias, weight: weight, isDiscoverEligible: eligible, requiresWebView: webView)
        }
        let pool = (0..<10).map { candidate("src-\($0)", weight: 100 - $0) }
            + [candidate("no-discover", weight: 999, eligible: false),
               candidate("webview", weight: 998, webView: true)]
        let first = RecommendationRankingRecall.select(pool, rotation: 0)
        XCTAssertEqual(first.map(\.alias), (0..<6).map { "src-\($0)" })
        // 换一批轮换窗口；无发现能力与 WebView 源永不入选。
        let rotated = RecommendationRankingRecall.select(pool, rotation: 6)
        XCTAssertEqual(rotated.map(\.alias), ["src-6", "src-7", "src-8", "src-9", "src-0", "src-1"])
        XCTAssertEqual(RecommendationRankingRecall.select(pool, rotation: 0, limit: 0), [])
        XCTAssertEqual(
            RecommendationRankingRecall.select(Array(pool.prefix(3)), rotation: 5).count, 3,
            "源少时全取不轮换丢弃"
        )
    }

    func testRankingCandidatesCountInPopularQuotaAndReason() {
        func item(_ index: Int, category: String) -> SearchBookItem {
            SearchBookItem(
                sourceID: "src-\(index)", sourceName: "测试书源", sourceType: "text",
                weight: 100 - index, bookName: "测试书 \(index)", author: "作者 \(index)",
                detailUrl: "https://example.test/book/\(index)", url: nil,
                cover: "https://example.test/cover.jpg", desc: "简介", category: category,
                status: "连载", lastChapterTitle: nil, wordCount: nil
            )
        }
        // 个性化 10 / 热门（含榜单 4 本）10 / 探索 10，limit 20 → 50/30/20 = 10/6/4。
        let genres = ["玄幻", "科幻", "都市", "历史", "悬疑"]
        var candidates: [SearchBookItem] = []
        var lanes: [String: RecommendationLane] = [:]
        for index in 0..<30 {
            let entry = item(index, category: genres[index % genres.count])
            candidates.append(entry)
            lanes[entry.id] = index < 10 ? .personalized : (index < 20 ? .popular : .explore)
        }
        let rankingKeys = Set((10..<14).map { BookRankingEngine.feedbackKey(for: candidates[$0]) })
        var profile = UserTasteProfile()
        profile.genreWeights = ["玄幻": 5.0]
        profile.representativeTitles = ["已读书"]
        let result = BookRankingEngine.rank(
            candidates: candidates, profile: profile, excludedTitles: [], dismissedIDs: [],
            limit: 20, lanes: lanes, rankingKeys: rankingKeys
        )
        XCTAssertEqual(result.count, 20)
        let byLane = Dictionary(grouping: result) { lanes[$0.item.id] ?? .popular }
        XCTAssertEqual(byLane[.personalized]?.count, 10)
        XCTAssertEqual(byLane[.popular]?.count, 6, "榜单计入热门通道，50/30/20 不变")
        XCTAssertEqual(byLane[.explore]?.count, 4)
        let rankingReasons = result.filter { rankingKeys.contains(BookRankingEngine.feedbackKey(for: $0.item)) }
        XCTAssertFalse(rankingReasons.isEmpty)
        for entry in rankingReasons {
            XCTAssertTrue(
                entry.reason.hasPrefix("书源榜单") || entry.reason.contains("同题材"),
                "榜单来源理由未标注：\(entry.reason)"
            )
        }
    }


    // MARK: - 列表分页

    func testFeedPagingFirstPageLoadMoreAndReset() {
        var paging = RecommendationFeedPaging()
        XCTAssertEqual(paging.visibleCount(totalCount: 60), 20, "首屏一页 20 本")
        XCTAssertTrue(paging.hasMore(totalCount: 60))
        paging.loadMore(totalCount: 60)
        XCTAssertEqual(paging.visibleCount(totalCount: 60), 40)
        paging.loadMore(totalCount: 60)
        XCTAssertEqual(paging.visibleCount(totalCount: 60), 60)
        XCTAssertFalse(paging.hasMore(totalCount: 60))
        paging.loadMore(totalCount: 60)
        XCTAssertEqual(paging.visibleLimit, 60, "到底后哨兵反复触发不顶高上限")
        paging.reset()
        XCTAssertEqual(paging.visibleCount(totalCount: 60), 20, "筛选/换一批重置回首屏")
    }

    func testFeedPagingDismissBackfillsAndStreamingGrowth() {
        var paging = RecommendationFeedPaging()
        // 不感兴趣不重置：总数少一本，可见条数保持 20，后续条目补位。
        XCTAssertEqual(paging.visibleCount(totalCount: 59), 20)
        // 流式期先到 25 本放行一页后 feed 继续增长：已放行页数保留、页边界不回退。
        paging.loadMore(totalCount: 25)
        XCTAssertEqual(paging.visibleCount(totalCount: 25), 25)
        XCTAssertFalse(paging.hasMore(totalCount: 25))
        XCTAssertEqual(paging.visibleCount(totalCount: 60), 40)
        XCTAssertTrue(paging.hasMore(totalCount: 60))
        // 总数不足一页时全部可见、无更多。
        var small = RecommendationFeedPaging()
        XCTAssertEqual(small.visibleCount(totalCount: 8), 8)
        XCTAssertFalse(small.hasMore(totalCount: 8))
        small.loadMore(totalCount: 8)
        XCTAssertEqual(small.visibleLimit, RecommendationFeedPaging.pageSize)
    }

    // MARK: - 增量发布

    func testPublishMergeSkipsScoreOnlyChanges() {
        let current = [makeBook(0), makeBook(1)]
        let rescored = current.map {
            RecommendedBook(item: $0.item, score: $0.score + 10, reason: $0.reason,
                            genre: $0.genre, mediaKind: $0.mediaKind)
        }
        XCTAssertFalse(
            RecommendationFeedPublishMerge.shouldPublish(current: current, next: rescored),
            "仅分数变化不回写 feed，整页不失效"
        )
        XCTAssertTrue(RecommendationFeedPublishMerge.shouldPublish(
            current: current, next: Array(rescored.reversed())), "顺序变化必须发布")
        XCTAssertTrue(RecommendationFeedPublishMerge.shouldPublish(
            current: current, next: Array(current.prefix(1))), "条数变化必须发布")
        let reasonChanged = [
            RecommendedBook(item: current[0].item, score: current[0].score, reason: "换个口味",
                            genre: current[0].genre, mediaKind: current[0].mediaKind),
            current[1]
        ]
        XCTAssertTrue(RecommendationFeedPublishMerge.shouldPublish(
            current: current, next: reasonChanged), "理由变化必须发布")
    }

    func testDisplayEqualityCoversDetailRequestURL() {
        let base = makeBook(0)
        let otherItem = SearchBookItem(
            sourceID: base.item.sourceID, sourceName: base.item.sourceName,
            sourceType: base.item.sourceType, weight: base.item.weight,
            bookName: base.item.bookName, author: base.item.author,
            detailUrl: base.item.detailUrl,
            detailRequestUrl: "https://example.test/other",
            url: base.item.url, cover: base.item.cover, desc: base.item.desc,
            category: base.item.category, status: base.item.status,
            lastChapterTitle: base.item.lastChapterTitle,
            wordCount: base.item.wordCount, origins: base.item.origins,
            infoHtml: base.item.infoHtml
        )
        let other = RecommendedBook(item: otherItem, score: base.score, reason: base.reason,
                                    genre: base.genre, mediaKind: base.mediaKind)
        XCTAssertEqual(base.item, other.item, "SearchBookItem.== 不含 detailRequestUrl")
        XCTAssertFalse(base.isDisplayEqual(to: other), "详情请求地址变化不能被行 Equatable 跳过")
    }

    // MARK: - 快照新鲜期 / 负缓存 / 召回预算（真机卡顿修复）

    func testSnapshotFreshWithinThirtyMinutes() {
        let savedAt = Date(timeIntervalSince1970: 1_000_000)
        let snapshot = RecommendationFeedSnapshot(
            feed: [makeBook(0)], lanes: [:], personalized: false, savedAt: savedAt
        )
        XCTAssertTrue(snapshot.isFresh(
            now: savedAt.addingTimeInterval(29 * 60), mediaFilter: .all))
        XCTAssertFalse(snapshot.isFresh(
            now: savedAt.addingTimeInterval(31 * 60), mediaFilter: .all))
        // 新鲜期与预取间隔对齐，避免两套口径互相打架。
        XCTAssertEqual(
            RecommendationFeedSnapshot.freshInterval,
            RecommendationPrefetchPolicy.minimumInterval
        )
    }

    func testSearchResultNegativeCacheShortTTL() {
        let cache = RecommendationSearchResultCache(ttl: 600, negativeTTL: 120)
        let now = Date(timeIntervalSince1970: 1_000_000)
        cache.storeNegative(keyword: "玄幻", alias: "src-a", fingerprint: "fp1", now: now)
        // 1 分钟内重复搜同关键词同源：负缓存命中，不再发请求。
        let hit = cache.outcome(
            keyword: "玄幻", alias: "src-a", fingerprint: "fp1",
            now: now.addingTimeInterval(60)
        )
        XCTAssertEqual(hit?.isNegative, true)
        XCTAssertEqual(hit?.items.count, 0)
        // 负缓存 TTL（±20% 抖动）过期后失效，源恢复机会不被长锁。
        XCTAssertNil(cache.outcome(
            keyword: "玄幻", alias: "src-a", fingerprint: "fp1",
            now: now.addingTimeInterval(145)
        ))
        // 成功结果覆盖负缓存后按正缓存命中。
        cache.storeNegative(keyword: "玄幻", alias: "src-a", fingerprint: "fp1", now: now)
        cache.store([makeBook(0).item], keyword: "玄幻", alias: "src-a", fingerprint: "fp1", now: now)
        let positive = cache.outcome(
            keyword: "玄幻", alias: "src-a", fingerprint: "fp1",
            now: now.addingTimeInterval(300)
        )
        XCTAssertEqual(positive?.isNegative, false)
        XCTAssertEqual(positive?.items.count, 1)
    }

    func testRecallBudgetEarlyStopAndCaps() {
        let budget = RecommendationRecallBudget.standard
        XCTAssertFalse(budget.shouldStop(elapsed: 1, accumulatedItems: 100))
        XCTAssertTrue(budget.shouldStop(elapsed: 1, accumulatedItems: 150), "候选够量即早停")
        XCTAssertTrue(budget.shouldStop(elapsed: 4, accumulatedItems: 10), "到截止时间截断慢源")
        XCTAssertEqual(budget.cappedCount(700), 200, "单路候选硬封顶")
        XCTAssertEqual(budget.cappedCount(120), 120)
        XCTAssertEqual(budget.cappedTimeout(10), 4, "推荐单源超时收紧")
        XCTAssertEqual(budget.cappedTimeout(3), 3)
    }

    func testHealthStoreExcludesCachedFailAndSkipped() {
        let suite = "RecommendationDataLayerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SourceSearchHealthStore(defaults: defaults)
        func report(success: Bool, message: String?) -> SourceRunReport {
            SourceRunReport(
                sourceID: "src-a", sourceName: "源", actionID: "search",
                success: success, runtimeEngine: "http", requestURL: nil,
                resolvedSourceAlias: "src-a", message: message, elapsedMs: 0
            )
        }
        store.record(reports: [
            report(success: false, message: "[cached-fail]"),
            report(success: true, message: "[skipped] early-stop")
        ])
        XCTAssertNil(store.healthByAlias()["src-a"], "缓存命中/早停跳过不重复记账")
    }

    // MARK: - 开源调研复核修复（并发/半开/快照/抖动/榜单）

    func testRecallBudgetConcurrencyCapsPerRoute() {
        let budget = RecommendationRecallBudget.standard
        // 普通搜索配置 32 不得照抄进推荐：每路两车道合计封顶 8。
        let withWebView = budget.laneLimits(
            configuredHTTP: 32, configuredWebView: 3, hasWebViewCandidates: true)
        XCTAssertEqual(withWebView.http + withWebView.webView, 8)
        XCTAssertEqual(withWebView.webView, 3, "WebView 车道保留既有上限")
        let httpOnly = budget.laneLimits(
            configuredHTTP: 32, configuredWebView: 3, hasWebViewCandidates: false)
        XCTAssertEqual(httpOnly.http, 8)
        // 用户配置更低时尊重配置，不反向放大。
        let low = budget.laneLimits(
            configuredHTTP: 4, configuredWebView: 2, hasWebViewCandidates: true)
        XCTAssertEqual(low.http, 4)
        XCTAssertEqual(low.webView, 2)
    }

    func testHalfOpenProbesOldestFirstAndRotateByOffset() {
        let dead = Array(0..<10)
        let base = Date(timeIntervalSince1970: 1_000_000)
        func probes(offset: Int) -> [Int] {
            RecommendationSourceSampling.halfOpenProbes(
                dead, offset: offset,
                alias: { "src-\($0)" },
                healthScore: { _ in 0.5 },
                // src-9 最久没失败、src-0 最近失败。
                lastFailureAt: { base.addingTimeInterval(Double(9 - $0) * 3600) }
            )
        }
        XCTAssertEqual(probes(offset: 0), [9, 8], "最久没试过的死源先探")
        XCTAssertEqual(probes(offset: 0).count, 2, "每轮至多 2 个")
        XCTAssertNotEqual(Set(probes(offset: 17)), Set(probes(offset: 0)),
                          "多路 offset 不同探不同死源")
        XCTAssertEqual(probes(offset: 10), probes(offset: 0), "轮换周期为死源数")
    }

    func testHealthStoreSlowFailureAccountingAndRecovery() {
        let suite = "RecommendationDataLayerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SourceSearchHealthStore(defaults: defaults)
        let now = Date(timeIntervalSince1970: 2_000_000)
        func report(success: Bool, message: String?) -> SourceRunReport {
            SourceRunReport(
                sourceID: "slow-src", sourceName: "源", actionID: "search",
                success: success, runtimeEngine: "http", requestURL: nil,
                resolvedSourceAlias: "slow-src", message: message, elapsedMs: 4000
            )
        }
        // 截止慢源记慢失败：连续计数 + 成功率 + 上次失败时间都落账。
        store.record(reports: [report(success: false, message: "[slow] deadline")], now: now)
        var health = store.healthByAlias()["slow-src"]
        XCTAssertEqual(health?.consecutiveFailures, 1)
        XCTAssertEqual(health?.failureCount, 1)
        XCTAssertEqual(health?.lastFailureAt, now)
        XCTAssertTrue(SourceSearchHealthStore.countsAsFailure(
            report(success: false, message: "[slow] deadline")))
        // 半开探测成功全清恢复。
        store.record(reports: [report(success: true, message: nil)],
                     now: now.addingTimeInterval(3600))
        health = store.healthByAlias()["slow-src"]
        XCTAssertEqual(health?.consecutiveFailures, 0)
        XCTAssertNil(health?.lastFailureAt)
        XCTAssertEqual(health?.successCount, 1)
    }

    func testSnapshotFreshClampsFutureAndFilterMismatch() {
        let savedAt = Date(timeIntervalSince1970: 1_000_000)
        let all = RecommendationFeedSnapshot(
            feed: [makeBook(0)], lanes: [:], personalized: false,
            mediaFilter: .all, savedAt: savedAt)
        // savedAt 在未来超过容差：不算新鲜，管线照常重跑。
        XCTAssertFalse(all.isFresh(
            now: savedAt.addingTimeInterval(-3600), mediaFilter: .all))
        // 小幅时钟偏差容忍。
        XCTAssertTrue(all.isFresh(
            now: savedAt.addingTimeInterval(-30), mediaFilter: .all))
        // 筛选子集不能当全部新鲜展示；同筛选才新鲜。
        let comic = RecommendationFeedSnapshot(
            feed: [makeBook(0)], lanes: [:], personalized: false,
            mediaFilter: .comic, savedAt: savedAt)
        XCTAssertFalse(comic.isFresh(now: savedAt.addingTimeInterval(60), mediaFilter: .all))
        XCTAssertTrue(comic.isFresh(now: savedAt.addingTimeInterval(60), mediaFilter: .comic))
        // 旧快照无筛选元数据：占位可展示，但不算新鲜。
        var legacy = all
        legacy.mediaFilterRaw = nil
        XCTAssertFalse(legacy.isFresh(now: savedAt.addingTimeInterval(60), mediaFilter: .all))
    }

    /// 审核回归：新鲜期与有效候选/源集绑定。A 源快照后停用 A、启用 B，
    /// 判定失效触发补刷（A 不显示、B 可补齐）；修剪后为空同样补刷；
    /// 无有效源后新增源不被新鲜期挡住；源集未变仍新鲜短路。
    func testFreshnessDecisionBindsFeedToCurrentSourceSet() {
        let fingerprintA = RecommendationSourceSetFingerprint.make(sourceIDs: ["a"])
        let fingerprintB = RecommendationSourceSetFingerprint.make(sourceIDs: ["b"])
        let fingerprintAB = RecommendationSourceSetFingerprint.make(sourceIDs: ["b", "a"])
        // 指纹顺序无关、增删敏感。
        XCTAssertEqual(fingerprintAB,
                       RecommendationSourceSetFingerprint.make(sourceIDs: ["a", "b", "a"]))
        XCTAssertNotEqual(fingerprintA, fingerprintB)
        XCTAssertNotEqual(fingerprintA, fingerprintAB)

        // 源集未变且候选有效：新鲜短路（0 请求正常路径）。
        XCTAssertEqual(
            RecommendationFeedFreshness.decision(
                feedSourceIDs: ["a"], validSourceIDs: ["a"],
                savedFingerprint: fingerprintA, currentFingerprint: fingerprintA),
            .valid)
        // 停用 A、启用 B：旧候选失效，取消新鲜补刷。
        XCTAssertEqual(
            RecommendationFeedFreshness.decision(
                feedSourceIDs: ["a"], validSourceIDs: ["b"],
                savedFingerprint: fingerprintA, currentFingerprint: fingerprintB),
            .invalidSources)
        // 修剪后为空（A 全量剔除）：空页不占新鲜期，补刷由 B 补齐。
        XCTAssertEqual(
            RecommendationFeedFreshness.decision(
                feedSourceIDs: [], validSourceIDs: ["b"],
                savedFingerprint: fingerprintA, currentFingerprint: fingerprintB),
            .emptyFeed)
        // 无有效源时空 feed 判定为空（显示空态、不确认新鲜）；
        // 新增有效源后同一判定仍触发补刷，无需等新鲜期。
        XCTAssertEqual(
            RecommendationFeedFreshness.decision(
                feedSourceIDs: [], validSourceIDs: [],
                savedFingerprint: RecommendationSourceSetFingerprint.make(sourceIDs: [String]()),
                currentFingerprint: RecommendationSourceSetFingerprint.make(sourceIDs: [String]())),
            .emptyFeed)
        // 仅新增 B（A 仍有效）：源集变化同样补刷，新源可进入推荐。
        XCTAssertEqual(
            RecommendationFeedFreshness.decision(
                feedSourceIDs: ["a"], validSourceIDs: ["a", "b"],
                savedFingerprint: fingerprintA, currentFingerprint: fingerprintAB),
            .sourceSetChanged)
        // 旧快照无源集指纹：不算新鲜、补刷后绑定。
        XCTAssertEqual(
            RecommendationFeedFreshness.decision(
                feedSourceIDs: ["a"], validSourceIDs: ["a"],
                savedFingerprint: nil, currentFingerprint: fingerprintA),
            .sourceSetChanged)
        // 书源表读取失败：不凭空失效，下次进页再校验。
        XCTAssertEqual(
            RecommendationFeedFreshness.decision(
                feedSourceIDs: ["a"], validSourceIDs: nil,
                savedFingerprint: fingerprintA, currentFingerprint: nil),
            .unverifiable)
    }

    func testSnapshotRoundTripKeepsSourceSetFingerprint() {
        let fingerprint = RecommendationSourceSetFingerprint.make(sourceIDs: ["a", "b"])
        let snapshot = RecommendationFeedSnapshot(
            feed: [makeBook(0)], lanes: [:], personalized: false,
            sourceSetFingerprint: fingerprint)
        let decoded = try! JSONDecoder().decode(
            RecommendationFeedSnapshot.self,
            from: try! JSONEncoder().encode(snapshot))
        XCTAssertEqual(decoded.sourceSetFingerprint, fingerprint)
    }

    /// 审核回归（可控仓库，非纯 decision 表）：召回开始只有 A，召回
    /// 期间新增 B，收尾不得把 A 的结果确认为 A+B 新鲜——判定源集
    /// 变化，调用方清指纹后下次进页校验触发补刷，B 不被新鲜期挡住。
    /// 源集未变才确认；读取失败/代次被取代/取消一律不确认。
    func testRecallSourceSetGuardDetectsSourceAddedDuringRecall() async {
        let repository = ControllableSourceRepository(aliases: ["a"])
        let recallGuard = await RecommendationRecallSourceSetGuard.begin(repository: repository)
        XCTAssertEqual(
            recallGuard.startFingerprint,
            RecommendationSourceSetFingerprint.make(sourceIDs: ["a"]))

        // 召回期间用户新增 B（搜索任务已按 A 完成目标源选取）。
        await repository.add(alias: "b")
        let changed = await recallGuard.finish(
            repository: repository, isCurrentGeneration: true, isCancelled: false)
        XCTAssertEqual(changed.decision, .sourceSetChanged)
        XCTAssertEqual(changed.currentSourceCount, 2)
        // 调用方清指纹落快照后，下次进页校验判源集变化补刷。
        XCTAssertEqual(
            RecommendationFeedFreshness.decision(
                feedSourceIDs: ["a"], validSourceIDs: ["a", "b"],
                savedFingerprint: nil,
                currentFingerprint: RecommendationSourceSetFingerprint.make(sourceIDs: ["a", "b"])),
            .sourceSetChanged)

        // 源集未变：确认新鲜（正常路径）。
        let steadyRepository = ControllableSourceRepository(aliases: ["a", "b"])
        let steadyGuard = await RecommendationRecallSourceSetGuard.begin(
            repository: steadyRepository)
        let confirmed = await steadyGuard.finish(
            repository: steadyRepository, isCurrentGeneration: true, isCancelled: false)
        XCTAssertEqual(confirmed.decision, .confirmed)
        XCTAssertEqual(confirmed.currentSourceCount, 2)

        // 收尾读取失败：未知不确认新鲜。
        await steadyRepository.setFetchFails(true)
        let unverifiable = await steadyGuard.finish(
            repository: steadyRepository, isCurrentGeneration: true, isCancelled: false)
        XCTAssertEqual(unverifiable.decision, .unverifiable)
        XCTAssertNil(unverifiable.currentSourceCount)

        // 开始读取失败同样未知；代次被取代/取消直接不确认。
        let unknownGuard = await RecommendationRecallSourceSetGuard.begin(
            repository: steadyRepository)
        XCTAssertNil(unknownGuard.startFingerprint)
        await steadyRepository.setFetchFails(false)
        let unknown = await unknownGuard.finish(
            repository: steadyRepository, isCurrentGeneration: true, isCancelled: false)
        XCTAssertEqual(unknown.decision, .unverifiable)
        let superseded = await steadyGuard.finish(
            repository: steadyRepository, isCurrentGeneration: false, isCancelled: false)
        XCTAssertEqual(superseded.decision, .superseded)
        let cancelled = await steadyGuard.finish(
            repository: steadyRepository, isCurrentGeneration: true, isCancelled: true)
        XCTAssertEqual(cancelled.decision, .superseded)
    }

    func testCacheTTLJitterDeterministicBoundedAndSpread() {
        let base: TimeInterval = 600
        var values: Set<Int> = []
        for index in 0..<100 {
            let key = "玄幻\u{1F}src-\(index)"
            let jittered = RecommendationSearchResultCache.jitteredTTL(base: base, key: key)
            XCTAssertGreaterThanOrEqual(jittered, base * 0.8)
            XCTAssertLessThan(jittered, base * 1.2)
            XCTAssertEqual(jittered,
                           RecommendationSearchResultCache.jitteredTTL(base: base, key: key),
                           "同 key 同系数，可测")
            values.insert(Int(jittered))
        }
        XCTAssertGreaterThan(values.count, 50, "整批过期时刻被打散，不同刻惊群")
    }

    func testRankingRecallSkipsDeadDedupesMirrorsAndPrefersHealthy() {
        func candidate(
            _ alias: String, weight: Int, health: Double = 0.5,
            dead: Bool = false, mirror: String? = nil
        ) -> RecommendationRankingRecall.Candidate {
            .init(alias: alias, weight: weight, isDiscoverEligible: true,
                  requiresWebView: false, healthScore: health,
                  isDead: dead, mirrorKey: mirror)
        }
        let pool = [
            candidate("dead-heavy", weight: 999, health: 0.9, dead: true),
            candidate("mirror-a", weight: 100, mirror: "host-x"),
            candidate("mirror-b", weight: 99, mirror: "host-x"),
            candidate("healthy", weight: 1, health: 0.95),
            candidate("plain", weight: 50)
        ]
        let picked = RecommendationRankingRecall.select(pool, rotation: 0, limit: 6)
        XCTAssertEqual(picked.map(\.alias), ["healthy", "mirror-a", "plain"],
                       "死源不照打、镜像只留代表、健康分桶优先于权重")
        // 实测镜像组同样去重。
        let grouped = RecommendationRankingRecall.select(
            [candidate("g1", weight: 10), candidate("g2", weight: 9)],
            rotation: 0, limit: 6, mirrorGroups: [["g1", "g2"]])
        XCTAssertEqual(grouped.map(\.alias), ["g1"])
    }

    func testPrefetchFutureSnapshotDoesNotBlockForever() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let decision = RecommendationPrefetchPolicy.decide(
            personalizationEnabled: true, pipelineRunning: false, alreadyLoaded: false,
            snapshotSavedAt: now.addingTimeInterval(86_400),
            lastAttemptAt: nil, network: .wifiOrWired, now: now)
        XCTAssertEqual(decision, .prefetch, "未来快照时间不算太新")
    }

    // MARK: - Stage 3: UCB 新源探索与垂类发现流优先

    func testUCBExplorationPicksLowSampleSource() {
        struct MockSource { let alias: String; let health: Double; let samples: Int }
        let pool = [
            MockSource(alias: "mature", health: 0.65, samples: 50),
            MockSource(alias: "brandNew", health: 0.5, samples: 0),
            MockSource(alias: "nearlyNew", health: 0.5, samples: 1)
        ]
        let picks = RecommendationSourceSampling.ucbExplorationPicks(
            pool,
            excluding: ["mature"],
            limit: 2,
            alias: { $0.alias },
            healthScore: { $0.health },
            sampleCount: { $0.samples }
        )
        XCTAssertEqual(picks.map(\.alias), ["brandNew", "nearlyNew"])
    }

    func testRankingRecallPrioritizesVerticalMatchedSources() {
        let candidates = [
            RecommendationRankingRecall.Candidate(alias: "generic", weight: 100, isDiscoverEligible: true, requiresWebView: false, healthScore: 0.8, isVerticalMatch: false),
            RecommendationRankingRecall.Candidate(alias: "vertical", weight: 10, isDiscoverEligible: true, requiresWebView: false, healthScore: 0.6, isVerticalMatch: true)
        ]
        let selected = RecommendationRankingRecall.select(candidates, rotation: 0, limit: 1)
        XCTAssertEqual(selected.map(\.alias), ["vertical"])
    }

    // MARK: - 推荐页快捷入架轻量身份匹配与精准回滚

    private func makeBookshelfCandidate(
        sourceID: String,
        name: String,
        author: String?,
        detailURL: String
    ) -> SearchBookItem {
        SearchBookItem(
            sourceID: sourceID, sourceName: sourceID, sourceType: "text", weight: 0,
            bookName: name, author: author, detailUrl: detailURL,
            detailRequestUrl: nil, url: detailURL, cover: nil, desc: nil,
            category: nil, status: nil, lastChapterTitle: nil, wordCount: nil,
            origins: [sourceID], infoHtml: nil
        )
    }

    func testBookshelfIndexDistinguishesSameTitleDifferentAuthorsAndPreservesCrossSourceMatches() {
        var index = RecommendationBookshelfIndex()
        index.insert(
            bookID: "src-a::https://a.example/book/1",
            title: "自定义书名",
            originalTitle: "同名书",
            author: "作者甲",
            detailURL: "https://a.example/book/1"
        )

        // 同名不同作者：独立识别为未在书架，允许单独入架。
        let sameTitleDiffAuthor = makeBookshelfCandidate(
            sourceID: "src-b", name: "同名书", author: "作者乙", detailURL: "https://b.example/book/2"
        )
        XCTAssertFalse(index.contains(sameTitleDiffAuthor))

        // 同名同作者跨源（命中原书名 & 繁简/前缀归一）：判定已在书架。
        let sameTitleSameAuthorCrossSource = makeBookshelfCandidate(
            sourceID: "src-c", name: "同名書", author: "作者：作者甲", detailURL: "https://c.example/book/3"
        )
        XCTAssertTrue(index.contains(sameTitleSameAuthorCrossSource))

        // 精确 detailURL 命中（即使书名/作者略有变化）：判定已在书架。
        let exactURLMatch = makeBookshelfCandidate(
            sourceID: "src-other", name: "另一显示名", author: "其他", detailURL: "https://a.example/book/1"
        )
        XCTAssertTrue(index.contains(exactURLMatch))

        // 精确 bookID 命中：判定已在书架。
        let exactIDMatch = makeBookshelfCandidate(
            sourceID: "src-a", name: "完全不同的名", author: "完全不同的作者", detailURL: "https://a.example/book/1"
        )
        XCTAssertTrue(index.contains(exactIDMatch))

        // merging 产生独立副本，不污染已确认基线索引。
        let merged = index.merging([sameTitleDiffAuthor])
        XCTAssertTrue(merged.contains(sameTitleDiffAuthor))
        XCTAssertFalse(index.contains(sameTitleDiffAuthor))
        let authorlessCandidate = makeBookshelfCandidate(
            sourceID: "src-d", name: "同名书", author: nil, detailURL: "https://d.example/book/4"
        )
        XCTAssertTrue(index.contains(authorlessCandidate))
    }

    @MainActor
    func testRecommendationViewModelQuickAddConcurrentFailureAndMidFlightRefreshPreserveOtherBookKeys() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let progressRepo = ScriptedRecommendationProgressRepo()
        let sourceRepo = ControllableSourceRepository(aliases: [])
        let logger = AppLogger(persistentDirectory: root)
        let searchUseCase = SearchBooksUseCase(
            environment: .current,
            sourceRepository: sourceRepo,
            runner: NoOpRecommendationRunner(),
            deduplicator: SearchResultDeduplicator()
        )
        let historySuite = "RecommendationQuickAdd.\(UUID().uuidString)"
        let historyDefaults = UserDefaults(suiteName: historySuite)!
        defer { historyDefaults.removePersistentDomain(forName: historySuite) }
        let statsRepo = EmptyRecommendationReadingStatsRepo()
        let localLibrary = LocalBookLibrary(rootURL: root)
        let vm = RecommendationFeedViewModel(
            searchBooksUseCase: searchUseCase,
            fetchSearchHistoryUseCase: FetchSearchHistoryUseCase(defaults: historyDefaults),
            readingStatsRepository: statsRepo,
            logger: logger,
            sourceRepository: sourceRepo,
            progressRepository: progressRepo,
            localBookLibrary: localLibrary,
            promoteBookToBookshelfUseCase: PromoteBookToBookshelfUseCase(progressRepository: progressRepo)
        )

        func makeEntry(sourceID: String, name: String, author: String?, url: String) -> RecommendedBook {
            let item = makeBookshelfCandidate(sourceID: sourceID, name: name, author: author, detailURL: url)
            return RecommendedBook(item: item, score: 1, reason: "测试", genre: "玄幻", mediaKind: .text)
        }

        func makeBookshelfItem(
            bookID: String,
            sourceID: String,
            title: String,
            originalTitle: String? = nil,
            author: String,
            detailURL: String
        ) -> BookshelfItemViewData {
            BookshelfItemViewData(
                bookID: bookID, sourceID: sourceID, sourceType: "text", detailURL: detailURL,
                title: title, originalTitle: originalTitle, author: author,
                coverURL: nil, localCoverPath: nil, progressText: "", chapterURL: "",
                chapterTitle: "", chapterIndex: 0, cachedChapters: nil, isUpdatePaused: false,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        }

        let entryA = makeEntry(sourceID: "src-a", name: "同名书", author: "作者甲", url: "https://a.example/same")
        let entryB = makeEntry(sourceID: "src-b", name: "同名书", author: "作者乙", url: "https://b.example/same")
        let sameAuthorACrossSource = makeEntry(sourceID: "src-c", name: "同名书", author: "作者甲", url: "https://c.example/same")
        let authorlessSameTitle = makeBookshelfCandidate(
            sourceID: "src-d", name: "同名书", author: nil, detailURL: "https://d.example/same"
        )

        // 1. 从空索引出发：A（作者甲）与 B（作者乙）并发快捷入架；A 挂起、B 成功、随后 A 失败。
        //    B 与无作者同名候选仍须保持命中，A 精准撤回且可再次入架。
        await progressRepo.gateSave(forBookID: entryA.item.id)
        let taskA = Task { await vm.addToBookshelf(entryA) }
        await progressRepo.waitUntilSuspended(bookID: entryA.item.id)
        XCTAssertTrue(vm.isInBookshelf(entryA.item))
        XCTAssertFalse(vm.isInBookshelf(entryB.item), "A 在途时，同名不同作者的 B 不得被拦截")

        let addedB = await vm.addToBookshelf(entryB)
        XCTAssertTrue(addedB)
        XCTAssertTrue(vm.isInBookshelf(entryB.item))

        await progressRepo.releaseSave(forBookID: entryA.item.id, shouldFail: true)
        let addedA = await taskA.value
        XCTAssertFalse(addedA)
        XCTAssertFalse(vm.isInBookshelf(entryA.item), "A 失败后应仅撤销自身待提交状态")
        XCTAssertTrue(vm.isInBookshelf(entryB.item), "A 失败不得误删已成功的 B")
        XCTAssertTrue(vm.isInBookshelf(authorlessSameTitle), "A 失败不得误删 B 共享的无作者书名键")
        let savedIDs = await progressRepo.savedBookIDs()
        XCTAssertEqual(savedIDs, [entryB.item.id])

        // 2. 写入挂起期间触发书架刷新（updateBookshelfStatus）：
        //    刷新带入改名后的 C（原书名《同名书》、作者丙），随后在途 A 失败不得破坏刷新后的已确认索引。
        await progressRepo.gateSave(forBookID: entryA.item.id)
        let taskA2 = Task { await vm.addToBookshelf(entryA) }
        await progressRepo.waitUntilSuspended(bookID: entryA.item.id)

        let refreshedC = makeBookshelfItem(
            bookID: "src-e::https://e.example/same",
            sourceID: "src-e",
            title: "自定义显示名",
            originalTitle: "同名书",
            author: "作者丙",
            detailURL: "https://e.example/same"
        )
        vm.updateBookshelfStatus(from: [refreshedC])
        XCTAssertTrue(vm.isInBookshelf(entryA.item), "刷新期间在途 A 仍保持待提交防重复点击")
        let sameAuthorCCrossSource = makeBookshelfCandidate(
            sourceID: "src-f", name: "同名书", author: "作者丙", detailURL: "https://f.example/same"
        )
        XCTAssertTrue(vm.isInBookshelf(sameAuthorCCrossSource))

        await progressRepo.releaseSave(forBookID: entryA.item.id, shouldFail: true)
        let addedA2 = await taskA2.value
        XCTAssertFalse(addedA2)
        XCTAssertFalse(vm.isInBookshelf(entryA.item))
        XCTAssertTrue(vm.isInBookshelf(sameAuthorCCrossSource), "A 失败回滚不得破坏期间刷新写入的 C")
        XCTAssertTrue(vm.isInBookshelf(authorlessSameTitle), "A 失败回滚不得破坏 C 共享的无作者书名键")

        // 3. 挂起期间书架刷新已包含 A 本身，即使在途写入抛错也不得把已确认在架的 A 抹掉，且跨源同作者拦截生效。
        await progressRepo.gateSave(forBookID: entryA.item.id)
        let taskA3 = Task { await vm.addToBookshelf(entryA) }
        await progressRepo.waitUntilSuspended(bookID: entryA.item.id)
        let refreshedA = makeBookshelfItem(
            bookID: entryA.item.id,
            sourceID: entryA.item.sourceID,
            title: "自定义甲书",
            originalTitle: "同名书",
            author: "作者甲",
            detailURL: entryA.item.detailUrl
        )
        vm.updateBookshelfStatus(from: [refreshedA])
        await progressRepo.releaseSave(forBookID: entryA.item.id, shouldFail: true)
        _ = await taskA3.value
        XCTAssertTrue(vm.isInBookshelf(entryA.item))
        XCTAssertTrue(vm.isInBookshelf(sameAuthorACrossSource.item))
        let duplicateAdded = await vm.addToBookshelf(sameAuthorACrossSource)
        XCTAssertFalse(duplicateAdded, "同名同作者跨源应保持已在书架，不重复入架")
    }
}

private actor ScriptedRecommendationProgressRepo: ReadingHistoryRepositoryProtocol {
    private var entries: [String: ReadingProgressEntry] = [:]
    private var gatedBookIDs: Set<String> = []
    private var pendingSaves: [String: CheckedContinuation<Bool, Never>] = [:]
    private var suspendedWaiters: [String: CheckedContinuation<Void, Never>] = [:]

    func gateSave(forBookID bookID: String) {
        gatedBookIDs.insert(bookID)
    }

    func waitUntilSuspended(bookID: String) async {
        if pendingSaves[bookID] != nil { return }
        await withCheckedContinuation { continuation in
            suspendedWaiters[bookID] = continuation
        }
    }

    func releaseSave(forBookID bookID: String, shouldFail: Bool) {
        gatedBookIDs.remove(bookID)
        if let continuation = pendingSaves.removeValue(forKey: bookID) {
            continuation.resume(returning: shouldFail)
        }
    }

    func savedBookIDs() -> [String] { Array(entries.keys) }

    func fetch(bookID: String) async throws -> ReadingProgressEntry? {
        entries[bookID]
    }

    func fetchAll(limit: Int) async throws -> [ReadingProgressEntry] {
        Array(entries.values.prefix(limit))
    }

    func fetchAllProgress(limit: Int) async throws -> [BookshelfProgressSnapshot] {
        Array(entries.values.prefix(limit)).map { BookshelfProgressSnapshot(entry: $0, comic: nil) }
    }

    func save(_ entry: ReadingProgressEntry) async throws {
        if gatedBookIDs.contains(entry.bookID) {
            let shouldFail = await withCheckedContinuation { continuation in
                pendingSaves[entry.bookID] = continuation
                if let waiter = suspendedWaiters.removeValue(forKey: entry.bookID) {
                    waiter.resume()
                }
            }
            if shouldFail { throw ReaderError.storageFailure("simulated save failure") }
        }
        entries[entry.bookID] = entry
    }

    func remove(bookID: String) async throws {
        entries.removeValue(forKey: bookID)
    }

    func removeTrialFootprints(bookIDs: [String]) async throws -> Int {
        0
    }

    func count() async throws -> Int {
        entries.count
    }
}

private struct EmptyRecommendationReadingStatsRepo: ReadingStatsRepositoryProtocol {
    func addSeconds(_ seconds: Int, bookID: String, bookTitle: String, mediaType: ReadingMediaType, dayKey: String) async throws {}
    func fetchDailyTotals(dayKeys: [String]) async throws -> [String: Int] { [:] }
    func fetchBookTotals(dayKeys: [String], limit: Int) async throws -> [ReadingStatsBookTotal] { [] }
    func fetchMediaTotals(dayKeys: [String]) async throws -> [ReadingMediaType: Int] { [:] }
    func fetchActiveDayKeys(sinceDayKey: String) async throws -> Set<String> { [] }
}

private struct NoOpRecommendationRunner: SourceActionRunning {
    func runSearch(source: NormalizedBookSource, keyword: String, page: Int) async throws -> ([SearchBookItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runBookWorld(
        source: NormalizedBookSource,
        category: String,
        filterKey: String?,
        filterValue: String?,
        extraFilters: [String: String],
        actionOverride: NormalizedSourceAction?,
        pageIndex: Int
    ) async throws -> ([SearchBookItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runBookDetail(source: NormalizedBookSource, inputURL: String, book: [String: String]) async throws -> (BookDetailModel, SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runChapterList(source: NormalizedBookSource, inputURL: String, book: [String: String], runPreUpdateJs: Bool) async throws -> ([ChapterItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runChapterContent(source: NormalizedBookSource, inputURL: String, maxPageCount: Int, nextChapterURL: String?, chapterTitle: String?, book: [String: String]) async throws -> (ChapterContentModel, SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }

    func runChapterReviews(source: NormalizedBookSource, chapterURL: String, title: String?, nextChapterURL: String?) async throws -> ([LegadoChapterReviewItem], SourceRunReport) {
        throw ReaderError.storageFailure("unused")
    }
}

/// 可控书源仓库替身：测试中途增源/模拟读取失败，复现召回期间源集变化。
private actor ControllableSourceRepository: SourceRepositoryProtocol {
    private var aliases: [String]
    private var fetchFails = false

    init(aliases: [String]) { self.aliases = aliases }

    func add(alias: String) { aliases.append(alias) }
    func setFetchFails(_ fails: Bool) { fetchFails = fails }

    func fetchSearchCandidates() async throws -> [SearchSourceCandidate] {
        if fetchFails { throw ReaderError.storageFailure("controllable fetch failure") }
        return aliases.map { alias in
            SearchSourceCandidate(
                rowID: alias, alias: alias, name: alias,
                bookSourceUrl: "https://\(alias).example.test", group: nil,
                sourceType: "text", weight: 0, usesWebViewForSearch: false,
                searchActionID: "searchBook", ruleEngine: nil
            )
        }
    }

    func upsert(_ storedSource: StoredSource) async throws -> Bool { true }
    func fetchAll() async throws -> [StoredSource] { [] }
    func fetchEnabled() async throws -> [StoredSource] { [] }
    func fetchEnabledForExecution() async throws -> [StoredSource] { [] }
    func fetchSource(alias: String) async throws -> StoredSource? { nil }
    func resolveExecutionSource(alias: String) async throws -> StoredSource? { nil }
    func disableSource(_ alias: String) async throws {}
    func deleteSource(_ alias: String) async throws {}
}
