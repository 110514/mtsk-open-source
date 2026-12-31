import Foundation

// 推荐数据层：feed 快照、搜索结果短缓存、书源健康分、镜像去重、分组轮换、画像指纹。
// 持久化沿用既有模式（UserDefaults + 版本化 Codable，见 BookTasteProfileStore /
// RecommendationFeedbackStore）；健康与镜像的原始记录复用既有
// SourceSearchHealthStore / SourceLatencyStore / SourceMirrorStore，这里只做纯函数合成，
// 不再建第二套统计。纯函数部分可单测锁定。

// MARK: - feed 快照（先显后刷）

/// 上次推荐 feed 的持久化快照：只存展示与打开详情必需字段。
/// 不存 detailRequestUrl（可能带会话请求头，见 SourceCandidatesCache 的公开地址原则）
/// 与 infoHtml（体积大、展示用不到）；简介截断到题材匹配的头部长度。
struct RecommendationFeedSnapshot: Codable, Equatable {
    static let currentVersion = 1
    /// 超过该时长只作占位展示，后台刷新照常进行。
    static let staleAfter: TimeInterval = 6 * 60 * 60
    /// 新鲜期（与空闲预取间隔对齐）：期内进页只展示快照、不重跑管线；
    /// 手动刷新/换一批/授权变化仍立即重跑。真机日志显示快照刚恢复就
    /// 全量重跑、三路串行 30–40 秒，是进页卡顿与流量浪费的主因之一。
    static let freshInterval: TimeInterval = 30 * 60
    static let maxEntries = 60

    var version: Int = currentVersion
    var savedAt: Date
    /// 快照是否由个性化画像生成：关闭个性化后不展示带口味理由的旧快照。
    var personalized: Bool
    /// 保存时的媒体筛选：feed 是筛选后的子集，冷启动默认「全部」时
    /// 不能把子集当全部新鲜展示（见 isFresh）。旧快照无此字段为 nil，
    /// 只能作占位、必须重跑管线。Optional 保证旧 JSON 仍可解码。
    var mediaFilterRaw: String?
    /// 保存时启用书源集合指纹（见 RecommendationSourceSetFingerprint）：
    /// 新鲜期与源集绑定，停用/新增书源后旧快照不再算新鲜、触发补刷，
    /// 不让失效条目或空页在新鲜期内长期展示。旧快照无此字段为 nil，
    /// 只能作占位、必须补刷。Optional 保证旧 JSON 仍可解码。
    var sourceSetFingerprint: String?
    var entries: [Entry]

    struct Entry: Codable, Equatable {
        var sourceID: String
        var sourceName: String
        var sourceType: String?
        var weight: Int
        var bookName: String
        var author: String?
        var detailUrl: String
        var url: String?
        var cover: String?
        var desc: String?
        var category: String?
        var status: String?
        var lastChapterTitle: String?
        var wordCount: String?
        var origins: [String]
        var score: Double
        var reason: String
        var genre: String?
        var mediaKindRaw: String
        var laneRaw: String

        init(book: RecommendedBook, lane: RecommendationLane) {
            let item = book.item
            sourceID = item.sourceID
            sourceName = item.sourceName
            sourceType = item.sourceType
            weight = item.weight
            bookName = item.bookName
            author = item.author
            detailUrl = item.detailUrl
            url = item.url
            cover = item.cover
            desc = item.desc.map { String($0.prefix(240)) }
            category = item.category
            status = item.status
            lastChapterTitle = item.lastChapterTitle
            wordCount = item.wordCount
            origins = item.origins
            score = book.score
            reason = book.reason
            genre = book.genre
            mediaKindRaw = book.mediaKind.rawValue
            laneRaw = lane.rawValue
        }

        var item: SearchBookItem {
            SearchBookItem(
                sourceID: sourceID,
                sourceName: sourceName,
                sourceType: sourceType,
                weight: weight,
                bookName: bookName,
                author: author,
                detailUrl: detailUrl,
                url: url,
                cover: cover,
                desc: desc,
                category: category,
                status: status,
                lastChapterTitle: lastChapterTitle,
                wordCount: wordCount,
                origins: origins
            )
        }

        var recommendedBook: RecommendedBook {
            RecommendedBook(
                item: item,
                score: score,
                reason: reason,
                genre: genre,
                mediaKind: RecommendationMediaKind(rawValue: mediaKindRaw) ?? .text
            )
        }

        var lane: RecommendationLane {
            RecommendationLane(rawValue: laneRaw) ?? .popular
        }
    }

    init(
        feed: [RecommendedBook],
        lanes: [String: RecommendationLane],
        personalized: Bool,
        mediaFilter: RecommendationMediaFilter = .all,
        sourceSetFingerprint: String? = nil,
        savedAt: Date = Date()
    ) {
        self.savedAt = savedAt
        self.personalized = personalized
        self.mediaFilterRaw = mediaFilter.rawValue
        self.sourceSetFingerprint = sourceSetFingerprint
        self.entries = feed.prefix(Self.maxEntries).map {
            Entry(book: $0, lane: lanes[$0.item.id] ?? .popular)
        }
    }

    /// 保存时的媒体筛选；旧快照（无元数据）返回 nil，口径未知。
    var mediaFilter: RecommendationMediaFilter? {
        mediaFilterRaw.flatMap(RecommendationMediaFilter.init(rawValue:))
    }

    func isStale(now: Date = Date()) -> Bool {
        now.timeIntervalSince(savedAt) > Self.staleAfter
    }

    /// 快照是否仍新鲜：新鲜期内的快照进页直接展示，不触发管线。
    /// 两道钳制：savedAt 在未来超过时钟容差（回拨/数据损坏）不算新鲜，
    /// 否则新鲜期被无限延长、管线永远不重跑；保存时筛选与当前筛选
    /// 不一致（或旧快照无筛选元数据）不算新鲜，筛选子集只能占位展示，
    /// 管线照常重跑补齐当前筛选的完整 feed。
    func isFresh(now: Date = Date(), mediaFilter currentFilter: RecommendationMediaFilter) -> Bool {
        let age = now.timeIntervalSince(savedAt)
        guard age >= -Self.clockSkewTolerance, age < Self.freshInterval else { return false }
        return mediaFilter == currentFilter
    }

