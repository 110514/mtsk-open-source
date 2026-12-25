//
//  LegadoSourceAdapter.swift
//  mtsk
//
//  Created by Codex on 2026/4/24.
//

import Foundation

struct LegadoExploreKind: Hashable {
    let title: String
    let url: String
}

enum LegadoContentPaginationRuleFallbacks {
    static let bqg5NextContentUrlRule = "//*[@id='pt_next']/@href"

    static func nextContentUrlRule(sourceURL: String) -> String? {
        guard isBQG5Source(sourceURL) else { return nil }
        return bqg5NextContentUrlRule
    }

    static func nextContentUrlRules(primaryRules: [String?], sourceURLs: [String]) -> [String] {
        var rules: [String] = []
        for sourceURL in sourceURLs {
            appendUnique(nextContentUrlRule(sourceURL: sourceURL), to: &rules)
        }
        for rule in primaryRules {
            appendUnique(rule, to: &rules)
        }
        return rules
    }

    static func combinedNextContentUrlRule(primaryRules: [String?], sourceURLs: [String]) -> String? {
        let rules = nextContentUrlRules(primaryRules: primaryRules, sourceURLs: sourceURLs)
        return rules.isEmpty ? nil : rules.joined(separator: "||")
    }

    private static func isBQG5Source(_ sourceURL: String) -> Bool {
        guard let host = URL(string: sourceURL)?.host?.lowercased() else {
            return sourceURL.lowercased().contains("bqg5.com")
        }
        return host == "bqg5.com" || host.hasSuffix(".bqg5.com")
    }

    private static func appendUnique(_ rawRule: String?, to rules: inout [String]) {
        guard let rule = rawRule?.trimmingCharacters(in: .whitespacesAndNewlines), !rule.isEmpty else {
            return
        }
        if !rules.contains(rule) {
            rules.append(rule)
        }
    }
}

enum LegadoContentPaginationLinkExtractor {
    private static let anchorRegex = try! NSRegularExpression(
        pattern: #"<a\b[^>]*\bid\s*=\s*['"]pt_next['"][^>]*\bhref\s*=\s*['"]([^'"]+)['"][^>]*>|<a\b[^>]*\bhref\s*=\s*['"]([^'"]+)['"][^>]*\bid\s*=\s*['"]pt_next['"][^>]*>"#,
        options: [.caseInsensitive]
    )

    static func nextContentURLs(html: String, baseURL: String, urlNormalizer: URLNormalizer) -> [String] {
        guard !html.isEmpty else { return [] }
        let nsHTML = html as NSString
        let range = NSRange(location: 0, length: nsHTML.length)
        var seen = Set<String>()
        var urls: [String] = []
        for match in anchorRegex.matches(in: html, range: range) {
            let hrefRange = match.range(at: 1).location != NSNotFound
                ? match.range(at: 1)
                : match.range(at: 2)
            guard hrefRange.location != NSNotFound else { continue }
            let href = nsHTML.substring(with: hrefRange)
            guard let absolute = urlNormalizer.absoluteURL(base: baseURL, path: href),
                  !seen.contains(absolute) else {
                continue
            }
            urls.append(absolute)
            seen.insert(absolute)
        }
        return urls
    }
}

enum LegadoSourceAdapter {
    static func isLegadoSourceObject(_ object: [String: Any]) -> Bool {
        object["bookSourceName"] != nil && object["bookSourceUrl"] != nil
    }

    static func decodeBookSource(from sourceObject: [String: Any]) throws -> BookSource {
        if isLegadoSourceObject(sourceObject) {
            return try makeCompatibilityBookSource(from: decodeLegadoSource(from: sourceObject))
        }

        guard let sourceData = JSONSafeValue.data(from: sourceObject, options: [.sortedKeys]) else {
            throw ReaderError.invalidSource("书源对象不是合法 JSON 结构")
        }
        return try JSONDecoder().decode(BookSource.self, from: sourceData)
    }

    static func decodeBookSource(fromRawJSON rawJSON: String) throws -> BookSource {
        guard let data = rawJSON.data(using: .utf8) else {
            throw ReaderError.invalidJSON
        }
        let object = try JSONSerialization.jsonObject(with: data)
        guard let sourceObject = object as? [String: Any], isLegadoSourceObject(sourceObject) else {
            throw ReaderError.invalidSource("不是开源阅读书源对象")
        }
        return try makeCompatibilityBookSource(from: decodeLegadoSource(from: sourceObject))
    }

    /// Some exported source files have an `exploreUrl` that was HTML-escaped as a whole
    /// (`&lt;js&gt;…&amp;…&lt;/js&gt;`). Legado itself would treat that as plain text and show no
    /// menu, so this is deliberate tolerance beyond Legado: only a value that *starts with* the
    /// escaped `<js>` tag is unescaped, and no other field or source is touched.
    static func repairingHTMLEscapedExploreScript(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("&lt;js&gt;") else { return raw }
        return trimmed
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    static func decodeLegadoSource(from sourceObject: [String: Any]) throws -> LegadoBookSource {
        var normalized = sourceObject
        if let explore = normalized["exploreUrl"] as? String {
            normalized["exploreUrl"] = repairingHTMLEscapedExploreScript(explore)
        }
        for key in ["ruleExplore", "ruleSearch", "ruleBookInfo", "ruleToc", "ruleContent", "ruleReview"] {
            if let value = normalized[key] {
                // Every Android rule JsonDeserializer treats an array (including
                // the common `[]` placeholder) as null, parses a string as
                // embedded JSON (a blank string is null), and rejects the source
                // for a non-JSON string or a number. Codable would otherwise
                // reject the whole source for the tolerated shapes.
                // Evidence: oracle/android-output/booksource_rule_shapes.json.
                if value is NSArray {
                    normalized.removeValue(forKey: key)
                } else if let text = value as? String {
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        normalized.removeValue(forKey: key)
                    } else if let decoded = decodeEmbeddedJSONObject(text) {
                        normalized[key] = decoded
                    }
                }
            }
        }
        guard let data = JSONSafeValue.data(from: normalized, options: [.sortedKeys]) else {
            throw ReaderError.invalidSource("开源阅读书源不是合法 JSON 结构")
        }
        return try JSONDecoder().decode(LegadoBookSource.self, from: data)
    }

