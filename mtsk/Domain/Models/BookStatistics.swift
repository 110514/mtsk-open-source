import Foundation

/// 书源详情统计的常见指标键（对应 `ruleBookInfo.statistics` 的键名），用于固定展示顺序和中文名称。
enum BookStatisticMetric: String, CaseIterable, Identifiable, Sendable {
    case likes
    case views
    case comments
    case photos

    var id: String { rawValue }

    var title: String {
        switch self {
        case .likes:
            return String(localized: "喜欢数")
        case .views:
            return String(localized: "观看量")
        case .comments:
            return String(localized: "评论数")
        case .photos:
            return String(localized: "图片总数")
        }
    }
}

/// 一项已格式化的统计值，详情页与「数据」标签共用展示语义。
struct BookStatisticItem: Identifiable, Equatable, Sendable {
    let key: String
    let title: String
    let rawValue: String
    let displayValue: String

    var id: String { key }
}

/// 把 `BookDetailModel.statistics` 整理成固定顺序、带名称和格式的展示项。
enum BookStatisticsPresentation {
    static func items(from statistics: [String: String]?) -> [BookStatisticItem] {
        guard let statistics, !statistics.isEmpty else { return [] }
        var items: [BookStatisticItem] = []
        for metric in BookStatisticMetric.allCases {
            guard let raw = trimmed(statistics[metric.rawValue]) else { continue }
            items.append(BookStatisticItem(
                key: metric.rawValue,
                title: metric.title,
                rawValue: raw,
                displayValue: DiscoverMetricRanking.formattedValue(raw)
            ))
        }
        let knownKeys = Set(BookStatisticMetric.allCases.map(\.rawValue))
        for key in statistics.keys.sorted() where !knownKeys.contains(key) {
            guard let raw = trimmed(statistics[key]) else { continue }
            items.append(BookStatisticItem(
                key: key,
                title: key,
                rawValue: raw,
                displayValue: DiscoverMetricRanking.formattedValue(raw)
            ))
        }
        return items
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// 「数据」标签：数值格式与本地排序的纯逻辑，便于单测。
enum DiscoverMetricRanking {
    static func numericValue(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let compact = raw.replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !compact.isEmpty else { return nil }
        return Double(compact)
    }

    /// 千分位显示整数统计；非数值保留原文。
    static func formattedValue(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = numericValue(trimmed), value.rounded() == value, abs(value) < 9.0e15 else {
            return trimmed
        }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: value)) ?? trimmed
    }

    /// 按指定统计键从高到低排序；缺少统计值的排在后面，同值保持原顺序。
    static func sorted(
        items: [SearchBookItem],
        statistics: [String: [String: String]],
        metricKey: String
    ) -> [SearchBookItem] {
        items.enumerated().sorted { lhs, rhs in
            let left = numericValue(statistics[lhs.element.id]?[metricKey])
            let right = numericValue(statistics[rhs.element.id]?[metricKey])
            switch (left, right) {
            case let (left?, right?):
                if left != right { return left > right }
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                break
            }
            return lhs.offset < rhs.offset
        }
        .map(\.element)
    }
}
