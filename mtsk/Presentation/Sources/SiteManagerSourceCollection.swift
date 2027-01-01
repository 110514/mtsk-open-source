import Foundation

/// A list projection shares the source buffer and copies only integer offsets.
/// Each summary excludes rules; filters and sections additionally reuse the
/// same summary buffer rather than copying it for every projection.
struct SiteManagerSourceCollection: RandomAccessCollection {
    typealias Index = Int

    let sourceBuffer: [SourceSummary]
    private let sourceIndices: [Int]

    init(_ sources: [SourceSummary]) {
        sourceBuffer = sources
        sourceIndices = Array(sources.indices)
    }

    private init(sourceBuffer: [SourceSummary], sourceIndices: [Int]) {
        self.sourceBuffer = sourceBuffer
        self.sourceIndices = sourceIndices
    }

    var startIndex: Int { sourceIndices.startIndex }
    var endIndex: Int { sourceIndices.endIndex }

    subscript(position: Int) -> SourceSummary {
        sourceBuffer[sourceIndices[position]]
    }

    func filtering(
        state: SiteReplicaStateFilter,
        format: SiteReplicaFormatFilter = .all,
        group: SiteReplicaGroupFilter = .all,
        smartFilter: SiteReplicaSmartFilter = .all,
        query: String,
        qualityScores: [String: SourceIntelligenceScorer.EffectiveSourceScore] = [:],
        searchFailingAliases: Set<String> = [],
        mirrorAliases: Set<String> = []
    ) -> Self {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state != .all || format != .all || group != .all || smartFilter != .all || !trimmedQuery.isEmpty else { return self }
        let normalizedQuery = trimmedQuery.folding(
            options: [.caseInsensitive, .diacriticInsensitive], locale: .current
        )
        let indices = sourceIndices.filter { index in
            let source = sourceBuffer[index]
            switch state {
            case .all: break
            case .enabled: if !source.isEnabled { return false }
            case .disabled: if source.isEnabled { return false }
            }
            if let wanted = format.format, source.format != wanted { return false }
            switch group {
            case .all: break
            case .ungrouped: if !SourceGroupTags.parse(source.group).isEmpty { return false }
            case .group(let name): if !SourceGroupTags.parse(source.group).contains(name) { return false }
            }
            if !Self.matchesSmartFilter(
                smartFilter,
                source: source,
                score: qualityScores[source.alias],
                searchFailingAliases: searchFailingAliases,
                mirrorAliases: mirrorAliases
            ) {
                return false
            }
            guard !normalizedQuery.isEmpty else { return true }
            return [source.name, source.sourceURL, source.alias].contains { value in
                value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                    .contains(normalizedQuery)
            }
        }
        return Self(sourceBuffer: sourceBuffer, sourceIndices: indices)
    }

    private static func matchesSmartFilter(
        _ filter: SiteReplicaSmartFilter,
        source: SourceSummary,
        score: SourceIntelligenceScorer.EffectiveSourceScore?,
        searchFailingAliases: Set<String>,
        mirrorAliases: Set<String>
    ) -> Bool {
        switch filter {
        case .all: return true
        case .discoverOnly: return source.isDiscoverOnly
        case .highQuality:
            guard source.isEnabled, let score else { return false }
            return score.hasHealthSample && !score.isDead && score.sourceCred >= 65
        case .mirrorGroup: return mirrorAliases.contains(source.alias)
        case .failing: return source.isEnabled && searchFailingAliases.contains(source.alias)
        }
    }