    static func makeCompatibilityBookSource(from legado: LegadoBookSource) -> BookSource {
        let headers = parseHeaders(legado.header)
        let searchRule = legado.ruleSearch
        let infoRule = legado.ruleBookInfo
        let tocRule = legado.ruleToc
        let contentRule = legado.ruleContent
        let reviewRule = legado.ruleReview
        let exploreRule = legado.ruleExplore
        let contentNextPageUrl = LegadoContentPaginationRuleFallbacks.combinedNextContentUrlRule(
            primaryRules: [contentRule?.nextContentUrl],
            sourceURLs: [legado.bookSourceUrl]
        )

        let searchAction = SourceAction(
            actionID: "searchBook",
            parserID: "Legado",
            host: legado.bookSourceUrl,
            httpHeaders: headers,
            validConfig: nil,
            responseFormatType: inferResponseFormat(listRule: searchRule?.bookList, fieldRules: [
                searchRule?.name,
                searchRule?.author,
                searchRule?.intro,
                searchRule?.kind,
                searchRule?.lastChapter,
                searchRule?.bookUrl,
                searchRule?.coverUrl,
                searchRule?.wordCount
            ]),
            responseDecryptType: nil,
            jsParser: nil,
            requestInfo: legado.searchUrl ?? "",
            list: searchRule?.bookList,
            bookName: searchRule?.name,
            title: searchRule?.name,
            detailUrl: searchRule?.bookUrl,
            url: searchRule?.bookUrl,
            author: searchRule?.author,
            cover: searchRule?.coverUrl,
            desc: searchRule?.intro,
            cat: searchRule?.kind,
            status: nil,
            lastChapterTitle: searchRule?.lastChapter,
            updateTime: searchRule?.updateTime,
            chapterListUrl: nil,
            content: nil,
            nextPageUrl: nil,
            moreKeys: sourceActionMoreKeys([
                ("checkKeyWord", searchRule?.checkKeyWord),
                ("wordCount", searchRule?.wordCount)
            ])
        )

        let detailAction = SourceAction(
            actionID: "bookDetail",
            parserID: "Legado",
            host: legado.bookSourceUrl,
            httpHeaders: headers,
            validConfig: nil,
            responseFormatType: inferResponseFormat(listRule: nil, fieldRules: [
                infoRule?.name,
                infoRule?.author,
                infoRule?.intro,
                infoRule?.kind,
                infoRule?.lastChapter,
                infoRule?.tocUrl,
                infoRule?.coverUrl,
                infoRule?.wordCount
            ]),
            responseDecryptType: nil,
            jsParser: nil,
            requestInfo: "%@result",
            list: nil,
            bookName: infoRule?.name,
            title: infoRule?.name,
            detailUrl: nil,
            url: nil,
            author: infoRule?.author,
            cover: infoRule?.coverUrl,
            desc: infoRule?.intro,
            cat: infoRule?.kind,
            status: nil,
            lastChapterTitle: infoRule?.lastChapter,
            updateTime: infoRule?.updateTime,
            chapterListUrl: infoRule?.tocUrl,
            content: nil,
            nextPageUrl: nil,
            moreKeys: sourceActionMoreKeys([
                ("wordCount", infoRule?.wordCount),
                ("canReName", infoRule?.canReName),
                ("downloadUrls", infoRule?.downloadUrls)
            ])
        )

        let chapterListAction = SourceAction(
            actionID: "chapterList",
            parserID: "Legado",
            host: legado.bookSourceUrl,
            httpHeaders: headers,
            validConfig: nil,
            responseFormatType: inferResponseFormat(listRule: tocRule?.chapterList, fieldRules: [
                tocRule?.chapterName,
                tocRule?.chapterUrl,
                tocRule?.nextTocUrl,
                tocRule?.isVolume,
                tocRule?.isVip,
                tocRule?.isPay,
                tocRule?.updateTime
            ]),
            responseDecryptType: nil,
            jsParser: nil,
            requestInfo: "%@result",
            list: tocRule?.chapterList,
            bookName: nil,
            title: tocRule?.chapterName,
            detailUrl: tocRule?.chapterUrl,
            url: tocRule?.chapterUrl,
            author: nil,
            cover: nil,
            desc: nil,
            cat: nil,
            status: nil,
            lastChapterTitle: nil,
            updateTime: tocRule?.updateTime,
            chapterListUrl: nil,
            content: nil,
            nextPageUrl: tocRule?.nextTocUrl,
            moreKeys: nil
        )

        let contentAction = SourceAction(
            actionID: "chapterContent",
            parserID: "Legado",
            host: legado.bookSourceUrl,
            httpHeaders: headers,
            validConfig: nil,
            responseFormatType: inferResponseFormat(listRule: nil, fieldRules: [
                contentRule?.content,
                contentRule?.title,
                contentNextPageUrl
            ]),
            responseDecryptType: nil,
            jsParser: nil,
            requestInfo: "%@result",
            list: nil,
            bookName: nil,
            title: contentRule?.title,
            detailUrl: nil,
            url: nil,
            author: nil,
            cover: nil,
            desc: nil,
            cat: nil,
            status: nil,
            lastChapterTitle: nil,
            updateTime: nil,
            chapterListUrl: nil,
            content: contentRule?.content,
            nextPageUrl: contentNextPageUrl,
            moreKeys: legadoContentMoreKeys(contentRule, reviewRule: reviewRule)
        )

        let bookWorld = makeBookWorldAction(
            legado: legado,
            exploreRule: exploreRule,
            searchRule: searchRule,
            headers: headers
        )

        return BookSource(
            sourceName: legado.bookSourceName,
            sourceUrl: legado.bookSourceUrl,
            sourceGroup: legado.bookSourceGroup,
            sourceType: legado.sourceTypeString,
            enable: legado.isEnabled ? 1 : 0,
            weight: String(legado.normalizedWeight),
            miniAppVersion: nil,
            lastModifyTime: legado.lastUpdateTime?.stringValue,
            httpHeaders: headers,
            searchBook: searchAction,
            bookDetail: detailAction,
            chapterList: chapterListAction,
            chapterContent: contentAction,
            bookWorld: bookWorld,
            legadoSource: legado
        )
    }

