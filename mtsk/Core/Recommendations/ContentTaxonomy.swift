import Foundation

/// 一级频道（6 类）。
enum ContentChannel: String, Codable, CaseIterable, Identifiable, Sendable {
    case male = "男频"
    case female = "女频"
    case acg = "二次元·轻小说"
    case publishing = "出版·人文"
    case comic = "漫画"
    case audio = "有声听书"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .male: return "男频"
        case .female: return "女频"
        case .acg: return "二次元"
        case .publishing: return "出版"
        case .comic: return "漫画"
        case .audio: return "听书"
        }
    }
}

/// 二级标准题材（15 类），并附带到旧 11 桶（`BookRecommendationGenre`）的确定性映射。
enum StandardGenre: String, Codable, CaseIterable, Identifiable, Sendable {
    case xuanhuan = "玄幻"
    case fantasy = "奇幻"
    case xianxia = "仙侠"
    case urban = "都市"
    case romance = "言情"
    case ancientRomance = "古言"
    case history = "历史"
    case scifi = "科幻"
    case mystery = "悬疑推理"
    case military = "军事谍战"
    case gaming = "游戏竞技"
    case infinite = "诸天无限"
    case lightNovel = "轻小说同人"
    case comic = "漫画"
    case publishing = "出版社科"

    var id: String { rawValue }

    var defaultChannel: ContentChannel {
        switch self {
        case .xuanhuan, .fantasy, .xianxia, .urban, .history, .scifi, .mystery, .military, .gaming, .infinite:
            return .male
        case .romance, .ancientRomance:
            return .female
        case .lightNovel:
            return .acg
        case .comic:
            return .comic
        case .publishing:
            return .publishing
        }
    }

    /// 到旧 11 桶（`BookRecommendationGenre`）的确定性映射，保持旧画像与旧 UI 100% 兼容。
    var legacyBucket: String {
        switch self {
        case .xuanhuan, .fantasy, .infinite: return "玄幻"
        case .xianxia: return "仙侠"
        case .urban: return "都市"
        case .romance, .ancientRomance: return "言情"
        case .history: return "历史"
        case .scifi: return "科幻"
        case .mystery: return "悬疑"
        case .military: return "军事"
        case .gaming: return "游戏"
        case .lightNovel, .comic: return "动漫"
        case .publishing: return "出版"
        }
    }
}

struct TaxonomyMatch: Equatable, Sendable {
    let channel: ContentChannel
    let genre: StandardGenre
    let confidence: Double
}

struct ContentTaxonomyResult: Equatable, Sendable {
    let channels: [ContentChannel: Double]
    let genres: [TaxonomyMatch]
    let subtags: [String]
}

/// 统一两级内容分类树 + 三级细分流派标签 + 上下文协同消歧（纯 Foundation）。
/// - 中性母题「穿越 / 重生」不再硬绑玄幻，必须结合协同词判定；无协同词时不强打错标。
/// - 结果按 `(category, desc.prefix(240))` 线程安全缓存（上限 4,096）。
enum ContentTaxonomy {
    static let maxCacheEntries = 4_096
    static let legacyBucketOrder: [String] = [
        "玄幻", "仙侠", "都市", "言情", "科幻", "历史", "悬疑", "军事", "游戏", "动漫", "出版"
    ]
    private static let standardGenreRank: [StandardGenre: Int] = Dictionary(
        uniqueKeysWithValues: StandardGenre.allCases.enumerated().map { ($1, $0) }
    )
    private static let legacyBucketRank: [String: Int] = Dictionary(
        uniqueKeysWithValues: legacyBucketOrder.enumerated().map { ($1, $0) }
    )

    struct GenreRule: Sendable {
        let genre: StandardGenre
        let keywords: [String]
    }

