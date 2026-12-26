//
//  RuntimeModels.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation

enum HTTPMethod: String, Codable {
    case get = "GET"
    case post = "POST"
    case head = "HEAD"
}

enum RuntimeEngine: String, Codable, Sendable {
    case http
    case webView
}

enum DiscoverMode: String, Codable, Hashable {
    case category
    case ranking

    var title: String {
        switch self {
        case .category:
            return "分类"
        case .ranking:
            return "榜单"
        }
    }
}

enum DiscoverFilterGroup: String, Codable, Hashable {
    case category
    case ranking
    /// 发现页「数据」标签：书籍按详情统计指标排行，不进分类/榜单。
    case data
}

struct DiscoverFilterEntry: Identifiable, Codable, Hashable {
    let id: String
    let label: String
    let actionKey: String
    let filterKey: String?
    let filterValue: String?
    let group: DiscoverFilterGroup
    let additionalFilters: [String: String]
    /// 数据入口对应的统计键（匹配 `ruleBookInfo.statistics`）；普通分类/榜单为 nil。
    let metricKey: String?
    /// 列表接口不支持该指标排序时，取回列表后按统计值在本地从高到低排列。
    let localSort: Bool?
    /// 本地排序只取候选列表前 N 部；nil 表示整页。
    let candidateLimit: Int?
    /// 数据入口的补充说明，显示在数据页。
    let metricNote: String?

    init(
        id: String,
        label: String,
        actionKey: String,
        filterKey: String?,
        filterValue: String?,
        group: DiscoverFilterGroup,
        additionalFilters: [String: String] = [:],
        metricKey: String? = nil,
        localSort: Bool? = nil,
        candidateLimit: Int? = nil,
        metricNote: String? = nil
    ) {
        self.id = id
        self.label = label
        self.actionKey = actionKey
        self.filterKey = filterKey
        self.filterValue = filterValue
        self.group = group
        self.additionalFilters = additionalFilters
        self.metricKey = metricKey
        self.localSort = localSort
        self.candidateLimit = candidateLimit
        self.metricNote = metricNote
    }
}

struct DiscoverSourceResolution: Codable, Hashable {
    let originalSource: String
    let activeSource: String
    let fallbackApplied: Bool
}

enum BookWorldParseFailureKind: String, Codable, Hashable {
    case emptyConfirmed
    case invalidXPathPredicate
    case jsonRuleMismatch
    case apiRejected
    case emptyNodes
    case unsupportedRule
    case weakFallbackOnly

    var isStructuralFailure: Bool {
        switch self {
        case .invalidXPathPredicate, .jsonRuleMismatch, .emptyNodes, .unsupportedRule:
            return true
        case .emptyConfirmed, .weakFallbackOnly, .apiRejected:
            return false
        }
    }
}

struct BookWorldParseDiagnostics: Codable, Hashable {
    let parseFailureKind: BookWorldParseFailureKind?
    let nodes: Int
    let parsedNameCount: Int
    let parsedDetailURLCount: Int
    let fallbackDetailURLCount: Int
    let droppedNodeCount: Int
    let items: Int
    let ruleSource: String

    var isWeakFallbackOnly: Bool {
        items > 0 && items < 5 && fallbackDetailURLCount == items
    }

    var shouldPersistHideEmptyEntry: Bool {
        parseFailureKind == .emptyConfirmed
    }

    var isStructuralFailure: Bool {
        parseFailureKind?.isStructuralFailure ?? false
    }

    var blocksAutomaticPagination: Bool {
        isWeakFallbackOnly || parseFailureKind == .weakFallbackOnly
    }
}

struct FetchSourceBookWorldOutput: Hashable {
    let items: [SearchBookItem]
    let report: SourceRunReport
    let activeSourceAlias: String
    let fallbackTrace: [String]
    let sourceResolution: DiscoverSourceResolution
    let bookWorldParseDiagnostics: BookWorldParseDiagnostics?
}

struct DiscoverFilterParser {
    static func entries(for source: NormalizedBookSource) -> [DiscoverFilterEntry] {
        source.bookWorld.keys.sorted().flatMap { actionKey -> [DiscoverFilterEntry] in
            guard let action = source.bookWorld[actionKey] else { return [] }
            return entries(actionKey: actionKey, action: action)
        }
    }

    static func pickDefaultEntry(
        in source: NormalizedBookSource,
        preferredGroup: DiscoverFilterGroup?
    ) -> DiscoverFilterEntry? {
        let entries = entries(for: source)
        guard !entries.isEmpty else { return nil }
        if let preferredGroup {
            return entries.first { $0.group == preferredGroup } ?? entries.first
        }
        return entries.first
    }

    static func entries(actionKey: String, action: NormalizedSourceAction) -> [DiscoverFilterEntry] {
        let raw = action.moreKeys["requestFilters"] ?? ""
        let displayLabel = action.moreKeys["legadoDisplayName"] ?? actionKey
        let actionGroup = classifyGroup(label: displayLabel, filterKey: nil, filterValue: nil, filters: [:])
        let parsed = parse(raw: raw, actionKey: actionKey).map { entry in
            DiscoverFilterEntry(
                id: entry.id,
                label: entry.label,
                actionKey: entry.actionKey,
                filterKey: entry.filterKey,
                filterValue: entry.filterValue,
                group: actionGroup,
                additionalFilters: entry.additionalFilters
            )
        }
        if !parsed.isEmpty {
            return deduplicated(parsed)
        }

        let fallbackValue = standaloneFilterValue(raw)
        let fallbackGroup = classifyGroup(label: displayLabel, filterKey: nil, filterValue: fallbackValue, filters: [:])
        return [
            DiscoverFilterEntry(
                id: "\(actionKey)|\(displayLabel)|\(fallbackValue ?? "")",
                label: displayLabel,
                actionKey: actionKey,
                filterKey: nil,
                filterValue: fallbackValue,
                group: fallbackGroup
            )
        ]
    }

