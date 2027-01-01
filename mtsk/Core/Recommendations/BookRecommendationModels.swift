import Foundation

// MARK: - 隐私与偏好（全部端侧存储，不上传）

/// 「推荐书籍」的授权与反馈状态。
/// 首次进入推荐页时明示告知「仅在本机计算、不上传阅读记录」，用户主动开启后才启用个性化画像；
/// 关闭或清除画像后自动回退到静态榜单，不残留任何个人偏好。
enum BookRecommendationPreference {
    static let enabledKey = "bs_recommendationEnabled"
    static let consentSeenKey = "bs_recommendationConsentSeen"
    static let dismissedKey = "bs_recommendationDismissedBookIDs"
    static let clearedAtKey = "bs_recommendationProfileClearedAt"
    /// 清除画像时一并让画像缓存失效的时间戳。
    static let profileVersionKey = "bs_recommendationProfileVersion"
    /// 探索比例档位（贴合口味 / 均衡推荐 / 多换口味），缺键默认 `.balanced`。
    static let explorationPresetKey = "bs_recommendationExplorationPreset.v1"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var explorationPreset: RecommendationExplorationPreset {
        get {
            guard let raw = UserDefaults.standard.string(forKey: explorationPresetKey),
                  let preset = RecommendationExplorationPreset(rawValue: raw) else {
                return .balanced
            }
            return preset
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: explorationPresetKey)
        }
    }

    static var hasSeenConsent: Bool {
        get { UserDefaults.standard.bool(forKey: consentSeenKey) }
        set { UserDefaults.standard.set(newValue, forKey: consentSeenKey) }
    }

    static var dismissedBookIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: dismissedKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: dismissedKey) }
    }

    static var profileVersion: Int {
        get { UserDefaults.standard.integer(forKey: profileVersionKey) }
        set { UserDefaults.standard.set(newValue, forKey: profileVersionKey) }
    }

    static func dismiss(_ bookID: String) {
        var ids = dismissedBookIDs
        ids.insert(bookID)
        dismissedBookIDs = ids
    }

    /// 一键清除画像：关闭个性化、清掉负反馈与全部本地画像缓存，回退静态榜单。
    static func clearProfile() {
        isEnabled = false
        dismissedBookIDs = []
        UserDefaults.standard.removeObject(forKey: clearedAtKey)
        UserDefaults.standard.removeObject(forKey: explorationPresetKey)
        profileVersion += 1
        BookTasteProfileStore.clear()
        RecommendationFeedbackStore.clear()
        // feed 快照含个性化理由，一键清除时同步删除，不让旧 feed 复活。
        RecommendationFeedSnapshotStore.clear()
    }
}

// MARK: - 推荐反馈（曝光 / 点击 / 负反馈，全部端侧）

/// 单本书的曝光记录：键为归一化书名 + 作者，跨书源同一本书共享一条。
struct RecommendationExposure: Codable, Equatable, Sendable {
    var count: Int = 0
    var lastExposedAt: Date = Date()
    var clicked: Bool = false
}

/// 排序引擎消费的反馈快照：曝光衰减、作者 / 题材 / 细分类负权重（反馈疲劳）、秒退冷却、书源评分。
struct RecommendationFeedback: Equatable, Sendable {
    var exposures: [String: RecommendationExposure] = [:]
    /// 作者 → 最近一次「不感兴趣」时间，30 天内降权并随时间衰减。
    var negativeAuthors: [String: Date] = [:]
    /// 题材 → 最近一次「不感兴趣」时间，同上。
    var negativeGenres: [String: Date] = [:]
    /// 三级细分流派 → 最近一次「不感兴趣」时间，同上（旧 JSON 缺键默认空）。
    var negativeSubtags: [String: Date] = [:]
    /// 书键 → 详情秒退（<5s 且无正向交互）时间，14 天轻度冷却（旧 JSON 缺键默认空）。
    var quickBounces: [String: Date] = [:]
    /// 书源 ID → 换源评分累积（SourceScoreStore），正负均可。
    var sourceScores: [String: Int] = [:]