    /// 分节：TOP（置顶）/ 小说 / 漫画 / 音频 / 视频；本页新导入的书源排在本分区第一项，
    /// 默认按手动顺序（customOrder 升序），切至 `.quality` 时在各分节内按真实质量排序。
    func sectionModels(
        pinnedTopIDs: Set<String>,
        highlightedIDs: Set<String> = [],
        sortMode: SiteManagerSortMode = .manual,
        qualityScores: [String: SourceIntelligenceScorer.EffectiveSourceScore] = [:]
    ) -> [SiteManagerSectionModel] {
        var groups = Array(repeating: [Int](), count: 5)
        for index in sourceIndices {
            let source = sourceBuffer[index]
            if pinnedTopIDs.contains(source.id) { groups[0].append(index); continue }
            let group: Int
            switch SiteReplicaType(sourceTypeValue: source.sourceType) {
            case .text: group = 1
            case .comic: group = 2
            case .audio: group = 3
            case .video: group = 4
            }
            groups[group].append(index)
        }
        let titles = SiteManagerSectionIndex.titles
        return groups.enumerated().map { group, indices in
            let sortedIndices = indices.sorted { lhs, rhs in
                let left = sourceBuffer[lhs], right = sourceBuffer[rhs]
                let leftHighlighted = highlightedIDs.contains(left.id), rightHighlighted = highlightedIDs.contains(right.id)
                if leftHighlighted != rightHighlighted { return leftHighlighted }
                if sortMode == .quality {
                    if left.isEnabled != right.isEnabled { return left.isEnabled }
                    if let ls = qualityScores[left.alias],
                       let rs = qualityScores[right.alias] {
                        if ls.isDead != rs.isDead { return !ls.isDead }
                        if ls.hasHealthSample != rs.hasHealthSample { return ls.hasHealthSample }
                        if abs(ls.sourceCred - rs.sourceCred) > 0.1 { return ls.sourceCred > rs.sourceCred }
                        if ls.speedTier != rs.speedTier { return ls.speedTier.rawValue < rs.speedTier.rawValue }
                    }
                }
                return SourceManualOrderPolicy.isOrderedBefore(
                    (customOrder: left.customOrder, weight: left.weight, name: left.name),
                    (customOrder: right.customOrder, weight: right.weight, name: right.name)
                )
            }
            return SiteManagerSectionModel(
                title: titles[group],
                sources: Self(sourceBuffer: sourceBuffer, sourceIndices: sortedIndices)
            )
        }
    }
}

/// 书源管理页一次求值所需的全部派生数据，按 `owner + revision + intelligenceRevision + 筛选条件` 纯内存缓存复用：
/// 绝不在 SwiftUI `body` 求值期读取 `UserDefaults` 或争抢全局 Store 锁；质量分由 ViewModel 异步计算后传入。
@MainActor
final class SiteManagerProjectionCache {
    struct Snapshot {
        /// 按启用状态 / 格式 / 分组 / 状态排查 / 搜索过滤后的书源。
        let filteredSources: SiteManagerSourceCollection
        let sections: [SiteManagerSectionModel]
        /// 当前范围（启用状态 / 搜索 / 分组 / 状态排查，不叠加格式本身）的各格式书源数。
        let formatCounts: [SourceFormat: Int]
        /// 全库各格式书源数，不受任何筛选影响：决定格式筛选区是否显示。
        let libraryFormatCounts: [SourceFormat: Int]
        /// 各书源行第二行展示的结构化元数据（状态圆点 + 精简文本）。
        let rowMeta: [String: SiteManagerRowMeta]

        var displayedSiteCount: Int {
            filteredSources.count
        }
    }
    private struct Key: Equatable {
        let owner: ObjectIdentifier
        let revision: Int
        let state: SiteReplicaStateFilter
        let format: SiteReplicaFormatFilter
        let group: SiteReplicaGroupFilter
        let smartFilter: SiteReplicaSmartFilter
        let sortMode: SiteManagerSortMode
        let intelligenceRevision: Int
        let query: String
        let pinned: Set<String>
        let newlyImported: Set<String>
    }
    private struct RowMetaCacheKey: Equatable {
        let owner: ObjectIdentifier
        let revision: Int
        let intelligenceRevision: Int
        let sortMode: SiteManagerSortMode
    }
    private var key: Key?
    private var value: Snapshot?
    private var rowMetaKey: RowMetaCacheKey?
    private var cachedRowMeta: [String: SiteManagerRowMeta] = [:]

