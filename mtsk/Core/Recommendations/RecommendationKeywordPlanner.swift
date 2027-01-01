import Foundation

/// 召回通道：个性化（同题材 / 同作者）/ 热门探索 / 换口味探索。
/// 对应 in-network 与 out-of-network 的分工：召回求不漏，排序与配额混排求排对。
enum RecommendationLane: String, Equatable, Sendable {
    case personalized
    case popular
    case explore
}

/// 一条召回路线：用哪个关键词、归入哪条通道（决定配额与理由标注）。
struct RecommendationRecallRoute: Equatable, Sendable {
    let lane: RecommendationLane
    let keyword: String
}

/// 配额混排比例（个性化 / 热门 / 探索），可调常量；某通道候选不足时由其余通道补位。
struct RecommendationMixQuota: Equatable, Sendable {
    var personalized: Double = 0.5
    var popular: Double = 0.3
    var explore: Double = 0.2

    static let `default` = RecommendationMixQuota()

    func share(for lane: RecommendationLane) -> Double {
        switch lane {
        case .personalized: return personalized
        case .popular: return popular
        case .explore: return explore
        }
    }
}

/// 冷启动分层：无历史不假装个性化，少量历史以种子书同类扩展，丰富历史全量亲和。
enum RecommendationColdStartTier: Equatable {
    case none
    case seed
    case full

    static func tier(profile: UserTasteProfile?, historyCount: Int) -> RecommendationColdStartTier {
        guard let profile, !profile.isEmpty, historyCount > 0 else { return .none }
        return historyCount <= 3 ? .seed : .full
    }
}

/// 全源搜索推荐的关键词规划：多路召回（个性化 / 热门 / 换口味），「换一批」通过 rotation 轮换。
/// 书源 explore 榜单是另一路召回（计入热门通道配额，见 RecommendationRankingRecall
/// 与 ViewModel 的榜单召回），不经关键词规划；热门关键词路仍以多题材词轮换覆盖无榜单源。
enum RecommendationKeywordPlanner {
    /// 热门兜底词池：覆盖主要题材桶，rotation 轮换避免每次同一批。
    static let fallbackKeywords = ["玄幻", "都市", "悬疑", "仙侠", "科幻", "历史", "言情", "军事"]
    static let maxKeywords = 4

