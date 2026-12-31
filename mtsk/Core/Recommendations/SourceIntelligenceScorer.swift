import Foundation

/// 书源真实权重评分器（纯 Foundation、零 UI/容器依赖）：
/// - `SourceCred`（0~100）：客观信誉，综合冷启动基线、静态规则完备度、写源人 `weight` 同分微调（0...1）、
///   全链路贝叶斯健康分（正文/目录/详情权重高于搜索）、延迟档位、产出元数据完整率、
///   Pairwise 换源净胜与手动源级好差评。
/// - `UserSourceAffinity`（0~30）：个人亲和，综合近 90 天阅读时长（30 天半衰期对数压缩）、
///   书架在读本数与显式置顶；全局搜索关闭「优先常用书源」时强制归零。
/// - `EffectiveSourceScore`：输出显式优先层级与镜像折叠后的综合排序值，
///   同时服务推荐采样/去重胜者、换源列表、搜索同书多源、全局搜索并发排队与书源管理页质量排序。
enum SourceIntelligenceScorer {
    static let defaultFlagThreshold = 5
    static let fastThresholdMs = 1_200
    static let slowThresholdMs = 4_000
    static let mirrorFoldMultiplier = 0.4
    static let coldStartBaseline = 50.0
    static let affinityCap = 30.0
    static let affinityHalfLifeDays = 30.0

    struct CredInput: Equatable, Sendable {
        let alias: String
        var rawWeight: Int = 0
        /// 静态规则完备度先验（0~10，可由 `staticPriorScore(...)` 计算）。
        var staticMetadataScore: Double = 0
        var searchConsecutiveFailures: Int = 0
        var searchSuccessCount: Int = 0
        var searchFailureCount: Int = 0
        var detailSuccess: Int = 0
        var detailFailure: Int = 0
        var catalogSuccess: Int = 0
        var catalogFailure: Int = 0
        var contentSuccess: Int = 0
        var contentFailure: Int = 0
        var latencyMs: Int? = nil
        var coverRate: Double? = nil
        var introRate: Double? = nil
        var categoryRate: Double? = nil
        var metadataSamples: Int = 0
        var switchWins: Int = 0
        var switchLosses: Int = 0
        var manualSourceScore: Int = 0
    }

    struct AffinityInput: Equatable, Sendable {
        var durationSeconds90d: Int = 0
        var daysSinceLastRead: Double? = nil
        var bookshelfCount: Int = 0
        var usageCount: Int = 0
        var isPinnedTop: Bool = false
    }

    enum SpeedTier: Int, Equatable, Sendable {
        case fast = 0
        case normal = 1
        case slow = 2

        var shortLabel: String {
            switch self {
            case .fast: return "快"
            case .normal: return "中"
            case .slow: return "慢"
            }
        }
    }

    struct EffectiveSourceScore: Equatable, Sendable {
        /// 显式优先层级：2=显式置顶，1=本机已确认手排（按场景启用），0=常规评分池。
        let priorityTier: Int
        /// 客观信誉分（0~100）。
        let sourceCred: Double
        /// 个人亲和分（0~30；关闭时为 0）。
        let userAffinity: Double
        /// 镜像折叠系数（代表源 1.0，其余同组源 0.4）。
        let mirrorMultiplier: Double
        /// 综合分（含镜像折叠）。
        let totalScore: Double
        let isDead: Bool
        let hasHealthSample: Bool
        let speedTier: SpeedTier
        /// 最近实测平均响应耗时（毫秒，无样本时为 nil）。
        let latencyMs: Int?
        let rawWeight: Int
        let alias: String

        var roundedCred: Int { Int(sourceCred.rounded()) }

        var formattedLatency: String? {
            guard let latencyMs, latencyMs > 0 else { return nil }
            if latencyMs >= 1_000 {
                return String(format: "%.1fs", Double(latencyMs) / 1_000.0)
            }
            return "\(latencyMs)ms"
        }
    }

    /// 延迟档位（与 `SourceLatencyPolicy` 阈值一致）。
    static func speedTier(for latencyMs: Int?) -> SpeedTier {
        guard let latencyMs, latencyMs > 0 else { return .normal }
        if latencyMs <= fastThresholdMs { return .fast }
        if latencyMs > slowThresholdMs { return .slow }
        return .normal
    }

    /// 静态规则完备度先验（0~10）：仅依赖 `SourceSummary.Metadata` 可选字段，零 JSON 解码开销。
    static func staticPriorScore(
        hasCoverRule: Bool?,
        hasIntroRule: Bool?,
        hasCategoryRule: Bool?,
        supportsDiscover: Bool,
        supportsParagraphReviews: Bool?,
        hasDiscoverData: Bool?
    ) -> Double {
        var score = 0.0
        if hasCoverRule == true { score += 2.0 }
        if hasIntroRule == true { score += 2.0 }
        if hasCategoryRule == true { score += 1.5 }
        if supportsDiscover { score += 2.0 }
        if supportsParagraphReviews == true { score += 1.5 }
        if hasDiscoverData == true { score += 1.0 }
        return min(10.0, score)
    }