    /// savedAt 允许超前当前时间的容差（秒）：小幅时钟偏差不触发无谓重跑。
    static let clockSkewTolerance: TimeInterval = 60

    /// 展示前一致性过滤（纯函数）：书源已删/停用（validSourceIDs 为 nil 表示未知、不滤）、
    /// 已「不感兴趣」、已在书架/历史（excludedTitles 为归一化书名）一律剔除，
    /// 与排序引擎的排除口径一致，避免快照把用户刚否掉的书又显示回来。
    func filtered(
        validSourceIDs: Set<String>?,
        dismissedIDs: Set<String>,
        excludedTitles: Set<String>
    ) -> RecommendationFeedSnapshot {
        var copy = self
        copy.entries = entries.filter { entry in
            if let validSourceIDs, !validSourceIDs.contains(entry.sourceID) { return false }
            let item = entry.item
            if dismissedIDs.contains(item.id) || dismissedIDs.contains(item.searchResultID) { return false }
            let title = BookRankingEngine.normalized(entry.bookName)
            if dismissedIDs.contains(title) || excludedTitles.contains(title) { return false }
            return true
        }
        return copy
    }
}

/// 快照落 UserDefaults（与画像/反馈同一存储面，便于一键清除）；损坏或版本不符自愈丢弃。
enum RecommendationFeedSnapshotStore {
    private static let key = "bs_recommendationFeedSnapshot.v1"

    static func load(defaults: UserDefaults = .standard) -> RecommendationFeedSnapshot? {
        guard let data = defaults.data(forKey: key) else { return nil }
        guard let snapshot = try? JSONDecoder().decode(RecommendationFeedSnapshot.self, from: data),
              snapshot.version == RecommendationFeedSnapshot.currentVersion,
              !snapshot.entries.isEmpty else {
            // 损坏/旧版本：删掉自愈，不让坏快照每次进页都解一遍。
            defaults.removeObject(forKey: key)
            return nil
        }
        return snapshot
    }

    static func save(_ snapshot: RecommendationFeedSnapshot, defaults: UserDefaults = .standard) {
        guard !snapshot.entries.isEmpty,
              let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: key)
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}

/// 启用书源集合指纹：排序后 FNV-1a 哈希 + 数量，源集增删/启停即变化，
/// 顺序无关。只存哈希不存别名清单，快照体积不随书源数膨胀。
enum RecommendationSourceSetFingerprint {
    static func make(sourceIDs: some Collection<String>) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for id in Set(sourceIDs).sorted() {
            for byte in id.utf8 {
                hash ^= UInt64(byte)
                hash &*= 0x100000001b3
            }
            hash ^= 0x1f
            hash &*= 0x100000001b3
        }
        return "\(Set(sourceIDs).count):\(String(hash, radix: 16))"
    }
}

/// 新鲜期有效性判定（纯函数，审核回归锁定）：时间新鲜不等于内容有效。
/// feed 为空、候选来源已不在启用源集、或源集指纹变化（停用旧源/
/// 新增新源）都取消新鲜状态并触发有界补刷；源集未知（读取失败）时
/// 不凭空判定失效，避免读取抖动引发连环重跑，下次进页再校验。
enum RecommendationFeedFreshness {
    enum Decision: Equatable {
        case valid
        case emptyFeed
        case invalidSources
        case sourceSetChanged
        case unverifiable
    }

    static func decision(
        feedSourceIDs: [String],
        validSourceIDs: Set<String>?,
        savedFingerprint: String?,
        currentFingerprint: String?
    ) -> Decision {
        guard !feedSourceIDs.isEmpty else { return .emptyFeed }
        guard let validSourceIDs, let currentFingerprint else { return .unverifiable }
        if feedSourceIDs.contains(where: { !validSourceIDs.contains($0) }) {
            return .invalidSources
        }
        guard let savedFingerprint else { return .sourceSetChanged }
        return savedFingerprint == currentFingerprint ? .valid : .sourceSetChanged
    }
}

/// 召回期源集守卫（审核回归锁定）：管线启动时记录召回所用源集指纹，
/// 收尾重新核对当前源集——只有同一集合、且当前代次未被取代/取消，
/// 才确认本轮结果新鲜。召回期间新增/停用书源（搜索任务已完成目标源
/// 选取、结果只覆盖旧集合）时不把旧结果标记为新集合新鲜，调用方清
/// 指纹与完成时间，下次进页补刷把新源纳入；任一端读取失败（未知）
/// 同样不确认新鲜，不凭猜测短路。
struct RecommendationRecallSourceSetGuard: Equatable {
    enum Decision: Equatable {
        case confirmed
        case sourceSetChanged
        case unverifiable
        case superseded
    }

    /// 召回开始时的源集指纹；开始时读取失败为 nil（未知，不确认新鲜）。
    let startFingerprint: String?

    init(validSourceIDs: Set<String>?) {
        startFingerprint = validSourceIDs.map {
            RecommendationSourceSetFingerprint.make(sourceIDs: $0)
        }
    }

    /// 召回开始：读当前启用源集并记录指纹（只读本地书源表）。
    static func begin(repository: any SourceRepositoryProtocol) async -> Self {
        Self(validSourceIDs: await Self.validSourceIDs(repository: repository))
    }

    /// 召回收尾核对：代次被取代/已取消直接判 superseded 不再读表；
    /// 当前源集与开始一致才 confirmed。currentSourceCount 供调用方
    /// 更新已知源数（空源集清快照等既有逻辑），读取失败为 nil。
    func finish(
        repository: any SourceRepositoryProtocol,
        isCurrentGeneration: Bool,
        isCancelled: Bool
    ) async -> (decision: Decision, currentSourceCount: Int?) {
        guard isCurrentGeneration, !isCancelled else { return (.superseded, nil) }
        let currentIDs = await Self.validSourceIDs(repository: repository)
        guard let startFingerprint, let currentIDs else {
            return (.unverifiable, currentIDs?.count)
        }
        let currentFingerprint = RecommendationSourceSetFingerprint.make(sourceIDs: currentIDs)
        return (
            currentFingerprint == startFingerprint ? .confirmed : .sourceSetChanged,
            currentIDs.count
        )
    }

