import XCTest
@testable import mtsk

final class BookRankingEngineTests: XCTestCase {
    private func makeItem(
        _ index: Int,
        category: String,
        weight: Int = 10,
        sourceID: String = "test-source",
        bookName: String? = nil,
        author: String? = nil,
        cover: String? = nil,
        desc: String? = nil,
        status: String? = "连载",
        wordCount: String? = nil
    ) -> SearchBookItem {
        SearchBookItem(
            sourceID: sourceID,
            sourceName: "测试书源",
            sourceType: "text",
            weight: weight,
            bookName: bookName ?? "测试书 \(index)",
            author: author ?? "作者 \(index % 3)",
            detailUrl: "https://example.test/book/\(index)",
            url: nil,
            cover: cover,
            desc: desc,
            category: category,
            status: status,
            lastChapterTitle: nil,
            wordCount: wordCount
        )
    }

    /// 单题材全源搜索即使命中大量候选，也不能因多样性打散而只展示前 2 本。
    func testSingleGenreDoesNotTruncateByDiversity() {
        let candidates = (0..<20).map { makeItem($0, category: "玄幻", weight: 50 - $0) }
        var profile = UserTasteProfile()
        profile.genreWeights = ["玄幻": 5.0]
        profile.representativeTitles = ["已读书"]

        let result = BookRankingEngine.rank(
            candidates: candidates,
            profile: profile,
            excludedTitles: [],
            dismissedIDs: [],
            limit: 60
        )
        XCTAssertEqual(result.count, 20)
        XCTAssertEqual(Set(result.map(\.item.id)).count, 20)
    }

    /// 跨题材时同题材连续不超过 2 本，且保留全部候选不重复。
    func testCrossGenreDiversityCapsConsecutiveAtTwo() {
        let candidates = (0..<6).map { makeItem($0, category: "玄幻", weight: 80 - $0) }
            + (6..<12).map { makeItem($0, category: "科幻", weight: 70 - ($0 - 6)) }
        var profile = UserTasteProfile()
        profile.genreWeights = ["玄幻": 6.0, "科幻": 2.0]
        profile.representativeTitles = ["已读书"]

        let result = BookRankingEngine.rank(
            candidates: candidates,
            profile: profile,
            excludedTitles: [],
            dismissedIDs: [],
            limit: 60
        )
        XCTAssertEqual(result.count, 12)
        XCTAssertEqual(Set(result.map(\.item.id)).count, 12)
        var streak = 0
        var lastGenre: String?
        for entry in result {
            if entry.genre == lastGenre { streak += 1 } else { streak = 1; lastGenre = entry.genre }
            XCTAssertLessThanOrEqual(streak, 2, "同题材连续超过 2 本：\(entry.item.bookName)")
        }
    }

    /// 无画像时退化为基于真实榜单名次（rankingRanks）与独立站点数的稳定热度排序；假 weight 不再加分。
    func testNoProfileFallsBackToHotRanking() {
        let lowRankFakeHeavy = makeItem(0, category: "玄幻", weight: 9_999)
        let topRanked = makeItem(1, category: "科幻", weight: 0)
        let midRanked = makeItem(2, category: "历史", weight: 10)
        let ranks: [String: Int] = [
            BookRankingEngine.feedbackKey(for: topRanked): 1,
            BookRankingEngine.feedbackKey(for: midRanked): 5,
            BookRankingEngine.feedbackKey(for: lowRankFakeHeavy): 30
        ]
        let result = BookRankingEngine.rank(
            candidates: [lowRankFakeHeavy, topRanked, midRanked],
            profile: nil,
            excludedTitles: [],
            dismissedIDs: [],
            limit: 10,
            rankingRanks: ranks
        )
        XCTAssertEqual(result.count, 3)
        XCTAssertEqual(result.first?.item.bookName, "测试书 1")
        XCTAssertEqual(result.last?.item.bookName, "测试书 0")
        XCTAssertEqual(result.first?.scoreBreakdown?.listRank, 1)
    }

    /// 曝光多次未点击的书被衰减，点击过的不罚，冷却后恢复。
    func testExposureDecayAndCooldown() {
        let now = Date()
        let stale = makeItem(0, category: "玄幻", weight: 60, bookName: "常曝光", author: "甲")
        let fresh = makeItem(1, category: "科幻", weight: 50, sourceID: "fresh-source", bookName: "新面孔", author: "乙")
        let ranks: [String: Int] = [
            BookRankingEngine.feedbackKey(for: stale): 2,
            BookRankingEngine.feedbackKey(for: fresh): 4
        ]
        var feedback = RecommendationFeedback.empty
        feedback.exposures[BookRankingEngine.feedbackKey(for: stale)] =
            RecommendationExposure(count: 5, lastExposedAt: now, clicked: false)

        let decayed = BookRankingEngine.rank(
            candidates: [stale, fresh], profile: nil, excludedTitles: [], dismissedIDs: [],
            limit: 10, feedback: feedback, rankingRanks: ranks, now: now
        )
        XCTAssertEqual(decayed.first?.item.bookName, "新面孔")

        feedback.exposures[BookRankingEngine.feedbackKey(for: stale)]?.clicked = true
        let clicked = BookRankingEngine.rank(
            candidates: [stale, fresh], profile: nil, excludedTitles: [], dismissedIDs: [],
            limit: 10, feedback: feedback, rankingRanks: ranks, now: now
        )
        XCTAssertEqual(clicked.first?.item.bookName, "常曝光")

        feedback.exposures[BookRankingEngine.feedbackKey(for: stale)] =
            RecommendationExposure(count: 5, lastExposedAt: now.addingTimeInterval(-60 * 86_400), clicked: false)
        let cooled = BookRankingEngine.rank(
            candidates: [stale, fresh], profile: nil, excludedTitles: [], dismissedIDs: [],
            limit: 10, feedback: feedback, rankingRanks: ranks, now: now
        )
        let staleScore = cooled.first { $0.item.bookName == "常曝光" }?.score ?? 0
        let freshScore = cooled.first { $0.item.bookName == "新面孔" }?.score ?? 0
        XCTAssertGreaterThan(staleScore, freshScore - 0.1)
    }