    /// 15 类标准题材词表（已移除易误判单字与中性母题「穿越/重生」）。
    static let genreRules: [GenreRule] = [
        GenreRule(genre: .xuanhuan, keywords: ["玄幻", "异世", "斗气", "高武", "东方玄幻", "异界大陆"]),
        GenreRule(genre: .fantasy, keywords: ["奇幻", "魔法", "魔幻", "剑与魔法", "西方奇幻", "巫师", "领主", "dnd", "克苏鲁"]),
        GenreRule(genre: .xianxia, keywords: ["仙侠", "修仙", "修真", "剑修", "大道", "灵气", "飞升", "宗门", "洪荒", "古典仙侠"]),
        GenreRule(genre: .urban, keywords: ["都市", "现实", "职场", "商战", "校园", "青春", "婚姻", "神豪", "文娱", "年代文"]),
        GenreRule(genre: .romance, keywords: ["现言", "言情", "爱情", "甜宠", "虐恋", "总裁", "婚恋", "现代言情", "豪门", "双男主"]),
        GenreRule(genre: .ancientRomance, keywords: ["古言", "古代言情", "宫斗", "宅斗", "嫡女", "皇后", "王爷", "世子", "郡主", "穿书古言"]),
        GenreRule(genre: .history, keywords: ["历史", "架空历史", "王朝", "宫廷", "三国", "唐朝", "宋代", "明朝", "清朝", "秦汉", "权谋"]),
        GenreRule(genre: .scifi, keywords: ["科幻", "未来", "星际", "机甲", "赛博", "末世", "废土", "硬科幻", "太空歌剧", "进化变异"]),
        GenreRule(genre: .mystery, keywords: ["悬疑", "推理", "惊悚", "恐怖", "犯罪", "侦探", "灵异", "刑侦", "规则怪谈", "怪谈"]),
        GenreRule(genre: .military, keywords: ["军事", "战争", "特种", "军旅", "谍战", "抗战", "兵王"]),
        GenreRule(genre: .gaming, keywords: ["游戏", "网游", "电竞", "虚拟", "体育", "竞技", "篮坛", "足球"]),
        GenreRule(genre: .infinite, keywords: ["诸天", "无限流", "无限", "副本", "轮回", "主神"]),
        GenreRule(genre: .lightNovel, keywords: ["轻小说", "二次元", "同人", "动漫", "综漫", "日轻", "原生幻想", "衍生同人"]),
        GenreRule(genre: .comic, keywords: ["漫画", "条漫", "韩漫", "日漫", "国漫", "彩漫"]),
        GenreRule(genre: .publishing, keywords: ["出版", "文学", "散文", "传记", "经管", "社科", "历史读物", "哲学", "心理", "名著"])
    ]

