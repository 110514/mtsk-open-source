//
//  SQLiteSourceRepository+Prioritization.swift
//  mtsk
//
//  PR-13（2026-09-23 结构债清偿）：自 SQLiteSourceRepository.swift 迁出的 extension 成员。
//  迁移为纯搬移 + lint 整形（private → internal 以跨文件可达），语义零改动。
//

import Foundation
extension SQLiteSourceRepository {
    static func prioritizeExecutionSources(_ sources: [StoredSource]) -> [StoredSource] {
        guard sources.count > 1 else {
            return sources
        }

        var bestByGroup: [String: StoredSource] = [:]
        for source in sources {
            let groupKey = executionGroupKey(for: source)
            if let existing = bestByGroup[groupKey] {
                if isPreferredExecutionSource(source, over: existing) {
                    bestByGroup[groupKey] = source
                }
            } else {
                bestByGroup[groupKey] = source
            }
        }

        return bestByGroup.values.sorted { lhs, rhs in
            isPreferredExecutionSource(lhs, over: rhs)
        }
    }

    static func preferredExecutionSource(
        for source: StoredSource,
        within candidates: [StoredSource]
    ) -> StoredSource {
        let groupKey = executionGroupKey(for: source)
        let siblings = candidates.filter { executionGroupKey(for: $0) == groupKey }
        guard !siblings.isEmpty else {
            return source
        }
        return siblings.sorted { lhs, rhs in
            isPreferredExecutionSource(lhs, over: rhs)
        }.first ?? source
    }

    static func isPreferredExecutionSource(_ lhs: StoredSource, over rhs: StoredSource) -> Bool {
        let lhsQuality = chapterListQualityScore(lhs.normalized.chapterList)
        let rhsQuality = chapterListQualityScore(rhs.normalized.chapterList)
        if lhsQuality != rhsQuality {
            return lhsQuality > rhsQuality
        }

        if lhs.normalized.weight != rhs.normalized.weight {
            return lhs.normalized.weight > rhs.normalized.weight
        }

        if lhs.updatedAt != rhs.updatedAt {
            return lhs.updatedAt > rhs.updatedAt
        }

        return lhs.alias.localizedStandardCompare(rhs.alias) == .orderedAscending
    }

    static func executionGroupKey(for source: StoredSource) -> String {
        executionGroupKey(alias: source.alias, sourceName: source.source.sourceName, sourceUrl: source.source.sourceUrl)
    }

    static func executionGroupKey(alias: String, sourceName: String, sourceUrl: String) -> String {
        SourceExecutionGrouping.groupKey(alias: alias, sourceName: sourceName, sourceUrl: sourceUrl)
    }

    static func normalizedExecutionName(_ value: String) -> String {
        SourceExecutionGrouping.normalizedName(value)
    }

    static func executionHostFamily(from urlString: String) -> String {
        SourceExecutionGrouping.hostFamily(from: urlString)
    }

    static func chapterListQualityScore(_ action: NormalizedSourceAction) -> Int {
        chapterListQualityScore(list: action.list, url: action.url, nextPageUrl: action.nextPageUrl, requestInfo: action.requestInfo)
    }

    static func chapterListQualityScore(list rawList: String?, url rawURL: String?, nextPageUrl rawNextPage: String?, requestInfo rawRequestInfo: String?) -> Int {
        let list = normalizedExpression(rawList)
        let chapterURL = normalizedExpression(rawURL)
        let nextPage = normalizedExpression(rawNextPage)
        let requestInfo = normalizedExpression(rawRequestInfo)

        var score = 0

        if list.contains("chapter") {
            score += 40
        }
        if list.contains("id='list'") || list.contains("id=\"list\"") {
            score += 12
        }
        if list.contains("(//ul)[2]") {
            score -= 70
        }

        if chapterURL == "//@href" || chapterURL == "/@href" {
            score -= 25
        } else if chapterURL.contains("//a/@href") || chapterURL.contains("/a/@href") {
            score += 16
        } else if chapterURL.contains("@href") {
            score += 4
        }

        if nextPage.contains("下一页") {
            score += 4
        }
        if requestInfo.contains("%@page")
            || requestInfo.contains("{{page}}")
            || requestInfo.contains("{page}") {
            score += 8
        }

        return score
    }

    static func normalizedExpression(_ value: String?) -> String {
        (value ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
    }

    /// 从 StoredSource 提取 customOrder 整数值（对标安卓 BookSource.customOrder）
    static func extractCustomOrder(from source: StoredSource) -> Int {
        // 优先从 LegadoBookSource.customOrder (SourceScalar?) 提取
        if let legadoCustomOrder = source.source.legadoSource?.customOrder?.intValue {
            return legadoCustomOrder
        }
        if let normalizedLegadoCustomOrder = source.normalized.legadoSource?.customOrder?.intValue {
            return normalizedLegadoCustomOrder
        }
        // 从 rawJSON 回退提取
        let raw = source.rawJSON
        guard !raw.isEmpty,
           let data = raw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return 0
        }
        if let order = json["customOrder"] as? Int { return order }
        if let orderStr = json["customOrder"] as? String { return Int(orderStr) ?? 0 }
        if let legado = json["legadoSource"] as? [String: Any] {
            if let order = legado["customOrder"] as? Int { return order }
            if let orderStr = legado["customOrder"] as? String { return Int(orderStr) ?? 0 }
        }
        return 0
    }
}