    private static func validSourceIDs(
        repository: any SourceRepositoryProtocol
    ) async -> Set<String>? {
        (try? await repository.fetchSearchCandidates()).map { Set($0.map(\.alias)) }
    }
}

// MARK: - 推荐搜索结果短缓存

/// 关键词 + 书源粒度的搜索结果缓存（仅推荐管线使用，见 SearchBooksUseCase 的
/// maxTargetSources 分支；普通搜索不读不写）。内存缓存、短 TTL：
/// 刷新/补充路在 TTL 内命中免请求（失败/空结果走短 TTL 负缓存）；
/// 书源可见字段变化（指纹不同）即失效，
/// 书源被删/停用时根本进不了候选池。规则正文变更但可见字段不变时靠 TTL 兜底。
/// 模式沿用 SourceCandidatesCache 的锁 + TTL + 修订号失效，只是载荷不同
/// （换源候选 AlternativeSource 与搜索条目语义不同，不硬套同一容器）。
final class RecommendationSearchResultCache: @unchecked Sendable {
    static let shared = RecommendationSearchResultCache()
    static let defaultTTL: TimeInterval = 10 * 60
    /// 失败/空结果的负缓存 TTL：真机日志里一路 60 源有 39 个 empty、
    /// 40 个 failed，旧实现只缓存成功结果，1 分钟内重复搜仍要把这
    /// 40 个源全量重打一遍（蜂窝单源 3–5 秒）。负结果短缓存 2 分钟，
    /// 同关键词短时重复直接命中；被拦（登录/验证）不进负缓存。
    static let negativeTTL: TimeInterval = 2 * 60

    /// 一次缓存查询结果：命中时 items 可能为空（负缓存），isNegative
    /// 区分「源刚失败/无结果」与「源有结果」，供报告与健康记账区分。
    struct Outcome: Equatable {
        let items: [SearchBookItem]
        let isNegative: Bool
    }

    private struct Entry {
        let items: [SearchBookItem]
        let fingerprint: String
        let storedAt: Date
        let ttl: TimeInterval
        let isNegative: Bool
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let ttl: TimeInterval
    private let negativeTTL: TimeInterval
    private let capacity: Int

    init(
        ttl: TimeInterval = defaultTTL,
        negativeTTL: TimeInterval = RecommendationSearchResultCache.negativeTTL,
        capacity: Int = 1024
    ) {
        self.ttl = max(ttl, 0)
        self.negativeTTL = max(negativeTTL, 0)
        self.capacity = max(capacity, 1)
    }

    /// 书源可见字段指纹：任一变化都视为书源变更，旧结果失效。
    static func fingerprint(for candidate: SearchSourceCandidate) -> String {
        [
            candidate.alias,
            candidate.bookSourceUrl,
            candidate.searchActionID,
            candidate.ruleEngine ?? "",
            candidate.sourceType,
            String(candidate.weight),
            candidate.usesWebViewForSearch ? "webview" : "http"
        ].joined(separator: "\u{1F}")
    }

    private static func key(keyword: String, alias: String) -> String {
        keyword.trimmingCharacters(in: .whitespacesAndNewlines) + "\u{1F}" + alias
    }

    func outcome(keyword: String, alias: String, fingerprint: String, now: Date = Date()) -> Outcome? {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.key(keyword: keyword, alias: alias)
        guard let entry = entries[key], entry.fingerprint == fingerprint,
              now.timeIntervalSince(entry.storedAt) < entry.ttl else {
            entries.removeValue(forKey: key)
            return nil
        }
        return Outcome(items: entry.items, isNegative: entry.isNegative)
    }

    func value(keyword: String, alias: String, fingerprint: String, now: Date = Date()) -> [SearchBookItem]? {
        outcome(keyword: keyword, alias: alias, fingerprint: fingerprint, now: now)?.items
    }

    /// TTL 确定性抖动：同一批结果同刻入缓存时，±20% 按 key 哈希打散过期时刻，
    /// 避免整批同刻过期、下一轮把几十个源同时重打（惊群；RFC 5861 的
    /// stale-while-revalidate 思路只借「过期时刻打散」，不引入随机数，
    /// 同 key 永远同系数，单测可锁定）。系数落在 [0.8, 1.2)。
    static func jitteredTTL(base: TimeInterval, key: String) -> TimeInterval {
        guard base > 0 else { return base }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let fraction = Double(hash % 1_000) / 1_000.0
        return base * (0.8 + 0.4 * fraction)
    }

    func store(_ items: [SearchBookItem], keyword: String, alias: String, fingerprint: String, now: Date = Date()) {
        let key = Self.key(keyword: keyword, alias: alias)
        insert(
            Entry(
                items: items, fingerprint: fingerprint, storedAt: now,
                ttl: Self.jitteredTTL(base: ttl, key: key), isNegative: false
            ),
            key: key, now: now
        )
    }

    /// 负结果入缓存（失败/超时/无结果）：短 TTL 内同关键词同源不再发请求。
    func storeNegative(keyword: String, alias: String, fingerprint: String, now: Date = Date()) {
        let key = Self.key(keyword: keyword, alias: alias)
        insert(
            Entry(
                items: [], fingerprint: fingerprint, storedAt: now,
                ttl: Self.jitteredTTL(base: negativeTTL, key: key), isNegative: true
            ),
            key: key, now: now
        )
    }