    /// 不感兴趣产生作者 / 题材级负权重，30 天后疲劳消退。
    func testNegativeFeedbackFatigue() {
        let now = Date()
        var profile = UserTasteProfile()
        profile.genreWeights = ["玄幻": 5.0]
        profile.representativeTitles = ["已读书"]
        let disliked = makeItem(0, category: "玄幻", weight: 50, bookName: "同作者新书", author: "讨厌的作者")
        let other = makeItem(1, category: "玄幻", weight: 50, sourceID: "another-source", bookName: "别人新书", author: "其他作者")
        var feedback = RecommendationFeedback.empty
        feedback.negativeAuthors["讨厌的作者"] = now

        let result = BookRankingEngine.rank(
            candidates: [disliked, other], profile: profile, excludedTitles: [], dismissedIDs: [],
            limit: 10, feedback: feedback, now: now
        )
        XCTAssertEqual(result.first?.item.bookName, "别人新书")

        feedback.negativeAuthors["讨厌的作者"] = now.addingTimeInterval(-31 * 86_400)
        let recovered = BookRankingEngine.rank(
            candidates: [disliked, other], profile: profile, excludedTitles: [], dismissedIDs: [],
            limit: 10, feedback: feedback, now: now
        )
        let dislikedScore = recovered.first { $0.item.bookName == "同作者新书" }?.score ?? 0
        let otherScore = recovered.first { $0.item.bookName == "别人新书" }?.score ?? 0
        XCTAssertEqual(dislikedScore, otherScore, accuracy: 0.3)
    }