    static let empty = RecommendationFeedback()
}

/// 反馈仅在用户开启个性化后记录（与画像同一授权），一键清除画像时同步清空。
enum RecommendationFeedbackStore {
    private static let key = "bs_recommendationFeedback.v1"
    /// 曝光日志上限，超出按最近曝光时间淘汰，避免无界增长。
    private static let exposureLimit = 400
    private static let bounceLimit = 200

    static func load() -> RecommendationFeedback {
        guard let data = UserDefaults.standard.data(forKey: key),
              let feedback = try? JSONDecoder().decode(StoredFeedback.self, from: data) else {
            return .empty
        }
        return RecommendationFeedback(
            exposures: feedback.exposures,
            negativeAuthors: feedback.negativeAuthors,
            negativeGenres: feedback.negativeGenres,
            negativeSubtags: feedback.negativeSubtags ?? [:],
            quickBounces: feedback.quickBounces ?? [:]
        )
    }

    static func recordExposures(keys: [String], now: Date = Date()) {
        guard !keys.isEmpty else { return }
        var feedback = load()
        for key in keys {
            var record = feedback.exposures[key] ?? RecommendationExposure()
            record.count += 1
            record.lastExposedAt = now
            feedback.exposures[key] = record
        }
        if feedback.exposures.count > exposureLimit {
            let keep = feedback.exposures
                .sorted { $0.value.lastExposedAt > $1.value.lastExposedAt }
                .prefix(exposureLimit)
            feedback.exposures = Dictionary(uniqueKeysWithValues: Array(keep))
        }
        save(feedback)
    }

    static func recordClick(key: String, now: Date = Date()) {
        var feedback = load()
        var record = feedback.exposures[key] ?? RecommendationExposure()
        record.clicked = true
        record.lastExposedAt = now
        feedback.exposures[key] = record
        save(feedback)
    }

    static func recordNegative(author: String?, genre: String?, subtags: [String] = [], now: Date = Date()) {
        var feedback = load()
        if let author, !author.isEmpty { feedback.negativeAuthors[author] = now }
        if let genre, !genre.isEmpty { feedback.negativeGenres[genre] = now }
        for tag in subtags where !tag.isEmpty { feedback.negativeSubtags[tag] = now }
        save(feedback)
    }

    static func removeNegative(author: String? = nil, genre: String? = nil, subtag: String? = nil) {
        var feedback = load()
        if let author { feedback.negativeAuthors[author] = nil }
        if let genre { feedback.negativeGenres[genre] = nil }
        if let subtag { feedback.negativeSubtags[subtag] = nil }
        save(feedback)
    }

