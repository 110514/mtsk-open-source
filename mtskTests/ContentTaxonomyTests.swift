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

    func testElevenSiteGenresOrientationsAndShortASCIIWordBoundary() {
        // 起点/多站补齐大类：武侠、体育、现实、短篇、幻想言情、浪漫青春
        let wuxia = ContentTaxonomy.classify(category: "传统武侠", description: "少年持剑入江湖，快意恩仇。")
        XCTAssertEqual(wuxia.genres.first?.genre, .wuxia)
        XCTAssertEqual(wuxia.genres.first?.genre.legacyBucket, "仙侠")

        let sports = ContentTaxonomy.classify(category: "篮球运动", description: "从 NBA 替补一路打成总决赛 MVP。")
        XCTAssertEqual(sports.genres.first?.genre, .sports)
        XCTAssertEqual(sports.genres.first?.genre.legacyBucket, "游戏")

        let youth = ContentTaxonomy.classify(category: "青春校园", description: "高中同桌暗恋与成长故事。")
        XCTAssertEqual(youth.genres.first?.genre, .youthRomance)
        XCTAssertNotNil(youth.channels[.female])
        XCTAssertNil(youth.channels[.male])

        let xianxiaRomance = ContentTaxonomy.classify(category: "仙侠奇缘", description: "师徒携手历劫飞升。")
        XCTAssertEqual(xianxiaRomance.genres.first?.genre, .fantasyRomance)
        XCTAssertTrue(xianxiaRomance.genres.contains { $0.genre == .xianxia })
        XCTAssertNotNil(xianxiaRomance.channels[.female])

        let xuanhuanRomance = ContentTaxonomy.classify(category: "玄幻言情", description: "异世大陆女强升级。")
        XCTAssertEqual(xuanhuanRomance.genres.first?.genre, .fantasyRomance)
        XCTAssertNotNil(xuanhuanRomance.channels[.female])

        let scifiRomance = ContentTaxonomy.classify(category: "科幻空间", description: "末世空间种田甜宠。")
        XCTAssertEqual(scifiRomance.genres.first?.genre, .fantasyRomance)
        XCTAssertNotNil(scifiRomance.channels[.female])

        let shortStory = ContentTaxonomy.classify(category: "短篇", description: "都市脑洞短故事。")
        XCTAssertEqual(shortStory.genres.first?.genre, .shortStory)

        // 晋江/长佩/番茄：独立性向维度 + 时空分类
        let jjwxcBL = ContentTaxonomy.classify(category: "纯爱 近代现代", description: "双男主豪门强强联手。")
        XCTAssertTrue(jjwxcBL.orientations.contains(.pureLove))
        XCTAssertEqual(jjwxcBL.genres.first?.genre, .romance)
        XCTAssertNotNil(jjwxcBL.channels[.female])

        let yuri = ContentTaxonomy.classify(category: "双女主", description: "现代都市百合甜宠。")
        XCTAssertTrue(yuri.orientations.contains(.yuri))

        // 飞卢/七猫/刺猬猫复合类名拆解
        let composite = ContentTaxonomy.classify(category: "历史军事", description: "抗战烽火谍战特工。")
        XCTAssertTrue(composite.genres.contains { $0.genre == .history })
        XCTAssertTrue(composite.genres.contains { $0.genre == .military })

        // 短纯 ASCII 词边界保护：public/global/before 不得误触发 bl/gl/be
        let englishDesc = ContentTaxonomy.classify(category: "科幻", description: "A public global table before dawn.")
        XCTAssertTrue(englishDesc.orientations.isEmpty)
        XCTAssertFalse(englishDesc.subtags.contains("虐恋情深"))
    }

    func testOrientationDisambiguatesOrdinaryDescriptionWordsAndKeepsNoCPNeutral() {
        // 反例 1：简介中普通植物词「百合花」不得误命中 .yuri、改判女频或附带百合细标签
        let lilyFlower = ContentTaxonomy.classify(category: "科幻", description: "研究员在实验室培育百合花。")
        XCTAssertTrue(lilyFlower.orientations.isEmpty)
        XCTAssertEqual(lilyFlower.genres.first?.genre, .scifi)
        XCTAssertNotNil(lilyFlower.channels[.male])
        XCTAssertNil(lilyFlower.channels[.female])
        XCTAssertFalse(lilyFlower.subtags.contains("百合双女主"))

        // 反例 2：近代现代 + 无CP 为中性偏好，不得归为言情或抬升女频
        let neutralNoCP = ContentTaxonomy.classify(category: "近代现代 无CP", description: "研究员的日常实验。")
        XCTAssertEqual(neutralNoCP.orientations, [.noCP])
        XCTAssertEqual(neutralNoCP.genres.first?.genre, .urban)
        XCTAssertFalse(neutralNoCP.genres.contains { $0.genre == .romance })
        XCTAssertNil(neutralNoCP.channels[.female])
        XCTAssertTrue(neutralNoCP.subtags.contains("无CP"))

        // 正例对照 1：明确分类标签「百合」「双女主」「纯爱」仍准确识别并归入对应频道与细标签
        let explicitYuri = ContentTaxonomy.classify(category: "百合", description: "两位女主携手破案。")
        XCTAssertEqual(explicitYuri.orientations, [.yuri])
        XCTAssertNotNil(explicitYuri.channels[.female])
        XCTAssertTrue(explicitYuri.subtags.contains("百合双女主"))

        let explicitDualHeroine = ContentTaxonomy.classify(category: "双女主", description: "星际舰长并肩作战。")
        XCTAssertEqual(explicitDualHeroine.orientations, [.yuri])
        XCTAssertNotNil(explicitDualHeroine.channels[.female])

        let explicitPureLove = ContentTaxonomy.classify(category: "纯爱", description: "校园强强联手。")
        XCTAssertEqual(explicitPureLove.orientations, [.pureLove])
        XCTAssertNotNil(explicitPureLove.channels[.female])
        XCTAssertTrue(explicitPureLove.subtags.contains("纯爱双男主"))

        // 正例对照 2：简介中「百合」配合明确情感协同信号可识别，单靠「百合花」加情感词仍被短语排除保护
        let descYuriWithCue = ContentTaxonomy.classify(category: "现代言情", description: "校园暗恋甜宠百合故事。")
        XCTAssertTrue(descYuriWithCue.orientations.contains(.yuri))

        let flowerWithRomanceWord = ContentTaxonomy.classify(category: "科幻", description: "研究员在实验室培育百合花，记录一段恋爱回忆。")
        XCTAssertFalse(flowerWithRomanceWord.orientations.contains(.yuri))
    }
}
