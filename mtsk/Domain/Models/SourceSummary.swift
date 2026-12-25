import Foundation

/// List data only. Rules and original JSON are loaded separately for an action.
struct SourceSummary: Identifiable, Equatable, Sendable {
    var id: String { alias }
    var bookSourceUrl: String { sourceURL }
    let alias: String
    let name: String
    let sourceURL: String
    let group: String?
    var isEnabled: Bool
    let weight: Int
    let importedAt: Date
    let updatedAt: Date
    let metadata: Metadata

    var sourceType: String { metadata.sourceType }
    var format: SourceFormat { SourceFormat(rawValue: metadata.format) ?? .legado }
    var isDiscoverEligible: Bool { isEnabled && metadata.supportsDiscover }
    /// 发现页动作是否需要 WebView（旧库未写入该字段时为 `nil`，调用方在解码后兜底校验）。
    var discoverRequiresWebView: Bool? { metadata.discoverRequiresWebView }
    var lastModifyTime: String? { metadata.lastModifyTime }
    var hasCopyrightNotice: Bool { metadata.hasCopyrightNotice }

    /// Persisted alongside the existing scalar columns. No scripts or rule strings.
    struct Metadata: Codable, Equatable, Sendable {
        let sourceType: String
        let format: String
        let lastModifyTime: String?
        let hasCopyrightNotice: Bool
        let supportsDiscover: Bool
        /// 必须为 Optional：旧库 `list_metadata` JSON 不含此键时解码仍须成功。
        let discoverRequiresWebView: Bool?

        static func bookWorldActionRequiresWebView(_ action: NormalizedSourceAction) -> Bool {
            let normalized = [
                action.requestInfo,
                action.jsParser ?? "",
                action.list ?? ""
            ]
            .joined(separator: "\n")
            .lowercased()
            return normalized.contains("webview")
                || normalized.contains("usewebview")
                || normalized.contains("webjs")
        }

        init(_ stored: StoredSource) {
            sourceType = stored.normalized.sourceType
            format = stored.format.rawValue
            lastModifyTime = stored.source.lastModifyTime
            let description = stored.source.bookDetail.desc ?? ""
            hasCopyrightNotice = description.contains("©") || description.contains("版权")
            if let legado = stored.source.legadoSource {
                supportsDiscover = legado.isEnabled && legado.isExploreEnabled
                    && legado.exploreUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            } else {
                supportsDiscover = !stored.normalized.bookWorld.isEmpty
            }
            discoverRequiresWebView = stored.normalized.bookWorld.values.contains(where: Self.bookWorldActionRequiresWebView)
        }
    }

    init(_ stored: StoredSource) {
        self.init(alias: stored.alias, name: stored.source.sourceName, sourceURL: stored.source.sourceUrl,
                  group: stored.source.sourceGroup?.trimmingCharacters(in: .whitespacesAndNewlines),
                  isEnabled: stored.normalized.isEnabled, weight: stored.normalized.weight,
                  importedAt: stored.importedAt, updatedAt: stored.updatedAt, metadata: Metadata(stored))
    }

    init(alias: String, name: String, sourceURL: String, group: String?, isEnabled: Bool,
         weight: Int, importedAt: Date, updatedAt: Date, metadata: Metadata) {
        self.alias = alias
        self.name = name
        self.sourceURL = sourceURL
        self.group = group?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.isEnabled = isEnabled
        self.weight = weight
        self.importedAt = importedAt
        self.updatedAt = updatedAt
        self.metadata = metadata
    }
}

/// 书源执行同站分组键（纯字符串规则，供仓储排序与发现页自动换源共用）。
enum SourceExecutionGrouping {
    static func groupKey(alias: String, sourceName: String, sourceUrl: String) -> String {
        let nameKey = normalizedName(sourceName)
        let hostKey = hostFamily(from: sourceUrl)

        if !nameKey.isEmpty, !hostKey.isEmpty {
            return "\(nameKey)|\(hostKey)"
        }
        if !nameKey.isEmpty {
            return nameKey
        }
        if !hostKey.isEmpty {
            return hostKey
        }
        return alias.lowercased()
    }

    static func normalizedName(_ value: String) -> String {
        var normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
        normalized = normalized.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
        normalized = normalized.replacingOccurrences(
            of: "[^\\p{L}\\p{N}\\p{Han}]+", with: "", options: .regularExpression
        )

        if normalized.range(of: "\\p{Han}", options: .regularExpression) != nil {
            normalized = normalized.replacingOccurrences(of: "^[a-z0-9]{1,2}", with: "", options: .regularExpression)
            normalized = normalized.replacingOccurrences(of: "[a-z0-9]{1,2}$", with: "", options: .regularExpression)
        }
        return normalized
    }

    static func hostFamily(from urlString: String) -> String {
        guard let host = URLComponents(string: urlString)?.host?.lowercased(), !host.isEmpty else {
            return ""
        }

        var normalizedHost = host
        let prefixes = ["www.", "m.", "wap."]
        var stripped = true
        while stripped {
            stripped = false
            for prefix in prefixes where normalizedHost.hasPrefix(prefix) {
                normalizedHost.removeFirst(prefix.count)
                stripped = true
            }
        }

        let segments = normalizedHost.split(separator: ".")
        if segments.count >= 2 {
            return segments.suffix(2).joined(separator: ".")
        }
        return normalizedHost
    }
}