    static func parseHeaders(_ raw: String?) -> [String: String]? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let data = raw.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let headers = object.reduce(into: [String: String]()) { partial, entry in
                let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
                let value = String(describing: entry.value).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, !value.isEmpty else { return }
                partial[key] = value
            }
            return headers.isEmpty ? nil : headers
        }

        var headers: [String: String] = [:]
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let separator = trimmed.firstIndex(of: ":") ?? trimmed.firstIndex(of: "=")
            guard let separator else { continue }
            let key = trimmed[..<separator].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = trimmed[trimmed.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !value.isEmpty else { continue }
            headers[String(key)] = String(value)
        }
        return headers.isEmpty ? nil : headers
    }

    private static func makeBookWorldAction(
        legado: LegadoBookSource,
        exploreRule: LegadoExploreRule?,
        searchRule: LegadoSearchRule?,
        headers: [String: String]?
    ) -> [String: SourceAction]? {
        guard let exploreURL = legado.exploreUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !exploreURL.isEmpty else {
            return nil
        }
        let trimmedExplore = exploreURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let looksLikeArray = trimmedExplore.first == "[" && trimmedExplore.last == "]"

        if let actions = parseExploreURLEntries(
            exploreURL: exploreURL,
            legado: legado,
            exploreRule: exploreRule,
            searchRule: searchRule,
            headers: headers
        ), !actions.isEmpty {
            return actions
        }
        if let actions = parseLineStyleExploreURLEntries(
            exploreURL: exploreURL,
            legado: legado,
            exploreRule: exploreRule,
            searchRule: searchRule,
            headers: headers
        ), !actions.isEmpty {
            return actions
        }
        if looksLikeArray {
            return nil
        }

        let action = SourceAction(
            actionID: "bookWorld",
            parserID: "Legado",
            host: legado.bookSourceUrl,
            httpHeaders: headers,
            validConfig: nil,
            responseFormatType: inferResponseFormat(listRule: exploreRule?.bookList, fieldRules: [
                exploreRule?.name,
                exploreRule?.author,
                exploreRule?.intro,
                exploreRule?.kind,
                exploreRule?.lastChapter,
                exploreRule?.bookUrl,
                exploreRule?.coverUrl
            ]),
            responseDecryptType: nil,
            jsParser: nil,
            requestInfo: exploreURL,
            list: exploreRule?.bookList,
            bookName: exploreRule?.name,
            title: exploreRule?.name,
            detailUrl: exploreRule?.bookUrl,
            url: exploreRule?.bookUrl,
            author: exploreRule?.author,
            cover: exploreRule?.coverUrl,
            desc: exploreRule?.intro,
            cat: exploreRule?.kind,
            status: nil,
            lastChapterTitle: exploreRule?.lastChapter,
            updateTime: exploreRule?.updateTime,
            chapterListUrl: nil,
            content: nil,
            nextPageUrl: nil,
            moreKeys: sourceActionMoreKeys([
                ("requestFilters", legado.exploreScreen),
                ("legadoBookWorldRuleSource", "ruleExplore")
            ])
        )
        return ["发现": action]
    }

    private static func parseExploreURLEntries(
        exploreURL: String,
        legado: LegadoBookSource,
        exploreRule: LegadoExploreRule?,
        searchRule: LegadoSearchRule?,
        headers: [String: String]?
    ) -> [String: SourceAction]? {
        guard let kinds = parseExploreKinds(exploreURL: exploreURL),
              !kinds.isEmpty else {
            return nil
        }

        var nameCounter: [String: Int] = [:]
        var actions: [String: SourceAction] = [:]

        let listRule = exploreRule?.bookList ?? searchRule?.bookList
        let nameRule = exploreRule?.name ?? searchRule?.name
        let authorRule = exploreRule?.author ?? searchRule?.author
        let introRule = exploreRule?.intro ?? searchRule?.intro
        let kindRule = exploreRule?.kind ?? searchRule?.kind
        let lastChapterRule = exploreRule?.lastChapter ?? searchRule?.lastChapter
        let bookUrlRule = exploreRule?.bookUrl ?? searchRule?.bookUrl
        let coverRule = exploreRule?.coverUrl ?? searchRule?.coverUrl
        let updateTimeRule = exploreRule?.updateTime ?? searchRule?.updateTime
        let wordCountRule = exploreRule?.wordCount ?? searchRule?.wordCount

        for kind in kinds {
            let action = SourceAction(
                actionID: "bookWorld",
                parserID: "Legado",
                host: legado.bookSourceUrl,
                httpHeaders: headers,
                validConfig: nil,
                responseFormatType: inferResponseFormat(listRule: listRule, fieldRules: [
                    nameRule,
                    authorRule,
                    introRule,
                    kindRule,
                    lastChapterRule,
                    bookUrlRule,
                    coverRule,
                    wordCountRule
                ]),
                responseDecryptType: nil,
                jsParser: nil,
                requestInfo: kind.url,
                list: listRule,
                bookName: nameRule,
                title: nameRule,
                detailUrl: bookUrlRule,
                url: bookUrlRule,
                author: authorRule,
                cover: coverRule,
                desc: introRule,
                cat: kindRule,
                status: nil,
                lastChapterTitle: lastChapterRule,
                updateTime: updateTimeRule,
                chapterListUrl: nil,
                content: nil,
                nextPageUrl: nil,
                moreKeys: mergingMoreKeys(
                    [
                        "legadoDisplayName": .string(kind.title),
                        "legadoBookWorldRuleSource": .string("ruleExplore")
                    ],
                    [
                        ("requestFilters", legado.exploreScreen),
                        ("wordCount", wordCountRule)
                    ]
                )
            )

            let actionKey = uniqueActionKey(for: kind.title, counter: &nameCounter)
            actions[actionKey] = action
        }

        return actions.isEmpty ? nil : actions
    }

    /// 发现项的 url 整个是 `{{ java.startBrowser(...) }}` 这类只做动作的脚本时（Legado 点击后
    /// 打开网页/弹提示，不加载书单），返回里面的脚本，让发现页把它当按钮执行，而不是去请求书单。
    static func actionOnlyExploreScript(fromURL url: String?) -> String? {
        guard let trimmed = url?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.hasPrefix("{{"), trimmed.hasSuffix("}}"), trimmed.count > 4 else { return nil }
        let inner = String(trimmed.dropFirst(2).dropLast(2))
        guard !inner.contains("{{"), !inner.contains("}}") else { return nil }
        let actionCalls = ["java.startBrowser", "java.startBrowserAwait", "java.toast", "java.longToast",
                           "java.showBrowser", "java.openUrl", "java.open(", "java.refreshExplore"]
        guard actionCalls.contains(where: { inner.contains($0) }) else { return nil }
        return inner.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 「数据」标签入口：去空白、跳过无效项，相同统计键只保留第一条。
    static func discoverDataMetrics(_ raw: [LegadoDiscoverDataItem]?) -> [LegadoDiscoverDataItem] {
        var seenKeys = Set<String>()
        var items: [LegadoDiscoverDataItem] = []
        for item in raw ?? [] {
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = item.key.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = item.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !key.isEmpty, !url.isEmpty, seenKeys.insert(key).inserted else { continue }
            let note = item.note?.trimmingCharacters(in: .whitespacesAndNewlines)
            let limit = item.candidateLimit.flatMap { $0 > 0 ? $0 : nil }
            items.append(LegadoDiscoverDataItem(
                title: title,
                key: key,
                url: url,
                localSort: item.localSort == true ? true : nil,
                candidateLimit: item.localSort == true ? limit : nil,
                note: note?.isEmpty == false ? note : nil
            ))
        }
        return items
    }

    static func parseExploreKinds(exploreURL: String) -> [LegadoExploreKind]? {
        let trimmed = exploreURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isLegadoExploreJavaScript(trimmed) else {
            return nil
        }

        if let array = parseJSONLikeArray(trimmed), !array.isEmpty {
            let kinds = array.compactMap { item -> LegadoExploreKind? in
                guard let title = stringValue(item["title"])?.nonBlank,
                      let url = stringValue(item["url"])?.nonBlank,
                      actionOnlyExploreScript(fromURL: url) == nil else {
                    return nil
                }
                return LegadoExploreKind(title: title, url: url)
            }
            return kinds.isEmpty ? nil : kinds
        }

        guard trimmed.contains("::") else {
            return nil
        }

        let normalized = trimmed.replacingOccurrences(of: "&&", with: "\n")
        let kinds = normalized.components(separatedBy: .newlines).compactMap { rawLine -> LegadoExploreKind? in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let separator = line.range(of: "::") else { return nil }
            let title = line[..<separator.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let url = line[separator.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let title = String(title).nonBlank,
                  let url = String(url).nonBlank else {
                return nil
            }
            return LegadoExploreKind(title: title, url: url)
        }
        return kinds.isEmpty ? nil : kinds
    }

    /// Legado shows an explore kind with a blank `url` as plain, non-clickable text. We do not render those,
    /// but when a menu has no usable category they are the source's own explanation
    /// (e.g. "请先登陆，登陆后刷新发现页即可"), so surface them instead of a generic error.
    /// Entries carrying a `type` (newer Legado select/toggle/button controls) are widgets, not notices.
    static func exploreNoticeTitles(fromMenuText text: String) -> [String] {
        guard let array = parseJSONLikeArray(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return []
        }
        return exploreNoticeTitles(fromObjects: array)
    }

    /// 把发现菜单解析成有序的菜单项：分类、控件（select/toggle/button/text）、分组标题。
    /// 与 `parseExploreKinds` 并存：后者只给出可点分类，前者保留菜单的完整结构。
    static func exploreMenuItems(fromMenuText text: String) -> [ExploreMenuItem] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let array = parseJSONLikeArray(trimmed) {
            return exploreMenuItems(fromObjects: array)
        }
        // 行式 `标题::URL`：只有分类。
        return (parseExploreKinds(exploreURL: trimmed) ?? []).enumerated().map { index, kind in
            ExploreMenuItem(
                id: "\(index)#\(kind.title)", kind: .category, title: kind.title, url: kind.url,
                chars: [], defaultValue: nil, action: nil, viewName: nil, widthPercent: nil
            )
        }
    }

    static func exploreMenuItems(fromObjects objects: [[String: Any]]) -> [ExploreMenuItem] {
        var items: [ExploreMenuItem] = []
        for (index, object) in objects.enumerated() {
            let title = stringValue(object["title"])?.nonBlank
            let typeName = stringValue(object["type"])?.nonBlank?.lowercased()
            let url = stringValue(object["url"])?.nonBlank
            let chars = (object["chars"] as? [Any] ?? []).compactMap { stringValue($0) }
            let widthPercent = (object["style"] as? [String: Any])
                .flatMap { stringValue($0["layout_flexBasisPercent"]) }
                .flatMap(Double.init)
                .flatMap { $0 > 0 ? $0 : nil }

            let kind: ExploreMenuItem.Kind
            let urlAction = typeName == nil ? actionOnlyExploreScript(fromURL: url) : nil
            switch typeName {
            case "select": kind = .select
            case "toggle": kind = .toggle
            case "button": kind = .button
            case "text": kind = .text
            default:
                if urlAction != nil {
                    kind = .button
                } else if url != nil {
                    kind = .category
                } else if let title, title.contains(where: { $0.isLetter || $0.isNumber }) {
                    kind = .header
                } else {
                    continue
                }
            }
            guard let title else { continue }
            if kind == .category, url == nil { continue }
            items.append(ExploreMenuItem(
                id: "\(index)#\(title)",
                kind: kind,
                title: title,
                url: kind == .category ? url : nil,
                chars: chars,
                defaultValue: stringValue(object["default"])?.nonBlank,
                action: stringValue(object["action"])?.nonBlank ?? urlAction,
                viewName: stringValue(object["viewName"])?.nonBlank,
                widthPercent: widthPercent
            ))
        }
        return items
    }

    static func exploreNoticeTitles(fromObjects objects: [[String: Any]]) -> [String] {
        var seen = Set<String>()
        var titles: [String] = []
        for object in objects {
            guard object["type"] == nil,
                  stringValue(object["url"])?.nonBlank == nil,
                  let title = stringValue(object["title"])?.nonBlank else { continue }
            // Filler cells such as "--" only pad a flex row.
            guard title.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            if seen.insert(title).inserted { titles.append(title) }
        }
        return Array(titles.prefix(3))
    }

    private static func parseLineStyleExploreURLEntries(
        exploreURL: String,
        legado: LegadoBookSource,
        exploreRule: LegadoExploreRule?,
        searchRule: LegadoSearchRule?,
        headers: [String: String]?
    ) -> [String: SourceAction]? {
        let trimmed = exploreURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isLegadoExploreJavaScript(trimmed),
              trimmed.contains("::") else {
            return nil
        }

        let listRule = exploreRule?.bookList ?? searchRule?.bookList
        let nameRule = exploreRule?.name ?? searchRule?.name
        let authorRule = exploreRule?.author ?? searchRule?.author
        let introRule = exploreRule?.intro ?? searchRule?.intro
        let kindRule = exploreRule?.kind ?? searchRule?.kind
        let lastChapterRule = exploreRule?.lastChapter ?? searchRule?.lastChapter
        let bookUrlRule = exploreRule?.bookUrl ?? searchRule?.bookUrl
        let coverRule = exploreRule?.coverUrl ?? searchRule?.coverUrl
        let updateTimeRule = exploreRule?.updateTime ?? searchRule?.updateTime
        let wordCountRule = exploreRule?.wordCount ?? searchRule?.wordCount

        var nameCounter: [String: Int] = [:]
        var actions: [String: SourceAction] = [:]
        for line in trimmed.components(separatedBy: .newlines) {
            let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let separator = line.range(of: "::") else { continue }
            let title = line[..<separator.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let requestInfo = line[separator.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !requestInfo.isEmpty else { continue }

            let action = SourceAction(
                actionID: "bookWorld",
                parserID: "Legado",
                host: legado.bookSourceUrl,
                httpHeaders: headers,
                validConfig: nil,
                responseFormatType: inferResponseFormat(listRule: listRule, fieldRules: [
                    nameRule,
                    authorRule,
                    introRule,
                    kindRule,
                    lastChapterRule,
                    bookUrlRule,
                    coverRule,
                    wordCountRule
                ]),
                responseDecryptType: nil,
                jsParser: nil,
                requestInfo: String(requestInfo),
                list: listRule,
                bookName: nameRule,
                title: nameRule,
                detailUrl: bookUrlRule,
                url: bookUrlRule,
                author: authorRule,
                cover: coverRule,
                desc: introRule,
                cat: kindRule,
                status: nil,
                lastChapterTitle: lastChapterRule,
                updateTime: updateTimeRule,
                chapterListUrl: nil,
                content: nil,
                nextPageUrl: nil,
                moreKeys: mergingMoreKeys(
                    [
                        "legadoDisplayName": .string(String(title)),
                        "legadoBookWorldRuleSource": .string("ruleExplore")
                    ],
                    [
                        ("requestFilters", legado.exploreScreen),
                        ("wordCount", wordCountRule)
                    ]
                )
            )

            let actionKey = uniqueActionKey(for: String(title), counter: &nameCounter)
            actions[actionKey] = action
        }

        return actions.isEmpty ? nil : actions
    }

    private static func parseJSONLikeArray(_ raw: String) -> [[String: Any]]? {
        if let strict = decodeJSONArray(from: raw) {
            return strict
        }

        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        guard let relaxed = relaxedJSONLikeArrayText(from: normalized) else {
            return nil
        }
        return decodeJSONArray(from: relaxed)
    }

    private static func decodeJSONArray(from text: String) -> [[String: Any]]? {
        guard let data = text.data(using: .utf8),
              let decoded = try? JSONSerialization.jsonObject(with: data),
              let array = decoded as? [[String: Any]] else {
            return nil
        }
        return array
    }

    private static func relaxedJSONLikeArrayText(from text: String) -> String? {
        var relaxed = text
        guard !relaxed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        relaxed = escapeNewlinesInsideJSONStrings(relaxed)
        if decodeJSONArray(from: relaxed) != nil {
            return relaxed
        }

        if let singleQuoteRegex = try? NSRegularExpression(pattern: "'([^'\\\\]*(?:\\\\.[^'\\\\]*)*)'") {
            let ns = NSString(string: relaxed)
            let matches = singleQuoteRegex.matches(in: relaxed, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                guard match.numberOfRanges == 2 else { continue }
                let inner = ns.substring(with: match.range(at: 1))
                    // Gson-lenient input escapes the quote as \' inside single-quoted strings; JSON has no such escape.
                    .replacingOccurrences(of: "\\'", with: "'")
                    .replacingOccurrences(of: "\\\\", with: "\\\\\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                relaxed = NSString(string: relaxed).replacingCharacters(in: match.range, with: "\"\(inner)\"")
            }
        }

        if let keyRegex = try? NSRegularExpression(pattern: "(?m)([\\{,]\\s*)([A-Za-z_][A-Za-z0-9_]*)(\\s*:)") {
            let ns = NSString(string: relaxed)
            let keyMatches = keyRegex.matches(in: relaxed, range: NSRange(location: 0, length: ns.length))
            for match in keyMatches.reversed() {
                guard match.numberOfRanges == 4 else { continue }
                let keyRange = match.range(at: 2)
                let colonEnd = match.range(at: 3)
                let key = ns.substring(with: keyRange)
                relaxed = NSString(string: relaxed).replacingCharacters(
                    in: NSRange(location: keyRange.location, length: keyRange.length + colonEnd.length),
                    with: "\"\(key)\":"
                )
            }
        }

        if let trailingCommaRegex = try? NSRegularExpression(pattern: ",\\s*([}\\]])") {
            relaxed = trailingCommaRegex.stringByReplacingMatches(
                in: relaxed,
                range: NSRange(location: 0, length: (relaxed as NSString).length),
                withTemplate: "$1"
            )
        }

        return relaxed
    }

    /// Escape literal newlines that appear inside quoted JSON strings.
    /// Legado book sources sometimes embed `{{...}}` template expressions with
    /// newlines inside JSON string values (e.g. exploreUrl arrays).  Standard
    /// JSON forbids unescaped control characters in strings, so `JSONSerialization`
    /// rejects them.  This pass replaces `\n` / `\r` inside quoted strings with `\\n` / `\\r`
    /// while leaving structural whitespace (outside strings) untouched.
    private static func escapeNewlinesInsideJSONStrings(_ text: String) -> String {
        var result: [Character] = []
        result.reserveCapacity(text.count)
        var inString = false
        var prev: Character = "\0"
        for ch in text {
            if ch == "\"" && prev != "\\" {
                inString.toggle()
                result.append(ch)
            } else if inString && ch == "\n" {
                result.append("\\")
                result.append("n")
            } else if inString && ch == "\r" {
                result.append("\\")
                result.append("r")
            } else {
                result.append(ch)
            }
            prev = ch
        }
        return String(result)
    }

    private static func uniqueActionKey(for title: String, counter: inout [String: Int]) -> String {
        let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = counter[normalized] ?? 0
        counter[normalized] = current + 1
        return current == 0 ? normalized : "\(normalized)#\(current + 1)"
    }

    private static func sourceActionMoreKeys(_ pairs: [(String, String?)]) -> [String: SourceScalar]? {
        let values = pairs.reduce(into: [String: SourceScalar]()) { result, pair in
            guard let value = pair.1?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else {
                return
            }
            result[pair.0] = .string(value)
        }
        return values.isEmpty ? nil : values
    }

    private static func mergingMoreKeys(
        _ base: [String: SourceScalar],
        _ pairs: [(String, String?)]
    ) -> [String: SourceScalar] {
        var values = base
        for pair in pairs {
            guard let value = pair.1?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else {
                continue
            }
            values[pair.0] = .string(value)
        }
        return values
    }

    private static func isLegadoExploreJavaScript(_ value: String) -> Bool {
        let lowered = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered.hasPrefix("@js:") || lowered.hasPrefix("<js>")
    }

    private static func legadoContentMoreKeys(_ contentRule: LegadoContentRule?, reviewRule: LegadoReviewRule?) -> [String: SourceScalar]? {
        var keys: [String: SourceScalar] = [:]
        if let sourceRegex = contentRule?.sourceRegex?.trimmingCharacters(in: .whitespacesAndNewlines), !sourceRegex.isEmpty {
            keys["sourceRegex"] = .string(sourceRegex)
        }
        if let webJs = contentRule?.webJs?.trimmingCharacters(in: .whitespacesAndNewlines), !webJs.isEmpty {
            keys["webJs"] = .string(webJs)
        }
        if let replaceRegex = contentRule?.replaceRegex?.trimmingCharacters(in: .whitespacesAndNewlines), !replaceRegex.isEmpty {
            keys["replaceRegex"] = .string(replaceRegex)
        }
        addReviewRuleMoreKeys(reviewRule, to: &keys)
        return keys.isEmpty ? nil : keys
    }

    private static func addReviewRuleMoreKeys(_ reviewRule: LegadoReviewRule?, to keys: inout [String: SourceScalar]) {
        guard let reviewRule else { return }
        for pair in [
            ("reviewUrl", reviewRule.reviewUrl),
            ("reviewAvatarRule", reviewRule.avatarRule),
            ("reviewContentRule", reviewRule.contentRule),
            ("reviewPostTimeRule", reviewRule.postTimeRule),
            ("reviewQuoteUrl", reviewRule.reviewQuoteUrl),
            ("reviewVoteUpUrl", reviewRule.voteUpUrl),
            ("reviewVoteDownUrl", reviewRule.voteDownUrl),
            ("reviewPostReviewUrl", reviewRule.postReviewUrl),
            ("reviewPostQuoteUrl", reviewRule.postQuoteUrl),
            ("reviewDeleteUrl", reviewRule.deleteUrl)
        ] {
            guard let value = pair.1?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
                continue
            }
            keys[pair.0] = .string(value)
        }
    }

    private static func inferResponseFormat(listRule: String?, fieldRules: [String?]) -> String {
        let rules = ([listRule] + fieldRules)
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !rules.isEmpty else { return "html" }
        let hasJSONRule = rules.contains { rule in
            rule.hasPrefix("$.") || rule.hasPrefix("$[") || rule.lowercased().hasPrefix("@json:")
        }
        return hasJSONRule ? "json" : "html"
    }

    private static func stringValue(_ value: Any?) -> String? {
        guard let value else { return nil }
        switch value {
        case let text as String:
            return text
        case let number as NSNumber:
            return number.stringValue
        case let bool as Bool:
            return bool ? "true" : "false"
        default:
            return nil
        }
    }

    private static func decodeEmbeddedJSONObject(_ raw: String) -> Any? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              JSONSerialization.isValidJSONObject(object) else {
            return nil
        }
        return object
    }
}

private extension String {
    var nonBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct ResolvedDiscoverEntry: Hashable {
    let entry: DiscoverFilterEntry
    let action: NormalizedSourceAction
}

actor DiscoverEntryResolver {
    private let ruleAnalyzer: LegadoRuleAnalyzer
    private struct CachedExploreMenu {
        let kinds: [LegadoExploreKind]
        let items: [ExploreMenuItem]
    }
    // Cache menu parsing only. Actions also depend on the current source rules and headers.
    private var cache: [String: CachedExploreMenu] = [:]
    private let logger: AppLogger?
    private var failures: [String: String] = [:]
    private var menus: [String: [ExploreMenuItem]] = [:]
    private let exploreInfoStore: ExploreInfoStore

    init(
        htmlXPathParser: HTMLXPathParser,
        jsonPathParser: JSONPathParser,
        javaScriptRuntime: JSRuntime,
        urlNormalizer: URLNormalizer,
        logger: AppLogger? = nil,
        exploreInfoStore: ExploreInfoStore = .shared
    ) {
        self.exploreInfoStore = exploreInfoStore
        self.logger = logger
        self.ruleAnalyzer = LegadoRuleAnalyzer(
            htmlXPathParser: htmlXPathParser,
            jsonPathParser: jsonPathParser,
            javaScriptRuntime: javaScriptRuntime,
            urlNormalizer: urlNormalizer
        )
    }

    static func isDiscoverEligible(_ source: StoredSource) -> Bool {
        if let legado = source.source.legadoSource {
            return legado.isEnabled
                && legado.isExploreEnabled
                && legado.exploreUrl?.nonBlank != nil
        }
        return source.normalized.isEnabled && !source.normalized.bookWorld.isEmpty
    }

    func entries(for source: StoredSource) async -> [ResolvedDiscoverEntry] {
        guard !Task.isCancelled else { return [] }
        if let legado = source.source.legadoSource {
            return await legadoEntries(for: source, legado: legado)
        }

        return DiscoverFilterParser.entries(for: source.normalized).compactMap { entry in
            guard let action = source.normalized.bookWorld[entry.actionKey] else { return nil }
            return ResolvedDiscoverEntry(entry: entry, action: action)
        }
    }

    func failureMessage(for source: StoredSource) -> String? {
        failures[source.alias]
    }

    struct BookSearchRequest: Equatable {
        let keyword: String
        let scope: String
    }

    struct ExploreActionOutcome: Equatable {
        /// 动作执行后的 infoMap（已持久化）。
        var infoMap: [String: String]
        /// 脚本调用了 `java.refreshExplore()`：发现页应重新生成菜单。
        var refreshRequested: Bool
        var errorMessage: String?
        var search: BookSearchRequest?
        var loginRequested = false
    }

    /// 执行控件的 `action`（新版发现筛选）。`value` 是用户刚选的值，会先写入 `infoMap[item.title]`，
    /// 与 Legado 一致：动作脚本里读 `infoMap[title]` 得到的就是新值。
    func runExploreAction(
        for source: StoredSource,
        item: ExploreMenuItem,
        value: String?,
        textValues: [String: String] = [:]
    ) -> ExploreActionOutcome {
        guard let legado = source.source.legadoSource else {
            return ExploreActionOutcome(infoMap: [:], refreshRequested: false, errorMessage: "不是开源阅读书源")
        }
        let key = legado.bookSourceUrl
        var infoMap = exploreInfoStore.infoMap(forSource: key)
        infoMap.merge(textValues) { _, draft in draft }
        if let value { infoMap[item.title] = value }
        exploreInfoStore.save(infoMap, forSource: key)

        guard let action = item.action?.trimmingCharacters(in: .whitespacesAndNewlines), !action.isEmpty else {
            return ExploreActionOutcome(infoMap: infoMap, refreshRequested: false, errorMessage: nil)
        }
        let script = """
        @js:
        (function() {
            var previous = Object.getOwnPropertyDescriptor(java, 'searchBook');
            var previousOpen = Object.getOwnPropertyDescriptor(java, 'open');
            var open = java.open;
            var search;
            var loginRequested = false;
            try {
                java.searchBook = function(keyword, scope) {
                    search = {keyword: String(keyword || ''), scope: String(scope || '')};
                };
                java.open = function(type) {
                    if (String(type || '').toLowerCase() === 'login') {
                        loginRequested = true;
                        return;
                    }
                    return open.apply(this, arguments);
                };
                (function() { \(action)
                }).call(this);
            } finally {
                if (previous) Object.defineProperty(java, 'searchBook', previous);
                else delete java.searchBook;
                if (previousOpen) Object.defineProperty(java, 'open', previousOpen);
                else delete java.open;
            }
            return JSON.stringify({
                infoMap: infoMap, refresh: __exploreState.refresh === true, search: search, loginRequested: loginRequested
            });
        }).call(this);
        """
        let params = LegadoRuntimeParams(
            key: nil,
            page: 1,
            baseURL: key,
            book: [:],
            chapter: [:],
            filters: [:],
            source: legado,
            extras: ["exploreInfoMap": exploreInfoStore.jsonString(forSource: key)]
        )
        do {
            let output = try ruleAnalyzer.evaluateLegadoJS(
                script: script,
                result: "",
                params: params,
                executionContext: .baseSource
            )
            guard let text = output as? String,
                  let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return ExploreActionOutcome(infoMap: infoMap, refreshRequested: false, errorMessage: nil)
            }
            if let updated = object["infoMap"] as? [String: Any] {
                infoMap = updated.reduce(into: [:]) { partial, entry in
                    if let text = Self.infoMapText(entry.value) { partial[entry.key] = text }
                }
                exploreInfoStore.save(infoMap, forSource: key)
            }
            return ExploreActionOutcome(
                infoMap: infoMap,
                refreshRequested: (object["refresh"] as? Bool) == true,
                errorMessage: nil,
                search: (object["search"] as? [String: String]).flatMap { values in
                    guard let keyword = values["keyword"] else { return nil }
                    return BookSearchRequest(keyword: keyword, scope: values["scope"] ?? "")
                },
                loginRequested: (object["loginRequested"] as? Bool) == true
            )
        } catch {
            logger?.logRuntime(
                "[discover.action] source=\(source.alias) item=\(item.title) error=\(error.localizedDescription)",
                category: "source",
                level: .error
            )
            return ExploreActionOutcome(infoMap: infoMap, refreshRequested: false, errorMessage: error.localizedDescription)
        }
    }

    private static func infoMapText(_ value: Any) -> String? {
        if value is NSNull { return nil }
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return String(describing: value)
    }

    func infoMap(for source: StoredSource) -> [String: String] {
        guard let legado = source.source.legadoSource else { return [:] }
        return exploreInfoStore.infoMap(forSource: legado.bookSourceUrl)
    }

    /// 最近一次 `entries(for:)` 解析出的完整菜单（含控件与分组标题），供发现页渲染。
    func menuItems(for source: StoredSource) -> [ExploreMenuItem] {
        menus[source.alias] ?? []
    }

    private func legadoEntries(for source: StoredSource, legado: LegadoBookSource) async -> [ResolvedDiscoverEntry] {
        guard Self.isDiscoverEligible(source),
              let exploreURL = legado.exploreUrl?.nonBlank else {
            failures[source.alias] = nil
            menus[source.alias] = nil
            return []
        }

        let cacheKey = "\(legado.bookSourceUrl)|\(exploreURL)"
        let isDynamic = isExploreJavaScript(exploreURL)
        // JS menus may depend on persisted settings, cookies and remote data.
        // The script identity alone is not a cache identity for those results.
        let kinds: [LegadoExploreKind]
        let menuItems: [ExploreMenuItem]
        var notices: [String] = []
        if !isDynamic, let cached = cache[cacheKey] {
            kinds = cached.kinds
            menuItems = cached.items
        } else if isDynamic {
            do {
                let resolvedMenu = try resolveJavaScriptExploreKinds(exploreURL: exploreURL, legado: legado)
                kinds = resolvedMenu.kinds
                notices = resolvedMenu.notices
                menuItems = resolvedMenu.items
            } catch {
                if error is CancellationError || Task.isCancelled {
                    logger?.logRuntime("[discover.resolve] source=\(source.alias) cancelled", category: "source", level: .info)
                    return []
                }
                let message = "发现分类脚本执行失败：\(error.localizedDescription)"
                failures[source.alias] = message
                menus[source.alias] = nil
                logger?.logRuntime(
                    "[discover.resolve] source=\(source.alias) error=\(DiagnosticDescription.error(error))",
                    category: "source",
                    level: .error
                )
                return []
            }
        } else {
            kinds = LegadoSourceAdapter.parseExploreKinds(exploreURL: exploreURL) ?? []
            menuItems = LegadoSourceAdapter.exploreMenuItems(fromMenuText: exploreURL)
        }

        guard !Task.isCancelled else { return [] }
        failures[source.alias] = nil
        menus[source.alias] = menuItems

        let dataMetrics = LegadoSourceAdapter.discoverDataMetrics(legado.discoverData)
        guard let baseAction = baseBookWorldAction(for: source, legado: legado),
              !(kinds.isEmpty && dataMetrics.isEmpty) else {
            failures[source.alias] = notices.isEmpty
                ? "书源没有返回可用的发现分类，请检查登录状态、线路或书源规则。"
                : "书源提示：\(notices.joined(separator: "；"))"
            let reason = kinds.isEmpty && dataMetrics.isEmpty ? "noKinds" : "noBaseAction"
            let notice = notices.first.map { " notice=\(String($0.prefix(80)))" } ?? ""
            logger?.logRuntime("[discover.resolve] source=\(source.alias) kinds=\(kinds.count) data=\(dataMetrics.count) usable=false reason=\(reason) notices=\(notices.count)\(notice)", category: "source", level: .warning)
            return []
        }

        var nameCounter: [String: Int] = [:]
        var resolved = kinds.flatMap { kind -> [ResolvedDiscoverEntry] in
            let actionKey = uniqueActionKey(for: kind.title, counter: &nameCounter)
            let action = actionOverride(from: baseAction, requestInfo: kind.url, displayName: kind.title)
            let entries = DiscoverFilterParser.entries(actionKey: actionKey, action: action)
            return entries.map { ResolvedDiscoverEntry(entry: $0, action: action) }
        }
        for metric in dataMetrics {
            let actionKey = uniqueActionKey(for: "data.\(metric.key)", counter: &nameCounter)
            let action = actionOverride(from: baseAction, requestInfo: metric.url, displayName: metric.title)
            let entry = DiscoverFilterEntry(
                id: "data|\(metric.key)|\(metric.title)",
                label: metric.title,
                actionKey: actionKey,
                filterKey: nil,
                filterValue: nil,
                group: .data,
                additionalFilters: [:],
                metricKey: metric.key,
                localSort: metric.localSort,
                candidateLimit: metric.candidateLimit,
                metricNote: metric.note
            )
            resolved.append(ResolvedDiscoverEntry(entry: entry, action: action))
        }

        if !isDynamic { cache[cacheKey] = CachedExploreMenu(kinds: kinds, items: menuItems) }
        logger?.logRuntime("[discover.resolve] source=\(source.alias) kinds=\(kinds.count) data=\(dataMetrics.count) entries=\(resolved.count)", category: "source")
        return resolved
    }

    private func resolveJavaScriptExploreKinds(
        exploreURL: String,
        legado: LegadoBookSource
    ) throws -> (kinds: [LegadoExploreKind], notices: [String], items: [ExploreMenuItem]) {
        let script = normalizedExploreScript(exploreURL)
        let params = LegadoRuntimeParams(
            key: nil,
            page: 1,
            baseURL: legado.bookSourceUrl,
            book: [:],
            chapter: [:],
            filters: [:],
            source: legado,
            extras: ["exploreInfoMap": exploreInfoStore.jsonString(forSource: legado.bookSourceUrl)]
        )
        let output = try ruleAnalyzer.evaluateLegadoJS(
            script: script,
            result: "",
            params: params,
            executionContext: .baseSource
        )
        let kinds = Self.exploreKinds(from: output)
        if kinds.isEmpty {
            // Explains `usable=false`: an empty string usually means the script
            // swallowed a failed request; a non-empty one means a shape mismatch.
            logger?.logRuntime("[discover.resolve] source=\(legado.bookSourceName) script output=\(Self.exploreOutputShape(output))", category: "source", level: .warning)
        }
        return (kinds, Self.exploreNotices(from: output), Self.exploreMenuItems(from: output))
    }

    private static func exploreOutputShape(_ output: Any) -> String {
        if let text = output as? String {
            let prefix = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40)
            return "String(len=\(text.count) prefix=\(prefix.debugDescription))"
        }
        if let array = output as? NSArray { return "Array(count=\(array.count))" }
        if let dictionary = output as? NSDictionary { return "Object(keys=\(dictionary.count))" }
        return String(describing: type(of: output))
    }

    private static func exploreMenuItems(from output: Any) -> [ExploreMenuItem] {
        if let text = output as? String {
            return LegadoSourceAdapter.exploreMenuItems(fromMenuText: text)
        }
        if let array = output as? [[String: Any]] {
            return LegadoSourceAdapter.exploreMenuItems(fromObjects: array)
        }
        if let nsArray = output as? NSArray {
            let objects = nsArray.compactMap { ($0 as? [String: Any]) ?? ($0 as? NSDictionary as? [String: Any]) }
            return LegadoSourceAdapter.exploreMenuItems(fromObjects: objects)
        }
        if let array = output as? [Any] {
            return LegadoSourceAdapter.exploreMenuItems(fromObjects: array.compactMap { $0 as? [String: Any] })
        }
        return []
    }

    private static func exploreNotices(from output: Any) -> [String] {
        if let text = output as? String {
            return LegadoSourceAdapter.exploreNoticeTitles(fromMenuText: text)
        }
        if let array = output as? [[String: Any]] {
            return LegadoSourceAdapter.exploreNoticeTitles(fromObjects: array)
        }
        if let nsArray = output as? NSArray {
            let objects = nsArray.compactMap { ($0 as? [String: Any]) ?? ($0 as? NSDictionary as? [String: Any]) }
            return LegadoSourceAdapter.exploreNoticeTitles(fromObjects: objects)
        }
        if let array = output as? [Any] {
            return LegadoSourceAdapter.exploreNoticeTitles(fromObjects: array.compactMap { $0 as? [String: Any] })
        }
        return []
    }

    private static func exploreKinds(from output: Any) -> [LegadoExploreKind] {
        if let text = output as? String {
            return LegadoSourceAdapter.parseExploreKinds(exploreURL: text) ?? []
        }
        if let array = output as? [[String: Any]] {
            return exploreKinds(fromArray: array)
        }
        if let nsArray = output as? NSArray {
            let array = nsArray.compactMap { element -> [String: Any]? in
                if let dictionary = element as? [String: Any] {
                    return dictionary
                }
                return element as? NSDictionary as? [String: Any]
            }
            return exploreKinds(fromArray: array)
        }
        if let array = output as? [Any] {
            return exploreKinds(fromArray: array.compactMap { $0 as? [String: Any] })
        }
        return []
    }

    private static func exploreKinds(fromArray array: [[String: Any]]) -> [LegadoExploreKind] {
        array.compactMap { object in
            guard let title = valueString(object["title"])?.nonBlank,
                  let url = valueString(object["url"])?.nonBlank,
                  LegadoSourceAdapter.actionOnlyExploreScript(fromURL: url) == nil else {
                return nil
            }
            return LegadoExploreKind(title: title, url: url)
        }
    }

    private func baseBookWorldAction(for source: StoredSource, legado: LegadoBookSource) -> NormalizedSourceAction? {
        if let existing = source.normalized.bookWorld.values.first {
            return existing
        }

        let rule = legado.ruleExplore
        let searchRule = legado.ruleSearch
        let headers = LegadoSourceAdapter.parseHeaders(legado.header) ?? [:]
        let list = rule?.bookList ?? searchRule?.bookList
        let name = rule?.name ?? searchRule?.name
        let author = rule?.author ?? searchRule?.author
        let intro = rule?.intro ?? searchRule?.intro
        let kind = rule?.kind ?? searchRule?.kind
        let lastChapter = rule?.lastChapter ?? searchRule?.lastChapter
        let updateTime = rule?.updateTime ?? searchRule?.updateTime
        let bookURL = rule?.bookUrl ?? searchRule?.bookUrl
        let cover = rule?.coverUrl ?? searchRule?.coverUrl
        let wordCount = rule?.wordCount ?? searchRule?.wordCount
        var moreKeys: [String: String] = [:]
        if let exploreScreen = legado.exploreScreen?.trimmingCharacters(in: .whitespacesAndNewlines),
           !exploreScreen.isEmpty {
            moreKeys["requestFilters"] = exploreScreen
        }
        if let wordCount = wordCount?.trimmingCharacters(in: .whitespacesAndNewlines),
           !wordCount.isEmpty {
            moreKeys["wordCount"] = wordCount
        }
        if rule?.bookList?.nonBlank != nil {
            moreKeys["legadoBookWorldRuleSource"] = "ruleExplore"
        }

        return NormalizedSourceAction(
            actionID: "bookWorld",
            parserID: "Legado",
            host: legado.bookSourceUrl,
            httpHeaders: headers,
            validConfig: nil,
            responseFormatType: Self.responseFormat(listRule: list, fieldRules: [
                name, author, intro, kind, lastChapter, bookURL, cover, wordCount
            ]),
            responseDecryptType: nil,
            jsParser: nil,
            requestInfo: "",
            list: list,
            bookName: name,
            title: name,
            detailUrl: bookURL,
            url: bookURL,
            author: author,
            cover: cover,
            desc: intro,
            cat: kind,
            status: nil,
            lastChapterTitle: lastChapter,
            updateTime: updateTime,
            chapterListUrl: nil,
            content: nil,
            nextPageUrl: nil,
            moreKeys: moreKeys
        )
    }

    private func actionOverride(
        from base: NormalizedSourceAction,
        requestInfo: String,
        displayName: String
    ) -> NormalizedSourceAction {
        var moreKeys = base.moreKeys
        moreKeys["legadoDisplayName"] = displayName
        moreKeys["legadoBookWorldRuleSource"] = "ruleExplore"
        moreKeys.removeValue(forKey: "legadoBookWorldMode")

        return NormalizedSourceAction(
            actionID: base.actionID,
            parserID: base.parserID,
            host: base.host,
            httpHeaders: base.httpHeaders,
            validConfig: base.validConfig,
            success: base.success,
            responseFormatType: base.responseFormatType,
            responseDecryptType: base.responseDecryptType,
            jsParser: base.jsParser,
            requestInfo: requestInfo,
            list: base.list,
            bookName: base.bookName,
            title: base.title,
            detailUrl: base.detailUrl,
            url: base.url,
            author: base.author,
            cover: base.cover,
            desc: base.desc,
            cat: base.cat,
            status: base.status,
            lastChapterTitle: base.lastChapterTitle,
            updateTime: base.updateTime,
            chapterListUrl: base.chapterListUrl,
            content: base.content,
            nextPageUrl: base.nextPageUrl,
            moreKeys: moreKeys
        )
    }

    private func normalizedExploreScript(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("@js:") {
            return trimmed
        }
        if trimmed.lowercased().hasPrefix("<js>"), trimmed.lowercased().hasSuffix("</js>") {
            return "@js:\n\(String(trimmed.dropFirst(4).dropLast(5)))"
        }
        return "@js:\n\(trimmed)"
    }

    private func isExploreJavaScript(_ raw: String) -> Bool {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered.hasPrefix("@js:") || lowered.hasPrefix("<js>")
    }

    private func uniqueActionKey(for title: String, counter: inout [String: Int]) -> String {
        let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = counter[normalized] ?? 0
        counter[normalized] = current + 1
        return current == 0 ? normalized : "\(normalized)#\(current + 1)"
    }

    private static func responseFormat(listRule: String?, fieldRules: [String?]) -> String {
        let rules = ([listRule] + fieldRules)
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !rules.isEmpty else { return "html" }
        return rules.contains { $0.hasPrefix("$.") || $0.hasPrefix("$[") || $0.lowercased().hasPrefix("@json:") }
            ? "json"
            : "html"
    }

    private static func valueString(_ value: Any?) -> String? {
        guard let value else { return nil }
        switch value {
        case let text as String:
            return text
        case let number as NSNumber:
            return number.stringValue
        case let bool as Bool:
            return bool ? "true" : "false"
        default:
            return nil
        }
    }
}