    /// 同书跨源去重：只保留一条，合并 origins 并标注多源可读，优先完整元数据。
    func testCrossSourceDeduplication() {
        let poor = makeItem(0, category: "玄幻", weight: 90, sourceID: "src-a", bookName: "同名书", author: "作者甲")
        let rich = makeItem(
            1, category: "玄幻", weight: 10, sourceID: "src-b", bookName: "同名书", author: "作者甲",
            cover: "https://example.test/cover.jpg", desc: "完整简介"
        )
        let result = BookRankingEngine.rank(
            candidates: [poor, rich], profile: nil, excludedTitles: [], dismissedIDs: [], limit: 10
        )
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.item.sourceID, "src-b")
        XCTAssertEqual(result.first?.item.originCount, 2)
        XCTAssertTrue(result.first?.reason.contains("2 个书源可读") ?? false)
    }

    /// 质量与新鲜度：完整元数据 + 完结 + 字数适中者排在裸条目之前。
    func testQualityAndFreshnessBoost() {
        let bare = makeItem(0, category: "玄幻", weight: 50, bookName: "裸条目", author: "甲", status: "暂停更新")
        let rich = makeItem(
            1, category: "科幻", weight: 50, bookName: "完整条目", author: "乙",
            cover: "https://example.test/c.jpg", desc: "简介", status: "已完结", wordCount: "200万字"
        )
        let result = BookRankingEngine.rank(
            candidates: [bare, rich], profile: nil, excludedTitles: [], dismissedIDs: [], limit: 10
        )
        XCTAssertEqual(result.first?.item.bookName, "完整条目")
    }

    /// 作者多样性衰减：同作者霸榜时其他作者的书被提前。
    func testAuthorDiversityDecay() {
        let prolific = (0..<4).map {
            makeItem($0, category: "玄幻", weight: 100 - $0, sourceID: "src-\($0)", bookName: "高产书 \($0)", author: "高产作者")
        }
        let other = makeItem(9, category: "科幻", weight: 60, sourceID: "src-x", bookName: "他人书", author: "其他作者")
        var ranks: [String: Int] = [BookRankingEngine.feedbackKey(for: other): 5]
        for (idx, item) in prolific.enumerated() {
            ranks[BookRankingEngine.feedbackKey(for: item)] = idx + 1
        }
        let result = BookRankingEngine.rank(
            candidates: prolific + [other], profile: nil, excludedTitles: [], dismissedIDs: [],
            limit: 10, rankingRanks: ranks
        )
        XCTAssertEqual(result.count, 5)
        let otherIndex = result.firstIndex { $0.item.bookName == "他人书" } ?? 99
        XCTAssertLessThanOrEqual(otherIndex, 2, "同作者衰减未生效，他人书位置 \(otherIndex)")
    }

    /// 配额混排：个性化占一半、探索位有标注且不被个性化挤掉。
    func testQuotaMixReservesExploreSlots() {
        let personalized = (0..<10).map {
            makeItem($0, category: "玄幻", weight: 100 - $0, sourceID: "p-\($0)", bookName: "个性书 \($0)", author: "作者P\($0)")
        }
        let popular = (10..<16).map {
            makeItem($0, category: "都市", weight: 60, sourceID: "h-\($0)", bookName: "热门书 \($0)", author: "作者H\($0)")
        }
        let explore = (20..<24).map {
            makeItem($0, category: "军事", weight: 10, sourceID: "e-\($0)", bookName: "探索书 \($0)", author: "作者E\($0)")
        }
        var lanes: [String: RecommendationLane] = [:]
        personalized.forEach { lanes[$0.id] = .personalized }
        popular.forEach { lanes[$0.id] = .popular }
        explore.forEach { lanes[$0.id] = .explore }
        let result = BookRankingEngine.rank(
            candidates: personalized + popular + explore,
            profile: nil, excludedTitles: [], dismissedIDs: [], limit: 10, lanes: lanes
        )
        XCTAssertEqual(result.count, 10)
        let exploreInResult = result.filter { lanes[$0.item.id] == .explore }
        XCTAssertEqual(exploreInResult.count, 2, "探索位应占 20%")
        XCTAssertTrue(exploreInResult.allSatisfy { $0.reason.hasPrefix("换个口味") })
        XCTAssertEqual(result.filter { lanes[$0.item.id] == .personalized }.count, 5)
    }

    /// 配额补位：探索为空时其余通道补足到 limit，不提前结束。
    func testQuotaMixFillsWhenExploreEmpty() {
        let personalized = (0..<8).map {
            makeItem($0, category: "玄幻", weight: 100 - $0, sourceID: "p-\($0)", bookName: "个性书 \($0)", author: "作者P\($0)")
        }
        let popular = (10..<18).map {
            makeItem($0, category: "都市", weight: 60, sourceID: "h-\($0)", bookName: "热门书 \($0)", author: "作者H\($0)")
        }
        var lanes: [String: RecommendationLane] = [:]
        personalized.forEach { lanes[$0.id] = .personalized }
        popular.forEach { lanes[$0.id] = .popular }
        let result = BookRankingEngine.rank(
            candidates: personalized + popular,
            profile: nil, excludedTitles: [], dismissedIDs: [], limit: 10, lanes: lanes
        )
        XCTAssertEqual(result.count, 10)
        XCTAssertEqual(Set(result.map(\.item.id)).count, 10)
    }

    /// 配额补位：探索只有 1 本时仍补足到 limit，且探索位保留。
    func testQuotaMixFillsWhenExploreShort() {
        let personalized = (0..<8).map {
            makeItem($0, category: "玄幻", weight: 100 - $0, sourceID: "p-\($0)", bookName: "个性书 \($0)", author: "作者P\($0)")
        }
        let popular = (10..<18).map {
            makeItem($0, category: "都市", weight: 60, sourceID: "h-\($0)", bookName: "热门书 \($0)", author: "作者H\($0)")
        }
        let explore = [makeItem(20, category: "军事", weight: 10, sourceID: "e-0", bookName: "探索书 0", author: "作者E0")]
        var lanes: [String: RecommendationLane] = [:]
        personalized.forEach { lanes[$0.id] = .personalized }
        popular.forEach { lanes[$0.id] = .popular }
        explore.forEach { lanes[$0.id] = .explore }
        let result = BookRankingEngine.rank(
            candidates: personalized + popular + explore,
            profile: nil, excludedTitles: [], dismissedIDs: [], limit: 10, lanes: lanes
        )
        XCTAssertEqual(result.count, 10)
        XCTAssertEqual(result.filter { lanes[$0.item.id] == .explore }.count, 1)
    }

    /// 缺桶场景：只有个性化一路时也补足到 limit；池不足时返回全部。
    func testQuotaMixSingleLaneFillsToLimit() {
        let personalized = (0..<12).map {
            makeItem($0, category: "玄幻", weight: 100 - $0, sourceID: "p-\($0)", bookName: "个性书 \($0)", author: "作者P\($0)")
        }
        var lanes: [String: RecommendationLane] = [:]
        personalized.forEach { lanes[$0.id] = .personalized }
        let result = BookRankingEngine.rank(
            candidates: personalized,
            profile: nil, excludedTitles: [], dismissedIDs: [], limit: 10, lanes: lanes
        )
        XCTAssertEqual(result.count, 10)
        let short = BookRankingEngine.rank(
            candidates: Array(personalized.prefix(4)),
            profile: nil, excludedTitles: [], dismissedIDs: [], limit: 10, lanes: lanes
        )
        XCTAssertEqual(short.count, 4)
    }

    /// 题材打散不丢候选：6 本 A + 6 本 B、limit=12 时全部保留且同题材连续不超过 2 本。
    func testScatterKeepsAllCandidates() {
        let candidates = (0..<6).map {
            makeItem($0, category: "玄幻", weight: 100 - $0, sourceID: "a-\($0)", bookName: "玄幻书 \($0)", author: "作者A\($0)")
        } + (6..<12).map {
            makeItem($0, category: "科幻", weight: 90 - ($0 - 6), sourceID: "b-\($0)", bookName: "科幻书 \($0)", author: "作者B\($0)")
        }
        let result = BookRankingEngine.rank(
            candidates: candidates, profile: nil, excludedTitles: [], dismissedIDs: [], limit: 12
        )
        XCTAssertEqual(result.count, 12)
        XCTAssertEqual(Set(result.map(\.item.id)).count, 12)
        var streak = 0
        var lastGenre: String?
        for entry in result {
            if entry.genre == lastGenre { streak += 1 } else { streak = 1; lastGenre = entry.genre }
            XCTAssertLessThanOrEqual(streak, 2, "同题材连续超过 2 本：\(entry.item.bookName)")
        }
    }

    /// 固定顺序回归（复审意见）：排序后候选为 AAAAAABBBBBB 时，前段贪心会把 A
    /// 耗尽、尾部连续 4 本 B；带剩余量前瞻的选择应输出连续不超过 2 本。
    /// 直接构造排序后候选，绕开热度 / jitter，保证顺序固定。
    func testScatterLookaheadAvoidsTailStreak() {
        let genres = Array(repeating: "玄幻", count: 6) + Array(repeating: "科幻", count: 6)
        let sorted = genres.enumerated().map { index, genre in
            RecommendedBook(
                item: makeItem(index, category: genre, sourceID: "s-\(index)", bookName: "书 \(index)", author: "作者\(index)"),
                score: Double(100 - index),
                reason: "测试",
                genre: genre,
                mediaKind: .text
            )
        }
        let result = BookRankingEngine.selectScattered(sorted, limit: 12)
        XCTAssertEqual(result.count, 12)
        XCTAssertEqual(Set(result.map(\.item.id)).count, 12)
        // A=玄幻、B=科幻：期望 AABAABABBABB，尾部不再连续 4 本 B。
        let pattern = result.map { $0.genre == "玄幻" ? "A" : "B" }.joined()
        XCTAssertEqual(pattern, "AABAABABBABB")
    }

    /// 配额混排后连续检查：交错输出尾部同题材连续 3 本、但保留配额与数量
    /// 存在可行重排时，最终输出应修正为连续不超过 2 本且配额不变。
    func testQuotaMixFinalOutputScattered() {
        // 排序后顺序（权重递减固定）：P/H/E 三路交错取书后尾部为 AAA。
        // 通道内顺序：个性化 AAAAA、热门 BBAA、探索 BBB（A=玄幻、B=科幻），
        // 交错输出 ABBABBAABAAA 尾部连续 3 本 A，总量 A7/B5 存在可行重排。
        let layout: [(lane: RecommendationLane, category: String)] = [
            (.personalized, "玄幻"), (.popular, "科幻"), (.explore, "科幻"),
            (.personalized, "玄幻"), (.popular, "科幻"), (.explore, "科幻"),
            (.personalized, "玄幻"), (.popular, "玄幻"), (.explore, "科幻"),
            (.personalized, "玄幻"), (.popular, "玄幻"), (.personalized, "玄幻")
        ]
        var lanes: [String: RecommendationLane] = [:]
        var ranks: [String: Int] = [:]
        let candidates = layout.enumerated().map { index, entry in
            let item = makeItem(
                index, category: entry.category, weight: 200 - index * 10,
                sourceID: "q-\(index)", bookName: "配额书 \(index)", author: "作者Q\(index)"
            )
            lanes[item.id] = entry.lane
            ranks[BookRankingEngine.feedbackKey(for: item)] = index + 1
            return item
        }
        // 只保留真榜单名次热度信号且无 jitter，排序顺序由 rankingRanks 严格递减固定。
        var weights = BookRankingWeights()
        weights.genre = 0
        weights.author = 0
        weights.media = 0
        weights.rankingHeat = 1
        weights.originCount = 0
        weights.jitterPersonalized = 0
        weights.jitterPlain = 0
        weights.quality = 0
        weights.freshness = 0
        let result = BookRankingEngine.rank(
            candidates: candidates, profile: nil, excludedTitles: [], dismissedIDs: [],
            limit: 12, weights: weights, lanes: lanes, rankingRanks: ranks
        )
        XCTAssertEqual(result.count, 12)
        XCTAssertEqual(Set(result.map(\.item.id)).count, 12)
        // 配额不变：个性化 5 / 热门 4 / 探索 3。
        XCTAssertEqual(result.filter { lanes[$0.item.id] == .personalized }.count, 5)
        XCTAssertEqual(result.filter { lanes[$0.item.id] == .popular }.count, 4)
        XCTAssertEqual(result.filter { lanes[$0.item.id] == .explore }.count, 3)
        var streak = 0
        var lastGenre: String?
        for entry in result {
            if entry.genre == lastGenre { streak += 1 } else { streak = 1; lastGenre = entry.genre }
            XCTAssertLessThanOrEqual(streak, 2, "配额混排后同题材连续超过 2 本：\(entry.item.bookName)")
        }
    }

    /// 冷启动分层：无历史走热门+探索，少量历史种子扩展，丰富历史个性化两路。
    func testColdStartTiersAndRoutes() {
        let cold = RecommendationKeywordPlanner.planRoutes(
            profile: nil, historyKeywords: [], historyCount: 0, rotation: 0
        )
        XCTAssertFalse(cold.contains { $0.lane == .personalized })
        XCTAssertTrue(cold.contains { $0.lane == .explore })
        for rotation in -8...8 {
            let routes = RecommendationKeywordPlanner.planRoutes(
                profile: nil, historyKeywords: ["都市"], historyCount: 0, rotation: rotation
            )
            XCTAssertTrue(routes.contains { $0.lane == .explore })
            XCTAssertEqual(Set(routes.map(\.keyword)).count, routes.count)
        }

        var profile = UserTasteProfile()
        profile.genreWeights = ["玄幻": 5.0]
        profile.authorWeights = ["某作者": 3.0]
        profile.representativeTitles = ["种子书"]
        let seed = RecommendationKeywordPlanner.planRoutes(
            profile: profile, historyKeywords: [], historyCount: 2, rotation: 0
        )
        XCTAssertTrue(seed.contains { $0.lane == .personalized && $0.keyword == "种子书" })

        let full = RecommendationKeywordPlanner.planRoutes(
            profile: profile, historyKeywords: [], historyCount: 30, rotation: 0
        )
        XCTAssertEqual(full.filter { $0.lane == .personalized }.count, 2)
        XCTAssertTrue(full.contains { $0.keyword == "某作者" })
        // 探索题材不得是画像已有题材。
        XCTAssertFalse(full.contains { $0.lane == .explore && $0.keyword == "玄幻" })
    }

    /// 多标签置信度：分类命中强于简介命中，单字关键词不再误判。
    func testGenreMultiLabelConfidence() {
        let matches = BookRecommendationGenre.match(category: "玄幻修真", description: "都市背景的爱情故事")
        XCTAssertEqual(matches.first?.name, "玄幻")
        XCTAssertEqual(matches.first?.confidence ?? 0, 1.0, accuracy: 0.001)
        // 简介弱命中置信度低于分类命中。
        let urban = matches.first { $0.name == "都市" }
        XCTAssertNotNil(urban)
        XCTAssertLessThan(urban?.confidence ?? 1, 1.0)
        // 单字「道/唐」不再误判仙侠/历史。
        XCTAssertNil(BookRecommendationGenre.match(category: "道德经解读", description: nil).first?.name)
        XCTAssertNil(BookRecommendationGenre.match(category: "唐诗三百首", description: nil).first?.name)
        XCTAssertEqual(BookRecommendationGenre.match(category: "唐朝历史", description: nil).first?.name, "历史")
    }

    /// 本地分类画像：无候选池时也能靠本地分类建题材权重（反查仅作兜底）。
    func testLocalCategoryProfileWithoutCandidates() async {
        // 画像构建依赖统计与历史仓库，此处以引擎侧等价路径验证：
        // 本地分类经多标签匹配后应产生可打分的题材权重。
        let matches = BookRecommendationGenre.match(category: "仙侠修真")
        XCTAssertTrue(matches.contains { $0.name == "仙侠" && $0.confidence >= 0.9 })
        var profile = UserTasteProfile()
        for match in matches {
            profile.genreWeights[match.name, default: 0] += 4.0 * match.confidence
        }
        let item = makeItem(0, category: "仙侠", weight: 10, bookName: "同类书", author: "乙")
        let other = makeItem(1, category: "军事", weight: 10, bookName: "异类书", author: "丙")
        let result = BookRankingEngine.rank(
            candidates: [other, item], profile: profile, excludedTitles: [], dismissedIDs: [], limit: 10
        )
        XCTAssertEqual(result.first?.item.bookName, "同类书")
    }

    /// 采样窗口：源少全跑不牺牲覆盖；源多时封顶、轮换换窗、WebView 源封顶补位。
    func testSourceSampleWindowCapsAndRotates() {
        let few = Array(0..<80)
        XCTAssertEqual(
            SearchSchedulingPolicy.sampleWindow(few, limit: 60, offset: 0, isWebView: { _ in false }),
            few
        )
        let many = Array(0..<1000)
        let first = SearchSchedulingPolicy.sampleWindow(many, limit: 60, offset: 0, isWebView: { $0 % 2 == 0 })
        XCTAssertEqual(first.count, 60)
        XCTAssertLessThanOrEqual(first.filter { $0 % 2 == 0 }.count, 8)
        let rotated = SearchSchedulingPolicy.sampleWindow(many, limit: 60, offset: 60, isWebView: { _ in false })
        XCTAssertEqual(rotated.count, 60)
        XCTAssertEqual(rotated.first, 60)
    }

    /// 大候选池封顶后仍出满 limit、配额探索位保留、打散不回退。
    func testRankLargePoolKeepsQuotaAndScatter() {
        var candidates: [SearchBookItem] = []
        var lanes: [String: RecommendationLane] = [:]
        let genres = ["玄幻", "科幻", "都市", "悬疑"]
        for index in 0..<4000 {
            let item = makeItem(
                index, category: genres[index % genres.count],
                weight: 100 - (index % 50), sourceID: "src-\(index % 200)",
                bookName: "大池书 \(index)", author: "作者 \(index % 300)",
                desc: "玄幻修真都市爱情悬疑推理的长简介" + String(repeating: "字", count: 200)
            )
            candidates.append(item)
            lanes[item.id] = index % 10 == 0 ? .explore : (index % 3 == 0 ? .personalized : .popular)
        }
        let result = BookRankingEngine.rank(
            candidates: candidates, profile: nil, excludedTitles: [], dismissedIDs: [],
            limit: 60, lanes: lanes
        )
        XCTAssertEqual(result.count, 60)
        XCTAssertEqual(Set(result.map(\.item.id)).count, 60)
        XCTAssertTrue(result.contains { $0.reason.hasPrefix("换个口味") })
    }

    /// 轮播条目数至少 8：候选充足时 feed 头部能取满 8 本且不重复，
    /// 候选不足时有多少显示多少（prefix 语义，不凑数）。
    func testHeroItemCountAtLeastEight() {
        XCTAssertGreaterThanOrEqual(RecommendedBooksPage.heroItemCount, 8)
        let candidates = (0..<40).map { index in
            makeItem(index, category: ["玄幻", "科幻", "都市", "悬疑"][index % 4],
                     bookName: "轮播书 \(index)", author: "作者 \(index)")
        }
        let feed = BookRankingEngine.rank(
            candidates: candidates, profile: nil, excludedTitles: [], dismissedIDs: [], limit: 60
        )
        let hero = Array(feed.prefix(RecommendedBooksPage.heroItemCount))
        XCTAssertEqual(hero.count, RecommendedBooksPage.heroItemCount)
        XCTAssertEqual(Set(hero.map(\.item.id)).count, hero.count)
        XCTAssertEqual(Array(feed.prefix(3)).prefix(RecommendedBooksPage.heroItemCount).count, 3)
    }

    // MARK: - 筛选前置等价性

    private func makeTypedItem(
        sourceID: String,
        sourceType: String?,
        bookName: String,
        author: String = "作者甲",
        weight: Int = 10,
        cover: String? = nil,
        desc: String? = nil,
        category: String? = nil
    ) -> SearchBookItem {
        SearchBookItem(
            sourceID: sourceID,
            sourceName: "测试书源",
            sourceType: sourceType,
            weight: weight,
            bookName: bookName,
            author: author,
            detailUrl: "https://example.test/\(sourceID)/\(bookName)",
            url: nil,
            cover: cover,
            desc: desc,
            category: category,
            status: "连载",
            lastChapterTitle: nil,
            wordCount: nil
        )
    }

    /// 前置过滤只剔书名命中的整组；按 id 不感兴趣不在前置阶段误删同书其他源。
    func testPrefilterOnlyDropsTitleMatches() {
        let readCopyA = makeTypedItem(sourceID: "a", sourceType: "text", bookName: "已读书")
        let readCopyB = makeTypedItem(sourceID: "b", sourceType: "text", bookName: "已读书")
        let kept = makeTypedItem(sourceID: "a", sourceType: "text", bookName: "新书")
        let dismissedByID = makeTypedItem(sourceID: "c", sourceType: "text", bookName: "被否书")
        let result = BookRankingEngine.prefilteredCandidates(
            [readCopyA, readCopyB, kept, dismissedByID],
            excludedTitles: [BookRankingEngine.normalized("已读书")],
            dismissedIDs: [dismissedByID.id, BookRankingEngine.normalized("不存在的书")]
        )
        XCTAssertEqual(result.map(\.id), [kept.id, dismissedByID.id])
        let untouched = BookRankingEngine.prefilteredCandidates(
            [kept], excludedTitles: [], dismissedIDs: []
        )
        XCTAssertEqual(untouched.count, 1)
    }

    /// 排除书名与「候选池里根本没有这本书」结果等价（顺序与集合一致）。
    func testExcludedTitlePrefilterEquivalentToAbsentCandidates() {
        let pool = (0..<12).map {
            makeItem($0, category: ["玄幻", "科幻", "都市"][$0 % 3],
                     bookName: "书 \($0)", author: "作者 \($0)")
        }
        let readCopies = (0..<3).map {
            makeTypedItem(sourceID: "mirror-\($0)", sourceType: "text",
                          bookName: "书 1", author: "作者 1", weight: 99,
                          cover: "https://example.test/c.jpg", desc: "简介", category: "玄幻")
        }
        let withExcluded = BookRankingEngine.rank(
            candidates: pool + readCopies, profile: nil,
            excludedTitles: [BookRankingEngine.normalized("书 1")],
            dismissedIDs: [], limit: 60
        )
        let withoutCandidates = BookRankingEngine.rank(
            candidates: pool.filter { $0.bookName != "书 1" }, profile: nil,
            excludedTitles: [], dismissedIDs: [], limit: 60
        )
        XCTAssertEqual(withExcluded.map(\.item.id), withoutCandidates.map(\.item.id))
        XCTAssertFalse(withExcluded.contains { $0.item.bookName == "书 1" })
    }

    /// 媒体筛选以去重胜者的媒介为准（现行语义锁定）：同书漫画源胜出时
    /// 文字筛选不展示、漫画筛选展示；文字源胜出时反之，漫画副本不救回。
    func testMediaFilterUsesDedupWinnerKind() {
        let comicWinner = makeTypedItem(
            sourceID: "comic-src", sourceType: "comic", bookName: "双栖书", weight: 90,
            cover: "https://example.test/c.jpg", desc: "简介", category: "玄幻"
        )
        let textLoser = makeTypedItem(sourceID: "text-src", sourceType: "text", bookName: "双栖书")
        let asText = BookRankingEngine.rank(
            candidates: [comicWinner, textLoser], profile: nil,
            excludedTitles: [], dismissedIDs: [], mediaFilter: .text, limit: 10
        )
        XCTAssertTrue(asText.isEmpty, "胜者是漫画时文字筛选不展示")
        let asComic = BookRankingEngine.rank(
            candidates: [comicWinner, textLoser], profile: nil,
            excludedTitles: [], dismissedIDs: [], mediaFilter: .comic, limit: 10
        )
        XCTAssertEqual(asComic.first?.item.sourceID, "comic-src")
        XCTAssertEqual(asComic.first?.mediaKind, .comic)

        let textWinner = makeTypedItem(
            sourceID: "text-src", sourceType: "text", bookName: "双栖书", weight: 90,
            cover: "https://example.test/c.jpg", desc: "简介", category: "玄幻"
        )
        let comicLoser = makeTypedItem(sourceID: "comic-src", sourceType: "comic", bookName: "双栖书")
        let textWinsComicFilter = BookRankingEngine.rank(
            candidates: [textWinner, comicLoser], profile: nil,
            excludedTitles: [], dismissedIDs: [], mediaFilter: .comic, limit: 10
        )
        XCTAssertTrue(textWinsComicFilter.isEmpty, "胜者是文字时漫画副本不救回")
    }

    /// 媒介判定看合并补齐后的分类：胜者无分类、败者分类为漫画时按漫画计。
    func testMediaFilterUsesMergedCategory() {
        let winner = makeTypedItem(
            sourceID: "a", sourceType: "text", bookName: "补齐书", weight: 90,
            cover: "https://example.test/c.jpg", desc: "江湖故事", category: nil
        )
        let loser = makeTypedItem(
            sourceID: "b", sourceType: "text", bookName: "补齐书", category: "漫画"
        )
        let asComic = BookRankingEngine.rank(
            candidates: [winner, loser], profile: nil,
            excludedTitles: [], dismissedIDs: [], mediaFilter: .comic, limit: 10
        )
        XCTAssertEqual(asComic.count, 1)
        XCTAssertEqual(asComic.first?.mediaKind, .comic)
        let asText = BookRankingEngine.rank(
            candidates: [winner, loser], profile: nil,
            excludedTitles: [], dismissedIDs: [], mediaFilter: .text, limit: 10
        )
        XCTAssertTrue(asText.isEmpty)
    }

    /// 按 id 不感兴趣：只否败者副本时书仍展示；否胜者时整书不展示（语义锁定）。
    func testDismissedIDAppliesToDedupWinner() {
        let winner = makeTypedItem(
            sourceID: "a", sourceType: "text", bookName: "被否书", weight: 90,
            cover: "https://example.test/c.jpg", desc: "简介", category: "玄幻"
        )
        let loser = makeTypedItem(sourceID: "b", sourceType: "text", bookName: "被否书")
        let loserDismissed = BookRankingEngine.rank(
            candidates: [winner, loser], profile: nil,
            excludedTitles: [], dismissedIDs: [loser.id], limit: 10
        )
        XCTAssertEqual(loserDismissed.count, 1)
        let winnerDismissed = BookRankingEngine.rank(
            candidates: [winner, loser], profile: nil,
            excludedTitles: [], dismissedIDs: [winner.id], limit: 10
        )
        XCTAssertTrue(winnerDismissed.isEmpty)
    }

    /// 各媒体筛选只出对应媒介，全部筛选不出视频（现行语义锁定）。
    func testMediaFiltersOnlyReturnMatchingKinds() {
        let pool = [
            makeTypedItem(sourceID: "t", sourceType: "text", bookName: "文字书", category: "玄幻"),
            makeTypedItem(sourceID: "c", sourceType: "comic", bookName: "漫画书", category: "玄幻"),
            makeTypedItem(sourceID: "a", sourceType: "audio", bookName: "听书", category: "玄幻"),
            makeTypedItem(sourceID: "v", sourceType: "video", bookName: "视频书", category: "玄幻")
        ]
        for (filter, kind) in [(RecommendationMediaFilter.text, RecommendationMediaKind.text),
                               (.comic, .comic), (.audio, .audio)] {
            let result = BookRankingEngine.rank(
                candidates: pool, profile: nil, excludedTitles: [], dismissedIDs: [],
                mediaFilter: filter, limit: 10
            )
            XCTAssertEqual(result.map(\.mediaKind), [kind], "筛选 \(filter.rawValue)")
        }
        let all = BookRankingEngine.rank(
            candidates: pool, profile: nil, excludedTitles: [], dismissedIDs: [],
            mediaFilter: .all, limit: 10
        )
        XCTAssertEqual(Set(all.map(\.mediaKind)), [.text, .comic, .audio])
    }

    /// 已取消的任务里 rank 立即返回空（分段检查点），未取消结果不受影响。
    func testRankReturnsEmptyWhenTaskCancelled() async {
        let pool = (0..<50).map { makeItem($0, category: "玄幻") }
        let task = Task { () -> [RecommendedBook] in
            // 先睡到被取消，醒来时任务已带取消标记再进 rank。
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return BookRankingEngine.rank(
                candidates: pool, profile: nil, excludedTitles: [], dismissedIDs: [],
                limit: 10
            )
        }
        task.cancel()
        let cancelled = await task.value
        XCTAssertTrue(cancelled.isEmpty)
        let normal = BookRankingEngine.rank(
            candidates: pool, profile: nil, excludedTitles: [], dismissedIDs: [],
            limit: 10
        )
        XCTAssertEqual(normal.count, 10)
    }

    func testFakeWeightAddsZeroHeatAndUniqueOriginsCollapseMirrors() {
        let a = makeItem(0, category: "玄幻", weight: 0, bookName: "低权重书", author: "作者甲")
        let b = makeItem(1, category: "玄幻", weight: 99_999, bookName: "高权重假热书", author: "作者乙")
        let ranked = BookRankingEngine.rank(
            candidates: [a, b], profile: nil, excludedTitles: [], dismissedIDs: [], seed: 0, limit: 10
        )
        let scoreA = ranked.first { $0.item.bookName == "低权重书" }?.scoreBreakdown?.trueHeat ?? -1
        let scoreB = ranked.first { $0.item.bookName == "高权重假热书" }?.scoreBreakdown?.trueHeat ?? -1
        XCTAssertEqual(scoreA, scoreB, accuracy: 0.0001)

        let mirrored = SearchBookItem(
            sourceID: "m1", sourceName: "M1", sourceType: "text", weight: 0,
            bookName: "镜像书", author: "作者丙", detailUrl: "https://m1.test/b",
            url: nil, cover: nil, desc: nil, category: "玄幻", status: nil,
            lastChapterTitle: nil, wordCount: nil, origins: ["m1", "m2", "m3", "real"]
        )
        let count = BookRankingEngine.uniqueOriginCount(
            for: mirrored,
            mirrorGroupByAlias: ["m1": "g1", "m2": "g1", "m3": "g1"]
        )
        XCTAssertEqual(count, 2)
    }

    func testQuickBouncePenaltyAndTopKAuthorRotation() {
        let now = Date()
        let bounced = makeItem(0, category: "玄幻", bookName: "秒退书", author: "甲")
        let normal = makeItem(1, category: "玄幻", bookName: "正常书", author: "乙")
        var feedback = RecommendationFeedback.empty
        feedback.quickBounces[BookRankingEngine.feedbackKey(for: bounced)] = now
        let ranked = BookRankingEngine.rank(
            candidates: [bounced, normal], profile: nil, excludedTitles: [], dismissedIDs: [],
            limit: 10, feedback: feedback, now: now
        )
        XCTAssertEqual(ranked.first?.item.bookName, "正常书")

        var profile = UserTasteProfile()
        profile.genreWeights = ["玄幻": 5.0]
        profile.authorWeights = ["作者A": 5.0, "作者B": 4.5, "作者C": 4.0]
        profile.subtagWeights = ["克苏鲁": 5.0]
        profile.representativeTitles = ["代表作"]
        let r0 = RecommendationKeywordPlanner.planRoutes(profile: profile, historyKeywords: [], historyCount: 10, rotation: 0)
        let r1 = RecommendationKeywordPlanner.planRoutes(profile: profile, historyKeywords: [], historyCount: 10, rotation: 1)
        XCTAssertNotEqual(r0.map(\.keyword), r1.map(\.keyword))
    }

    func testScoreBreakdownDoesNotBreakDisplayEquality() {
        let item = makeItem(0, category: "奇幻", bookName: "展示平等书", author: "甲")
        let lhs = RecommendedBook(item: item, score: 1.0, reason: "热门 · 奇幻", genre: "奇幻", mediaKind: .text, scoreBreakdown: nil)
        let rhs = RecommendedBook(
            item: item, score: 2.5, reason: "热门 · 奇幻", genre: "奇幻", mediaKind: .text,
            scoreBreakdown: BookScoreBreakdown(
                taste: 1, trueHeat: 0.5, sourceExperience: 0.2, metadataFreshness: 0.8,
                negativePenalty: 0, matchedSubtag: "克苏鲁", listRank: 2, uniqueOriginCount: 3, subtags: ["克苏鲁"]
            )
        )
        XCTAssertTrue(lhs.isDisplayEqual(to: rhs))
    }

    func testChannelFilterAndExplorationPresetQuotas() {
        let maleBook = makeItem(0, category: "玄幻", bookName: "男频书", author: "甲")
        let femaleBook = makeItem(1, category: "古言宫斗", bookName: "女频书", author: "乙")
        let rankingKey = BookRankingEngine.feedbackKey(for: maleBook)

        let femaleOnly = BookRankingEngine.rank(
            candidates: [maleBook, femaleBook], profile: nil, excludedTitles: [], dismissedIDs: [],
            channelFilter: .female, limit: 10
        )
        XCTAssertEqual(femaleOnly.map(\.item.bookName), ["女频书"])

        let rankingOnly = BookRankingEngine.rank(
            candidates: [maleBook, femaleBook], profile: nil, excludedTitles: [], dismissedIDs: [],
            channelFilter: .ranking, limit: 10, rankingKeys: [rankingKey]
        )
        XCTAssertEqual(rankingOnly.map(\.item.bookName), ["男频书"])

        XCTAssertEqual(RecommendationExplorationPreset.focused.quota.personalized, 0.7, accuracy: 0.001)
        XCTAssertEqual(RecommendationExplorationPreset.balanced.quota, .default)
        XCTAssertEqual(RecommendationExplorationPreset.adventurous.quota.explore, 0.5, accuracy: 0.001)
    }

    func testOrientationMatchingBoostsPreferredAndDampsUnrelatedNicheOrientation() {
        var deterministicWeights = BookRankingWeights.default
        deterministicWeights.jitterPersonalized = 0
        deterministicWeights.jitterPlain = 0

        let regular = makeItem(0, category: "现代言情", sourceID: "src-regular", bookName: "普通现言", author: "甲")
        let pureLove = makeItem(1, category: "纯爱 近代现代", sourceID: "src-purelove", bookName: "纯爱双男主", author: "乙")

        var romanceProfile = UserTasteProfile()
        romanceProfile.genreWeights = ["言情": 5.0]
        romanceProfile.channelWeights = [ContentChannel.female.rawValue: 5.0]
        let forRomanceReader = BookRankingEngine.rank(
            candidates: [pureLove, regular],
            profile: romanceProfile,
            excludedTitles: [],
            dismissedIDs: [],
            seed: 0,
            limit: 10,
            weights: deterministicWeights
        )
        XCTAssertEqual(forRomanceReader.first?.item.bookName, "普通现言")
        XCTAssertEqual(
            (forRomanceReader[0].scoreBreakdown?.taste ?? 0) - (forRomanceReader[1].scoreBreakdown?.taste ?? 0),
            0.35,
            accuracy: 0.0001
        )

        var blProfile = romanceProfile
        blProfile.orientationWeights = [ContentOrientation.pureLove.rawValue: 5.0]
        let forBLReader = BookRankingEngine.rank(
            candidates: [regular, pureLove],
            profile: blProfile,
            excludedTitles: [],
            dismissedIDs: [],
            seed: 0,
            limit: 10,
            weights: deterministicWeights
        )
        XCTAssertEqual(forBLReader.first?.item.bookName, "纯爱双男主")
        XCTAssertEqual(
            (forBLReader[0].scoreBreakdown?.taste ?? 0) - (forBLReader[1].scoreBreakdown?.taste ?? 0),
            deterministicWeights.channel,
            accuracy: 0.0001
        )

        // 独立 sourceID + 零微扰隔离同源衰减与随机项：验证「百合花」普通词义不触发 CP 阻尼，
        // 而明确带「百合」分类标签的对照项确实被降权。
        let scifiLily = makeItem(2, category: "科幻", sourceID: "src-scifi-a", bookName: "星海植物学", author: "丙", desc: "研究员在实验室培育百合花。")
        let scifiPlain = makeItem(3, category: "科幻", sourceID: "src-scifi-b", bookName: "星海天文学", author: "丁", desc: "研究员在实验室观测星云。")
        let scifiExplicitYuri = makeItem(4, category: "科幻 百合", sourceID: "src-scifi-c", bookName: "星海双星", author: "戊", desc: "研究员在实验室观测星云。")
        var scifiProfile = UserTasteProfile()
        scifiProfile.genreWeights = ["科幻": 5.0]
        scifiProfile.channelWeights = [ContentChannel.male.rawValue: 5.0]
        let scifiRanked = BookRankingEngine.rank(
            candidates: [scifiLily, scifiPlain, scifiExplicitYuri],
            profile: scifiProfile,
            excludedTitles: [],
            dismissedIDs: [],
            seed: 0,
            limit: 10,
            weights: deterministicWeights
        )
        XCTAssertEqual(scifiRanked.count, 3)
        let lilyEntry = scifiRanked.first { $0.item.bookName == "星海植物学" }
        let plainEntry = scifiRanked.first { $0.item.bookName == "星海天文学" }
        let yuriEntry = scifiRanked.first { $0.item.bookName == "星海双星" }
        XCTAssertNotNil(lilyEntry)
        XCTAssertNotNil(plainEntry)
        XCTAssertNotNil(yuriEntry)
        XCTAssertEqual(lilyEntry?.scoreBreakdown?.taste ?? -1, plainEntry?.scoreBreakdown?.taste ?? -2, accuracy: 0.0001)
        XCTAssertEqual(lilyEntry?.score ?? -1, plainEntry?.score ?? -2, accuracy: 0.0001)
        XCTAssertGreaterThan((lilyEntry?.scoreBreakdown?.taste ?? 0) - (yuriEntry?.scoreBreakdown?.taste ?? 0), 0.34)
    }

    func testHeroAndListPartitionHasNoOverlapAndHandlesSmallFeed() {
        let feed = (0..<12).map { index in
            RecommendedBook(
                item: makeItem(index, category: "玄幻", bookName: "去重书 \(index)", author: "作者 \(index)"),
                score: Double(12 - index),
                reason: "热门",
                genre: "玄幻",
                mediaKind: .text
            )
        }
        let hero = Array(feed.prefix(RecommendedBooksPage.heroItemCount))
        let list = RecommendedBooksPage.listItems(from: feed, heroCount: hero.count)
        XCTAssertEqual(list.count, 4)
        XCTAssertTrue(Set(hero.map(\.id)).isDisjoint(with: Set(list.map(\.id))))
        XCTAssertEqual(list.first?.item.bookName, "去重书 8")

        // 总数 <= heroItemCount 时列表为空，不重复展示且不越界。
        let small = Array(feed.prefix(5))
        XCTAssertTrue(RecommendedBooksPage.listItems(from: small, heroCount: small.count).isEmpty)
        XCTAssertTrue(RecommendedBooksPage.listItems(from: small, heroCount: RecommendedBooksPage.heroItemCount).isEmpty)
    }

    func testKeywordPlannerSkipsMultiNarratorAuthorStrings() {
        var profile = UserTasteProfile()
        profile.genreWeights = ["仙侠": 10.0]
        profile.authorWeights = [
            "本地导入": 30.0,
            "未知": 25.0,
            "游美有声-笔记说书,沐小微,相缘,猫不理UU,小妖OMEN": 20.0,
            "爱潜水的乌贼": 8.0
        ]
        let routes = RecommendationKeywordPlanner.planRoutes(
            profile: profile,
            historyKeywords: [],
            historyCount: 10,
            rotation: 0
        )
        let keywords = routes.map(\.keyword)
        XCTAssertFalse(keywords.contains("本地导入"))
        XCTAssertFalse(keywords.contains("未知"))
        XCTAssertFalse(keywords.contains { $0.contains("游美有声") })
        XCTAssertTrue(keywords.contains("爱潜水的乌贼"))
        XCTAssertFalse(RecommendationKeywordPlanner.isMeaningfulAuthor("本地导入"))
        XCTAssertFalse(RecommendationKeywordPlanner.isMeaningfulAuthor("佚名"))
        XCTAssertFalse(RecommendationKeywordPlanner.isSearchableAuthorKeyword("甲,乙"))
        XCTAssertTrue(RecommendationKeywordPlanner.isSearchableAuthorKeyword("爱潜水的乌贼"))
    }

    func testExploreReasonAvoidsRedundancyAndContradictionWithFamiliarGenre() {
        var profile = UserTasteProfile()
        profile.genreWeights = ["玄幻": 10.0]
        profile.representativeTitles = ["夜无疆"]

        let exploreFamiliar = makeItem(0, category: "玄幻", sourceID: "src-e1", bookName: "魔法科学家", author: "曲予")
        let exploreNew = makeItem(1, category: "都市", sourceID: "src-e2", bookName: "下山即无敌", author: "冯一病")
        let lanes: [String: RecommendationLane] = [
            exploreFamiliar.id: .explore,
            exploreNew.id: .explore
        ]
        let ranked = BookRankingEngine.rank(
            candidates: [exploreFamiliar, exploreNew],
            profile: profile,
            excludedTitles: [],
            dismissedIDs: [],
            limit: 10,
            lanes: lanes
        )
        XCTAssertEqual(ranked.count, 2)
        for entry in ranked {
            XCTAssertTrue(entry.reason.hasPrefix("换个口味"))
            XCTAssertFalse(entry.reason.contains("探索新题材"))
            XCTAssertFalse(entry.reason.contains("与你常读的"))
        }
    }
}
