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
    /// 手动排序值（`sources.custom_order` 列，升序）。旧数据/未排序为 0，
    /// 展示层以权重降序、名称升序兜底，保持升级前显示不变。
    var customOrder: Int
    let importedAt: Date
    let updatedAt: Date
    let metadata: Metadata

    var sourceType: String { metadata.sourceType }
    var format: SourceFormat { SourceFormat(rawValue: metadata.format) ?? .legado }
    var isDiscoverEligible: Bool { isEnabled && metadata.supportsDiscover }
    /// 仅含发现/榜单入口而缺少正文阅读规则的书源（只适合找书，不能直接看正文）。
    var isDiscoverOnly: Bool { metadata.supportsDiscover && metadata.supportsContent == false }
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
        /// 静态规则完备度先验（全部 Optional，旧库 `list_metadata` 缺键解码为 nil）。
        let hasCoverRule: Bool?
        let hasIntroRule: Bool?
        let hasCategoryRule: Bool?
        let supportsParagraphReviews: Bool?
        let hasDiscoverData: Bool?
        /// 是否具备正文阅读规则（Optional，旧库 `list_metadata` 缺键解码为 nil，待后台按需补齐）。
        let supportsContent: Bool?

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
            let searchAction = stored.normalized.searchBook
            let detailAction = stored.normalized.bookDetail
            let infoRule = stored.normalized.legadoSource?.ruleBookInfo
            hasCoverRule = Self.hasRule(searchAction.cover, detailAction.cover, infoRule?.coverUrl)
            hasIntroRule = Self.hasRule(searchAction.desc, detailAction.desc, infoRule?.intro)
            hasCategoryRule = Self.hasRule(searchAction.cat, detailAction.cat, infoRule?.kind)
            let reviewURL = stored.normalized.legadoSource?.ruleReview?.reviewUrl
            let hasXBSReview = Self.hasRule(
                stored.normalized.chapterContent.moreKeys["paragraphReview"],
                stored.normalized.chapterContent.moreKeys["reviewUrl"]
            )
            supportsParagraphReviews = Self.hasRule(reviewURL) || hasXBSReview
            hasDiscoverData = !(stored.normalized.legadoSource?.discoverData?.isEmpty ?? true)
            supportsContent = Self.detectSupportsContent(stored)
        }

        private static func detectSupportsContent(_ stored: StoredSource) -> Bool {
            let legado = stored.source.legadoSource
            // 单文件 JS 书源导入时会剥离 `ruleContent`，正文能力取决于 `mainJs` 是否定义 `getContent`。
            if let legado, legado.isJsSource {
                return legado.mainJs?.contains("getContent") == true
            }

            let media = stored.normalized.sourceType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let normalizedContent = stored.normalized.chapterContent
            let rawContent = stored.source.chapterContent
            let legadoContent = legado?.ruleContent
            let hasContentExtraction = Self.hasRule(
                normalizedContent.content,
                normalizedContent.jsParser,
                rawContent.content,
                rawContent.jsParser,
                legadoContent?.content,
                legadoContent?.contentBatch,
                legadoContent?.webJs,
                legadoContent?.sourceRegex,
                legadoContent?.subContent,
                legadoContent?.callBackJs
            )
            if hasContentExtraction { return true }

            // 音视频源允许正文规则为空（直接播放章节地址），只要有目录或正文请求规则即视为可阅读/播放。
            if media == "audio" || media == "video" {
                let toc = stored.normalized.chapterList
                return Self.hasRule(
                    toc.list,
                    toc.jsParser,
                    toc.requestInfo,
                    legado?.ruleToc?.chapterList,
                    legado?.ruleToc?.chapterUrl,
                    normalizedContent.requestInfo,
                    rawContent.requestInfo
                )
            }
            // 香色源若配置了正文请求模板也保守视为可读，避免误标。
            if legado == nil {
                return Self.hasRule(normalizedContent.requestInfo, rawContent.requestInfo)
            }
            return false
        }

        init(
            sourceType: String,
            format: String,
            lastModifyTime: String?,
            hasCopyrightNotice: Bool,
            supportsDiscover: Bool,
            discoverRequiresWebView: Bool? = nil,
            hasCoverRule: Bool? = nil,
            hasIntroRule: Bool? = nil,
            hasCategoryRule: Bool? = nil,
            supportsParagraphReviews: Bool? = nil,
            hasDiscoverData: Bool? = nil,
            supportsContent: Bool? = nil
        ) {
            self.sourceType = sourceType
            self.format = format
            self.lastModifyTime = lastModifyTime
            self.hasCopyrightNotice = hasCopyrightNotice
            self.supportsDiscover = supportsDiscover
            self.discoverRequiresWebView = discoverRequiresWebView
            self.hasCoverRule = hasCoverRule
            self.hasIntroRule = hasIntroRule
            self.hasCategoryRule = hasCategoryRule
            self.supportsParagraphReviews = supportsParagraphReviews
            self.hasDiscoverData = hasDiscoverData
            self.supportsContent = supportsContent
        }

        private static func hasRule(_ values: String?...) -> Bool {
            values.contains { value in
                guard let value else { return false }
                return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
    }

    /// 单参数重载必须保留：`customOrder` 若写成默认参数，`map(SourceSummary.init)`
    /// 这类函数引用只会得到 `(StoredSource, Int) -> SourceSummary`，无法匹配 `(StoredSource) -> SourceSummary`。
    init(_ stored: StoredSource) {
        self.init(stored, customOrder: 0)
    }

    init(_ stored: StoredSource, customOrder: Int) {
        self.init(alias: stored.alias, name: stored.source.sourceName, sourceURL: stored.source.sourceUrl,
                  group: stored.source.sourceGroup?.trimmingCharacters(in: .whitespacesAndNewlines),
                  isEnabled: stored.normalized.isEnabled, weight: stored.normalized.weight,
                  customOrder: customOrder,
                  importedAt: stored.importedAt, updatedAt: stored.updatedAt, metadata: Metadata(stored))
    }

    init(alias: String, name: String, sourceURL: String, group: String?, isEnabled: Bool,
         weight: Int, customOrder: Int = 0, importedAt: Date, updatedAt: Date, metadata: Metadata) {
        self.alias = alias
        self.name = name
        self.sourceURL = sourceURL
        self.group = group?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.isEnabled = isEnabled
        self.weight = weight
        self.customOrder = customOrder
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