    private static func parse(raw: String, actionKey: String) -> [DiscoverFilterEntry] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }

        if let jsonEntries = parseJSONStyleFilters(normalized, actionKey: actionKey), !jsonEntries.isEmpty {
            return jsonEntries
        }

        if let textEntries = parseLineStyleFilters(normalized, actionKey: actionKey), !textEntries.isEmpty {
            return textEntries
        }

        return []
    }

    private static func parseJSONStyleFilters(_ raw: String, actionKey: String) -> [DiscoverFilterEntry]? {
        guard let first = raw.first, first == "[" || first == "{" else { return nil }
        guard let json = decodeLooseJSON(raw) else {
            return nil
        }

        if let array = json as? [Any] {
            return parseJSONArrayFilters(array, actionKey: actionKey)
        }
        if let dictionary = json as? [String: Any] {
            return parseJSONObjectFilters(dictionary, actionKey: actionKey)
        }
        return nil
    }

    private static func decodeLooseJSON(_ raw: String) -> Any? {
        if let data = raw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data, options: []) {
            return json
        }

        var relaxed = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // 兼容常见书源写法：requestFilters 用单引号包裹对象/数组键值。
        if let singleQuoteRegex = try? NSRegularExpression(pattern: "'([^'\\\\]*(?:\\\\.[^'\\\\]*)*)'") {
            let ns = relaxed as NSString
            let matches = singleQuoteRegex.matches(in: relaxed, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                guard match.numberOfRanges == 2 else { continue }
                let quoted = ns.substring(with: match.range(at: 1))
                    .replacingOccurrences(of: "\"", with: "\\\"")
                relaxed = (relaxed as NSString).replacingCharacters(in: match.range, with: "\"\(quoted)\"")
            }
        }

        // 去掉末尾多余逗号，避免 `[...,]` / `{...,}` 导致解析失败。
        if let trailingCommaRegex = try? NSRegularExpression(pattern: ",\\s*([}\\]])") {
            relaxed = trailingCommaRegex.stringByReplacingMatches(
                in: relaxed,
                range: NSRange(location: 0, length: (relaxed as NSString).length),
                withTemplate: "$1"
            )
        }

        guard let data = relaxed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return nil
        }
        return json
    }

    private static func parseJSONArrayFilters(_ array: [Any], actionKey: String) -> [DiscoverFilterEntry] {
        struct ParsedGroup {
            let key: String?
            let title: String?
            let items: [(label: String, value: String, extra: [String: String])]
        }

        var groups: [ParsedGroup] = []
        var index = 0
        for element in array {
            guard let object = element as? [String: Any] else { continue }
            let key = valueString(object["key"]) ?? valueString(object["name"]) ?? valueString(object["field"])
            let title = valueString(object["title"]) ?? valueString(object["label"])
            let rawItems = object["items"] as? [Any] ?? object["list"] as? [Any] ?? object["children"] as? [Any] ?? []
            var parsedItems: [(label: String, value: String, extra: [String: String])] = []

            if rawItems.isEmpty {
                let label = (title ?? key ?? "筛选\(index + 1)").trimmingCharacters(in: .whitespacesAndNewlines)
                if !label.isEmpty {
                    let value = valueString(object["value"] ?? object["path"] ?? object["url"]) ?? ""
                    parsedItems.append((label: label, value: value, extra: [:]))
                }
                index += 1
                if !parsedItems.isEmpty {
                    groups.append(ParsedGroup(key: key, title: title, items: parsedItems))
                }
                continue
            }

            for item in rawItems {
                guard let itemObject = item as? [String: Any] else { continue }
                let label = valueString(itemObject["title"])
                    ?? valueString(itemObject["name"])
                    ?? valueString(itemObject["label"])
                    ?? valueString(itemObject["text"])
                guard let finalLabel = label?.nonBlank else { continue }
                let value = valueString(itemObject["value"])
                    ?? valueString(itemObject["path"])
                    ?? valueString(itemObject["url"])
                    ?? valueString(itemObject["id"])
                    ?? valueString(itemObject["filter"])
                    ?? ""

                var extra = stringScalarMap(from: itemObject)
                extra.removeValue(forKey: "title")
                extra.removeValue(forKey: "name")
                extra.removeValue(forKey: "label")
                extra.removeValue(forKey: "text")
                extra.removeValue(forKey: "value")
                extra.removeValue(forKey: "path")
                extra.removeValue(forKey: "url")
                extra.removeValue(forKey: "id")
                extra.removeValue(forKey: "filter")
                if let title = title?.nonBlank {
                    extra["groupTitle"] = title
                }
                parsedItems.append((label: finalLabel, value: value, extra: extra))
            }

            index += 1
            if !parsedItems.isEmpty {
                groups.append(ParsedGroup(key: key, title: title, items: parsedItems))
            }
        }

        // 多维筛选（如书旗）需要把其它维度的默认项一起带上，否则 requestInfo 里的 params.filters 不完整。
        var defaultFilters: [String: String] = [:]
        for group in groups {
            guard let key = group.key?.nonBlank else { continue }
            if let first = group.items.first {
                defaultFilters[key] = first.value
            }
        }

        var entries: [DiscoverFilterEntry] = []
        for group in groups {
            for item in group.items {
                var filters = defaultFilters
                filters.merge(item.extra) { _, new in new }
                filters = mergedFilters(base: filters, key: group.key, value: item.value)
                entries.append(
                    makeEntry(
                        actionKey: actionKey,
                        label: item.label,
                        filterKey: group.key,
                        filterValue: item.value,
                        filters: filters
                    )
                )
            }
        }
        return entries
    }

    private static func parseJSONObjectFilters(_ dictionary: [String: Any], actionKey: String) -> [DiscoverFilterEntry] {
        var entries: [DiscoverFilterEntry] = []
        for (label, value) in dictionary {
            let finalLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !finalLabel.isEmpty else { continue }

            if let valueDict = value as? [String: Any] {
                let flattened = stringScalarMap(from: valueDict)
                let candidateKey = ["filter", "path", "url", "value", "id", "type", "cat", "category", "title"]
                    .first { flattened[$0]?.nonBlank != nil }
                let filterValue = candidateKey.flatMap { flattened[$0] }
                let filters = mergedFilters(base: flattened, key: candidateKey, value: filterValue)
                entries.append(
                    makeEntry(
                        actionKey: actionKey,
                        label: finalLabel,
                        filterKey: candidateKey,
                        filterValue: filterValue,
                        filters: filters
                    )
                )
            } else if let valueText = valueString(value)?.nonBlank {
                let filters = mergedFilters(base: [:], key: nil, value: valueText)
                entries.append(
                    makeEntry(
                        actionKey: actionKey,
                        label: finalLabel,
                        filterKey: nil,
                        filterValue: valueText,
                        filters: filters
                    )
                )
            }
        }
        return entries
    }

    private static func parseLineStyleFilters(_ raw: String, actionKey: String) -> [DiscoverFilterEntry]? {
        let lines = raw
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        var grouped: [(key: String?, label: String, value: String)] = []
        var currentKey: String?

        for line in lines {
            guard !line.isEmpty else { continue }
            if !line.contains("::") {
                currentKey = line.nonBlank
                continue
            }
            guard let separator = line.range(of: "::") else { continue }
            let label = line[..<separator.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = line[separator.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let finalLabel = label.nonBlank else { continue }
            let finalValue = String(value)
            grouped.append((key: currentKey?.nonBlank, label: finalLabel, value: finalValue))
        }

        if grouped.isEmpty {
            let compact = raw.replacingOccurrences(of: "\n", with: " ")
            let pattern = #"(.*?)::(.*?)(?=\s+[^\s:]+::|$)"#
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let ns = compact as NSString
                let matches = regex.matches(in: compact, range: NSRange(location: 0, length: ns.length))
                for match in matches {
                    guard match.numberOfRanges == 3 else { continue }
                    let label = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                    let value = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let finalLabel = label.nonBlank else { continue }
                    grouped.append((key: nil, label: finalLabel, value: value))
                }
            }
        }

        if grouped.isEmpty {
            return []
        }

        var defaultFilters: [String: String] = [:]
        for entry in grouped {
            guard let key = entry.key?.nonBlank else { continue }
            if defaultFilters[key] == nil {
                defaultFilters[key] = entry.value
            }
        }

        var entries: [DiscoverFilterEntry] = []
        for item in grouped {
            var filters = defaultFilters
            filters = mergedFilters(base: filters, key: item.key, value: item.value)
            entries.append(
                makeEntry(
                    actionKey: actionKey,
                    label: item.label,
                    filterKey: item.key,
                    filterValue: item.value,
                    filters: filters
                )
            )
        }

        return entries
    }

    private static func mergedFilters(base: [String: String], key: String?, value: String?) -> [String: String] {
        var filters = base
        let normalizedValue = value ?? ""
        if let key = key?.nonBlank {
            filters[key] = normalizedValue
        }
        if filters["cat"] == nil {
            filters["cat"] = normalizedValue
        }
        filters["filter"] = filters["filter"] ?? normalizedValue
        filters["requestFilters"] = filters["requestFilters"] ?? normalizedValue
        return filters
    }

    private static func makeEntry(
        actionKey: String,
        label: String,
        filterKey: String?,
        filterValue: String?,
        filters: [String: String]
    ) -> DiscoverFilterEntry {
        let group = classifyGroup(label: label, filterKey: filterKey, filterValue: filterValue, filters: filters)
        let id = [
            actionKey,
            filterKey ?? "_",
            label,
            filterValue ?? "",
            filters.sorted(by: { $0.key < $1.key }).map { "\($0)=\($1)" }.joined(separator: "&")
        ].joined(separator: "|")
        return DiscoverFilterEntry(
            id: id,
            label: label,
            actionKey: actionKey,
            filterKey: filterKey,
            filterValue: filterValue,
            group: group,
            additionalFilters: filters
        )
    }

    private static func classifyGroup(
        label: String,
        filterKey: String?,
        filterValue: String?,
        filters: [String: String]
    ) -> DiscoverFilterGroup {
        let rankingTokens = [
            "点击榜", "热榜", "日榜", "周榜", "月榜", "推荐榜", "排行", "排行榜", "榜单",
            "rank", "ranking", "visit", "vote", "goodnum", "top", "newbook", "postdate",
            "lastupdate", "hot", "update"
        ]
        let combined = ([label, filterKey ?? "", filterValue ?? ""] + filters.values)
            .joined(separator: " ")
            .lowercased()
        if rankingTokens.contains(where: { combined.contains($0.lowercased()) }) {
            return .ranking
        }
        return .category
    }

    private static func deduplicated(_ entries: [DiscoverFilterEntry]) -> [DiscoverFilterEntry] {
        var seen = Set<String>()
        var result: [DiscoverFilterEntry] = []
        for entry in entries {
            if seen.insert(entry.id).inserted {
                result.append(entry)
            }
        }
        return result
    }

    private static func standaloneFilterValue(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("::") || trimmed.contains("\n") || trimmed.contains("\r") {
            return nil
        }
        if trimmed.first == "[" || trimmed.first == "{" {
            return nil
        }
        return trimmed
    }

    private static func stringScalarMap(from object: [String: Any]) -> [String: String] {
        object.reduce(into: [String: String]()) { partial, pair in
            if let value = valueString(pair.value)?.nonBlank {
                partial[pair.key] = value
            }
        }
    }

    private static func valueString(_ value: Any?) -> String? {
        guard let value else { return nil }
        switch value {
        case let string as String:
            return string
        case let bool as Bool:
            return bool ? "true" : "false"
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }
}

struct QueryInfo: Codable, Hashable {
    let url: String?
    let title: String?
    let extra: [String: String]

    init(url: String? = nil, title: String? = nil, extra: [String: String] = [:]) {
        self.url = url
        self.title = title
        self.extra = extra
    }
}

struct LastResponseInfo: Codable, Hashable {
    let nextPageUrl: String?
    let raw: [String: String]

    init(nextPageUrl: String? = nil, raw: [String: String] = [:]) {
        self.nextPageUrl = nextPageUrl
        self.raw = raw
    }
}

struct RuleRuntimeParams: Codable, Hashable {
    let keyWord: String?
    let pageIndex: Int?
    let filters: [String: String]
    let filterEntry: DiscoverFilterEntry?
    let queryInfo: QueryInfo?
    let responseURL: String?
    let lastResponse: LastResponseInfo?

    init(
        keyWord: String? = nil,
        pageIndex: Int? = nil,
        filters: [String: String] = [:],
        filterEntry: DiscoverFilterEntry? = nil,
        queryInfo: QueryInfo? = nil,
        responseURL: String? = nil,
        lastResponse: LastResponseInfo? = nil
    ) {
        self.keyWord = keyWord
        self.pageIndex = pageIndex
        self.filters = filters
        self.filterEntry = filterEntry
        self.queryInfo = queryInfo
        self.responseURL = responseURL
        self.lastResponse = lastResponse
    }

    var dictionaryValue: [String: Any] {
        [
            "keyWord": keyWord as Any,
            "pageIndex": pageIndex as Any,
            "filters": filters,
            "filterEntry": filterEntry.map {
                [
                    "id": $0.id,
                    "label": $0.label,
                    "actionKey": $0.actionKey,
                    "filterKey": $0.filterKey as Any,
                    "filterValue": $0.filterValue as Any,
                    "group": $0.group.rawValue,
                    "additionalFilters": $0.additionalFilters
                ]
            } as Any,
            "queryInfo": queryInfo?.dictionaryValue as Any,
            "responseUrl": responseURL as Any,
            "lastResponse": lastResponse?.dictionaryValue as Any
        ]
    }
}

extension QueryInfo {
    var dictionaryValue: [String: Any] {
        var payload: [String: Any] = [
            "url": url as Any,
            "title": title as Any,
            "extra": extra
        ]
        for (key, value) in extra where payload[key] == nil {
            payload[key] = value
        }
        return payload
    }
}

extension LastResponseInfo {
    var dictionaryValue: [String: Any] {
        [
            "nextPageUrl": nextPageUrl as Any,
            "raw": raw
        ]
    }
}

struct MultipartFileDescriptor: Codable, Hashable {
    let fieldName: String
    let fileName: String
    let contentType: String?
    let data: Data
}

struct RequestDescriptor: Codable, Hashable {
    let url: String
    let method: HTTPMethod
    private(set) var headers: [String: String]
    let queryItems: [String: String]
    let bodyParams: [String: String]
    let bodyData: Data?
    let uploadType: String?
    let uploadServerID: Int?
    let uploadOrigin: String?
    /// ★ 二进制响应模式开关（对标 Android UrlOption.type）
    ///
    /// Android 语义：
    /// ```kotlin
    /// // AnalyzeUrl.kt line 405-406
    /// if (type != null) {
    ///     return StrResponse(url, HexUtil.encodeHexStr(getByteArrayAwait()))
    /// }
    /// ```
    /// 当 type 不为空时，响应体取原始 bytes → HexUtil.encodeHexStr() → hex 字符串返回
    ///
    /// iOS 对齐：当此字段不为 nil 时，ResponseLoader 返回 hex 编码的二进制数据
    /// 而非默认的文本解码
    let binaryResponseMode: Bool
    /// 当 binaryResponseMode 为 true 时，若此开关为 true，则在物化响应时跳过
    /// 生成十六进制文本（LoadedResponse.text 赋 nil），仅保留 rawData。
    /// 供 ComicImagePipeline 图片下载使用（图片只消耗 rawData，不消耗 text）。
    let omitsBinaryResponseText: Bool
    /// ★ 文件上传上下文（对标 Android AnalyzeUrl.upload 的 fileRequest 占位符注入）
    ///
    /// Android 机制：
    /// ```kotlin
    /// // DirectLinkUpload.upLoad(fileName, file, contentType)
    /// // → AnalyzeUrl.upload() 遍历 bodyMap:
    /// //   if (value == "fileRequest") bodyMap[key] = RequestBody.create(contentType, file)
    /// ```
    ///
    /// iOS 对齐：
    /// - 规则解析阶段：value=="fileRequest" 的字段存入 multipartFileRequestFields
    /// - 请求构建阶段：从 FileUploadRegistry 查找已注册的文件数据，填入此字典
    /// - ResponseLoader 构建 multipart 时：优先使用此上下文中的真实文件数据
    let fileUploadContext: [String: MultipartFileDescriptor]
    let multipartBodyParams: [String: String]
    let multipartFileFields: [MultipartFileDescriptor]
    let multipartFileRequestFields: [String]
    let charset: String?
    let retryCount: Int?
    let forbidCookie: Bool
    /// Request an observation of a direct, credential-free HTTP transaction without disabling the source cookie jar.
    var verifiesAnonymousHTTP: Bool?
    let forbidCache: Bool
    let allowsInsecureSSL: Bool
    let cacheTime: TimeInterval?
    let sourceRegex: String?
    let useWebView: Bool
    let webViewHTML: String?
    let webViewJs: String?
    let webViewJsDelay: TimeInterval
    let webViewSkipUrls: [String]
    let webViewSkipUrlsUnless: [String]
    let webViewFinishOnCommit: Bool
    let overrideURLRegex: String?
    let sourceConcurrencyKey: String?
    /// Whose cookie partition this request reads and writes, for requests that
    /// have no `sourceConcurrencyKey`. That key cannot double as the owner:
    /// ResponseLoader reads it as the AnalyzeURL marker and derives default
    /// headers and response-cookie persistence from it. The resolved owner
    /// also partitions response caching and in-flight request reuse.
    private(set) var cookieOwnerKey: String?
    let concurrentRate: String?
    let debugStage: String?
    let proxy: ProxyConfig?
    /// 请求读取超时（秒），由 URL option `timeout`（毫秒）解析得来，为 nil 时沿用环境默认超时
    private(set) var timeout: TimeInterval?
    /// 是否跟随重定向，由 URL option `followRedirects` 解析得来，为 nil 时沿用默认跟随策略
    let followRedirects: Bool?
    /// 响应体二次处理 JS 脚本，由 URL option `bodyJs` 解析得来（对标 Android UrlOption.bodyJs）
    let bodyJs: String?
    /// 强制解析 IP（支持逗号分隔多个 IPv4/IPv6 字面量），由 URL option `dnsIp`/`resolveIp` 解析得来（对标 Android UrlOption.dnsIp）
    let dnsIp: String?
    /// 显式重试时绕过响应缓存与在飞 GET 请求合并。
    var bypassesInFlightCoalescing: Bool? = nil
    /// 显式标记预取请求，确保旧系统（无 async TaskLocal）也能保持低优先级并发限制。
    var isPrefetchLoad: Bool? = nil

    /// The explicit owner key, else the concurrency key, else no source.
    var cookieOwner: CookieOwner {
        let explicit = cookieOwnerKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return CookieOwner(sourceKey: explicit.isEmpty ? sourceConcurrencyKey : explicit)
    }

    /// The source `cookieOwner` resolves to, for copies that must not carry
    /// `sourceConcurrencyKey` but should keep the cookie partition.
    var resolvedCookieOwnerKey: String? {
        if case .source(let key) = cookieOwner { return key }
        return nil
    }

    /// The same request with another cookie owner key; every other field is
    /// copied (`CookieOwnerKernelBuilderTests` checks that with `Mirror`).
    func withCookieOwnerKey(_ cookieOwnerKey: String?) -> RequestDescriptor {
        var copy = self
        copy.cookieOwnerKey = cookieOwnerKey
        return copy
    }

    func withTimeout(_ timeout: TimeInterval?) -> RequestDescriptor {
        var copy = self
        copy.timeout = timeout
        return copy
    }

    /// 合并补充请求头（不区分大小写覆盖已有同名头），其余请求属性保持不变。
    func mergingHeaders(_ extraHeaders: [String: String]) -> RequestDescriptor {
        guard !extraHeaders.isEmpty else { return self }
        var merged = headers
        for (key, value) in extraHeaders {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty else { continue }
            if let existingKey = merged.keys.first(where: { $0.caseInsensitiveCompare(trimmedKey) == .orderedSame }) {
                merged.removeValue(forKey: existingKey)
            }
            merged[trimmedKey] = value
        }
        var copy = self
        copy.headers = merged
        return copy
    }

    init(
        url: String,
        method: HTTPMethod,
        headers: [String: String],
        queryItems: [String: String],
        bodyParams: [String: String],
        bodyData: Data?,
        uploadType: String? = nil,
        uploadServerID: Int? = nil,
        uploadOrigin: String? = nil,
        binaryResponseMode: Bool = false,
        omitsBinaryResponseText: Bool = false,
        fileUploadContext: [String: MultipartFileDescriptor] = [:],
        multipartBodyParams: [String: String] = [:],
        multipartFileFields: [MultipartFileDescriptor] = [],
        multipartFileRequestFields: [String] = [],
        charset: String? = nil,
        retryCount: Int? = nil,
        forbidCookie: Bool,
        verifiesAnonymousHTTP: Bool? = nil,
        forbidCache: Bool,
        allowsInsecureSSL: Bool = false,
        cacheTime: TimeInterval?,
        sourceRegex: String?,
        useWebView: Bool,
        webViewHTML: String? = nil,
        webViewJs: String?,
        webViewJsDelay: TimeInterval,
        webViewSkipUrls: [String],
        webViewSkipUrlsUnless: [String],
        webViewFinishOnCommit: Bool,
        overrideURLRegex: String? = nil,
        sourceConcurrencyKey: String? = nil,
        cookieOwnerKey: String? = nil,
        concurrentRate: String? = nil,
        debugStage: String? = nil,
        proxy: ProxyConfig? = nil,
        timeout: TimeInterval? = nil,
        followRedirects: Bool? = nil,
        bodyJs: String? = nil,
        dnsIp: String? = nil,
        bypassesInFlightCoalescing: Bool? = nil,
        isPrefetchLoad: Bool? = nil
    ) {
        self.url = url
        self.method = method
        self.headers = headers
        self.queryItems = queryItems
        self.bodyParams = bodyParams
        self.bodyData = bodyData
        self.uploadType = uploadType
        self.uploadServerID = uploadServerID
        self.uploadOrigin = uploadOrigin
        self.binaryResponseMode = binaryResponseMode
        self.omitsBinaryResponseText = omitsBinaryResponseText
        self.fileUploadContext = fileUploadContext
        self.multipartBodyParams = multipartBodyParams
        self.multipartFileFields = multipartFileFields
        self.multipartFileRequestFields = multipartFileRequestFields
        self.charset = charset
        self.retryCount = retryCount
        self.forbidCookie = forbidCookie
        self.verifiesAnonymousHTTP = verifiesAnonymousHTTP
        self.forbidCache = forbidCache
        self.allowsInsecureSSL = allowsInsecureSSL
        self.cacheTime = cacheTime
        self.sourceRegex = sourceRegex
        self.useWebView = useWebView
        self.webViewHTML = webViewHTML
        self.webViewJs = webViewJs
        self.webViewJsDelay = webViewJsDelay
        self.webViewSkipUrls = webViewSkipUrls
        self.webViewSkipUrlsUnless = webViewSkipUrlsUnless
        self.webViewFinishOnCommit = webViewFinishOnCommit
        self.overrideURLRegex = overrideURLRegex
        self.sourceConcurrencyKey = sourceConcurrencyKey
        self.cookieOwnerKey = cookieOwnerKey
        self.concurrentRate = concurrentRate
        self.debugStage = debugStage
        self.proxy = proxy
        self.timeout = timeout
        self.followRedirects = followRedirects
        self.bodyJs = bodyJs
        self.dnsIp = dnsIp
        self.bypassesInFlightCoalescing = bypassesInFlightCoalescing
        self.isPrefetchLoad = isPrefetchLoad
    }
}

/// Proxy configuration for book source requests
struct ProxyConfig: Codable, Hashable {
    let url: String
    let type: ProxyType

    enum ProxyType: String, Codable, Hashable {
        case http
        case socks5
        case https
    }

    init(url: String) {
        self.url = url
        if url.lowercased().hasPrefix("socks5://") {
            self.type = .socks5
        } else if url.lowercased().hasPrefix("https://") {
            self.type = .https
        } else {
            self.type = .http
        }
    }

    var proxyURL: URL? {
        URL(string: url)
    }

    /// Extract authenticated proxy URL if user:pass@host:port format
    var authenticatedURL: URL? {
        guard let proxyURL = proxyURL,
              let host = proxyURL.host else { return nil }

        var urlString: String
        if let user = proxyURL.user, let pass = proxyURL.password {
            urlString = "\(type.rawValue)://\(user):\(pass)@\(host)"
            if let port = proxyURL.port {
                urlString += ":\(port)"
            }
        } else {
            urlString = "\(type.rawValue)://\(host)"
            if let port = proxyURL.port {
                urlString += ":\(port)"
            }
        }
        return URL(string: urlString)
    }

    /// Returns the proxy URL without authentication credentials
    var hostAndPort: (host: String, port: Int)? {
        guard let proxyURL = proxyURL,
              let host = proxyURL.host else { return nil }
        let port = proxyURL.port ?? defaultPort
        return (host, port)
    }

    private var defaultPort: Int {
        switch type {
        case .http:
            return 80
        case .https:
            return 443
        case .socks5:
            return 1080
        }
    }
}

struct LoadedResponse: Hashable, Sendable {
    let finalURL: String
    let statusCode: Int?
    let headers: [String: String]
    let rawData: Data
    let text: String?
    let runtimeEngine: RuntimeEngine
    let overrideURL: String?
    var requestPrivacy: HTTPRequestPrivacy = .unverified
    /// A direct cookie-bearing GET/401 observed for the isolated formatter. It conveys no privacy or cache grant.
    var directHTTP401ForFormatting = false
    var verifiedAnonymousHTTP: Bool { requestPrivacy == .anonymous }
    var verifiedDisplayOnlyHTTP: Bool { requestPrivacy == .anonymous || requestPrivacy == .displayPreferencesOnly }
    var verifiedAnonymousRefusalHTTP: Bool { statusCode == 401 && requestPrivacy.permitsRefusalCallback }

    init(
        finalURL: String,
        statusCode: Int?,
        headers: [String: String],
        rawData: Data,
        text: String?,
        runtimeEngine: RuntimeEngine,
        overrideURL: String? = nil
    ) {
        self.finalURL = finalURL
        self.statusCode = statusCode
        self.headers = headers
        self.rawData = rawData
        self.text = text
        self.runtimeEngine = runtimeEngine
        self.overrideURL = overrideURL
    }

    /// Shared text decoding used across ResponseLoader, ResponseRuleExecutor, and ParserExecutor.
    /// Prefer declared charset before fallback decoding, otherwise some GBK pages can poison
    /// cached titles/content with mojibake.
    static func decodeText(from data: Data, headers: [String: String]) -> String? {
        return decodeText(from: data, headers: headers, charset: nil)
    }

    /// Decodes a response using the same precedence as AnalyzeUrl:
    /// request charset, byte-order mark, response Content-Type, HTML meta,
    /// then the platform fallback chain.
    static func decodeText(from data: Data, headers: [String: String], charset: String?) -> String? {
        let declaredCharset = charset ?? charsetFromBOM(data) ?? Self.charset(from: headers) ?? Self.charset(fromHTMLPrefix: data)
        if let declared = decodeText(from: data, charsetName: declaredCharset),
           !declared.isEmpty || !data.isEmpty {
            return declared
        }
        return decodeText(from: data)
    }

    /// Total counterpart of `decodeText(from:headers:charset:)`.
    ///
    /// ★ 对标 Android: `OkHttpUtils.kt:80 ResponseBody.text()` 最终走 `String(bytes, charset)`，
    /// 而 Java/Kotlin 的 `String(ByteArray, Charset)` 永远不会失败 —— 非法字节替换成 U+FFFD。
    /// Foundation 的 `String(data:encoding:)` 在同样的输入上返回 nil，于是我们把 Legado 能正常
    /// 解析的响应报成「书源响应无法解码为文本」（典型例子：漫画源 chapterUrl 直接是 .jpg，
    /// 正文规则只用 `@get:{img}` 取 put 变量，根本不看响应体）。
    static func decodeTextLossy(from data: Data, headers: [String: String], charset: String?) -> String {
        let declaredCharset = charset ?? charsetFromBOM(data) ?? Self.charset(from: headers) ?? Self.charset(fromHTMLPrefix: data)
        if let declared = decodeText(from: data, charsetName: declaredCharset) {
            return declared
        }
        // 声明了字符集但有几个非法字节时，宁可按声明的字符集容错解码，也不要掉进下面
        // 那条「UTF-8 → GB18030 → UTF-16」的猜测链里整篇变乱码。
        if let encoding = stringEncoding(for: declaredCharset), encoding != .utf8,
           let lossy = lossyText(from: data, encoding: encoding) {
            return lossy
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let gb18030 = decodeText(from: data, charsetName: "gb18030") {
            return gb18030
        }
        // 这里**故意**不走 `decodeText(from:)` 末尾那个 UTF-16 兜底：UTF-16 几乎来者不拒，
        // 二进制体会被解成一串无意义的 CJK，而 Android 没有这一步。BOM 已经在上面认过了。
        // 与 `new String(bytes, UTF_8)` 逐字节等价：非法序列变 U+FFFD，长度与结构保留。
        return String(decoding: data, as: UTF8.self)
    }

    /// Lossy decode for a *legacy* (non-Unicode) charset, where the byte-wise UTF-8 fallback
    /// would turn the whole body into replacement characters.
    private static func lossyText(from data: Data, encoding: String.Encoding) -> String? {
        var converted: NSString?
        let options: [StringEncodingDetectionOptionsKey: Any] = [
            .suggestedEncodingsKey: [encoding.rawValue],
            .useOnlySuggestedEncodingsKey: true,
            .allowLossyKey: true,
            .lossySubstitutionKey: "\u{FFFD}"
        ]
        NSString.stringEncoding(
            for: data,
            encodingOptions: options,
            convertedString: &converted,
            usedLossyConversion: nil
        )
        return converted as String?
    }

    static func decodeText(from data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        let gb18030Encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let gb18030 = String(data: data, encoding: gb18030Encoding) {
            return gb18030
        }
        return String(data: data, encoding: .unicode)
    }

    private static func decodeText(from data: Data, charsetName: String?) -> String? {
        guard let encoding = stringEncoding(for: charsetName) else { return nil }
        return String(data: data, encoding: encoding)
    }

    private static func charset(from headers: [String: String]) -> String? {
        for (key, value) in headers where key.caseInsensitiveCompare("Content-Type") == .orderedSame {
            if let charset = charset(fromContentType: value) {
                return charset
            }
        }
        return nil
    }

    private static func charset(fromContentType contentType: String) -> String? {
        let pattern = #"(?i)charset\s*=\s*["']?([A-Za-z0-9._-]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: contentType, range: NSRange(contentType.startIndex..., in: contentType)),
              let range = Range(match.range(at: 1), in: contentType) else {
            return nil
        }
        return String(contentType[range])
    }

    private static func charset(fromHTMLPrefix data: Data) -> String? {
        let prefix = data.prefix(4096)
        let ascii = String(decoding: prefix, as: Unicode.ASCII.self)
        return charset(fromMetaHTML: ascii) ?? charset(fromContentType: ascii)
    }

    private static func charsetFromBOM(_ data: Data) -> String? {
        let bytes = Array(data.prefix(4))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { return "utf-8" }
        if bytes.starts(with: [0xFF, 0xFE, 0x00, 0x00]) { return "utf-32le" }
        if bytes.starts(with: [0x00, 0x00, 0xFE, 0xFF]) { return "utf-32be" }
        if bytes.starts(with: [0xFF, 0xFE]) { return "utf-16le" }
        if bytes.starts(with: [0xFE, 0xFF]) { return "utf-16be" }
        return nil
    }

    private static func charset(fromMetaHTML html: String) -> String? {
        let patterns = [
            #"(?i)<meta\b[^>]*\bcharset\s*=\s*["']?([A-Za-z0-9._-]+)"#,
            #"(?i)<meta\b[^>]*\bhttp-equiv\s*=\s*["']?content-type["']?[^>]*\bcontent\s*=\s*["'][^"']*charset\s*=\s*([A-Za-z0-9._-]+)"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let range = Range(match.range(at: 1), in: html) else {
                continue
            }
            return String(html[range])
        }
        return nil
    }

    private static func stringEncoding(for rawName: String?) -> String.Encoding? {
        guard let rawName else { return nil }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            .lowercased()
        guard !name.isEmpty else { return nil }

        switch name {
        case "utf-8", "utf8":
            return .utf8
        case "gbk", "gb2312", "gb_2312-80", "gb-2312", "gb18030", "gb-18030", "gb18030-2000":
            return String.Encoding(
                rawValue: CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
                )
            )
        default:
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
        }
    }
}