struct LegadoCompatibilityReport: Hashable {
    struct Summary: Hashable {
        let totalSources: Int
        let textSources: Int
        let discoverableSources: Int
        let unsupportedSources: Int
        let featureCounts: [Feature: Int]
        let riskCounts: [RiskCategory: Int]
    }

    struct Entry: Hashable {
        let sourceName: String
        let sourceURL: String
        let sourceType: String
        let discoverable: Bool
        let features: Set<Feature>
        let risks: Set<RiskCategory>
        let unsupportedReasons: [String]
        /// 漫画独立评估（PR-1）：仅 comic 类型非 nil。
        let manga: MangaSourceAssessment?

        var isSupportedCandidate: Bool {
            unsupportedReasons.isEmpty
        }

        var riskLevel: String {
            if !unsupportedReasons.isEmpty {
                return "unsupported"
            }
            if risks.contains(.nonTextSource) || risks.contains(.webView) || risks.contains(.login) {
                return "high"
            }
            if risks.contains(.jsBridge) || risks.contains(.searchURLSyntax) || risks.contains(.customRequest) {
                return "medium"
            }
            if risks.isEmpty {
                return "low"
            }
            return "watch"
        }
    }

    enum Feature: String, CaseIterable, Hashable, Codable {
        case discoverMenu
        case discoverJavaScript
        case discoverJSON
        case jsLib
        case requestJavaScript
        case inlineJavaScript
        case postRequest
        case customHeaders
        case charset
        case retry
        case jsonRule
        case xpathRule
        case cssRule
        case jsRule
        case jsoupBridge
        case sourceRegex
        case webJs
        case webView
        case replaceRegex
        case paginatedContent
        case cookieOrLogin
        case crypto
        case exploreScreen
        case nonText
        /// 漫画类型且有正文规则：图片清单可提取（PR-1 基线，不代表阅读引擎就绪）。
        case mangaContent
    }

