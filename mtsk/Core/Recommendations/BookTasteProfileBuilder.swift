import Foundation

/// 端侧口味画像构建：只读取本机阅读统计与阅读历史，并在端侧聚合成题材 / 作者 / 媒介权重。
/// 不上传任何书目、时长或浏览轨迹；候选池仅用于给「已读书」补齐题材标签。
enum BookTasteProfileBuilder {
    private static let windowDays = 90
    private static let maxBooks = 60
    private static let halfLifeDays = 30.0

    /// 全部计算在本地完成，时间衰减 + 时长对数压缩 + 媒介系数，避免单本长时阅读霸榜。
    @MainActor
    static func build(
        stats: any ReadingStatsRepositoryProtocol,
        history: ReadingHistoryViewModel,
        candidates: [SearchBookItem],
        engagement: [String: Double] = [:],
        localCategories: [String: String] = [:],
        fingerprint: String? = nil,
        now: Date = Date()
    ) async -> UserTasteProfile {
        let calendar = Calendar.current
        let dayKeys = (0..<windowDays).compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: now)
        }.map { ReadingSessionTiming.dayKey(for: $0, calendar: calendar) }

        let totals = (try? await stats.fetchBookTotals(dayKeys: dayKeys, limit: maxBooks)) ?? []
        if history.items.isEmpty {
            await history.load(limit: 200)
        }

        // 书名归一化：去掉书名号与空白，用于把统计记录与阅读历史对齐。
        func normalizeTitle(_ raw: String) -> String {
            raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "《", with: "")
                .replacingOccurrences(of: "》", with: "")
                .lowercased()
        }

        struct Accumulated {
            var title: String
            var author: String = ""
            var mediaTypes: Set<ReadingMediaType> = []
            var seconds: Int = 0
            var weight: Double = 0
            var lastReadAt: Date = .distantPast
        }

        var books: [String: Accumulated] = [:]
        for total in totals {
            let key = normalizeTitle(total.bookTitle)
            guard !key.isEmpty else { continue }
            var entry = books[key] ?? Accumulated(title: total.bookTitle)
            entry.seconds += total.seconds
            entry.mediaTypes.formUnion(total.mediaTypes)
            books[key] = entry
        }

        // 历史记录提供作者与最近阅读时间；时间衰减按距今天数计算。
        for item in history.items {
            let key = normalizeTitle(item.title)
            guard !key.isEmpty else { continue }
            var entry = books[key] ?? Accumulated(title: item.title)
            if entry.author.isEmpty, !item.author.isEmpty { entry.author = item.author }
            entry.lastReadAt = max(entry.lastReadAt, item.lastReadAt)
            let daysAgo = max(0, now.timeIntervalSince(item.lastReadAt) / 86_400)
            let decay = exp(-daysAgo / halfLifeDays)
            let durationScore = min(6.0, log1p(Double(entry.seconds) / 60.0))
            // 强正信号按成本分级叠加（笔记 > 书签 > 阅读进度，由调用方聚合为 engagement，
            // 键为归一化书名）；与时长同乘时间衰减，避免旧笔记永久霸榜。
            entry.weight = durationScore * decay + (item.isInBookshelf ? 0.35 * decay : 0)
                + (engagement[key] ?? 0) * decay
            books[key] = entry
        }

        // 统计记录里没有历史条目的书，也按保守衰减计入时长权重。
        for (key, entry) in books where entry.lastReadAt == .distantPast {
            var updated = entry
            let durationScore = min(6.0, log1p(Double(updated.seconds) / 60.0))
            updated.weight = durationScore * 0.6
            books[key] = updated
        }

        // 用当前候选池给已读书反查题材（只在端侧内存里做，不新增网络请求）。
        var candidateByTitle: [String: SearchBookItem] = [:]
        var candidateByAuthor: [String: SearchBookItem] = [:]
        for item in candidates {
            candidateByTitle[normalizeTitle(item.bookName)] = item
            if let author = item.author, RecommendationKeywordPlanner.isMeaningfulAuthor(author) {
                candidateByAuthor[author.lowercased()] = item
            }
        }

        var profile = UserTasteProfile()
        profile.version = BookRecommendationPreference.profileVersion
        profile.updatedAt = now

        var channelWeights: [String: Double] = [:]
        var subtagWeights: [String: Double] = [:]
        var orientationWeights: [String: Double] = [:]
        let ranked = books.values.sorted { $0.weight > $1.weight }
        for entry in ranked {
            guard entry.weight > 0.01 else { continue }
            // 本地分类优先（book_category 表回填，键为归一化书名+作者）；
            // 无本地分类的老数据回退候选池反查，不丢已有画像信号。
            let localKey = normalizeTitle(entry.title) + "\u{1F}" + normalizeTitle(entry.author)
            let taxonomy: ContentTaxonomyResult
            let matches: [(name: String, confidence: Double)]
            if let localCategory = localCategories[localKey] {
                taxonomy = ContentTaxonomy.classify(category: localCategory)
            } else {
                var matched = candidateByTitle[normalizeTitle(entry.title)]
                if matched == nil, RecommendationKeywordPlanner.isMeaningfulAuthor(entry.author) {
                    matched = candidateByAuthor[entry.author.lowercased()]
                }
                taxonomy = ContentTaxonomy.classify(category: matched?.category, description: matched?.desc, sourceType: matched?.sourceType)
            }
            matches = ContentTaxonomy.legacyGenres(from: taxonomy)
            for match in matches {
                profile.genreWeights[match.name, default: 0] += entry.weight * match.confidence
            }
            for (channel, confidence) in taxonomy.channels {
                channelWeights[channel.rawValue, default: 0] += entry.weight * confidence
            }
            for tag in taxonomy.subtags {
                subtagWeights[tag, default: 0] += entry.weight * 0.7
            }
            for orientation in taxonomy.orientations {
                orientationWeights[orientation.rawValue, default: 0] += entry.weight
            }
            if RecommendationKeywordPlanner.isMeaningfulAuthor(entry.author) {
                profile.authorWeights[entry.author, default: 0] += entry.weight * 0.8
            }
            for media in entry.mediaTypes {
                let factor = Self.mediaFactor(media)
                profile.mediaWeights[media.rawValue, default: 0] += entry.weight * factor
            }
        }

        // 收敛到 Top N，避免画像无限膨胀。
        profile.genreWeights = Dictionary(uniqueKeysWithValues: profile.genreWeights.sorted { $0.value > $1.value }.prefix(8).map { ($0.key, $0.value) })
        if !channelWeights.isEmpty {
            profile.channelWeights = Dictionary(uniqueKeysWithValues: channelWeights.sorted { $0.value > $1.value }.prefix(6).map { ($0.key, $0.value) })
        }
        if !subtagWeights.isEmpty {
            profile.subtagWeights = Dictionary(uniqueKeysWithValues: subtagWeights.sorted { $0.value > $1.value }.prefix(16).map { ($0.key, $0.value) })
        }
        if !orientationWeights.isEmpty {
            profile.orientationWeights = Dictionary(uniqueKeysWithValues: orientationWeights.sorted { $0.value > $1.value }.prefix(4).map { ($0.key, $0.value) })
        }
        profile.authorWeights = Dictionary(uniqueKeysWithValues: profile.authorWeights.sorted { $0.value > $1.value }.prefix(12).map { ($0.key, $0.value) })
        profile.mediaWeights = Dictionary(uniqueKeysWithValues: profile.mediaWeights.sorted { $0.value > $1.value }.prefix(5).map { ($0.key, $0.value) })
        profile.representativeTitles = Array(ranked.prefix(6).map(\.title))
        profile.recentBookTitles = Array(ranked.prefix(40).map { normalizeTitle($0.title) })

        profile.fingerprint = fingerprint
        BookTasteProfileStore.save(profile)
        return profile
    }

    private static func mediaFactor(_ media: ReadingMediaType) -> Double {
        switch media {
        case .text: return 1.0
        case .local: return 0.95
        case .comic: return 0.90
        case .audiobook: return 0.90
        case .readAloud: return 0.75
        }
    }
}