    private func insert(_ entry: Entry, key: String, now: Date) {
        lock.lock()
        defer { lock.unlock() }
        entries = entries.filter { now.timeIntervalSince($0.value.storedAt) < $0.value.ttl }
        if entries.count >= capacity {
            // 超容先淘汰最旧的一批，避免逐条删的抖动。
            let sorted = entries.sorted { $0.value.storedAt < $1.value.storedAt }
            for (key, _) in sorted.prefix(entries.count - capacity + 1) {
                entries.removeValue(forKey: key)
            }
        }
        entries[key] = entry
    }

}

// MARK: - 推荐召回预算（早停）

/// 推荐单路召回的预算（纯函数）：feed 只需要 60 本排序，单路候选
/// 攒够即截断慢源尾巴，不等每个源跑满超时。真机日志单路 60 源
/// 耗时 3.5–16.3 秒（一次 112 秒）、回包 500–700 条，远超排序所需；
/// 蜂窝下慢源拖尾是整轮 30–40 秒的主因。普通搜索不传预算、行为不变。
struct RecommendationRecallBudget: Equatable, Sendable {
    /// 单路截止时间：到点取消未完成源，保留已到结果。
    var deadline: TimeInterval = 4
    /// 累积候选达到该量级即早停（足够去重/配额/打散出 60 本 feed）。
    var sufficientItems: Int = 150
    /// 单路累积候选硬封顶：超出部分直接截断，不进合并与去重。
    var maxItems: Int = 200
    /// 推荐专用单源超时上限（普通搜索仍 10 秒、WebView 15–20 秒）。
    var perSourceTimeoutCap: TimeInterval = 4
    /// 每路在飞请求上限（HTTP + WebView 两条车道合计）：多路并行时
    /// 全局峰值 ≈ 路数 × 此值。普通搜索的 32 并发是用户点名全源搜索
    /// 的配置，推荐是后台聚合，四路照抄就是理论 128 在飞；经验证的
    /// 同类实现把搜索并发压在个位数（Legado MAX_THREAD=9），这里
    /// 每路 8、四路约 32，普通搜索不变（不传预算不收敛）。
    var maxConcurrency: Int = 8

    static let standard = RecommendationRecallBudget()

    /// 两条车道的并发分配（纯函数）：WebView 车道先保留其既有上限
    /// （每个都是真实 WKWebView，本就只有 2–3），HTTP 车道吃剩余名额，
    /// 合计不超 maxConcurrency；无 WebView 候选时 HTTP 独占全部名额。
    /// 入参为已按温度收敛的配置值，这里只做推荐预算封顶。
    func laneLimits(
        configuredHTTP: Int,
        configuredWebView: Int,
        hasWebViewCandidates: Bool
    ) -> (http: Int, webView: Int) {
        let cap = max(1, maxConcurrency)
        guard hasWebViewCandidates else {
            return (http: max(1, min(configuredHTTP, cap)), webView: max(1, configuredWebView))
        }
        let webView = max(1, min(configuredWebView, cap - 1))
        let http = max(1, min(configuredHTTP, cap - webView))
        return (http: http, webView: webView)
    }

    /// 是否应停止接收新结果：候选已够或已到截止时间。
    func shouldStop(elapsed: TimeInterval, accumulatedItems: Int) -> Bool {
        accumulatedItems >= sufficientItems || elapsed >= deadline
    }

    /// 累积候选截断到硬封顶后的条数。
    func cappedCount(_ accumulatedItems: Int) -> Int {
        min(max(accumulatedItems, 0), maxItems)
    }

    /// 单源超时取既有策略与推荐上限的较小值。
    func cappedTimeout(_ policyTimeout: TimeInterval) -> TimeInterval {
        min(policyTimeout, perSourceTimeoutCap)
    }
}

// MARK: - 书源健康分

/// 健康分合成（纯函数）：成功率（SourceSearchHealthStore 累计）+ 连续失败 +
/// 延迟（SourceLatencyStore 的 EMA）→ 0...1，越高越优先采样。
/// 无样本源给中性分，不因「没跑过」被埋到队尾（轮换仍能覆盖到）；
/// 连续失败达到既有标红阈值视为死源，采样时有替代就跳过。
enum SourceHealthScore {
    static let neutral = 0.5

    static func score(
        consecutiveFailures: Int,
        successRate: Double?,
        sampleCount: Int,
        latencyMs: Int?
    ) -> Double {
        SourceIntelligenceScorer.healthScore01(
            consecutiveFailures: consecutiveFailures,
            successRate: successRate,
            sampleCount: sampleCount,
            latencyMs: latencyMs
        )
    }

    static func isDead(consecutiveFailures: Int) -> Bool {
        consecutiveFailures >= SourceSearchHealthStore.flagThreshold
    }
}

// MARK: - 镜像去重与分组轮换采样

/// 推荐采样的源选择（纯函数）：在既有排序（权重/用量/速度档/标红）与
/// SearchSchedulingPolicy.sampleWindow 之上叠加镜像去重、健康分排序、
/// 域名分组轮换与死源跳过。只服务推荐管线（maxTargetSources 分支），
/// 普通搜索的排序与全跑语义不变。
enum RecommendationSourceSampling {
    /// 保守镜像键：同域名 + 同搜索动作 + 同规则引擎 + 同类型才算同一站的重复导入。
    /// 域名或动作缺失返回 nil（不合并，宁可少合）。结果签名镜像
    /// （SourceMirrorStore，实测同后端）是更强证据，由调用方以分组形式传入。
    static func mirrorKey(host: String?, searchActionID: String, ruleEngine: String?, sourceType: String) -> String? {
        guard let host, !host.isEmpty, !searchActionID.isEmpty else { return nil }
        return [host.lowercased(), searchActionID, ruleEngine ?? "", sourceType.lowercased()]
            .joined(separator: "\u{1F}")
    }

    /// 域名提取：bookSourceUrl 可能是裸域名或带路径，统一取 host 小写。
    static func host(of bookSourceUrl: String) -> String? {
        let trimmed = bookSourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let host = URLComponents(string: trimmed)?.host, !host.isEmpty {
            return host.lowercased()
        }
        // 裸域名（无 scheme）：取第一段并去掉端口。
        let first = trimmed.split(separator: "/").first.map(String.init) ?? trimmed
        let host = first.split(separator: ":").first.map(String.init) ?? first
        return host.contains(".") ? host.lowercased() : nil
    }