    /// 52 个高频三级细分流派标签（标签名, 匹配词列表）。
    static let subtagCatalog: [(name: String, keywords: [String])] = [
        ("克苏鲁", ["克苏鲁", "旧日", "不可名状", "san值"]),
        ("规则怪谈", ["规则怪谈", "怪谈"]),
        ("赛博朋克", ["赛博朋克", "赛博", "义体"]),
        ("种田基建", ["种田", "基建", "领主建设"]),
        ("凡人流", ["凡人流", "散修", "稳健修仙"]),
        ("系统", ["系统", "金手指", "面板"]),
        ("甜宠", ["甜宠", "先婚后爱", "团宠"]),
        ("年代文", ["年代文", "七零", "八零", "九零"]),
        ("刑侦", ["刑侦", "法医", "破案", "重案"]),
        ("硬科幻", ["硬科幻", "天体", "物理", "量子"]),
        ("无限流", ["无限流", "主神空间", "轮回者"]),
        ("权谋", ["权谋", "朝堂", "帝王心术"]),
        ("宫斗宅斗", ["宫斗", "宅斗", "侯府", "深宫"]),
        ("经管传记", ["经管", "传记", "回忆录", "商业史"]),
        ("废土末世", ["废土", "末世", "丧尸", "末日"]),
        ("星际机甲", ["星际", "机甲", "虫族", "战舰"]),
        ("诡异悬疑", ["诡异", "民俗", "风水", "恐怖复苏"]),
        ("灵气复苏", ["灵气复苏", "高武", "异能觉醒"]),
        ("无敌流", ["无敌", "满级", "开局无敌"]),
        ("苟道稳健", ["苟道", "长生", "稳健"]),
        ("家族修仙", ["家族修仙", "宗门经营"]),
        ("洪荒封神", ["洪荒", "封神", "西游"]),
        ("文娱明星", ["文娱", "娱乐圈", "影帝", "作曲"]),
        ("职场商战", ["职场", "商战", "金融", "创业"]),
        ("神豪", ["神豪", "返现"]),
        ("学霸科技", ["学霸", "黑科技", "科研"]),
        ("校园青春", ["校园", "青春", "暗恋", "学长"]),
        ("破镜重圆", ["破镜重圆", "追妻"]),
        ("虐恋情深", ["虐恋", "be"]),
        ("大女主", ["大女主", "女强", "清醒独立"]),
        ("快穿", ["快穿", "穿书"]),
        ("兽世星际", ["兽世", "abo", "哨向"]),
        ("萌宝", ["萌宝", "带球跑"]),
        ("三国秦汉", ["三国", "秦末", "汉末", "大秦"]),
        ("两晋隋唐", ["大唐", "隋唐", "大明", "大宋"]),
        ("抗战谍战", ["抗战", "谍战", "特工", "潜伏"]),
        ("第四天灾", ["第四天灾", "玩家"]),
        ("幕后黑手", ["幕后黑手", "造物主"]),
        ("迪化", ["迪化", "误解"]),
        ("模拟器", ["模拟器", "人生模拟"]),
        ("御兽", ["御兽", "宠兽", "召唤师"]),
        ("炼丹符箓", ["炼丹", "阵法", "符箓"]),
        ("巫师", ["巫师", "魔药", "真理"]),
        ("诡秘", ["诡秘", "序列", "魔药途径"]),
        ("原生幻想", ["原生幻想", "轻小说"]),
        ("综漫同人", ["综漫", "火影", "海贼", "宝可梦", "斗罗"]),
        ("治愈日常", ["治愈", "日常", "美食", "慢生活"]),
        ("心理哲学", ["心理学", "哲学", "思维模型"]),
        ("推理探案", ["本格", "社会派", "密室", "侦探"]),
        ("电竞网游", ["电竞", "lol", "王者", "全息网游"]),
        ("热血国漫", ["国漫", "热血漫", "条漫"]),
        ("有声广播", ["广播剧", "有声书", "评书", "相声"])
    ]

    /// 上下文协同消歧：当文本出现中性母题「穿越/重生」时，按协同词归类；无协同词返回空。
    private static let neutralMotifs = ["穿越", "重生"]
    private static let disambiguationRules: [(genre: StandardGenre, cues: [String])] = [
        (.ancientRomance, ["古言", "宫斗", "宅斗", "嫡女", "王爷", "世子", "郡主", "皇后", "娘娘", "侯府"]),
        (.history, ["朝代", "架空", "权谋", "王朝", "三国", "唐朝", "宋代", "明朝", "清朝", "皇帝", "史书", "科举"]),
        (.xianxia, ["修仙", "灵气", "宗门", "飞升", "仙侠", "修真", "筑基", "金丹", "元婴"]),
        (.xuanhuan, ["玄幻", "异世", "斗气", "异界", "神格", "武魂"]),
        (.fantasy, ["魔法", "骑士", "巫师", "巨龙", "领主"]),
        (.urban, ["都市", "校园", "职场", "总裁", "年代", "文娱", "神豪", "商业"]),
        (.scifi, ["星际", "机甲", "赛博", "末世", "废土", "科幻"])
    ]

    private static let cacheLock = NSLock()
    private static var cache: [String: ContentTaxonomyResult] = [:]

