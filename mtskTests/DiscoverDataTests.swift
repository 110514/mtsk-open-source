import Foundation
import Testing
@testable import mtsk

/// 发现页「数据」标签：书源扩展字段、统计规则、数值格式与排序的纯逻辑测试。
@Suite("Discover data")
struct DiscoverDataTests {
    private func decodeLegado(_ json: String) throws -> LegadoBookSource {
        try JSONDecoder().decode(LegadoBookSource.self, from: Data(json.utf8))
    }

    @Test func parsesStatisticsRulesFromObjectAndJSONString() {
        let objectRule = LegadoBookInfoRule(statistics: .object([
            "likes": .string("  $.likes  "),
            "views": .string("$.total_views"),
            "blank": .string("   "),
            "number": .int(1)
        ]))
        #expect(objectRule.statisticsRules == ["likes": "$.likes", "views": "$.total_views"])

        let stringRule = LegadoBookInfoRule(
            statistics: .string(#"{"likes":"$.likes","comments":" $.comment_total ","empty":""}"#)
        )
        #expect(stringRule.statisticsRules == ["likes": "$.likes", "comments": "$.comment_total"])

        #expect(LegadoBookInfoRule().statisticsRules.isEmpty)
        #expect(LegadoBookInfoRule(statistics: .string("not json")).statisticsRules.isEmpty)
    }

    @Test func discoverDataMetricsTrimAndDeduplicate() {
        let items = [
            LegadoDiscoverDataItem(title: " 喜欢数 ", key: " likes ", url: " /list?o=tf "),
            LegadoDiscoverDataItem(title: "重复喜欢", key: "likes", url: "/other"),
            LegadoDiscoverDataItem(title: "", key: "views", url: "/list?o=mv"),
            LegadoDiscoverDataItem(title: "观看量", key: "views", url: "/list?o=mv"),
            LegadoDiscoverDataItem(
                title: "评论数", key: "comments", url: "/list?o=mv",
                localSort: true, candidateLimit: 20, note: " 候选说明 "
            ),
            LegadoDiscoverDataItem(
                title: "图片总数", key: "photos", url: "/list?o=mp",
                localSort: false, candidateLimit: 10
            )
        ]
        let result = LegadoSourceAdapter.discoverDataMetrics(items)
        #expect(result.map(\.key) == ["likes", "views", "comments", "photos"])
        #expect(result[0].title == "喜欢数" && result[0].url == "/list?o=tf")
        #expect(result[2].localSort == true && result[2].candidateLimit == 20 && result[2].note == "候选说明")
        #expect(result[3].localSort == nil && result[3].candidateLimit == nil)
    }

    @Test func decodesDiscoverDataAndStatisticsWhileKeepingLegacySourcesValid() throws {
        let source = try decodeLegado("""
        {
          "bookSourceName": "测试源",
          "bookSourceUrl": "https://example.test",
          "exploreUrl": "分类::/list?page={{page}}",
          "discoverData": [
            {"title": "喜欢数", "key": "likes", "url": "/list?o=tf"},
            {"title": "评论数", "key": "comments", "url": "/list?o=mv", "localSort": true, "candidateLimit": 20}
          ],
          "ruleBookInfo": {
            "init": "$.data",
            "name": "$.name",
            "statistics": {"likes": "$.likes", "comments": "$.comment_total"}
          }
        }
        """)
        #expect(source.discoverData?.map(\.key) == ["likes", "comments"])
        #expect(source.discoverData?.last?.localSort == true)
        #expect(source.discoverData?.last?.candidateLimit == 20)
        #expect(source.ruleBookInfo?.statisticsRules == ["likes": "$.likes", "comments": "$.comment_total"])

        let legacy = try decodeLegado("""
        {"bookSourceName": "旧源", "bookSourceUrl": "https://example.test", "exploreUrl": "分类::/list"}
        """)
        #expect(legacy.discoverData == nil)
        #expect(legacy.ruleBookInfo == nil)
    }

    @Test func importComparatorDetectsDiscoverDataChanges() throws {
        let base = """
        {"bookSourceName":"源","bookSourceUrl":"https://example.test","exploreUrl":"分类::/list",
         "discoverData":[{"title":"喜欢数","key":"likes","url":"/list?o=tf"}]}
        """
        let changed = """
        {"bookSourceName":"源","bookSourceUrl":"https://example.test","exploreUrl":"分类::/list",
         "discoverData":[{"title":"喜欢数","key":"likes","url":"/list?o=mv"}]}
        """
        #expect(BookSourceImportComparator.isLegadoEquivalent(try decodeLegado(base), try decodeLegado(base)))
        #expect(!BookSourceImportComparator.isLegadoEquivalent(try decodeLegado(base), try decodeLegado(changed)))
    }

    @Test func metricRankingFormatsAndSortsValues() {
        func item(_ id: String) -> SearchBookItem {
            SearchBookItem(
                sourceID: "s", sourceName: "源", sourceType: "comic", weight: 0,
                bookName: id, author: nil, detailUrl: "https://example.test/album/\(id)",
                url: nil, cover: nil, desc: nil, category: nil, status: nil,
                lastChapterTitle: nil, wordCount: nil
            )
        }
        let items = [item("a"), item("b"), item("c"), item("d")]
        let stats = [
            items[0].id: ["comments": "28", "likes": "773"],
            items[1].id: ["comments": "2385", "likes": "173058"],
            items[2].id: ["likes": "bad"],
            items[3].id: ["comments": "5", "likes": "100"]
        ]
        let byComments = DiscoverMetricRanking.sorted(items: items, statistics: stats, metricKey: "comments")
        #expect(byComments.map(\.bookName) == ["b", "a", "d", "c"])
        let byLikes = DiscoverMetricRanking.sorted(items: items, statistics: stats, metricKey: "likes")
        #expect(byLikes.map(\.bookName) == ["b", "a", "d", "c"])

        #expect(DiscoverMetricRanking.formattedValue("1551936") == "1,551,936")
        #expect(DiscoverMetricRanking.formattedValue(" 2385 ") == "2,385")
        #expect(DiscoverMetricRanking.formattedValue("待定") == "待定")
    }

    @Test func statisticsPresentationOrdersKnownMetricsAndKeepsExtras() {
        let items = BookStatisticsPresentation.items(from: [
            "photos": "10246",
            "likes": "1551936",
            "views": "75034934",
            "comments": "16942",
            "extra_score": "9.5",
            "blank": "  "
        ])
        #expect(items.map(\.key) == ["likes", "views", "comments", "photos", "extra_score"])
        #expect(Array(items.prefix(4).map(\.title)) == BookStatisticMetric.allCases.map(\.title))
        #expect(items.last?.title == "extra_score")
        #expect(items.first?.displayValue == "1,551,936")
        #expect(items.last?.displayValue == "9.5")
        #expect(BookStatisticsPresentation.items(from: nil).isEmpty)
        #expect(BookStatisticsPresentation.items(from: ["likes": " "]).isEmpty)
    }

    @Test func bookDetailStatisticsSurviveCopiesAndCodableWhileLegacyDecodesNil() throws {
        let stats = ["likes": "1551936", "views": "75034934", "comments": "16942", "photos": "10246"]
        let detail = BookDetailModel(
            sourceID: "s", sourceName: "源", title: "书", cover: "https://example.test/a.jpg",
            desc: "简介", statistics: stats
        )
        #expect(detail.displaySnapshot.statistics == stats)
        #expect(detail.replacingDescription("新简介").statistics == stats)
        #expect(detail.keepingListCover("https://example.test/b.jpg", sourceID: "s").statistics == stats)
        #expect(detail.keepingListCover("https://example.test/b.jpg", sourceID: "other").statistics == stats)

        let item = SearchBookItem(
            sourceID: "s", sourceName: "源", sourceType: "comic", weight: 0,
            bookName: "书", author: nil, detailUrl: "https://example.test/album/1",
            url: nil, cover: nil, desc: nil, category: nil, status: nil,
            lastChapterTitle: nil, wordCount: nil
        )
        #expect(detail.filled(from: item).statistics == stats)

        let encoded = try JSONEncoder().encode(detail)
        let decoded = try JSONDecoder().decode(BookDetailModel.self, from: encoded)
        #expect(decoded.statistics == stats)

        var legacyObject = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacyObject.removeValue(forKey: "statistics")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        let legacyDecoded = try JSONDecoder().decode(BookDetailModel.self, from: legacyData)
        #expect(legacyDecoded.statistics == nil)
    }

    @Test func collectionsTabCountsDataAsSiblingTab() {
        let category = DiscoverFilterEntry(id: "cat", label: "全部", actionKey: "a", filterKey: nil, filterValue: nil, group: .category)
        let ranking = DiscoverFilterEntry(id: "rank", label: "热榜", actionKey: "r", filterKey: nil, filterValue: nil, group: .ranking)
        let data = DiscoverFilterEntry(
            id: "data|likes|喜欢数", label: "喜欢数", actionKey: "data.likes",
            filterKey: nil, filterValue: nil, group: .data, metricKey: "likes"
        )
        #expect(DiscoverCollectionsLayout.hasMultipleTabs(categoryEntries: [], rankingEntries: [], dataEntries: [data]))
        #expect(DiscoverCollectionsLayout.hasMultipleTabs(categoryEntries: [category], rankingEntries: [ranking], dataEntries: [data]))
        #expect(DiscoverCollectionsLayout.hasMultipleTabs(categoryEntries: [category], rankingEntries: [], dataEntries: []))
        #expect(!DiscoverCollectionsLayout.hasMultipleTabs(categoryEntries: [], rankingEntries: [], dataEntries: []))
        #expect(DiscoverFilterGroup.data.mode == nil)
    }
}
