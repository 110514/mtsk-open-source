import Foundation
import XCTest
@testable import mtsk

final class ContentTaxonomyTests: XCTestCase {
    func testNeutralMotifDisambiguationAvoidsWrongXuanhuanLabel() {
        let bare = ContentTaxonomy.classify(category: "穿越重生", description: "一段全新的人生旅程")
        XCTAssertFalse(bare.genres.contains { $0.genre == .xuanhuan })

        let ancient = ContentTaxonomy.classify(category: "穿越", description: "嫡女重生回侯府，与王爷联手宫斗宅斗。")
        XCTAssertEqual(ancient.genres.first?.genre, .ancientRomance)
        XCTAssertEqual(ancient.channels[.female], ancient.genres.first?.confidence)

        let history = ContentTaxonomy.classify(category: "重生", description: "回到大唐科举朝堂，开启权谋王朝之路。")
        XCTAssertEqual(history.genres.first?.genre, .history)

        let xianxia = ContentTaxonomy.classify(category: "穿越", description: "少年进入修仙宗门，吸收灵气从筑基到飞升。")
        XCTAssertEqual(xianxia.genres.first?.genre, .xianxia)
    }

    func testSubtagExtractionAndLegacyBucketMapping() {
        let result = ContentTaxonomy.classify(
            category: "悬疑推理",
            description: "规则怪谈与克苏鲁旧日交织的刑侦破案故事。"
        )
        XCTAssertTrue(result.subtags.contains("规则怪谈"))
        XCTAssertTrue(result.subtags.contains("克苏鲁"))
        XCTAssertTrue(result.subtags.contains("刑侦"))

        let legacy = ContentTaxonomy.matchLegacyGenres(category: "古言宫斗", description: "嫡女宅斗")
        XCTAssertEqual(legacy.first?.name, "言情")

        // 同置信度按旧 11 桶声明序决胜（玄幻先于仙侠），且大写英文流派词（BE / ABO / LOL）正常命中。
        let tiedLegacy = ContentTaxonomy.matchLegacyGenres(category: "玄幻修真")
        XCTAssertEqual(tiedLegacy.first?.name, "玄幻")
        let upperSubtags = ContentTaxonomy.classify(category: "网游言情", description: "全息 LOL 电竞与 ABO 虐恋 BE 结局")
        XCTAssertTrue(upperSubtags.subtags.contains("电竞网游"))
        XCTAssertTrue(upperSubtags.subtags.contains("兽世星际"))
        XCTAssertTrue(upperSubtags.subtags.contains("虐恋情深"))
    }

    func testSourceTaxonomyStoreStaticAndRuntimeHistogramAndReset() {
        let suiteName = "ContentTaxonomyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SourceTaxonomyStore(defaults: defaults)

        store.recordStaticTitles(alias: "s1", fingerprint: "v1", titles: ["玄幻榜", "仙侠榜", "男频热榜"], sourceType: "text")
        XCTAssertEqual(store.profile(for: "s1")?.dominantChannel, .male)

        store.recordRuntimeOutputs(alias: "s1", entries: [
            (category: "漫画", desc: "国漫", sourceType: "comic"),
            (category: "漫画", desc: "条漫", sourceType: "comic"),
            (category: "有声", desc: "广播剧", sourceType: "audio"),
            (category: "有声", desc: "有声书", sourceType: "audio")
        ])
        XCTAssertEqual(store.profile(for: "s1")?.isMultiMedia, true)

        store.invalidateIfFingerprintChanged(alias: "s1", fingerprint: "v2")
        XCTAssertTrue(store.profile(for: "s1")?.staticChannels.isEmpty == true)

        store.reset(aliases: ["s1"])
        XCTAssertNil(store.profile(for: "s1"))
    }

    func testSourceTaxonomyStoreBatchWriteAndCrossInstanceVisibilityAndConcurrency() {
        let suiteName = "ContentTaxonomyTests.Batch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let primary = SourceTaxonomyStore(defaults: defaults)
        let peer = SourceTaxonomyStore(defaults: defaults)

        let firstMutated = primary.recordStaticTitlesBatch([
            .init(alias: "s1", fingerprint: "fp1", titles: ["玄幻热榜", "仙侠榜"], sourceType: "text"),
            .init(alias: "s2", fingerprint: "fp2", titles: ["古言宫斗", "女频新书"], sourceType: "text")
        ])
        XCTAssertTrue(firstMutated)
        // 指纹未变时整批跳过，不重复落盘。
        let secondMutated = primary.recordStaticTitlesBatch([
            .init(alias: "s1", fingerprint: "fp1", titles: ["玄幻热榜"], sourceType: "text"),
            .init(alias: "s2", fingerprint: "fp2", titles: ["古言宫斗"], sourceType: "text")
        ])
        XCTAssertFalse(secondMutated)
        // 同 UserDefaults 另一实例应立即感知写入。
        XCTAssertEqual(peer.profile(for: "s1")?.dominantChannel, .male)
        XCTAssertEqual(peer.profile(for: "s2")?.dominantChannel, .female)

        // 并发写入与高频读取不死锁、不丢数据，随后 clearAll 彻底清空。
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "ContentTaxonomyTests.concurrent", attributes: .concurrent)
        for idx in 0..<20 {
            group.enter()
            queue.async {
                primary.recordRuntimeOutputs(alias: "c\(idx % 5)", entries: [(category: "科幻", desc: "星际机甲", sourceType: "text")])
                _ = primary.allProfiles()
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual((0..<5).reduce(0) { $0 + (primary.profile(for: "c\($1)")?.runtimeSamples ?? 0) }, 20)

        primary.clearAll()
        XCTAssertTrue(peer.allProfiles().isEmpty)
    }
}