struct SourceValidationReport: Codable, Hashable, Identifiable {
    var id: String { sourceAlias }

    let sourceAlias: String
    let passed: Bool
    let errors: [String]
    let warnings: [String]
}

struct SourceImportReport: Codable, Hashable {
    let importedCount: Int
    let updatedCount: Int
    let failedCount: Int
    let reports: [SourceValidationReport]
}

struct SourceImportPreview: Hashable, Sendable {
    struct Item: Identifiable, Hashable, Sendable {
        enum Status: String, Hashable, Sendable {
            case new
            case update
            case unchanged

            var title: String {
                switch self {
                case .new:
                    return "新增"
                case .update:
                    return "更新"
                case .unchanged:
                    return "未变化"
                }
            }
        }

        var id: String
        let alias: String
        let sourceName: String
        let sourceUrl: String
        let status: Status
        var inputAlias: String? = nil
        var format: SourceFormat = .legado
        /// 多文件合并预览时该条目来自第几份文件（与待确认 payload 下标一致）及其来源文件名；单文件预览均为 nil。
        var payloadIndex: Int? = nil
        var sourceFileName: String? = nil
        var selectionAlias: String {
            let raw = inputAlias ?? alias
            guard let index = payloadIndex else { return raw }
            return "\(index)\(SourceImportPreview.batchSelectionSeparator)\(raw)"
        }
    }