    enum RiskCategory: String, CaseIterable, Hashable, Codable {
        case searchURLSyntax
        case customRequest
        case directoryPagination
        case directoryPreUpdateJS
        case contentPagination
        case jsBridge
        case webView
        case login
        case imageDecode
        case nonTextSource
        case crypto
        case sourceRegex
        case replaceRegex
    }

    let entries: [Entry]
    let summary: Summary

    static func make(from sources: [LegadoBookSource]) -> LegadoCompatibilityReport {
        let entries = sources.map(entry(for:))
        var featureCounts: [Feature: Int] = [:]
        var riskCounts: [RiskCategory: Int] = [:]
        for entry in entries {
            for feature in entry.features {
                featureCounts[feature, default: 0] += 1
            }
            for risk in entry.risks {
                riskCounts[risk, default: 0] += 1
            }
        }
        let summary = Summary(
            totalSources: entries.count,
            textSources: entries.filter { $0.sourceType == "text" }.count,
            discoverableSources: entries.filter(\.discoverable).count,
            unsupportedSources: entries.filter { !$0.unsupportedReasons.isEmpty }.count,
            featureCounts: featureCounts,
            riskCounts: riskCounts
        )
        return LegadoCompatibilityReport(entries: entries, summary: summary)
    }

    static func make(jsonData: Data) throws -> LegadoCompatibilityReport {
        let object = try JSONSerialization.jsonObject(with: jsonData)
        let sourceObjects: [[String: Any]]
        if let array = object as? [[String: Any]] {
            sourceObjects = array
        } else if let dictionary = object as? [String: Any] {
            sourceObjects = dictionary.values.compactMap { $0 as? [String: Any] }
        } else {
            throw ReaderError.invalidJSON
        }
        let sources = try sourceObjects
            .filter(LegadoSourceAdapter.isLegadoSourceObject(_:))
            .map(LegadoSourceAdapter.decodeLegadoSource(from:))
        return make(from: sources)
    }