    /// 分组轮换键：同域名一组；无域名按类型兜底分组，避免无域名源全部挤成一组。
    static func groupKey(host: String?, sourceType: String, alias: String) -> String {
        if let host, !host.isEmpty { return "host:" + host.lowercased() }
        let type = sourceType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return type.isEmpty ? "alias:" + alias : "type:" + type
    }

    /// 镜像去重：同镜像键或同实测镜像组只保留排序最靠前的代表。
    static func dedupeMirrors<Source>(
        _ ranked: [Source],
        alias: (Source) -> String,
        mirrorKey: (Source) -> String?,
        mirrorGroups: [[String]]
    ) -> [Source] {
        var groupIDByAlias: [String: Int] = [:]
        for (index, group) in mirrorGroups.enumerated() {
            for member in group { groupIDByAlias[member] = index }
        }
        var seenKeys = Set<String>()
        var seenGroups = Set<Int>()
        return ranked.filter { source in
            if let key = mirrorKey(source) {
                guard seenKeys.insert(key).inserted else { return false }
            }
            if let groupID = groupIDByAlias[alias(source)] {
                guard seenGroups.insert(groupID).inserted else { return false }
            }
            return true
        }
    }

    /// 分组轮换交错：各组轮流出一个代表（组内保持原排序），
    /// 让采样窗口均匀覆盖不同站点，而不是被同站多源占满。
    static func interleaveByGroup<Source>(_ ranked: [Source], groupKey: (Source) -> String) -> [Source] {
        var groups: [[Source]] = []
        var indexByKey: [String: Int] = [:]
        for source in ranked {
            let key = groupKey(source)
            if let index = indexByKey[key] {
                groups[index].append(source)
            } else {
                indexByKey[key] = groups.count
                groups.append([source])
            }
        }
        guard groups.count > 1 else { return ranked }
        var result: [Source] = []
        result.reserveCapacity(ranked.count)
        var round = 0
        var emitted = 0
        while emitted < ranked.count {
            for group in groups where round < group.count {
                result.append(group[round])
                emitted += 1
            }
            round += 1
        }
        return result
    }

    /// 每轮半开探测的死源名额：死源（连续失败达标）默认不打，但每轮
    /// 放行至多 2 个试探，成功即由健康记账清零恢复（熔断半开思路，
    /// 只借思路不引依赖）；否则活源够时死源永久埋没、站点恢复了也
    /// 永远轮不到。探测名额计入 limit 窗口，不额外扩请求量。
    static let halfOpenProbeLimit = 2