    /// 组装样式 A 第二行元数据：语义状态圆点 + `格式 · 分组 · 实测耗时`（按质量排序时在首位带出评分）。
    static func buildRowMeta(
        sources: [SourceSummary],
        scores: [String: SourceIntelligenceScorer.EffectiveSourceScore],
        searchFailingAliases: Set<String>,
        sortMode: SiteManagerSortMode
    ) -> [String: SiteManagerRowMeta] {
        var map: [String: SiteManagerRowMeta] = [:]
        map.reserveCapacity(sources.count)
        for source in sources {
            let formatTitle = source.format.title
            if source.isEnabled && searchFailingAliases.contains(source.alias) {
                map[source.alias] = SiteManagerRowMeta(
                    statusTone: .failing,
                    text: "搜索屡次失败 · \(formatTitle)",
                    isEmphasizedFailing: true
                )
                continue
            }

            let score = scores[source.alias]
            let tone: SiteManagerRowMeta.StatusTone
            if let score, score.hasHealthSample {
                if score.isDead {
                    tone = .failing
                } else if score.sourceCred >= 80 && score.speedTier != .slow {
                    tone = .healthy
                } else {
                    tone = .caution
                }
            } else {
                tone = .none
            }

            var parts: [String] = []
            if sortMode == .quality, let score, score.hasHealthSample {
                parts.append("\(score.roundedCred)")
            }
            parts.append(formatTitle)
            if source.isDiscoverOnly {
                parts.append("仅发现")
            }
            let groupTags = SourceGroupTags.parse(source.group)
            if !groupTags.isEmpty {
                parts.append(groupTags.prefix(2).joined(separator: "/"))
            }
            if !source.isDiscoverOnly, let latency = score?.formattedLatency {
                parts.append(latency)
            }
            map[source.alias] = SiteManagerRowMeta(
                statusTone: tone,
                text: parts.joined(separator: " · "),
                isEmphasizedFailing: false
            )
        }
        return map
    }

    func snapshot(owner: ObjectIdentifier, revision: Int, sources: [SourceSummary],
                  state: SiteReplicaStateFilter, format: SiteReplicaFormatFilter = .all,
                  group: SiteReplicaGroupFilter = .all,
                  smartFilter: SiteReplicaSmartFilter = .all,
                  sortMode: SiteManagerSortMode = .manual,
                  intelligenceRevision: Int = 0,
                  qualityScores: [String: SourceIntelligenceScorer.EffectiveSourceScore] = [:],
                  searchFailingAliases: Set<String> = [],
                  mirrorAliases: Set<String> = [],
                  query: String, pinned: Set<String>,
                  newlyImported: Set<String> = []) -> Snapshot {
        let canCacheByRevision = intelligenceRevision > 0 || (qualityScores.isEmpty && searchFailingAliases.isEmpty && mirrorAliases.isEmpty)
        let newKey = Key(owner: owner, revision: revision, state: state, format: format, group: group,
                         smartFilter: smartFilter, sortMode: sortMode, intelligenceRevision: intelligenceRevision,
                         query: query, pinned: pinned, newlyImported: newlyImported)
        if canCacheByRevision, key == newKey, let value { return value }

        let meta: [String: SiteManagerRowMeta]
        let newMetaKey = RowMetaCacheKey(
            owner: owner,
            revision: revision,
            intelligenceRevision: intelligenceRevision,
            sortMode: sortMode
        )
        if canCacheByRevision, rowMetaKey == newMetaKey {
            meta = cachedRowMeta
        } else {
            meta = Self.buildRowMeta(
                sources: sources,
                scores: qualityScores,
                searchFailingAliases: searchFailingAliases,
                sortMode: sortMode
            )
            if canCacheByRevision {
                rowMetaKey = newMetaKey
                cachedRowMeta = meta
            }
        }

        let allSources = SiteManagerSourceCollection(sources)
        let filtered = allSources.filtering(
            state: state,
            format: format,
            group: group,
            smartFilter: smartFilter,
            query: query,
            qualityScores: qualityScores,
            searchFailingAliases: searchFailingAliases,
            mirrorAliases: mirrorAliases
        )
        var formatCounts: [SourceFormat: Int] = [:]
        for source in allSources.filtering(
            state: state,
            group: group,
            smartFilter: smartFilter,
            query: query,
            qualityScores: qualityScores,
            searchFailingAliases: searchFailingAliases,
            mirrorAliases: mirrorAliases
        ) {
            formatCounts[source.format, default: 0] += 1
        }
        var libraryFormatCounts: [SourceFormat: Int] = [:]
        for source in sources {
            libraryFormatCounts[source.format, default: 0] += 1
        }
        let snapshot = Snapshot(
            filteredSources: filtered,
            sections: filtered.sectionModels(
                pinnedTopIDs: pinned,
                highlightedIDs: newlyImported,
                sortMode: sortMode,
                qualityScores: qualityScores
            ),
            formatCounts: formatCounts,
            libraryFormatCounts: libraryFormatCounts,
            rowMeta: meta
        )
        if canCacheByRevision {
            key = newKey
            value = snapshot
        }
        return snapshot
    }
}