    /// 解析时被跳过、不会出现在列表里的书源，以及原因（例如 Release 构建不收 http 地址）。
    struct Skipped: Hashable, Sendable {
        let alias: String
        let reason: String
    }

    let items: [Item]
    var skipped: [Skipped] = []
    var replacementRules: ReaderFilterRuleCodec.ImportPreview? = nil

    func count(of format: SourceFormat) -> Int {
        items.filter { $0.format == format }.count
    }

    /// 跳过原因按类归并，最多的在前：「http 地址 328 个」这样一眼能看懂。
    var skippedReasonSummary: [(reason: String, count: Int)] {
        var counts: [String: Int] = [:]
        for item in skipped { counts[Self.reasonCategory(item.reason), default: 0] += 1 }
        return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    static func reasonCategory(_ reason: String) -> String {
        if reason.contains("协议不被当前构建支持") { return "使用 http 地址（当前版本只支持 https）" }
        if reason.contains("editor-safe") || reason.contains("香色传输配置") { return "规则格式不规范" }
        if reason.contains("not dictionary") || reason.contains("not valid JSON") { return "不是有效的书源" }
        return "其他原因"
    }

    var newCount: Int {
        items.filter { $0.status == .new }.count
    }

    var updateCount: Int {
        items.filter { $0.status == .update }.count
    }

    var unchangedCount: Int {
        items.filter { $0.status == .unchanged }.count
    }
}

extension SourceImportPreview {
    /// 多文件合并预览里「文件序号 + 文件内 alias」组合选中键的分隔符（单元分隔符，不会出现在 alias 里）。
    static let batchSelectionSeparator: Character = "\u{1F}"