    /// 写源人自填 `weight` 压缩为 `0...1` 的同分决胜微调（阻断 `9999` 霸榜）。
    static func normalizedWeightTieBreaker(_ rawWeight: Int) -> Double {
        guard rawWeight > 0 else { return 0 }
        return min(1.0, log1p(Double(rawWeight)) / log1p(10_000.0))
    }

    /// 兼容旧 `SourceHealthScore.score` 的 0...1 健康分计算（消除两套重复公式）。
    static func healthScore01(
        consecutiveFailures: Int,
        successRate: Double?,
        sampleCount: Int,
        latencyMs: Int?
    ) -> Double {
        var value = 0.5
        if let successRate, sampleCount >= 3 {
            let confidence = min(1.0, Double(sampleCount) / 10.0)
            value = 0.5 + (successRate - 0.5) * confidence
        }
        value -= min(0.5, Double(max(consecutiveFailures, 0)) * 0.12)
        switch speedTier(for: latencyMs) {
        case .fast: value += 0.1
        case .normal: break
        case .slow: value -= 0.15
        }
        return min(1.0, max(0.0, value))
    }

    /// 贝叶斯平滑成功率（先验均值 0.5，伪样本数 `priorStrength`）。
    private static func bayesianRate(success: Int, failure: Int, priorStrength: Double = 4.0) -> Double {
        let s = Double(max(0, success))
        let f = Double(max(0, failure))
        return (s + 0.5 * priorStrength) / (s + f + priorStrength)
    }

    /// 计算客观信誉分 `SourceCred`（0~100）。
    static func sourceCred(
        from input: CredInput,
        flagThreshold: Int = defaultFlagThreshold
    ) -> (score: Double, isDead: Bool, hasSample: Bool) {
        let searchTotal = input.searchSuccessCount + input.searchFailureCount
        let detailTotal = input.detailSuccess + input.detailFailure
        let catalogTotal = input.catalogSuccess + input.catalogFailure
        let contentTotal = input.contentSuccess + input.contentFailure
        let totalSamples = searchTotal + detailTotal + catalogTotal + contentTotal
        let hasSample = totalSamples > 0 || input.searchConsecutiveFailures > 0 || input.metadataSamples > 0

        let isDead = input.searchConsecutiveFailures >= flagThreshold
        var score = coldStartBaseline
        score += min(10.0, max(0.0, input.staticMetadataScore))
        score += normalizedWeightTieBreaker(input.rawWeight)

        // 全链路贝叶斯健康分：正文(10) > 目录(7) > 详情(5) > 搜索(4)，总跨度约 -26...+26。
        let searchDelta = (bayesianRate(success: input.searchSuccessCount, failure: input.searchFailureCount) - 0.5) * 8.0
        let detailDelta = (bayesianRate(success: input.detailSuccess, failure: input.detailFailure, priorStrength: 3.0) - 0.5) * 10.0
        let catalogDelta = (bayesianRate(success: input.catalogSuccess, failure: input.catalogFailure, priorStrength: 3.0) - 0.5) * 14.0
        let contentDelta = (bayesianRate(success: input.contentSuccess, failure: input.contentFailure, priorStrength: 3.0) - 0.5) * 20.0
        score += searchDelta + detailDelta + catalogDelta + contentDelta

        // 连续搜索失败为最新证据，达阈值强降权。
        if input.searchConsecutiveFailures > 0 {
            score -= min(28.0, Double(input.searchConsecutiveFailures) * 4.5)
        }
        if isDead {
            score -= 10.0
        }

        // 延迟速度档修正。
        switch speedTier(for: input.latencyMs) {
        case .fast: score += 8.0
        case .normal: break
        case .slow: score -= 10.0
        }

        // 搜索产出元数据完整率（封面/简介/分类，封顶 +8 / -4）。
        if input.metadataSamples > 0 {
            let cover = input.coverRate ?? 0.5
            let intro = input.introRate ?? 0.5
            let category = input.categoryRate ?? 0.5
            let weighted = cover * 0.45 + intro * 0.35 + category * 0.20
            let confidence = min(1.0, Double(input.metadataSamples) / 5.0)
            score += (weighted - 0.5) * 16.0 * confidence
        }

        // Pairwise 换源净胜（平滑压缩，封顶 ±8）。
        let netSwitch = input.switchWins - input.switchLosses
        if netSwitch != 0 {
            let magnitude = min(8.0, log1p(Double(abs(netSwitch))) * 3.5)
            score += netSwitch > 0 ? magnitude : -magnitude
        }

        // 用户源级好差评（温和叠加，封顶 ±10；单书好差评仍由调用方最高优先处理）。
        if input.manualSourceScore != 0 {
            score += Double(max(-5, min(5, input.manualSourceScore))) * 2.0
        }

        let clamped = min(100.0, max(0.0, score))
        return (clamped, isDead, hasSample)
    }