    static func recordQuickBounce(key: String, subtags: [String] = [], now: Date = Date()) {
        guard !key.isEmpty else { return }
        var feedback = load()
        feedback.quickBounces[key] = now
        if feedback.quickBounces.count > bounceLimit {
            let keep = feedback.quickBounces
                .sorted { $0.value > $1.value }
                .prefix(bounceLimit)
            feedback.quickBounces = Dictionary(uniqueKeysWithValues: Array(keep))
        }
        for tag in subtags.prefix(3) where !tag.isEmpty {
            feedback.negativeSubtags[tag] = now
        }
        save(feedback)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    private struct StoredFeedback: Codable {
        var exposures: [String: RecommendationExposure] = [:]
        var negativeAuthors: [String: Date] = [:]
        var negativeGenres: [String: Date] = [:]
        var negativeSubtags: [String: Date]?
        var quickBounces: [String: Date]?
    }

    private static func save(_ feedback: RecommendationFeedback) {
        let stored = StoredFeedback(
            exposures: feedback.exposures,
            negativeAuthors: feedback.negativeAuthors,
            negativeGenres: feedback.negativeGenres,
            negativeSubtags: feedback.negativeSubtags.isEmpty ? nil : feedback.negativeSubtags,
            quickBounces: feedback.quickBounces.isEmpty ? nil : feedback.quickBounces
        )
        guard let data = try? JSONEncoder().encode(stored) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

// MARK: - 端侧用户画像

/// 用户口味画像：只保存聚合后的题材 / 频道 / 细分流派 / 作者 / 媒介权重与代表性书名，不保存阅读正文或逐条轨迹。
struct UserTasteProfile: Codable, Equatable, Sendable {
    var genreWeights: [String: Double] = [:]
    /// 一级频道权重（可选字段兼容旧 JSON）。
    var channelWeights: [String: Double]? = nil
    /// 三级细分流派权重（可选字段兼容旧 JSON）。
    var subtagWeights: [String: Double]? = nil
    /// 独立性向 / CP 取向权重（可选字段兼容旧 JSON，防纯爱/百合/女尊与普通言情串推）。
    var orientationWeights: [String: Double]? = nil
    var authorWeights: [String: Double] = [:]
    var mediaWeights: [String: Double] = [:]
    /// 用于生成「因为你常读《X》」这类可解释理由，最多 6 本。
    var representativeTitles: [String] = []
    /// 最近消费过的书名（最多 40 本），用于候选池反查题材与去重，不保存正文或逐条轨迹。
    var recentBookTitles: [String] = []
    var updatedAt: Date = Date()
    var version: Int = 0
    /// 构建输入指纹（RecommendationProfileFingerprint）：未变时复用已存画像不重算。
    /// 可选字段兼容旧版本已存 JSON（缺键解码为 nil，触发一次重算后补齐）。
    var fingerprint: String? = nil

    var isEmpty: Bool {
        genreWeights.isEmpty && authorWeights.isEmpty && mediaWeights.isEmpty && recentBookTitles.isEmpty
    }

    var topGenres: [String] {
        genreWeights.sorted { $0.value > $1.value }.map(\.key)
    }
}

/// 画像仅落在本机 UserDefaults，便于清除与备份隔离；容量固定很小（几 KB）。
enum BookTasteProfileStore {
    private static let key = "bs_recommendationTasteProfile.v1"

    static func load() -> UserTasteProfile? {
        guard let data = UserDefaults.standard.data(forKey: key),
              let profile = try? JSONDecoder().decode(UserTasteProfile.self, from: data),
              profile.version == BookRecommendationPreference.profileVersion else { return nil }
        return profile
    }

    static func save(_ profile: UserTasteProfile) {
        var copy = profile
        copy.version = BookRecommendationPreference.profileVersion
        guard let data = try? JSONEncoder().encode(copy) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

// MARK: - 题材归一化

/// 书源分类字段高度不统一，这里收敛到一组稳定的中文题材桶；
/// 无法识别时返回 nil，排序时退化为作者 / 简介关键词 / 热度信号，不硬塞错标签。
enum BookRecommendationGenre {
    /// 旧 11 题材桶名称序（词表与匹配逻辑已统一收敛至 `ContentTaxonomy`，消除重复词表）。
    static let names: [String] = ContentTaxonomy.legacyBucketOrder

    /// 多标签匹配（已桥接至统一分类树 `ContentTaxonomy`，含「穿越/重生」上下文消歧与 4,096 缓存）。
    /// 保持旧 11 桶 API 与返回值 100% 兼容。
    static func match(category: String?, description: String? = nil) -> [(name: String, confidence: Double)] {
        ContentTaxonomy.matchLegacyGenres(category: category, description: description)
    }
}

// MARK: - 推荐结果

/// 推荐打分拆解（诊断与可解释理由生成，不参与 `isDisplayEqual`）。
struct BookScoreBreakdown: Equatable, Sendable {
    let taste: Double
    let trueHeat: Double
    let sourceExperience: Double
    let metadataFreshness: Double
    let negativePenalty: Double
    let matchedSubtag: String?
    let listRank: Int?
    let uniqueOriginCount: Int
    let subtags: [String]
}

struct RecommendedBook: Identifiable, Equatable, Sendable {
    let item: SearchBookItem
    let score: Double
    /// 可解释理由，直接展示在书籍卡片下方。
    let reason: String
    let genre: String?
    /// 统一后的媒介类型（文字 / 漫画 / 听书），用于角标与筛选。
    let mediaKind: RecommendationMediaKind
    /// 可选打分拆解（不参与 `isDisplayEqual`，避免仅诊断字段变化触发重绘）。
    let scoreBreakdown: BookScoreBreakdown?

    var id: String { item.id }

    init(
        item: SearchBookItem,
        score: Double,
        reason: String,
        genre: String?,
        mediaKind: RecommendationMediaKind,
        scoreBreakdown: BookScoreBreakdown? = nil
    ) {
        self.item = item
        self.score = score
        self.reason = reason
        self.genre = genre
        self.mediaKind = mediaKind
        self.scoreBreakdown = scoreBreakdown
    }

    /// 展示相等：除分数外，行/hero 展示与点击/不感兴趣动作依赖的字段全等。
    /// 分数不展示，流式重排只改分数时行视图与整表发布都可跳过，避免整表抖动；
    /// `detailRequestUrl` / `infoHtml` 不在 `SearchBookItem.==` 内，但详情打开依赖，须单独比。
    func isDisplayEqual(to other: RecommendedBook) -> Bool {
        item == other.item
            && item.detailRequestUrl == other.item.detailRequestUrl
            && item.infoHtml == other.item.infoHtml
            && reason == other.reason
            && genre == other.genre
            && mediaKind == other.mediaKind
    }
}

/// 排序时的媒介筛选维度：全部 / 按媒介（文字 / 漫画 / 听书）。
enum RecommendationMediaFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case text = "文字"
    case comic = "漫画"
    case audio = "听书"

    var id: String { rawValue }

    func matches(_ kind: RecommendationMediaKind) -> Bool {
        switch self {
        case .all: return kind != .video
        case .text: return kind == .text
        case .comic: return kind == .comic
        case .audio: return kind == .audio
        }
    }
}

/// 推荐页频道 / 榜单轻量筛选（纯本地候选池过滤，零额外网络请求）。
enum RecommendationChannelFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部频道"
    case male = "男频"
    case female = "女频"
    case acg = "二次元"
    case publishing = "出版"
    case ranking = "书源热榜"

    var id: String { rawValue }

    func matches(channels: Set<ContentChannel>, isRankingHit: Bool) -> Bool {
        switch self {
        case .all: return true
        case .male: return channels.contains(.male)
        case .female: return channels.contains(.female)
        case .acg: return channels.contains(.acg)
        case .publishing: return channels.contains(.publishing)
        case .ranking: return isRankingHit
        }
    }
}

/// 推荐探索力度档位（直接映射 `RecommendationMixQuota` 通道配额）。
enum RecommendationExplorationPreset: String, CaseIterable, Identifiable, Sendable {
    case focused = "贴合口味"
    case balanced = "均衡推荐"
    case adventurous = "多换口味"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .focused: return String(localized: "70% 贴合常读 · 20% 热门 · 10% 探索")
        case .balanced: return String(localized: "50% 贴合常读 · 30% 热门 · 20% 探索")
        case .adventurous: return String(localized: "20% 贴合常读 · 30% 热门 · 50% 探索")
        }
    }

    var quota: RecommendationMixQuota {
        switch self {
        case .focused: return RecommendationMixQuota(personalized: 0.7, popular: 0.2, explore: 0.1)
        case .balanced: return .default
        case .adventurous: return RecommendationMixQuota(personalized: 0.2, popular: 0.3, explore: 0.5)
        }
    }
}

/// 推荐负反馈原因分级：避免「读过这本书」误伤喜欢的作者与题材。
enum RecommendationDismissReason: Equatable, Sendable {
    case alreadyRead
    case notThisBook
    case lessLikeGenre
    case lessLikeAuthor
}