    /// 多份书源文件的预览合并成一个批量预览：条目 id 与 `selectionAlias` 按文件序号加作用域，不同文件的同名 alias 可独立勾选。
    static func merged(_ previews: [(preview: SourceImportPreview, fileName: String?)]) -> SourceImportPreview {
        var items: [Item] = [], skipped: [Skipped] = []
        for (index, entry) in previews.enumerated() {
            items += entry.preview.items.map { original in
                var item = original
                item.id = "\(index)|\(original.id)"; item.payloadIndex = index; item.sourceFileName = entry.fileName
                return item
            }
            skipped += entry.preview.skipped
        }
        return SourceImportPreview(items: items, skipped: skipped)
    }

    /// 把勾选的组合键拆回「文件序号 → 文件内 alias 集合」；不带作用域的键（单文件预览）归到第 0 份。
    static func splitBatchSelection(_ selectedKeys: Set<String>) -> [Int: Set<String>] {
        var grouped: [Int: Set<String>] = [:]
        for key in selectedKeys {
            let parts = key.split(separator: batchSelectionSeparator, maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2, let index = Int(parts[0]) { grouped[index, default: []].insert(String(parts[1])) }
            else { grouped[0, default: []].insert(key) }
        }
        return grouped
    }
}

extension SourceImportReport {
    func merging(_ other: SourceImportReport) -> SourceImportReport {
        .init(importedCount: importedCount + other.importedCount, updatedCount: updatedCount + other.updatedCount,
              failedCount: failedCount + other.failedCount, reports: reports + other.reports)
    }
}

struct SourceRunReport: Codable, Hashable, Identifiable {
    var id: String { "\(sourceID)-\(actionID)-\(requestURL ?? "none")" }