    static func planRoutes(
        profile: UserTasteProfile?,
        historyKeywords: [String],
        historyCount: Int,
        rotation: Int
    ) -> [RecommendationRecallRoute] {
        let tier = RecommendationColdStartTier.tier(profile: profile, historyCount: historyCount)
        var routes: [RecommendationRecallRoute] = []

        switch tier {
        case .none:
            // 冷启动：热门多题材轮换 + 搜索历史（若有）+ 一条探索位。
            routes.append(contentsOf: rotatedFallback(rotation: rotation, count: 2)
                .map { RecommendationRecallRoute(lane: .popular, keyword: $0) })
            if let history = historyKeywords.first {
                routes.append(RecommendationRecallRoute(lane: .popular, keyword: history))
            }
            if let explore = exploreGenre(profile: profile, rotation: rotation, excluding: routes) {
                routes.append(RecommendationRecallRoute(lane: .explore, keyword: explore))
            }
        case .seed:
            // 种子扩展：代表书名 + Top 题材作个性化路，热门与探索各一。
            if let profile {
                if let title = profile.representativeTitles.first, !title.isEmpty {
                    routes.append(RecommendationRecallRoute(lane: .personalized, keyword: title))
                }
                if let genre = profile.topGenres.first {
                    routes.append(RecommendationRecallRoute(lane: .personalized, keyword: genre))
                }
            }
            if let popular = rotatedFallback(rotation: rotation, count: 1).first {
                routes.append(RecommendationRecallRoute(lane: .popular, keyword: popular))
            }
            if let explore = exploreGenre(profile: profile, rotation: rotation, excluding: routes) {
                routes.append(RecommendationRecallRoute(lane: .explore, keyword: explore))
            }
        case .full:
            // 全量亲和：Top 题材 + Top-K（K≤5）常读作者/高权重三级细分流派轮换，热门与探索各一。
            if let profile {
                let genres = profile.topGenres
                if !genres.isEmpty {
                    let genre = genres[((rotation % genres.count) + genres.count) % genres.count]
                    routes.append(RecommendationRecallRoute(lane: .personalized, keyword: genre))
                }
                let topAuthors = profile.authorWeights
                    .sorted { $0.value > $1.value }
                    .map(\.key)
                    .filter(isSearchableAuthorKeyword)
                    .prefix(5)
                let topSubtags = (profile.subtagWeights ?? [:])
                    .sorted { $0.value > $1.value }
                    .prefix(3)
                    .map(\.key)
                    .filter { !$0.isEmpty }
                let rotatingPool = Array(topAuthors) + topSubtags
                if !rotatingPool.isEmpty {
                    let keyword = rotatingPool[((rotation % rotatingPool.count) + rotatingPool.count) % rotatingPool.count]
                    routes.append(RecommendationRecallRoute(lane: .personalized, keyword: keyword))
                }
            }
            if let popular = rotatedFallback(rotation: rotation, count: 1).first {
                routes.append(RecommendationRecallRoute(lane: .popular, keyword: popular))
            }
            if let explore = exploreGenre(profile: profile, rotation: rotation, excluding: routes) {
                routes.append(RecommendationRecallRoute(lane: .explore, keyword: explore))
            }
        }

        // 去重（同词只搜一次，保留先出现的通道）并截断到上限。
        var seen = Set<String>()
        var unique: [RecommendationRecallRoute] = []
        for route in routes {
            let keyword = route.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !keyword.isEmpty, seen.insert(keyword.lowercased()).inserted else { continue }
            unique.append(RecommendationRecallRoute(lane: route.lane, keyword: keyword))
        }
        if unique.isEmpty {
            return fallbackKeywords.prefix(2).map { RecommendationRecallRoute(lane: .popular, keyword: $0) }
        }
        return Array(unique.prefix(maxKeywords))
    }

    /// 历史记录或导入流程产生的占位作者名（如无作者本地书的「本地导入」），不得进入口味画像或全源搜索。
    private static let placeholderAuthors: Set<String> = [
        "本地导入", "本地书籍", "未知", "未知作者", "佚名", "无", "暂无", "网络", "整理", "unknown", "anonymous"
    ]

    /// 判断是否为有效作者名（排除空白与「本地导入」「未知」「佚名」等占位词）。
    static func isMeaningfulAuthor(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !placeholderAuthors.contains(trimmed.lowercased())
    }

    /// 过滤占位作者、多主播拼接串与超长噪声作者名（如「本地导入」「主播A,主播B,...」），避免白白占用全源搜索召回配额。
    static func isSearchableAuthorKeyword(_ raw: String) -> Bool {
        guard isMeaningfulAuthor(raw) else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 14 else { return false }
        let separators = CharacterSet(charactersIn: ",，、/;；|")
        return trimmed.rangeOfCharacter(from: separators) == nil
    }

    /// 换口味探索题材：画像未覆盖的题材桶，按 rotation 轮换。
    private static func exploreGenre(profile: UserTasteProfile?, rotation: Int, excluding routes: [RecommendationRecallRoute]) -> String? {
        let known = Set(profile?.genreWeights.keys ?? [:].keys).union(routes.map { $0.keyword.trimmingCharacters(in: .whitespacesAndNewlines) })
        let pool = BookRecommendationGenre.names.filter { !known.contains($0) }
        guard !pool.isEmpty else { return nil }
        return pool[((rotation % pool.count) + pool.count) % pool.count]
    }

    private static func rotatedFallback(rotation: Int, count: Int) -> [String] {
        let pool = fallbackKeywords
        let shift = ((rotation % pool.count) + pool.count) % pool.count
        let rotated = Array(pool[shift...] + pool[..<shift])
        return Array(rotated.prefix(count))
    }
}