    /// 半开探测选择（纯函数）：死源按上次失败时间升序（最久没试过的先，
    /// 无时间记录的旧账视为最久），同刻按健康分降序、原排序兜底；
    /// 再按 offset 轮换起点——多路并行时各路 offset 不同，探的是不同
    /// 死源而不是四路同探一个；换一批 offset 前进，探测随之轮换覆盖。
    static func halfOpenProbes<Source>(
        _ dead: [Source],
        offset: Int,
        limit: Int = halfOpenProbeLimit,
        alias: (Source) -> String,
        healthScore: (Source) -> Double,
        lastFailureAt: (Source) -> Date?
    ) -> [Source] {
        guard limit > 0, !dead.isEmpty else { return [] }
        let ordered = dead.enumerated().sorted { lhs, rhs in
            let lhsAt = lastFailureAt(lhs.element) ?? .distantPast
            let rhsAt = lastFailureAt(rhs.element) ?? .distantPast
            if lhsAt != rhsAt { return lhsAt < rhsAt }
            let lhsScore = healthScore(lhs.element)
            let rhsScore = healthScore(rhs.element)
            if lhsScore != rhsScore { return lhsScore > rhsScore }
            if alias(lhs.element) != alias(rhs.element) {
                return alias(lhs.element) < alias(rhs.element)
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
        guard ordered.count > limit else { return ordered }
        let start = ((offset % ordered.count) + ordered.count) % ordered.count
        let rotated = Array(ordered[start...] + ordered[..<start])
        return Array(rotated.prefix(limit))
    }

    /// UCB 新源探索名额（低样本新导入启用源的冷启动测活，计入采样窗口内，不额外扩并发）。
    static let ucbExplorationLimit = 2

    /// UCB 探索奖励选源（纯函数）：`score + c * sqrt(ln(total + 1) / (samples + 1))`。
    static func ucbExplorationPicks<Source>(
        _ candidates: [Source],
        excluding aliases: Set<String>,
        limit: Int = ucbExplorationLimit,
        explorationWeight: Double = 0.35,
        alias: (Source) -> String,
        healthScore: (Source) -> Double,
        sampleCount: (Source) -> Int
    ) -> [Source] {
        guard limit > 0, !candidates.isEmpty else { return [] }
        let eligible = candidates.filter { !aliases.contains(alias($0)) && sampleCount($0) < 3 }
        guard !eligible.isEmpty else { return [] }
        let totalSamples = max(1, candidates.reduce(0) { $0 + max(0, sampleCount($1)) })
        let logTotal = log(Double(totalSamples + 1))
        return eligible
            .map { source -> (source: Source, ucb: Double, alias: String) in
                let n = Double(max(0, sampleCount(source)))
                let bonus = explorationWeight * sqrt(logTotal / (n + 1.0))
                return (source, healthScore(source) + bonus, alias(source))
            }
            .sorted { lhs, rhs in
                if abs(lhs.ucb - rhs.ucb) > 0.0001 { return lhs.ucb > rhs.ucb }
                return lhs.alias < rhs.alias
            }
            .prefix(limit)
            .map(\.source)
    }

    /// 完整选择：镜像去重 → 健康分桶排序（桶内保持既有排序）→ 分组交错 →
    /// 采样窗口。死源一律只走半开探测名额（见 halfOpenProbes），
    /// 小源池（≤120 或 ≤limit）同样跳过死源、不再全跑照打；
    /// 唯一例外是活源为零（全池标死，多半是记账环境异常），
    /// 此时无替代可用，保留全跑覆盖不让推荐直接空转。
    static func select<Source>(
        _ ranked: [Source],
        limit: Int,
        offset: Int,
        alias: (Source) -> String,
        mirrorKey: (Source) -> String?,
        mirrorGroups: [[String]],
        groupKey: (Source) -> String,
        healthScore: (Source) -> Double,
        isDead: (Source) -> Bool,
        isWebView: (Source) -> Bool,
        lastFailureAt: (Source) -> Date? = { _ in nil },
        sampleCount: ((Source) -> Int)? = nil
    ) -> [Source] {
        let deduped = dedupeMirrors(
            ranked, alias: alias, mirrorKey: mirrorKey, mirrorGroups: mirrorGroups
        )
        guard limit > 0 else { return deduped }

        // 健康分量化成 0.1 桶：快稳源整体靠前，桶内不打乱权重/用量排序。
        let ordered = deduped.enumerated().sorted { lhs, rhs in
            let lhsBucket = Int(healthScore(lhs.element) * 10)
            let rhsBucket = Int(healthScore(rhs.element) * 10)
            if lhsBucket != rhsBucket { return lhsBucket > rhsBucket }
            return lhs.offset < rhs.offset
        }.map(\.element)

        let alive = ordered.filter { !isDead($0) }
        let dead = ordered.filter { isDead($0) }
        guard !alive.isEmpty else { return deduped }
        // 探测名额至多 limit-1：窗口至少留一个活源位置。
        let probes = halfOpenProbes(
            dead, offset: offset,
            limit: min(Self.halfOpenProbeLimit, max(1, limit - 1)),
            alias: alias,
            healthScore: healthScore, lastFailureAt: lastFailureAt
        )

        // 小源池：活源全跑（不牺牲覆盖）+ 探测名额，死源其余跳过。
        guard deduped.count > 120, deduped.count > limit else {
            return alive + probes
        }

        let interleavedAlive = interleaveByGroup(alive, groupKey: groupKey)
        // UCB 低样本新源探索：在活源窗口内预留 2 个名额，不扩大总请求量。
        let ucbBudget = sampleCount != nil ? min(Self.ucbExplorationLimit, max(0, limit - probes.count - 1)) : 0
        let aliveLimit = max(1, limit - probes.count - ucbBudget)
        let picked = SearchSchedulingPolicy.sampleWindow(
            interleavedAlive, limit: aliveLimit, offset: offset, isWebView: isWebView,
            fullRunThreshold: aliveLimit
        )
        let ucbPicks: [Source]
        if let sampleCount, ucbBudget > 0 {
            ucbPicks = ucbExplorationPicks(
                alive,
                excluding: Set(picked.map(alias)),
                limit: ucbBudget,
                alias: alias,
                healthScore: healthScore,
                sampleCount: sampleCount
            )
        } else {
            ucbPicks = []
        }
        return picked + ucbPicks + probes
    }
}

// MARK: - 画像指纹

/// 画像输入指纹（纯函数）：书架/历史关键字段 + 强正信号 + 本地分类 + 日期桶
/// 的 FNV-1a 哈希（跨启动稳定，不能用每进程随机的 Hasher）。
/// 指纹未变则复用 BookTasteProfileStore 的已存画像，不重算；
/// 日期桶保证时间衰减至多滞后一天。候选池不入指纹（本地分类已覆盖题材反查，
/// 候选变化不该让画像每轮失效）。
enum RecommendationProfileFingerprint {
    struct HistoryEntry {
        let title: String
        let author: String
        let lastReadAt: Date
        let isInBookshelf: Bool
        let progressSummary: String
    }

    static func make(
        history: [HistoryEntry],
        engagement: [String: Double],
        localCategories: [String: String],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        var parts: [String] = ["schema:v2"]
        let day = calendar.dateComponents([.year, .month, .day], from: now)
        parts.append("day:\(day.year ?? 0)-\(day.month ?? 0)-\(day.day ?? 0)")
        for entry in history.sorted(by: { $0.title < $1.title }) {
            parts.append([
                entry.title, entry.author,
                String(Int(entry.lastReadAt.timeIntervalSince1970)),
                entry.isInBookshelf ? "shelf" : "-",
                entry.progressSummary
            ].joined(separator: "\u{1F}"))
        }
        for key in engagement.keys.sorted() {
            parts.append("eng:\(key)=\(engagement[key] ?? 0)")
        }
        for key in localCategories.keys.sorted() {
            parts.append("cat:\(key)=\(localCategories[key] ?? "")")
        }
        return fnv1a(parts.joined(separator: "\n"))
    }

    static func fnv1a(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}

// MARK: - 空闲预取条件

/// 预取时的网络形态（由 NetworkPathGenerationMonitor 的路径签名映射）：
/// 只认 Wi-Fi / 有线且非蜂窝、非计费（isExpensive）的路径，未知一律不预取。
enum RecommendationPrefetchNetwork: Equatable {
    case wifiOrWired
    case cellular
    case expensive
    case offline
    case unknown
}

/// 空闲预取判定（纯函数）：条件刻意保守——个性化已授权、当前无管线在跑、
/// 推荐页尚未加载过（进页刷新优先）、距上次刷新（feed 快照保存时间）至少
/// 30 分钟、距上次预取尝试至少 30 分钟（失败不连环重试）、网络为
/// Wi-Fi/有线非计费。任一不满足返回原因供日志定位，不预取。
enum RecommendationPrefetchPolicy {
    static let minimumInterval: TimeInterval = 30 * 60
    /// 启动后延迟再判定：避开冷启动书架加载与首帧渲染的资源竞争。
    static let startupDelay: TimeInterval = 15

    enum Decision: Equatable {
        case prefetch
        case skipPersonalizationDisabled
        case skipPipelineRunning
        case skipAlreadyLoaded
        case skipTooRecent
        case skipNetwork
    }

    static func decide(
        personalizationEnabled: Bool,
        pipelineRunning: Bool,
        alreadyLoaded: Bool,
        snapshotSavedAt: Date?,
        lastAttemptAt: Date?,
        network: RecommendationPrefetchNetwork,
        now: Date = Date()
    ) -> Decision {
        guard personalizationEnabled else { return .skipPersonalizationDisabled }
        guard !pipelineRunning else { return .skipPipelineRunning }
        guard !alreadyLoaded else { return .skipAlreadyLoaded }
        // 未来时间（时钟回拨）不算「太新」：否则间隔被无限延长、永不预取。
        if let snapshotSavedAt {
            let age = now.timeIntervalSince(snapshotSavedAt)
            if age >= 0, age < minimumInterval { return .skipTooRecent }
        }
        if let lastAttemptAt {
            let age = now.timeIntervalSince(lastAttemptAt)
            if age >= 0, age < minimumInterval { return .skipTooRecent }
        }
        guard network == .wifiOrWired else { return .skipNetwork }
        return .prefetch
    }

    /// 路径签名 → 预取网络形态：蜂窝在场（哪怕同时有 Wi-Fi 接口）按蜂窝处理，
    /// 计费路径（热点等 isExpensive）单独拒绝；签名未知（监视器未上报）不预取。
    static func network(
        isSatisfied: Bool?,
        interfaceMask: UInt8?,
        isExpensive: Bool
    ) -> RecommendationPrefetchNetwork {
        guard let isSatisfied, let interfaceMask else { return .unknown }
        guard isSatisfied else { return .offline }
        // 位掩码与 NetworkPathGenerationMonitor.PathSignature 一致：
        // 1 = wifi，2 = cellular，4 = wiredEthernet，8 = other。
        if interfaceMask & 2 != 0 { return .cellular }
        if isExpensive { return .expensive }
        if interfaceMask & (1 | 4) != 0 { return .wifiOrWired }
        return .unknown
    }
}

// MARK: - 后台排序发布代次

/// 后台排序的发布闸门（纯逻辑）：每次发布请求递增代次，后台算完回主线程时
/// 只有最新代次的结果能上屏，过期计算直接丢弃（与管线 runID 同一思路，
/// 但粒度是单次 publishFeed，流式节流与手动操作互不误杀）。
struct RecommendationPublishGate: Equatable {
    private(set) var generation = 0

    mutating func begin() -> Int {
        generation += 1
        return generation
    }

    func accepts(_ candidate: Int) -> Bool {
        candidate == generation
    }
}

// MARK: - explore 榜单召回选源

/// 榜单召回的选源（纯函数）：只从启用发现、非 WebView 的书源里取一小窗，
/// 与关键词路同一套健康口径——死源不照打（半开探测由关键词路承担，
/// 榜单是补充召回不重复探）、镜像只留代表、健康分桶优先于权重；
/// rotation（换一批批次）轮换窗口。无榜单入口的源在取入口阶段
/// 自动跳过（见 ViewModel），不碰发现页的选源语义。
enum RecommendationRankingRecall {
    /// 每轮最多打几个源的榜单：榜单是补充召回，不与关键词路抢请求预算。
    static let maxSources = 6
    /// 单源榜单最多并入条数（与关键词路 itemsPerSource 对齐）。
    static let maxItemsPerSource = 12
    /// 整批榜单召回的截止时间：与关键词路 4 秒同一量级（入口解析多一步），
    /// 超时保留已到结果，不拖住管线收尾。
    static let deadline: TimeInterval = 6

    struct Candidate: Equatable {
        let alias: String
        let weight: Int
        let isDiscoverEligible: Bool
        let requiresWebView: Bool
        /// 健康分（SourceHealthScore 合成）；无样本中性分。
        var healthScore: Double = SourceHealthScore.neutral
        /// 连续失败达标的死源：榜单不打，等关键词路半开探测恢复。
        var isDead: Bool = false
        /// 镜像键（同域名同类型，见 ViewModel 组装）；nil 不合并。
        var mirrorKey: String? = nil
        /// 是否命中用户偏好的垂类频道/题材（垂类发现流主力召回优先）。
        var isVerticalMatch: Bool = false
    }

    static func select(
        _ candidates: [Candidate],
        rotation: Int,
        limit: Int = maxSources,
        mirrorGroups: [[String]] = []
    ) -> [Candidate] {
        guard limit > 0 else { return [] }
        // 垂类命中优先 → 健康分桶（0.1）→ 权重降序 → alias 稳定排序。
        let eligible = candidates
            .filter { $0.isDiscoverEligible && !$0.requiresWebView && !$0.isDead }
            .sorted { lhs, rhs in
                if lhs.isVerticalMatch != rhs.isVerticalMatch { return lhs.isVerticalMatch }
                let lhsBucket = Int(lhs.healthScore * 10)
                let rhsBucket = Int(rhs.healthScore * 10)
                if lhsBucket != rhsBucket { return lhsBucket > rhsBucket }
                return lhs.weight != rhs.weight ? lhs.weight > rhs.weight : lhs.alias < rhs.alias
            }
        // 镜像去重复用关键词路同一实现：同镜像键/实测同后端组只留最靠前代表。
        let deduped = RecommendationSourceSampling.dedupeMirrors(
            eligible, alias: { $0.alias }, mirrorKey: { $0.mirrorKey },
            mirrorGroups: mirrorGroups
        )
        guard deduped.count > limit else { return deduped }
        let shift = ((rotation % deduped.count) + deduped.count) % deduped.count
        let rotated = Array(deduped[shift...] + deduped[..<shift])
        return Array(rotated.prefix(limit))
    }
}

// MARK: - 列表分页与增量发布（UI 层纯逻辑）

/// 推荐列表分页（纯逻辑）：首屏一页、滚到底逐页放行，hero 轮播不参与分页。
/// 筛选变化 / 换一批 / 刷新由调用方 `reset()` 回到首屏；「不感兴趣」不重置，
/// 可见条数不变、后续条目自动补位。流式发布 feed 增长时已放行页数保留。
struct RecommendationFeedPaging: Equatable {
    static let pageSize = 20

    private(set) var visibleLimit = RecommendationFeedPaging.pageSize

    mutating func reset() {
        visibleLimit = Self.pageSize
    }

    func visibleCount(totalCount: Int) -> Int {
        min(visibleLimit, max(0, totalCount))
    }

    func hasMore(totalCount: Int) -> Bool {
        visibleCount(totalCount: totalCount) < totalCount
    }

    /// 放行下一页；已全部可见时无操作，避免哨兵反复触发把上限顶到无界。
    /// 上限不按当前总数封顶：流式期 feed 还会增长，封顶会让页边界错位。
    mutating func loadMore(totalCount: Int) {
        guard hasMore(totalCount: totalCount) else { return }
        visibleLimit += Self.pageSize
    }
}

/// feed 增量发布判定（纯逻辑）：新旧 feed 逐位展示相等（见
/// `RecommendedBook.isDisplayEqual`，分数差异不算）时不回写 `@Published feed`，
/// 整页不失效重绘；顺序或任一展示字段变化才发布。配合稳定 identity
/// （`item.id`）与 Equatable 行，流式期只有真正变化的行重绘。
enum RecommendationFeedPublishMerge {
    static func shouldPublish(current: [RecommendedBook], next: [RecommendedBook]) -> Bool {
        guard current.count == next.count else { return true }
        return zip(current, next).contains { !$0.isDisplayEqual(to: $1) }
    }
}

/// 推荐页轻量书架身份索引（纯值类型）：复用 `SearchBookIdentity`、`BookRankingEngine.normalized` 与
/// `TextMatchNormalizer.canonical`，保留精确 `bookID`、`detailURL`、自定义书名、原书名与作者；
/// 保证同名不同作者可独立入架，同名同作者跨源 / 改名原书名 / 精确 ID 或 URL 保持匹配，
/// 且快捷入架失败回滚时仅撤销本次新增标记。
struct RecommendationBookshelfIndex: Equatable, Sendable {
    struct RollbackToken: Equatable, Sendable {
        fileprivate let insertedBookID: String?
        fileprivate let insertedDetailURL: String?
        fileprivate let insertedTitleAuthorKeys: [String]
        fileprivate let insertedAuthorlessTitleKeys: [String]
        fileprivate let insertedAllTitleKeys: [String]
    }

    private(set) var bookIDs: Set<String> = []
    private(set) var detailURLs: Set<String> = []
    private(set) var titleAuthorKeys: Set<String> = []
    private(set) var authorlessTitleKeys: Set<String> = []
    private(set) var allTitleKeys: Set<String> = []

    @discardableResult
    mutating func insert(
        bookID: String,
        title: String,
        originalTitle: String? = nil,
        author rawAuthor: String?,
        detailURL: String?
    ) -> RollbackToken {
        let insertedBookID = (!bookID.isEmpty && bookIDs.insert(bookID).inserted) ? bookID : nil
        let trimmedURL = detailURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let insertedDetailURL = (!trimmedURL.isEmpty && detailURLs.insert(trimmedURL).inserted) ? trimmedURL : nil

        let canonicalAuthor = Self.canonicalAuthor(rawAuthor)
        var candidateTitles = Set<String>()
        let primary = Self.canonicalTitle(title)
        if !primary.isEmpty { candidateTitles.insert(primary) }
        if let originalTitle {
            let original = Self.canonicalTitle(originalTitle)
            if !original.isEmpty { candidateTitles.insert(original) }
        }

        var insertedTitleAuthor: [String] = []
        var insertedAuthorless: [String] = []
        var insertedAll: [String] = []
        for canonicalTitle in candidateTitles {
            if allTitleKeys.insert(canonicalTitle).inserted {
                insertedAll.append(canonicalTitle)
            }
            if let canonicalAuthor {
                let pair = Self.titleAuthorKey(title: canonicalTitle, author: canonicalAuthor)
                if titleAuthorKeys.insert(pair).inserted {
                    insertedTitleAuthor.append(pair)
                }
            } else if authorlessTitleKeys.insert(canonicalTitle).inserted {
                insertedAuthorless.append(canonicalTitle)
            }
        }
        return RollbackToken(
            insertedBookID: insertedBookID,
            insertedDetailURL: insertedDetailURL,
            insertedTitleAuthorKeys: insertedTitleAuthor,
            insertedAuthorlessTitleKeys: insertedAuthorless,
            insertedAllTitleKeys: insertedAll
        )
    }

    @discardableResult
    mutating func insert(_ item: SearchBookItem) -> RollbackToken {
        insert(
            bookID: item.id,
            title: item.bookName,
            originalTitle: nil,
            author: item.author,
            detailURL: item.detailUrl
        )
    }

    mutating func rollback(_ token: RollbackToken) {
        if let id = token.insertedBookID { bookIDs.remove(id) }
        if let url = token.insertedDetailURL { detailURLs.remove(url) }
        for key in token.insertedTitleAuthorKeys { titleAuthorKeys.remove(key) }
        for key in token.insertedAuthorlessTitleKeys { authorlessTitleKeys.remove(key) }
        for key in token.insertedAllTitleKeys { allTitleKeys.remove(key) }
    }

    func contains(_ item: SearchBookItem) -> Bool {
        if !item.id.isEmpty, bookIDs.contains(item.id) { return true }
        let trimmedURL = item.detailUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedURL.isEmpty, detailURLs.contains(trimmedURL) { return true }
        let canonicalTitle = Self.canonicalTitle(item.bookName)
        guard !canonicalTitle.isEmpty else { return false }
        if let canonicalAuthor = Self.canonicalAuthor(item.author) {
            return titleAuthorKeys.contains(Self.titleAuthorKey(title: canonicalTitle, author: canonicalAuthor))
                || authorlessTitleKeys.contains(canonicalTitle)
        }
        return allTitleKeys.contains(canonicalTitle)
    }

    private static func canonicalTitle(_ raw: String) -> String {
        TextMatchNormalizer.canonical(BookRankingEngine.normalized(raw))
    }

    private static func canonicalAuthor(_ raw: String?) -> String? {
        let stripped = String(SearchBookIdentity.key(name: "", author: raw).dropFirst())
        guard !stripped.isEmpty, stripped != "未知作者" else { return nil }
        let normalized = TextMatchNormalizer.canonical(BookRankingEngine.normalized(stripped))
        return normalized.isEmpty ? nil : normalized
    }

    private static func titleAuthorKey(title: String, author: String) -> String {
        "\(title)\u{1F}\(author)"
    }
}