    let sourceID: String
    let sourceName: String
    let actionID: String
    let success: Bool
    let runtimeEngine: String
    let requestURL: String?
    let executedRequestURL: String?
    let finalResponseURL: String?
    let attemptedRequestURLs: [String]?
    let resolvedSourceAlias: String?
    let message: String?
    let elapsedMs: Int
    let bookWorldParseDiagnostics: BookWorldParseDiagnostics?
    /// The final HTTP status, when the source engine observed an actual response.
    var responseStatusCode: Int? = nil

    init(
        sourceID: String,
        sourceName: String,
        actionID: String,
        success: Bool,
        runtimeEngine: String,
        requestURL: String?,
        executedRequestURL: String? = nil,
        finalResponseURL: String? = nil,
        attemptedRequestURLs: [String]? = nil,
        resolvedSourceAlias: String? = nil,
        message: String?,
        elapsedMs: Int,
        bookWorldParseDiagnostics: BookWorldParseDiagnostics? = nil
    ) {
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.actionID = actionID
        self.success = success
        self.runtimeEngine = runtimeEngine
        self.requestURL = requestURL
        self.executedRequestURL = executedRequestURL
        self.finalResponseURL = finalResponseURL
        self.attemptedRequestURLs = attemptedRequestURLs
        self.resolvedSourceAlias = resolvedSourceAlias
        self.message = message
        self.elapsedMs = elapsedMs
        self.bookWorldParseDiagnostics = bookWorldParseDiagnostics
    }
}

extension SourceRunReport {
    var isPartialChapterList: Bool {
        actionID == "chapterList" && (message?.contains("partial=") ?? false)
    }