    static func classify(category: String?, description: String? = nil, sourceType: String? = nil) -> ContentTaxonomyResult {
        let categoryText = (category ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let descText = String((description ?? "").prefix(240)).lowercased()
        let typeText = (sourceType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        guard !categoryText.isEmpty || !descText.isEmpty || typeText == "comic" || typeText == "audio" else {
            return ContentTaxonomyResult(channels: [:], genres: [], subtags: [])
        }

        let cacheKey = "\(typeText)\u{1F}\(categoryText)\u{1F}\(descText)"
        cacheLock.lock()
        if let hit = cache[cacheKey] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let combined = categoryText + " " + descText
        var genreScores: [StandardGenre: Double] = [:]

        for rule in genreRules {
            var score = 0.0
            for keyword in rule.keywords {
                if categoryText.contains(keyword) {
                    score += 1.0
                    if score >= 1.0 { break }
                } else if descText.contains(keyword) {
                    score += 0.3
                    if score >= 1.0 { break }
                }
            }
            if score >= 0.3 {
                genreScores[rule.genre] = min(1.0, score)
            }
        }

        // 中性母题消歧：仅当出现「穿越/重生」且存在明确协同词时补强对应题材，不强塞玄幻。
        let hasNeutralMotif = neutralMotifs.contains { combined.contains($0) }
        if hasNeutralMotif {
            for rule in disambiguationRules {
                if rule.cues.contains(where: { combined.contains($0) }) {
                    let boost = rule.cues.contains(where: { categoryText.contains($0) }) ? 0.9 : 0.6
                    genreScores[rule.genre] = max(genreScores[rule.genre] ?? 0, boost)
                }
            }
        }

        // 显式媒介类型提示
        if typeText == "comic" {
            genreScores[.comic] = max(genreScores[.comic] ?? 0, 1.0)
        }

        let matches: [TaxonomyMatch] = genreScores
            .map { TaxonomyMatch(channel: $0.key.defaultChannel, genre: $0.key, confidence: $0.value) }
            .sorted {
                if $0.confidence != $1.confidence { return $0.confidence > $1.confidence }
                return (standardGenreRank[$0.genre] ?? .max) < (standardGenreRank[$1.genre] ?? .max)
            }

        var channels: [ContentChannel: Double] = [:]
        for match in matches {
            channels[match.channel] = max(channels[match.channel] ?? 0, match.confidence)
        }
        if typeText == "audio" || combined.contains("有声") || combined.contains("听书") || combined.contains("广播剧") {
            channels[.audio] = max(channels[.audio] ?? 0, typeText == "audio" ? 1.0 : 0.7)
        }
        if categoryText.contains("男频") || categoryText.contains("男生") {
            channels[.male] = max(channels[.male] ?? 0, 1.0)
        }
        if categoryText.contains("女频") || categoryText.contains("女生") {
            channels[.female] = max(channels[.female] ?? 0, 1.0)
        }

        var subtags: [String] = []
        subtags.reserveCapacity(6)
        for entry in subtagCatalog where entry.keywords.contains(where: { combined.contains($0) }) {
            subtags.append(entry.name)
            if subtags.count >= 8 { break }
        }

        let result = ContentTaxonomyResult(channels: channels, genres: matches, subtags: subtags)
        cacheLock.lock()
        if cache.count >= maxCacheEntries {
            cache.removeAll(keepingCapacity: true)
        }
        cache[cacheKey] = result
        cacheLock.unlock()
        return result
    }

    /// 从已有分类结果映射至旧 11 桶（避免同一候选重复调用 `classify`），同置信度按旧 11 桶声明序决胜。
    static func legacyGenres(from classified: ContentTaxonomyResult) -> [(name: String, confidence: Double)] {
        var bucketScores: [String: Double] = [:]
        for match in classified.genres {
            let bucket = match.genre.legacyBucket
            bucketScores[bucket] = max(bucketScores[bucket] ?? 0, match.confidence)
        }
        return bucketScores
            .map { (name: $0.key, confidence: $0.value) }
            .sorted {
                if $0.confidence != $1.confidence { return $0.confidence > $1.confidence }
                return (legacyBucketRank[$0.name] ?? .max) < (legacyBucketRank[$1.name] ?? .max)
            }
    }

    /// 桥接至旧 11 桶（`BookRecommendationGenre.match`），同桶取最大置信度。
    static func matchLegacyGenres(category: String?, description: String? = nil) -> [(name: String, confidence: Double)] {
        legacyGenres(from: classify(category: category, description: description))
    }
}

/// 书源三维自动分类画像（静态 explore 入口标签 + 运行期产出直方图 + 源指纹）。
struct SourceTaxonomyProfile: Codable, Equatable, Sendable {
    var fingerprint: String = ""
    var staticChannels: [String: Int] = [:]
    var staticGenres: [String: Int] = [:]
    var runtimeChannels: [String: Int] = [:]
    var runtimeGenres: [String: Int] = [:]
    var runtimeMediaTypes: [String: Int] = [:]
    var runtimeSamples: Int = 0

    var dominantChannel: ContentChannel? {
        mergedChannels().max(by: { $0.value < $1.value })?.key
    }

    var dominantGenre: StandardGenre? {
        mergedGenres().max(by: { $0.value < $1.value })?.key
    }

    /// 是否名义为 text 却稳定产出漫画/听书，或跨多媒介产出的「多栖源」。
    var isMultiMedia: Bool {
        let activeMedia = runtimeMediaTypes.filter { $0.value >= 2 }
        return activeMedia.count >= 2
    }

    func matches(channel: ContentChannel) -> Bool {
        if let count = mergedChannels()[channel], count > 0 { return true }
        return false
    }

    func mergedChannels() -> [ContentChannel: Int] {
        var result: [ContentChannel: Int] = [:]
        for (raw, count) in staticChannels {
            if let ch = ContentChannel(rawValue: raw) { result[ch, default: 0] += count }
        }
        for (raw, count) in runtimeChannels {
            if let ch = ContentChannel(rawValue: raw) { result[ch, default: 0] += count }
        }
        return result
    }

    func mergedGenres() -> [StandardGenre: Int] {
        var result: [StandardGenre: Int] = [:]
        for (raw, count) in staticGenres {
            if let genre = StandardGenre(rawValue: raw) { result[genre, default: 0] += count }
        }
        for (raw, count) in runtimeGenres {
            if let genre = StandardGenre(rawValue: raw) { result[genre, default: 0] += count }
        }
        return result
    }

    var compactLabel: String? {
        let ch = dominantChannel?.shortLabel
        let genre = dominantGenre?.rawValue
        if let ch, let genre, ch != genre {
            return "\(ch)/\(genre)"
        }
        return genre ?? ch
    }
}

/// 本机派生书源分类画像存储（`sourceIntelligence.taxonomy.v1`，不入备份与配置转移）。
final class SourceTaxonomyStore: @unchecked Sendable {
    static let shared = SourceTaxonomyStore()
    static let storageKey = "sourceIntelligence.taxonomy.v1"

    struct StaticTitleBatchEntry: Sendable {
        let alias: String
        let fingerprint: String
        let titles: [String]
        let sourceType: String?
    }

    private let box: UserDefaultsCodableBox<[String: SourceTaxonomyProfile]>

    init(defaults: UserDefaults = .standard) {
        self.box = UserDefaultsCodableBox(
            defaults: defaults,
            storageKey: Self.storageKey,
            emptyValue: { [:] },
            isEmpty: { $0.isEmpty }
        )
    }

    func profile(for alias: String) -> SourceTaxonomyProfile? {
        box.read()[alias]
    }

    func allProfiles() -> [String: SourceTaxonomyProfile] {
        box.read()
    }

    /// 静态提取书源 `explore` / `bookWorld` 入口标题写入画像（指纹一致则跳过）。
    func recordStaticTitles(alias: String, fingerprint: String, titles: [String], sourceType: String? = nil) {
        recordStaticTitlesBatch([
            StaticTitleBatchEntry(alias: alias, fingerprint: fingerprint, titles: titles, sourceType: sourceType)
        ])
    }

    /// 批量静态分类写入：在锁外完成规则分类计算，锁内合并后单次落盘，避免逐源写盘引发高频通知。
    @discardableResult
    func recordStaticTitlesBatch(_ entries: [StaticTitleBatchEntry]) -> Bool {
        guard !entries.isEmpty else { return false }
        let existing = box.read()
        var computed: [(alias: String, fingerprint: String, channels: [String: Int], genres: [String: Int])] = []
        computed.reserveCapacity(entries.count)
        for entry in entries {
            let trimmed = entry.alias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !entry.titles.isEmpty else { continue }
            if let current = existing[trimmed],
               !entry.fingerprint.isEmpty,
               current.fingerprint == entry.fingerprint,
               !current.staticChannels.isEmpty {
                continue
            }
            var staticChannels: [String: Int] = [:]
            var staticGenres: [String: Int] = [:]
            for title in entry.titles.prefix(64) {
                let result = ContentTaxonomy.classify(category: title, sourceType: entry.sourceType)
                for channel in result.channels.keys {
                    staticChannels[channel.rawValue, default: 0] += 1
                }
                for match in result.genres.prefix(2) {
                    staticGenres[match.genre.rawValue, default: 0] += 1
                }
            }
            computed.append((trimmed, entry.fingerprint, staticChannels, staticGenres))
        }
        guard !computed.isEmpty else { return false }

        return box.mutate { map in
            var mutated = false
            for item in computed {
                var profile = map[item.alias] ?? SourceTaxonomyProfile()
                if !item.fingerprint.isEmpty,
                   profile.fingerprint == item.fingerprint,
                   !profile.staticChannels.isEmpty {
                    continue
                }
                profile.fingerprint = item.fingerprint
                profile.staticChannels = item.channels
                profile.staticGenres = item.genres
                map[item.alias] = profile
                mutated = true
            }
            return mutated
        }
    }

    /// 运行期搜索/发现产出直方图增量累加（零额外网络请求）。
    func recordRuntimeOutputs(alias: String, entries: [(category: String?, desc: String?, sourceType: String?)]) {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !entries.isEmpty else { return }
        recordRuntimeOutputsBatch([trimmed: entries])
    }

    /// 整轮搜索收尾单次批量落盘：锁外分类聚合，锁内合并单次写入 `UserDefaults`。
    func recordRuntimeOutputsBatch(
        _ batch: [String: [(category: String?, desc: String?, sourceType: String?)]]
    ) {
        guard !batch.isEmpty else { return }
        var deltas: [(alias: String, channels: [String: Int], genres: [String: Int], media: [String: Int], samples: Int)] = []
        deltas.reserveCapacity(batch.count)
        for (rawAlias, entries) in batch {
            let trimmed = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !entries.isEmpty else { continue }
            var channels: [String: Int] = [:]
            var genres: [String: Int] = [:]
            var media: [String: Int] = [:]
            var samples = 0
            for item in entries.prefix(20) {
                let result = ContentTaxonomy.classify(category: item.category, description: item.desc, sourceType: item.sourceType)
                for channel in result.channels.keys {
                    channels[channel.rawValue, default: 0] += 1
                }
                if let topGenre = result.genres.first?.genre {
                    genres[topGenre.rawValue, default: 0] += 1
                }
                let normalizedMedia = (item.sourceType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !normalizedMedia.isEmpty {
                    media[normalizedMedia, default: 0] += 1
                }
                samples += 1
            }
            if samples > 0 {
                deltas.append((trimmed, channels, genres, media, samples))
            }
        }
        guard !deltas.isEmpty else { return }

        box.mutate { map in
            for delta in deltas {
                var profile = map[delta.alias] ?? SourceTaxonomyProfile()
                for (k, v) in delta.channels { profile.runtimeChannels[k, default: 0] += v }
                for (k, v) in delta.genres { profile.runtimeGenres[k, default: 0] += v }
                for (k, v) in delta.media { profile.runtimeMediaTypes[k, default: 0] += v }
                profile.runtimeSamples += delta.samples
                map[delta.alias] = profile
            }
            return true
        }
    }

    func invalidateIfFingerprintChanged(alias: String, fingerprint: String) {
        box.mutate { map in
            guard var profile = map[alias], !profile.fingerprint.isEmpty, profile.fingerprint != fingerprint else {
                return false
            }
            profile.fingerprint = fingerprint
            profile.staticChannels.removeAll()
            profile.staticGenres.removeAll()
            map[alias] = profile
            return true
        }
    }

    func reset(aliases: some Sequence<String>) {
        let targets = Array(aliases)
        guard !targets.isEmpty else { return }
        box.mutate { map in
            let before = map.count
            for alias in targets { map[alias] = nil }
            return map.count != before
        }
    }

    func clearAll() {
        box.clear()
    }
}