    /// 计算个人亲和分 `UserSourceAffinity`（0~30）。关闭时强制返回 0。
    static func userAffinity(from input: AffinityInput, enabled: Bool) -> Double {
        guard enabled else { return 0 }
        var score = 0.0
        if input.durationSeconds90d > 0 {
            let minutes = Double(input.durationSeconds90d) / 60.0
            let decay: Double
            if let days = input.daysSinceLastRead, days >= 0 {
                decay = exp(-days / affinityHalfLifeDays)
            } else {
                decay = 0.6
            }
            score += min(16.0, log1p(minutes) * 2.8) * decay
        } else if input.usageCount > 0 {
            let decay: Double
            if let days = input.daysSinceLastRead, days >= 0 {
                decay = exp(-days / affinityHalfLifeDays)
            } else {
                decay = 0.7
            }
            score += min(8.0, log1p(Double(input.usageCount)) * 2.6) * decay
        }
        if input.bookshelfCount > 0 {
            score += min(8.0, log1p(Double(input.bookshelfCount)) * 3.8)
        }
        if input.isPinnedTop {
            score += 6.0
        }
        return min(affinityCap, max(0.0, score))
    }

    /// 合成 `EffectiveSourceScore`。
    static func effectiveScore(
        credInput: CredInput,
        affinityInput: AffinityInput = AffinityInput(),
        affinityEnabled: Bool = true,
        isConfirmedManualOrder: Bool = false,
        useConfirmedManualTier: Bool = false,
        mirrorFolded: Bool = false,
        flagThreshold: Int = defaultFlagThreshold
    ) -> EffectiveSourceScore {
        let cred = sourceCred(from: credInput, flagThreshold: flagThreshold)
        let affinity = userAffinity(from: affinityInput, enabled: affinityEnabled)
        let tier: Int
        if affinityInput.isPinnedTop && affinityEnabled {
            tier = 2
        } else if isConfirmedManualOrder && useConfirmedManualTier {
            tier = 1
        } else {
            tier = 0
        }
        let multiplier = mirrorFolded ? mirrorFoldMultiplier : 1.0
        return EffectiveSourceScore(
            priorityTier: tier,
            sourceCred: cred.score,
            userAffinity: affinity,
            mirrorMultiplier: multiplier,
            totalScore: (cred.score + affinity) * multiplier,
            isDead: cred.isDead,
            hasHealthSample: cred.hasSample,
            speedTier: speedTier(for: credInput.latencyMs),
            latencyMs: credInput.latencyMs.flatMap { $0 > 0 ? $0 : nil },
            rawWeight: credInput.rawWeight,
            alias: credInput.alias
        )
    }

    /// 同镜像组折叠：每组仅 `sourceCred` 最高的代表保留 1.0，其余成员返回 `mirrorFoldMultiplier`（0.4）。
    static func mirrorMultipliers(
        credByAlias: [String: Double],
        mirrorGroups: [[String]]
    ) -> [String: Double] {
        var result: [String: Double] = [:]
        for group in mirrorGroups where group.count >= 2 {
            let representative = group.max { lhs, rhs in
                let lc = credByAlias[lhs] ?? coldStartBaseline
                let rc = credByAlias[rhs] ?? coldStartBaseline
                if lc != rc { return lc < rc }
                return lhs > rhs
            }
            for alias in group where alias != representative {
                result[alias] = mirrorFoldMultiplier
            }
        }
        return result
    }

    /// 比较两个 `EffectiveSourceScore`（用于降序排列：`lhs` 应排在 `rhs` 前则返回 true）。
    static func isPreferred(_ lhs: EffectiveSourceScore, over rhs: EffectiveSourceScore) -> Bool {
        if lhs.isDead != rhs.isDead { return !lhs.isDead }
        if lhs.priorityTier != rhs.priorityTier { return lhs.priorityTier > rhs.priorityTier }
        if abs(lhs.totalScore - rhs.totalScore) > 0.001 { return lhs.totalScore > rhs.totalScore }
        if lhs.speedTier != rhs.speedTier { return lhs.speedTier.rawValue < rhs.speedTier.rawValue }
        if lhs.rawWeight != rhs.rawWeight { return lhs.rawWeight > rhs.rawWeight }
        return lhs.alias.localizedStandardCompare(rhs.alias) == .orderedAscending
    }
}