    private static func entry(for source: LegadoBookSource) -> Entry {
        let text = allRuleText(for: source)
        let explore = source.exploreUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var features = Set<Feature>()
        if !explore.isEmpty { features.insert(.discoverMenu) }
        if isJavaScript(explore) { features.insert(.discoverJavaScript) }
        if explore.hasPrefix("[") || explore.hasPrefix("{") { features.insert(.discoverJSON) }
        if source.jsLib?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false { features.insert(.jsLib) }
        if allRequestRules(for: source).contains(where: isJavaScript) { features.insert(.requestJavaScript) }
        if text.contains("{{"), text.contains("}}") { features.insert(.inlineJavaScript) }
        if containsAny(text, needles: ["\"method\":\"POST\"", "\"method\": \"POST\"", "\"POST\":true", "\"POST\": true", "httpParams", "method: \"POST\"", "method:'POST'"]) {
            features.insert(.postRequest)
        }
        if source.header?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false || text.contains("httpHeaders") || text.contains("\"headers\"") {
            features.insert(.customHeaders)
        }
        if containsAny(text, needles: ["\"charset\"", "charset:"]) { features.insert(.charset) }
        if containsAny(text, needles: ["\"retry\"", "retry:"]) { features.insert(.retry) }
        if containsAny(text, needles: ["$.", "$[", "@json:"]) { features.insert(.jsonRule) }
        if containsAny(text, needles: ["@xpath:", "//"]) { features.insert(.xpathRule) }
        if containsAny(text, needles: ["@css:", "class.", "tag.", "id.", "@href", "@src"]) { features.insert(.cssRule) }
        if containsAny(text, needles: ["@js:", "<js>", "\n/js"]) { features.insert(.jsRule) }
        if containsAny(text, needles: ["org.jsoup", ".select("]) { features.insert(.jsoupBridge) }
        if source.ruleContent?.sourceRegex?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false || text.contains("sourceRegex") {
            features.insert(.sourceRegex)
        }
        if source.ruleContent?.webJs?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false || text.contains("webJs") || text.contains("webViewJs") {
            features.insert(.webJs)
        }
        if containsAny(text, needles: ["\"webView\"", "webView:", "useWebView"]) { features.insert(.webView) }
        if source.ruleContent?.replaceRegex?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false || text.contains("##") {
            features.insert(.replaceRegex)
        }
        if source.ruleContent?.nextContentUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            features.insert(.paginatedContent)
        }
        if source.loginUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || source.loginUi?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || source.loginCheckJs?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || text.lowercased().contains("cookie") {
            features.insert(.cookieOrLogin)
        }
        if containsAny(text, needles: ["CryptoJS", "AES.", "MD5(", "SHA256", "sha256", "base64"]) {
            features.insert(.crypto)
        }
        if source.exploreScreen?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            features.insert(.exploreScreen)
        }
        if source.sourceKind != .text {
            features.insert(.nonText)
        }
        // PR-1 漫画独立评估：类型判定只用 sourceKind。
        let mangaAssessment = MangaSourceCompatibility.assess(source: source)
        if mangaAssessment?.parseSupport == .supported {
            features.insert(.mangaContent)
        }
        let risks = riskCategories(for: source, text: text, features: features)

        var unsupportedReasons: [String] = []
        if source.sourceKind != .text {
            // ★ b3b: 非文字源分级别支持
            switch source.sourceKind {
            case .audio:
                unsupportedReasons.append("音频源：探索可用，播放需原生音频模块")
            case .comic:
                unsupportedReasons.append("非文字漫画源：探索可用，阅读需图片渲染引擎")
            case .file:
                unsupportedReasons.append("下载型书源：仅提供下载服务，不进入正文阅读兼容目标")
            default:
                // rss/atom/video 走字符串兜底（历史行为保留；模型层不产生这些值）
                switch source.sourceTypeString.lowercased() {
                case "rss", "atom":
                    // RSS/ATOM 源：基础探索可用，搜索和内容解析需 RSS 适配器
                    features.insert(.discoverMenu)  // RSS feed 本身就是 discover 菜单
                    // 不加入 unsupportedReasons — RSS 源在第一阶段有限可用
                    break
                case "video":
                    unsupportedReasons.append("视频源：探索可用，播放需视频播放器")
                default:
                    unsupportedReasons.append("非文字小说源暂不进入第一阶段兼容目标")
                }
            }
        }

        return Entry(
            sourceName: source.bookSourceName,
            sourceURL: source.bookSourceUrl,
            sourceType: source.sourceTypeString,
            discoverable: source.isEnabled && source.isExploreEnabled && !explore.isEmpty,
            features: features,
            risks: risks,
            unsupportedReasons: unsupportedReasons,
            manga: mangaAssessment
        )
    }

    func jsonObject(includeEntries: Bool = true) -> [String: Any] {
        var object: [String: Any] = [
            "summary": [
                "totalSources": summary.totalSources,
                "textSources": summary.textSources,
                "discoverableSources": summary.discoverableSources,
                "unsupportedSources": summary.unsupportedSources,
                "featureCounts": countObject(summary.featureCounts),
                "riskCounts": countObject(summary.riskCounts)
            ]
        ]
        if includeEntries {
            object["entries"] = entries.map { entry in
                var item: [String: Any] = [
                    "sourceName": entry.sourceName,
                    "sourceURL": entry.sourceURL,
                    "sourceType": entry.sourceType,
                    "discoverable": entry.discoverable,
                    "riskLevel": entry.riskLevel,
                    "features": entry.features.map(\.rawValue).sorted(),
                    "risks": entry.risks.map(\.rawValue).sorted(),
                    "unsupportedReasons": entry.unsupportedReasons
                ]
                // PR-1 漫画独立评估：仅 comic 类型携带。
                if let manga = entry.manga {
                    item["manga"] = [
                        "kind": manga.kind.stringValue,
                        "hasContentRule": manga.hasContentRule,
                        "hasPaginatedContent": manga.hasPaginatedContent,
                        "hasImageDecode": manga.hasImageDecode,
                        "hasImageStyle": manga.hasImageStyle,
                        "parseSupport": manga.parseSupport.rawValue
                    ] as [String: Any]
                }
                return item
            }
        }
        return object
    }

    func jsonData(includeEntries: Bool = true, prettyPrinted: Bool = true) throws -> Data {
        let options: JSONSerialization.WritingOptions = prettyPrinted
            ? [.prettyPrinted, .sortedKeys]
            : []
        return try JSONSerialization.data(
            withJSONObject: jsonObject(includeEntries: includeEntries),
            options: options
        )
    }

    private static func allRequestRules(for source: LegadoBookSource) -> [String] {
        [source.searchUrl, source.exploreUrl].compactMap { $0 }
    }

    private static func riskCategories(
        for source: LegadoBookSource,
        text: String,
        features: Set<Feature>
    ) -> Set<RiskCategory> {
        var risks = Set<RiskCategory>()
        let searchURL = source.searchUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if searchURLHasComplexSyntax(searchURL) {
            risks.insert(.searchURLSyntax)
        }
        if features.contains(.postRequest) || features.contains(.customHeaders) || features.contains(.charset) || features.contains(.retry) {
            risks.insert(.customRequest)
        }
        if source.ruleToc?.nextTocUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            risks.insert(.directoryPagination)
        }
        if source.ruleToc?.preUpdateJs?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || source.ruleToc?.formatJs?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            risks.insert(.directoryPreUpdateJS)
        }
        if source.ruleContent?.nextContentUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            risks.insert(.contentPagination)
        }
        if features.contains(.jsLib)
            || features.contains(.requestJavaScript)
            || features.contains(.jsRule)
            || features.contains(.jsoupBridge)
            || containsAny(text, needles: ["java.", "org.jsoup", "java.ajax"]) {
            risks.insert(.jsBridge)
        }
        if features.contains(.webView) || features.contains(.webJs) {
            risks.insert(.webView)
        }
        if source.loginUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || source.loginUi?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || source.loginCheckJs?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || text.lowercased().contains("cookie") {
            risks.insert(.login)
        }
        if source.coverDecodeJs?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || source.ruleContent?.imageDecode?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            risks.insert(.imageDecode)
        }
        if source.sourceKind != .text {
            risks.insert(.nonTextSource)
        }
        if features.contains(.crypto) {
            risks.insert(.crypto)
        }
        if features.contains(.sourceRegex) {
            risks.insert(.sourceRegex)
        }
        if features.contains(.replaceRegex) {
            risks.insert(.replaceRegex)
        }
        return risks
    }

    private static func searchURLHasComplexSyntax(_ searchURL: String) -> Bool {
        guard !searchURL.isEmpty else { return false }
        return isJavaScript(searchURL)
            || searchURL.contains("{{page")
            || searchURL.contains(",{")
            || searchURL.contains("\n{")
            || containsAny(searchURL, needles: [
                "@get:",
                "@post:",
                "\"method\"",
                "method:",
                "\"body\"",
                "body:",
                "\"headers\"",
                "headers:",
                "\"charset\"",
                "charset:",
                "\"POST\"",
                "POST:"
            ])
    }

    private static func allRuleText(for source: LegadoBookSource) -> String {
        var parts: [String] = [
            source.bookSourceUrl,
            source.exploreUrl,
            source.exploreScreen,
            source.searchUrl,
            source.header,
            source.jsLib,
            source.loginUrl,
            source.loginUi,
            source.loginCheckJs,
            source.coverDecodeJs
        ].compactMap { $0 }

        if let rule = source.ruleSearch {
            parts += [rule.checkKeyWord, rule.bookList, rule.name, rule.author, rule.intro, rule.kind, rule.lastChapter, rule.updateTime, rule.bookUrl, rule.coverUrl, rule.wordCount].compactMap { $0 }
        }
        if let rule = source.ruleExplore {
            parts += [rule.bookList, rule.name, rule.author, rule.intro, rule.kind, rule.lastChapter, rule.updateTime, rule.bookUrl, rule.coverUrl, rule.wordCount].compactMap { $0 }
        }
        if let rule = source.ruleBookInfo {
            parts += [rule.`init`, rule.name, rule.author, rule.intro, rule.kind, rule.lastChapter, rule.updateTime, rule.coverUrl, rule.tocUrl, rule.wordCount, rule.canReName, rule.downloadUrls].compactMap { $0 }
        }
        if let rule = source.ruleToc {
            parts += [rule.preUpdateJs, rule.chapterList, rule.chapterName, rule.chapterUrl, rule.formatJs, rule.isVolume, rule.isVip, rule.isPay, rule.updateTime, rule.nextTocUrl].compactMap { $0 }
        }
        if let rule = source.ruleContent {
            parts += [rule.content, rule.title, rule.nextContentUrl, rule.webJs, rule.sourceRegex, rule.replaceRegex, rule.imageStyle, rule.imageDecode, rule.payAction].compactMap { $0 }
        }
        return parts.joined(separator: "\n")
    }

    private static func isJavaScript(_ raw: String) -> Bool {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered.hasPrefix("@js:") || lowered.hasPrefix("<js>") || lowered.hasPrefix("js\n")
    }

    private static func containsAny(_ text: String, needles: [String]) -> Bool {
        needles.contains { text.range(of: $0, options: [.caseInsensitive]) != nil }
    }

    private func countObject<T: RawRepresentable & Hashable>(_ counts: [T: Int]) -> [String: Int] where T.RawValue == String {
        Dictionary(uniqueKeysWithValues: counts.map { ($0.key.rawValue, $0.value) })
    }
}