    /// 复制一份并替换 message，其余字段（含状态码）原样保留。
    /// 简繁补搜命中时用来在原报告上标注补搜词。
    func replacingMessage(_ message: String?) -> SourceRunReport {
        var copy = SourceRunReport(
            sourceID: sourceID,
            sourceName: sourceName,
            actionID: actionID,
            success: success,
            runtimeEngine: runtimeEngine,
            requestURL: requestURL,
            executedRequestURL: executedRequestURL,
            finalResponseURL: finalResponseURL,
            attemptedRequestURLs: attemptedRequestURLs,
            resolvedSourceAlias: resolvedSourceAlias,
            message: message,
            elapsedMs: elapsedMs,
            bookWorldParseDiagnostics: bookWorldParseDiagnostics
        )
        copy.responseStatusCode = responseStatusCode
        return copy
    }
}

/// 登录前冻结的单源重跑快照：session、关键词、页码全部取自请求登录的那一刻，
/// 而不是恢复执行的那一刻。执行前先校验 session 仍是当前会话。
struct SearchSourceRetrySnapshot: Sendable, Equatable {
    let sessionID: Int
    let sourceID: String
    let keyword: String
    let page: Int
}

/// 单源重跑的真实结果，供认证恢复映射为 AuthResumeOutcome：
/// applied→resumed，stale/busy→skipped，failed→failed。
enum SearchSourceRetryOutcome: Sendable, Equatable {
    case applied
    case stale
    case busy
    case failed
}

private extension String {
    var nonBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
