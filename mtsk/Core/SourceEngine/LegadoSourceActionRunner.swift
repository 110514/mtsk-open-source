//
//  LegadoSourceActionRunner.swift
//  mtsk
//
//  Created by Codex on 2026/4/24.
//

import CryptoKit
import Foundation
import SwiftSoup

actor ChapterListHTMLRuntimeStore {
    static let shared = ChapterListHTMLRuntimeStore()
    private var htmlByKey: [String: String] = [:]

    func store(_ html: String, sourceID: String, chapterListURL: String) {
        htmlByKey[key(sourceID: sourceID, chapterListURL: chapterListURL)] = html
    }

    func take(sourceID: String, chapterListURL: String) -> String? {
        htmlByKey.removeValue(forKey: key(sourceID: sourceID, chapterListURL: chapterListURL))
    }

    func get(sourceID: String, chapterListURL: String) -> String? {
        htmlByKey[key(sourceID: sourceID, chapterListURL: chapterListURL)]
    }

    func clear(sourceID: String, chapterListURL: String) {
        htmlByKey.removeValue(forKey: key(sourceID: sourceID, chapterListURL: chapterListURL))
    }

    private func key(sourceID: String, chapterListURL: String) -> String {
        "\(sourceID)::\(normalizedChapterURLMatchText(chapterListURL))"
    }
}

enum LegadoContentPostProcessor {
    private static let entityRegex = try! NSRegularExpression(pattern: #"&(#x?[0-9A-Fa-f]+|[A-Za-z][A-Za-z0-9]+);"#)

    private static let namedEntities: [String: String] = [
        "amp": "&",
        "lt": "<",
        "gt": ">",
        "quot": "\"",
        "apos": "'",
        "nbsp": "\u{00A0}",
        "shy": "\u{00AD}",
        "ensp": "\u{2002}",
        "emsp": "\u{2003}",
        "thinsp": "\u{2009}",
        "copy": "©",
        "reg": "®",
        "middot": "·",
        "hellip": "…",
        "ndash": "–",
        "mdash": "—",
        "lsquo": "‘",
        "rsquo": "’",
        "ldquo": "“",
        "rdquo": "”",
        "laquo": "«",
        "raquo": "»"
    ]

    static func html4UnescapedIfNeeded(_ value: String) -> String {
        guard value.contains("&") else { return value }
        let nsValue = value as NSString
        let matches = entityRegex.matches(in: value, range: NSRange(location: 0, length: nsValue.length))
        guard !matches.isEmpty else { return value }

        var output = value
        for match in matches.reversed() {
            guard match.numberOfRanges == 2,
                  let tokenRange = Range(match.range(at: 1), in: value),
                  let fullRange = Range(match.range, in: output) else {
                continue
            }
            let token = String(value[tokenRange])
            guard let replacement = replacementEntity(for: token) else {
                continue
            }
            output.replaceSubrange(fullRange, with: replacement)
        }
        return output
    }

    static func trimLinesBeforeReplace(_ value: String) -> String {
        value
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .joined(separator: "\n")
    }

    static func indentLinesAfterReplace(_ value: String) -> String {
        value
            .components(separatedBy: .newlines)
            .map { line in
                line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? line : "　　\(line)"
            }
            .joined(separator: "\n")
    }

    static func applyGlobalReplaceRules(_ value: String) -> String {
        var output = value
        for rule in LegadoGlobalReplaceRuleStore.shared.enabledRules() {
            let result = rule.applyReportingTimeout(to: output)
            output = result.text
            // Android ContentProcessor：RegexTimeoutException 时把规则禁用，后续章节不再每章卡一次。
            if result.timedOut {
                LegadoGlobalReplaceRuleStore.shared.disable(rule)
            }
        }
        return output
    }

    /// 长正文不能只凭「登录后 / 付费章节」等词判墙：剧情叙述里也会出现。
    /// 低于此长度仍按原规则拦截；达到后只认独立成句的祈使提示
    /// （如长预览尾部的「请登录后继续阅读」），判墙后由调用方抛错保留
    /// 登录/购买入口，且该预览不会作为完整章节缓存。
    static let accessWallLongContentThreshold = 500

    static func accessWallKind(in text: String, readableContent: String? = nil) -> LegadoAccessWallKind? {
        if let readableContent,
           readableCharacterCount(in: readableContent) >= accessWallLongContentThreshold {
            return longContentAccessWallKind(in: readableContent)
        }
        let compact = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
            .lowercased()
        guard !compact.isEmpty else { return nil }

        let loginTokens = [
            "请登录",
            "登录后",
            "loginrequired",
            "pleaselogin",
            "signin"
        ]
        if loginTokens.contains(where: { compact.contains($0.lowercased()) }) {
            return .login
        }

        let payTokens = [
            "请购买",
            "购买本章",
            "付费章节",
            "订阅本章",
            "vip章节",
            "vipchapter",
            "paywall"
        ]
        if payTokens.contains(where: { compact.contains($0.lowercased()) }) {
            return .payment
        }
        return nil
    }

    /// 长正文里区分叙述词与真实提示：只看独立成段/成句的短句，
    /// 且须带祈使或条件语义（请/需要/才能/继续阅读等）。
    /// 「下次登录后存活」这类叙述句不命中；预览尾部的
    /// 「请登录后继续阅读」「请购买本章后继续阅读」命中。
    private static func longContentAccessWallKind(in readableContent: String) -> LegadoAccessWallKind? {
        let segments = promptSegments(in: readableContent)
        let loginPatterns = [
            "请登录",
            "需要登录",
            "登录后才能",
            "登录后可继续",
            "登录后继续",
            "登录后阅读",
            "登录后查看",
            "登录后解锁",
            "loginrequired",
            "pleaselogin",
            "signinrequired",
            "signintocontinue",
            "signintoread"
        ]
        if segments.contains(where: { segment in
            loginPatterns.contains(where: { segment.contains($0) })
        }) {
            return .login
        }
        let payPatterns = [
            "请购买",
            "购买本章后",
            "购买后继续",
            "购买后阅读",
            "请订阅",
            "订阅本章后",
            "订阅后继续",
            "订阅后阅读",
            "付费章节请",
            "vip章节请",
            "请付费",
            "pleasesubscribe",
            "subscribetocontinue",
            "subscribetoread"
        ]
        if segments.contains(where: { segment in
            payPatterns.contains(where: { segment.contains($0) })
        }) {
            return .payment
        }
        return nil
    }

    /// 把可读正文切成段落/句子并压成无空白小写，只保留短句：
    /// 真实提示是独立短句，叙述长句里偶然带词不参与判定。
    private static func promptSegments(in readableContent: String) -> [String] {
        let withBreaks = readableContent
            .replacingOccurrences(
                of: "(?i)<br[^>]*>|</p>|</div>",
                with: "\n",
                options: .regularExpression
            )
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return withBreaks
            .components(separatedBy: CharacterSet(charactersIn: "\n。！？!?；;"))
            .map {
                $0.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
                    .lowercased()
            }
            .filter { !$0.isEmpty && $0.count <= 120 }
    }

    /// 只数读者能看到的字：去掉标签（含图片 data URI 等属性）和空白，
    /// 避免评论卡的 SVG 数据把短墙面撑成长正文。
    static func readableCharacterCount(in text: String) -> Int {
        let withoutTags = text.replacingOccurrences(
            of: "<[^>]+>",
            with: "",
            options: .regularExpression
        )
        return withoutTags
            .replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
            .count
    }

    private static func replacementEntity(for token: String) -> String? {
        if token.hasPrefix("#x") || token.hasPrefix("#X") {
            return unicodeScalarString(token.dropFirst(2), radix: 16)
        }
        if token.hasPrefix("#") {
            return unicodeScalarString(token.dropFirst(), radix: 10)
        }
        return namedEntities[token.lowercased()]
    }

    private static func unicodeScalarString<S: StringProtocol>(_ value: S, radix: Int) -> String? {
        guard let code = UInt32(value, radix: radix),
              let scalar = UnicodeScalar(code) else {
            return nil
        }
        return String(Character(scalar))
    }
}

enum LegadoAccessWallKind {
    case login
    case payment
}

struct LegadoChapterReviewItem: Codable, Hashable, Sendable {
    let avatarURL: String?
    let content: String
    let postTime: String?
    let quoteURL: String?
}

struct LegadoGlobalReplaceRule: Sendable, Hashable {
    let name: String
    let pattern: String
    let replacement: String
    let isEnabled: Bool
    /// Android `ReplaceRule.timeoutMillisecond`；≤0 时用 `getValidTimeoutMillisecond()` 的默认 3000 ms。
    let timeoutMillisecond: Int

    init(name: String, pattern: String, replacement: String = "", isEnabled: Bool = true, timeoutMillisecond: Int = 0) {
        self.name = name
        self.pattern = pattern
        self.replacement = replacement
        self.isEnabled = isEnabled
        self.timeoutMillisecond = timeoutMillisecond
    }

    var validTimeout: TimeInterval {
        timeoutMillisecond > 0 ? TimeInterval(timeoutMillisecond) / 1000 : 3
    }

    func apply(to text: String) -> String {
        applyReportingTimeout(to: text).text
    }

    /// 导入的规则来自第三方，正则可能灾难性回溯。超时与 Android 一样放弃这条规则；
    /// 但正文原样返回，不像 Android 那样换成「规则名 + 异常栈」。
    func applyReportingTimeout(to text: String) -> (text: String, timedOut: Bool) {
        guard isEnabled, !pattern.isEmpty else { return (text, false) }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return (text.replacingOccurrences(of: pattern, with: replacement), false)
        }
        let deadline = Date().addingTimeInterval(validTimeout)
        var matches: [NSTextCheckingResult] = []
        var timedOut = false
        // reportProgress 让灾难性回溯途中也能回调，按时停下。
        regex.enumerateMatches(
            in: text, options: [.reportProgress], range: NSRange(location: 0, length: (text as NSString).length)
        ) { match, _, stop in
            if Date() >= deadline {
                timedOut = true
                stop.pointee = true
                return
            }
            if let match { matches.append(match) }
        }
        guard !timedOut else { return (text, true) }
        let output = NSMutableString(string: text)
        for match in matches.reversed() {
            output.replaceCharacters(
                in: match.range,
                with: regex.replacementString(for: match, in: text, offset: 0, template: replacement)
            )
        }
        return (output as String, false)
    }
}

final class LegadoGlobalReplaceRuleStore: @unchecked Sendable {
    static let shared = LegadoGlobalReplaceRuleStore()

    private let lock = NSLock()
    private var rules: [LegadoGlobalReplaceRule] = []

    func enabledRules() -> [LegadoGlobalReplaceRule] {
        lock.lock()
        let value = rules.filter(\.isEnabled)
        lock.unlock()
        return value
    }

    func replaceRules(_ newRules: [LegadoGlobalReplaceRule]) {
        lock.lock()
        rules = newRules
        lock.unlock()
    }

    func disable(_ rule: LegadoGlobalReplaceRule) {
        lock.lock()
        if let index = rules.firstIndex(where: { $0.name == rule.name && $0.pattern == rule.pattern }) {
            let current = rules[index]
            rules[index] = LegadoGlobalReplaceRule(
                name: current.name, pattern: current.pattern, replacement: current.replacement,
                isEnabled: false, timeoutMillisecond: current.timeoutMillisecond
            )
        }
        lock.unlock()
    }

    func appendRules(_ newRules: [LegadoGlobalReplaceRule]) {
        lock.lock()
        var merged = rules
        for rule in newRules {
            if let index = merged.firstIndex(where: { $0.name == rule.name && $0.pattern == rule.pattern }) {
                merged[index] = rule
            } else {
                merged.append(rule)
            }
        }
        rules = merged
        lock.unlock()
    }
}

/// PR-2 漫画清单选项：章节解析是否执行内联图片下载/解码。
/// 漫画 manifest 管线用 `withValue(false)` 包裹一次 `runChapterContent` 调用，
/// 使解析直接返回带原始图片引用的正文，不等待整章图片下载。
/// 默认 true：小说/听书/旧调用方行为零变化；TaskLocal 随任务树传播，
/// 不影响并发的其他章节加载；mock runner 无视该标记（按原逻辑返回）。
enum ChapterContentManifestOptions {
    @TaskLocal static var decodeInlineImages = true
}

struct LegadoSourceActionRunner: LegadoChapterRuleVariableCarrying, BatchContentSourceActionRunning {
    private let responseLoader: ResponseLoader
    private let htmlXPathParser: HTMLXPathParser
    private let jsonPathParser: JSONPathParser
    private let javaScriptRuntime: JSRuntime
    private let urlNormalizer: URLNormalizer
    private let pageGuard: PageGuard
    private let contentCleaner: ContentCleaner
    private let logger: AppLogger
    private let imageDecoder: LegadoImageDecoder

    init(
        responseLoader: ResponseLoader,
        htmlXPathParser: HTMLXPathParser,
        jsonPathParser: JSONPathParser,
        javaScriptRuntime: JSRuntime,
        urlNormalizer: URLNormalizer,
        pageGuard: PageGuard,
        contentCleaner: ContentCleaner,
        logger: AppLogger
    ) {
        self.responseLoader = responseLoader
        self.htmlXPathParser = htmlXPathParser
        self.jsonPathParser = jsonPathParser
        self.javaScriptRuntime = javaScriptRuntime
        self.urlNormalizer = urlNormalizer
        self.pageGuard = pageGuard
        self.contentCleaner = contentCleaner
        self.logger = logger
        self.imageDecoder = LegadoImageDecoder(
            javaScriptRuntime: javaScriptRuntime,
            htmlXPathParser: htmlXPathParser,
            jsonPathParser: jsonPathParser,
            urlNormalizer: urlNormalizer,
            logger: logger
        )
    }

    func runSearch(source: NormalizedBookSource, keyword: String, page: Int = 1) async throws -> ([SearchBookItem], SourceRunReport) {
        let started = Date()
        let tools = makeRuleTools()
        let legado = executionSource(from: source)
        let searchPage = max(page, 1)
        // Android WebBook.searchBookAwait creates one standalone RuleData for
        // the whole search request. AnalyzeUrl, and any native URL re-entry it
        // performs, must observe this same caller-owned object.
        let searchModelObjects = LegadoRuntimeModelObjects(
            book: [:],
            chapter: [:],
            source: legado,
            ruleData: [:]
        )
        let context = actionContext(
            actionID: "search",
            source: legado,
            key: keyword,
            page: searchPage,
            modelObjects: searchModelObjects
        )
        let params = context.runtimeParams
        let request = try tools.requestBuilder.build(
            ruleURL: legado.searchUrl,
            context: context
        )
        var response = try await loadPreparedResponse(request, stage: "search")
        response = try await applyLoginCheckIfNeeded(
            response,
            source: legado,
            context: context,
            analyzer: tools.ruleAnalyzer,
            stage: "search"
        )
        let rule = legado.ruleSearch ?? LegadoSearchRule(
            checkKeyWord: nil,
            bookList: source.searchBook.list,
            name: source.searchBook.bookName ?? source.searchBook.title,
            author: source.searchBook.author,
            intro: source.searchBook.desc,
            kind: source.searchBook.cat,
            lastChapter: source.searchBook.lastChapterTitle,
            updateTime: source.searchBook.updateTime,
            bookUrl: source.searchBook.detailUrl ?? source.searchBook.url,
            coverUrl: source.searchBook.cover,
            wordCount: nil
        )
        if BookUrlPatternMatcher.matches(response.finalURL, pattern: legado.bookUrlPattern) {
            let book = legadoBookContext(url: response.finalURL)
            let detail = try parseBookDetail(
                source: source,
                legado: legado,
                response: response,
                inputURL: response.finalURL,
                params: context.transitioning(
                    to: "detail",
                    page: searchPage,
                    baseURL: response.finalURL,
                    resultURL: response.finalURL,
                    book: book
                ).runtimeParams,
                analyzer: tools.ruleAnalyzer
            )
            let item = SearchBookItem(
                sourceID: source.alias,
                sourceName: source.sourceName,
                sourceType: source.sourceType,
                weight: source.weight,
                bookName: detail.displayTitle,
                author: detail.author,
                detailUrl: response.finalURL,
                url: response.finalURL,
                cover: detail.cover,
                desc: detail.desc,
                category: detail.category,
                status: detail.status,
                lastChapterTitle: detail.lastChapterTitle,
                wordCount: nil,
                infoHtml: response.text
            )
            return (
                [item],
                report(
                    source: source,
                    actionID: "searchBook",
                    requestURL: request.url,
                    executedRequestURL: request.url,
                    finalResponseURL: response.finalURL,
                    success: true,
                    runtimeEngine: response.runtimeEngine,
                    message: "legado.search page=\(searchPage) detailByBookUrlPattern",
                    started: started
                )
            )
        }
        let shushanV6 = ShushanLoginProfile.isV6(legado)
        let qingtian = QingtianLoginProfile.matches(source: legado)
        let listRuleOrdering = listRuleOrdering(from: rule.bookList)
        let nodes = try tools.ruleAnalyzer.nodes(
            rule: listRuleOrdering.rule,
            content: response.text ?? "",
            baseURL: response.finalURL,
            params: params
        )
        var parsedNameCount = 0
        var parsedDetailURLCount = 0
        var droppedNodeCount = 0
        var items: [SearchBookItem] = []
        for (nodeIndex, node) in nodes.enumerated() {
            let itemSession = bookRuleSession(
                node: node,
                nodeIndex: nodeIndex,
                responseURL: response.finalURL,
                params: params,
                analyzer: tools.ruleAnalyzer
            )
            let itemParams = itemSession.params
            let itemState = itemSession.state
            let rawName = try tools.ruleAnalyzer.string(rule: rule.name, node: node, params: itemParams, state: itemState)
            let name = LegadoBookHelpFormatter.name(rawName)
            if !name.isEmpty {
                parsedNameCount += 1
            }
            let detailRequestURL = try firstURLValue(
                rule: rule.bookUrl,
                node: node,
                params: itemParams,
                analyzer: tools.ruleAnalyzer,
                state: itemState
            )
            if !detailRequestURL.isEmpty {
                parsedDetailURLCount += 1
            }
            guard !name.isEmpty else {
                droppedNodeCount += 1
                continue
            }
            let resolvedDetailRequestURL = detailRequestURL.isEmpty ? response.finalURL : detailRequestURL
            let detailResolution = detailURLResolution(from: resolvedDetailRequestURL, baseURL: response.finalURL)
            // 搜索结果的请求选项要留存：书架/历史只用去掉选项的展示地址重新拉详情。
            await DetailRequestURLStore.shared.record(
                sourceID: source.alias,
                detailURL: detailResolution.displayURL,
                requestURL: detailResolution.requestURL
            )
            let cover = searchBookCover(rule.coverUrl, baseURL: response.finalURL, node: node, params: itemParams, analyzer: tools.ruleAnalyzer, state: itemState)
            let infoHtml = normalizedChapterURLMatchText(response.finalURL) == normalizedChapterURLMatchText(detailResolution.displayURL)
                ? response.text
                : nil
            let rawAuthor = try tools.ruleAnalyzer.string(rule: rule.author, node: node, params: itemParams, state: itemState)
            let itemKind = BookRuntimeKindStore.searchResultType(
                bookType: itemParams.modelObjects.book.value(forKey: "type"),
                shushanV6: shushanV6,
                qingtian: qingtian,
                node: node.value
            )
            if let itemKind {
                await BookRuntimeKindStore.shared.record(
                    sourceType: itemKind,
                    sourceID: source.alias,
                    urls: [detailResolution.displayURL, detailResolution.requestURL],
                    sourceDefaultType: source.sourceType
                )
            }
            items.append(SearchBookItem(
                sourceID: source.alias,
                sourceName: source.sourceName,
                sourceType: itemKind ?? source.sourceType,
                weight: source.weight,
                bookName: name,
                author: LegadoBookHelpFormatter.author(rawAuthor),
                detailUrl: detailResolution.displayURL,
                detailRequestUrl: detailResolution.requestURL,
                url: detailResolution.displayURL,
                cover: cover,
                desc: optionalSearchField(rule.intro, node: node, params: itemParams, analyzer: tools.ruleAnalyzer, state: itemState, transform: LegadoHtmlFormatter.format),
                category: optionalSearchListField(rule.kind, node: node, params: itemParams, analyzer: tools.ruleAnalyzer, state: itemState),
                status: nil,
                lastChapterTitle: optionalSearchField(rule.lastChapter, node: node, params: itemParams, analyzer: tools.ruleAnalyzer, state: itemState),
                wordCount: optionalSearchField(rule.wordCount, node: node, params: itemParams, analyzer: tools.ruleAnalyzer, state: itemState, transform: LegadoSearchBookFieldMaterializer.wordCount),
                infoHtml: infoHtml
            ))
        }
        let rawItemCount = items.count
        items = deduplicatedSearchItems(items)
        if listRuleOrdering.reverseOutput {
            items.reverse()
        }
        logger.logRuntime(
            "[legado.search] parse page=\(searchPage), nodes=\(nodes.count), name=\(parsedNameCount), detailURL=\(parsedDetailURLCount), dropped=\(droppedNodeCount), rawItems=\(rawItemCount), items=\(items.count)",
            category: "engine"
        )
        guard !items.isEmpty else {
            if let fallback = try await searchDetailFallback(
                source: source,
                legado: legado,
                runtimeContext: context.runtimeContext,
                keyword: keyword,
                searchPage: searchPage,
                searchRequestURL: request.url,
                searchResponse: response,
                analyzer: tools.ruleAnalyzer,
                started: started
            ) {
                return (
                    fallback.items,
                    report(
                        source: source,
                        actionID: "searchBook",
                        requestURL: request.url,
                        executedRequestURL: fallback.executedRequestURL,
                        finalResponseURL: fallback.finalResponseURL,
                        success: true,
                        runtimeEngine: fallback.runtimeEngine,
                        message: "legado.search page=\(searchPage) detailFallbackByPage items=\(fallback.items.count)",
                        attemptedRequestURLs: fallback.attemptedRequestURLs,
                        started: started
                    )
                )
            }
            throw ReaderError.parserFailure("legado.search：书籍列表为空或字段映射未命中")
        }
        return (
            items,
            report(
                source: source,
                actionID: "searchBook",
                requestURL: request.url,
                executedRequestURL: request.url,
                finalResponseURL: response.finalURL,
                success: true,
                runtimeEngine: response.runtimeEngine,
                message: "legado.search page=\(searchPage) items=\(items.count)",
                started: started
            )
        )
    }

    func runBookWorld(
        source: NormalizedBookSource,
        category: String,
        filterKey: String?,
        filterValue: String?,
        extraFilters: [String: String],
        actionOverride: NormalizedSourceAction? = nil,
        pageIndex: Int
    ) async throws -> ([SearchBookItem], SourceRunReport) {
        let started = Date()
        let tools = makeRuleTools()
        let legado = executionSource(from: source)
        let selectedAction = actionOverride ?? source.bookWorld[category]
        let fallbackAction = selectedAction ?? source.bookWorld.values.first
        let exploreURL = emptyToNil(legado.exploreUrl ?? "")
        let usesKeywordSearch = fallbackAction?.moreKeys["legadoBookWorldMode"] == "searchKeyword"
        let actionRuleURL = !usesKeywordSearch
            ? Self.resolvedLineStyleExploreURL(fallbackAction?.requestInfo, category: category)
            : nil
        let sourceExploreURL = actionOverride == nil
            ? Self.resolvedLineStyleExploreURL(exploreURL, category: category)
            : nil
        let fallbackRuleURL = Self.resolvedLineStyleExploreURL(fallbackAction?.requestInfo, category: category)
        let ruleURL = actionRuleURL ?? sourceExploreURL ?? fallbackRuleURL
        guard let ruleURL, !ruleURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ReaderError.invalidSource("当前书源没有发现/分类 URL")
        }
        guard !Self.isUnresolvedExploreMenu(ruleURL) else {
            throw ReaderError.invalidSource("发现菜单未解析为具体分类 URL")
        }
        let keyword = usesKeywordSearch ? (extraFilters["keyword"] ?? filterValue ?? category) : nil
        let context = actionContext(actionID: "bookWorld", source: legado, key: keyword, page: pageIndex, filters: extraFilters)
        let params = context.runtimeParams
        let request = try tools.requestBuilder.build(
            ruleURL: ruleURL,
            context: context
        )
        var response = try await loadPreparedResponse(request, stage: "bookWorld")
        response = try await applyLoginCheckIfNeeded(
            response,
            source: legado,
            context: context,
            analyzer: tools.ruleAnalyzer,
            stage: "bookWorld"
        )
        let fallbackRule = LegadoExploreRule(
            bookList: fallbackAction?.list,
            name: fallbackAction?.bookName ?? fallbackAction?.title,
            author: fallbackAction?.author,
            intro: fallbackAction?.desc,
            kind: fallbackAction?.cat,
            lastChapter: fallbackAction?.lastChapterTitle,
            updateTime: fallbackAction?.updateTime,
            bookUrl: fallbackAction?.detailUrl ?? fallbackAction?.url,
            coverUrl: fallbackAction?.cover,
            wordCount: fallbackAction?.moreKeys["wordCount"]
        )
        let shouldUseRuleExplore = fallbackAction?.moreKeys["legadoBookWorldRuleSource"] == "ruleExplore"
        let hasSelectedActionRule = emptyToNil(selectedAction?.list ?? "") != nil
        let usesRuleExplore = !usesKeywordSearch
            && emptyToNil(legado.ruleExplore?.bookList ?? "") != nil
            && (shouldUseRuleExplore || !hasSelectedActionRule)
        let rule = usesRuleExplore
            ? (legado.ruleExplore ?? fallbackRule)
            : fallbackRule
        let nodes = try tools.ruleAnalyzer.nodes(rule: rule.bookList, content: response.text ?? "", baseURL: response.finalURL, params: params)
        var parsedNameCount = 0
        var parsedDetailURLCount = 0
        var fallbackDetailURLCount = 0
        var droppedNodeCount = 0
        let shushanV6 = ShushanLoginProfile.isV6(legado)
        let qingtian = QingtianLoginProfile.matches(source: legado)
        var pendingRuntimeKinds: [(kind: String, urls: [String])] = []
        var pendingDetailRequestURLs: [(displayURL: String, requestURL: String)] = []
        let items = try nodes.enumerated().compactMap { nodeIndex, node -> SearchBookItem? in
            let itemSession = bookRuleSession(
                node: node,
                nodeIndex: nodeIndex,
                responseURL: response.finalURL,
                params: params,
                analyzer: tools.ruleAnalyzer
            )
            let itemParams = itemSession.params
            let itemState = itemSession.state
            let rawName = try tools.ruleAnalyzer.string(rule: rule.name, node: node, params: itemParams, state: itemState)
            let name = LegadoBookHelpFormatter.name(rawName)
            guard !name.isEmpty else {
                droppedNodeCount += 1
                return nil
            }
            parsedNameCount += 1
            let parsedDetailRequestURL = try firstURLValue(
                rule: rule.bookUrl,
                node: node,
                params: itemParams,
                analyzer: tools.ruleAnalyzer,
                state: itemState
            )
            let rawAuthor = try tools.ruleAnalyzer.string(rule: rule.author, node: node, params: itemParams, state: itemState)
            let detailRequestURL: String
            if parsedDetailRequestURL.isEmpty {
                fallbackDetailURLCount += 1
                detailRequestURL = fallbackBookWorldDetailURL(
                    node: node,
                    name: rawName,
                    author: emptyToNil(rawAuthor),
                    category: category,
                    responseURL: response.finalURL
                )
            } else {
                parsedDetailURLCount += 1
                detailRequestURL = parsedDetailRequestURL
            }
            let detailResolution = detailURLResolution(from: detailRequestURL, baseURL: response.finalURL)
            if let requestURL = detailResolution.requestURL {
                pendingDetailRequestURLs.append((detailResolution.displayURL, requestURL))
            }
            let itemKind = BookRuntimeKindStore.searchResultType(
                bookType: itemParams.modelObjects.book.value(forKey: "type"),
                shushanV6: shushanV6,
                qingtian: qingtian,
                node: node.value
            )
            if let itemKind {
                pendingRuntimeKinds.append((itemKind, [detailResolution.displayURL, detailResolution.requestURL].compactMap { $0 }))
            }
            return SearchBookItem(
                sourceID: source.alias,
                sourceName: source.sourceName,
                sourceType: itemKind ?? source.sourceType,
                weight: source.weight,
                bookName: name,
                author: LegadoBookHelpFormatter.author(rawAuthor),
                detailUrl: detailResolution.displayURL,
                detailRequestUrl: detailResolution.requestURL,
                url: detailResolution.displayURL,
                cover: searchBookCover(
                    rule.coverUrl,
                    baseURL: response.finalURL,
                    node: node,
                    params: itemParams,
                    analyzer: tools.ruleAnalyzer,
                    state: itemState
                ),
                desc: optionalSearchField(rule.intro, node: node, params: itemParams, analyzer: tools.ruleAnalyzer, state: itemState, transform: LegadoHtmlFormatter.format),
                category: optionalSearchListField(rule.kind, node: node, params: itemParams, analyzer: tools.ruleAnalyzer, state: itemState),
                status: nil,
                lastChapterTitle: optionalSearchField(rule.lastChapter, node: node, params: itemParams, analyzer: tools.ruleAnalyzer, state: itemState),
                wordCount: optionalSearchField(rule.wordCount, node: node, params: itemParams, analyzer: tools.ruleAnalyzer, state: itemState, transform: LegadoSearchBookFieldMaterializer.wordCount),
                infoHtml: normalizedChapterURLMatchText(response.finalURL) == normalizedChapterURLMatchText(detailResolution.displayURL)
                    ? response.text
                    : nil
            )
        }
        for entry in pendingRuntimeKinds {
            await BookRuntimeKindStore.shared.record(
                sourceType: entry.kind,
                sourceID: source.alias,
                urls: entry.urls,
                sourceDefaultType: source.sourceType
            )
        }
        for entry in pendingDetailRequestURLs {
            await DetailRequestURLStore.shared.record(
                sourceID: source.alias,
                detailURL: entry.displayURL,
                requestURL: entry.requestURL
            )
        }
        let ruleSource = usesRuleExplore ? "ruleExplore" : "bookWorldAction"
        let parseFailureKind = Self.bookWorldParseFailureKind(
            responseText: response.text,
            listRule: rule.bookList,
            nodesCount: nodes.count,
            parsedNameCount: parsedNameCount,
            droppedNodeCount: droppedNodeCount,
            itemsCount: items.count,
            fallbackDetailURLCount: fallbackDetailURLCount
        )
        let diagnostics = BookWorldParseDiagnostics(
            parseFailureKind: parseFailureKind,
            nodes: nodes.count,
            parsedNameCount: parsedNameCount,
            parsedDetailURLCount: parsedDetailURLCount,
            fallbackDetailURLCount: fallbackDetailURLCount,
            droppedNodeCount: droppedNodeCount,
            items: items.count,
            ruleSource: ruleSource
        )
        let diagnosticMessage = "legado.bookWorld category=\(category), nodes=\(nodes.count), name=\(parsedNameCount), detailURL=\(parsedDetailURLCount), fallbackDetailURL=\(fallbackDetailURLCount), dropped=\(droppedNodeCount), items=\(items.count), parseFailureKind=\(parseFailureKind?.rawValue ?? "none"), weakFallbackOnly=\(diagnostics.isWeakFallbackOnly), rule=\(ruleSource)"
        logger.logRuntime("[legado.bookWorld] parse \(diagnosticMessage)", category: "engine")
        return (
            items,
            report(
                source: source,
                actionID: "bookWorld",
                requestURL: request.url,
                executedRequestURL: request.url,
                finalResponseURL: response.finalURL,
                success: true,
                runtimeEngine: response.runtimeEngine,
                message: diagnosticMessage,
                bookWorldParseDiagnostics: diagnostics,
                started: started
            )
        )
    }

    func runBookDetail(
        source: NormalizedBookSource,
        inputURL: String,
        book: [String: String] = [:]
    ) async throws -> (BookDetailModel, SourceRunReport) {
        let started = Date()
        let tools = makeRuleTools()
        let legado = executionSource(from: source)
        let bookContext = mergingBookContext(book, url: inputURL)
        let context = actionContext(
            actionID: "detail",
            source: legado,
            key: nil,
            page: 1,
            baseURLOverride: inputURL,
            resultURL: inputURL,
            book: bookContext
        )
        let params = context.runtimeParams
        if let infoHtml = bookContext["infoHtml"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !infoHtml.isEmpty {
            let response = LoadedResponse(
                finalURL: inputURL,
                statusCode: nil,
                headers: [:],
                rawData: Data(infoHtml.utf8),
                text: infoHtml,
                runtimeEngine: .http
            )
            let detail = try parseBookDetail(
                source: source,
                legado: legado,
                response: response,
                inputURL: inputURL,
                params: params,
                analyzer: tools.ruleAnalyzer,
                initialBook: book
            )
            return (
                detail,
                report(
                    source: source,
                    actionID: "bookDetail",
                    requestURL: inputURL,
                    executedRequestURL: nil,
                    finalResponseURL: inputURL,
                    success: true,
                    runtimeEngine: response.runtimeEngine,
                    message: "legado.detail title=\(detail.displayTitle) cachedInfoHtml",
                    started: started
                )
            )
        }
        let requestRuleURL = detailRequestURL(from: bookContext, fallback: inputURL)
        let request = try tools.requestBuilder.build(
            ruleURL: requestRuleURL,
            context: context
        )
        var response = try await loadPreparedResponse(request, stage: "detail")
        response = try await applyLoginCheckIfNeeded(
            response,
            source: legado,
            context: context,
            analyzer: tools.ruleAnalyzer,
            stage: "detail"
        )
        let detailParams = context.transitioning(
            to: "detail.parse",
            baseURL: inputURL,
            resultURL: response.finalURL,
            book: bookContext
        ).runtimeParams
        let detail = try parseBookDetail(
            source: source,
            legado: legado,
            response: response,
            inputURL: inputURL,
            params: detailParams,
            analyzer: tools.ruleAnalyzer,
            initialBook: book
        )
        if !Self.skipsDetailRuntimeCaching,
           let kind = BookRuntimeKindStore.sourceType(
            fromBookType: detailParams.modelObjects.book.value(forKey: "type"),
            shushanV6: ShushanLoginProfile.isV6(legado),
            qingtian: QingtianLoginProfile.matches(source: legado)
        ) {
            await BookRuntimeKindStore.shared.record(
                sourceType: kind,
                sourceID: source.alias,
                urls: [inputURL, response.finalURL, detail.url, detail.chapterListUrl],
                sourceDefaultType: source.sourceType
            )
        }
        if !Self.skipsDetailRuntimeCaching, let cachedHtml = detail.tocHtml ?? detail.infoHtml {
            await ChapterListHTMLRuntimeStore.shared.store(
                cachedHtml,
                sourceID: source.alias,
                chapterListURL: detail.chapterListUrl ?? inputURL
            )
            await ChapterListHTMLRuntimeStore.shared.store(
                cachedHtml,
                sourceID: source.alias,
                chapterListURL: inputURL
            )
        }
        return (
            detail,
            report(
                source: source,
                actionID: "bookDetail",
                requestURL: requestRuleURL,
                executedRequestURL: request.url,
                finalResponseURL: response.finalURL,
                success: true,
                runtimeEngine: response.runtimeEngine,
                message: "legado.detail title=\(detail.displayTitle)",
                started: started
            )
        )
    }

    /// 设置后，目录解析在拿到这么多章后立即收手（不翻页），用于“先读当前章”的懒加载入口。
    /// 用 TaskLocal 传递，避免改动 SourceActionRunning 协议及其所有实现。
    @TaskLocal static var catalogHeadLimit: Int?
    /// 发现页「数据」只读取详情统计时置为 true：不把详情响应写进目录/类型运行时缓存。
    @TaskLocal static var skipsDetailRuntimeCaching = false
    @TaskLocal static var catalogProgress: ReaderCatalogSessionStore.Publish?

    static func isReverseToc(_ book: [String: String]) -> Bool {
        book["reverseToc"]?.lowercased() == "true" || book["reverseToc"] == "1"
    }

    func runChapterList(
        source: NormalizedBookSource,
        inputURL: String,
        runPreUpdateJs: Bool = false,
        book: [String: String] = [:],
        maxPageCount: Int? = nil
    ) async throws -> ([ChapterItem], SourceRunReport) {
        let started = Date()
        let headLimit = Self.catalogHeadLimit
        var headLimitReached = false
        let tools = makeRuleTools()
        let trace = ReaderOpeningTrace(logger: logger)
        trace.mark("catalogStart")
        defer { trace.mark("catalogFinished") }
        let tocInvocationID = UUID().uuidString
        let legado = executionSource(from: source)
        let rule = legado.ruleToc ?? LegadoTocRule(
            preUpdateJs: source.chapterList.moreKeys["preUpdateJs"],
            chapterList: source.chapterList.list,
            chapterName: source.chapterList.title,
            chapterUrl: source.chapterList.url ?? source.chapterList.detailUrl,
            formatJs: source.chapterList.moreKeys["formatJs"],
            isVolume: source.chapterList.moreKeys["isVolume"],
            isVip: source.chapterList.moreKeys["isVip"],
            isPay: source.chapterList.moreKeys["isPay"],
            updateTime: source.chapterList.updateTime,
            nextTocUrl: source.chapterList.nextPageUrl
        )
        // Final title formatting and reverse ordering require the complete list.
        // Keep their evaluation order intact; only stable prefixes are exposed.
        let publishesStablePrefix = Self.catalogProgress != nil
            && (rule.formatJs?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
            && LegadoChapterListOrderPipeline.preservesRawOrder(
                listRule: rule.chapterList, reverseToc: Self.isReverseToc(book))
        var lastPrefixPublish = ProcessInfo.processInfo.systemUptime
        let rootBookContext = chapterListBookContext(book, inputURL: inputURL, pageURL: inputURL)
        let rootContext = LegadoRuntimeContext(
            source: legado,
            actionID: "chapterList",
            page: 1,
            baseURL: inputURL,
            responseURL: inputURL,
            book: rootBookContext
        )
        if runPreUpdateJs,
           let preUpdateJs = rule.preUpdateJs?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preUpdateJs.isEmpty {
            // java.refreshTocUrl() is a synchronous Android API.  When the
            // current Book already carries infoHtml, the detail parser can
            // safely re-enter the same JSContext on this thread.  Installing
            // this evaluation-owned hook avoids the old Task + semaphore
            // cycle: the outer shared-jsLib evaluation holds its realm lock,
            // while a second task would otherwise wait for that same lock.
            let cachedRefreshTocURL: ((String, String, [String: String]) -> String?)? = {
                guard let infoHtml = rootBookContext["infoHtml"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !infoHtml.isEmpty else {
                    return nil
                }
                return { [self] sourceKey, bookURL, callbackBook in
                    self.refreshTocURLFromCachedBook(
                        source: source,
                        sourceKey: sourceKey,
                        inputURL: bookURL,
                        book: callbackBook,
                        analyzer: tools.ruleAnalyzer
                    )
                }
            }()
            do {
                let context = LegadoActionContext(runtimeContext: rootContext.transitioning(
                    to: "chapterList.preUpdateJs",
                    baseURL: inputURL,
                    responseURL: inputURL,
                    book: rootBookContext
                ))
                _ = try tools.ruleAnalyzer.evaluateLegadoJS(
                    script: preUpdateJs,
                    result: "",
                    params: context.runtimeParams,
                    refreshTocURL: cachedRefreshTocURL
                )
            } catch {
                await logger.log("[legado.chapterList] preUpdateJs failed: \(error.localizedDescription)", category: "engine")
            }
        }
        let configuredMaxPages = maxPageCount
            ?? Int(source.chapterList.moreKeys["maxPage"] ?? "")
            ?? 30
        let maxPages = min(max(configuredMaxPages, 1), 120)
        let configuredBudgetSeconds = Double(source.chapterList.moreKeys["catalogBudgetSeconds"] ?? "") ?? 8
        let wallClockBudgetSeconds = min(max(configuredBudgetSeconds, 1), 30)
        var pageURL = inputURL
        var visited = Set<String>()
        var chapters: [ChapterItem] = []
        var finalResponseURL: String?
        var executedRequestURL: String?
        var attemptedRequestURLs: [String] = []
        var runtimeEngine: RuntimeEngine = .http
        var page = 1
        var truncatedByBudget = false
        var partialError: String?
        var catalogContextURL = inputURL
        var pendingPageURLs: [String] = []
        let expansionState = ChapterListExpansionState()
        var parsingRule = rule
        parsingRule.chapterList = chapterListSelectionRule(from: rule.chapterList)

        while page <= maxPages {
            try Task.checkCancellation()
            if !chapters.isEmpty, Date().timeIntervalSince(started) >= wallClockBudgetSeconds {
                truncatedByBudget = true
                break
            }
            let pageKey = ChapterListPaginationResolver.visitedKey(for: pageURL)
            guard expansionState.visitedPageKeys.insert(pageKey).inserted else { break }
            visited.insert(pageKey)

            do {
                let pageBookContext = chapterListBookContext(book, inputURL: inputURL, pageURL: pageURL)
                let context = LegadoActionContext(runtimeContext: rootContext.transitioning(
                    to: "chapterList",
                    page: page,
                    baseURL: pageURL,
                    responseURL: pageURL,
                    book: pageBookContext
                ))
                let bookUrl = (book["bookUrl"] ?? book["url"] ?? inputURL).trimmingCharacters(in: .whitespacesAndNewlines)
                let tocUrl = (book["tocUrl"] ?? book["chapterListUrl"] ?? inputURL).trimmingCharacters(in: .whitespacesAndNewlines)
                let detailRequest = detailRequestURL(from: pageBookContext, fallback: bookUrl)
                var response: LoadedResponse
                if page == 1,
                   (bookUrl == tocUrl || detailRequest == tocUrl),
                   pageURL == tocUrl,
                   let tocHtml = book["tocHtml"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !tocHtml.isEmpty {
                    response = LoadedResponse(
                        finalURL: pageURL,
                        statusCode: nil,
                        headers: [:],
                        rawData: Data(tocHtml.utf8),
                        text: tocHtml,
                        runtimeEngine: .http
                    )
                } else {
                    let request = try tools.requestBuilder.build(
                        ruleURL: pageURL,
                        context: context
                    )
                    if !attemptedRequestURLs.contains(request.url) {
                        attemptedRequestURLs.append(request.url)
                    }
                    expansionState.appendAttemptedURL(request.url)
                    var networkResponse = try await loadPreparedResponse(request, stage: "chapterList")
                    networkResponse = try await applyLoginCheckIfNeeded(
                        networkResponse,
                        source: legado,
                        context: context,
                        analyzer: tools.ruleAnalyzer,
                        stage: "chapterList"
                    )
                    executedRequestURL = executedRequestURL ?? request.url
                    response = networkResponse
                }
                trace.mark("catalogResponse")
                runtimeEngine = response.runtimeEngine
                finalResponseURL = response.finalURL
                if page == 1,
                   !response.finalURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    catalogContextURL = response.finalURL
                }
                if page == 1, let responseText = response.text, !responseText.isEmpty {
                    await ChapterListHTMLRuntimeStore.shared.store(responseText, sourceID: source.alias, chapterListURL: inputURL)
                }
                let finalKey = ChapterListPaginationResolver.visitedKey(for: response.finalURL)
                expansionState.visitedPageKeys.insert(finalKey)
                visited.insert(finalKey)
                let parseParams = context.transitioning(
                    to: "chapterList.parse",
                    baseURL: pageURL,
                    resultURL: response.finalURL,
                    book: pageBookContext
                ).runtimeParams
                let nodes = try tools.ruleAnalyzer.nodes(
                    rule: parsingRule.chapterList,
                    content: response.text ?? "",
                    baseURL: pageURL,
                    redirectURL: response.finalURL,
                    params: parseParams
                )
                trace.mark("catalogNodes", count: nodes.count)
                if page == 1 {
                    trace.mark("catalogModelSyncStart")
                    javaScriptRuntime.refreshRuntimeModelObjects(from: parseParams)
                    trace.mark("catalogModelSyncFinished")
                }
                if page == 1,
                   let kind = BookRuntimeKindStore.sourceType(
                       fromBookType: parseParams.modelObjects.book.value(forKey: "type"),
                       shushanV6: ShushanLoginProfile.isV6(legado),
                       qingtian: QingtianLoginProfile.matches(source: legado)
                   ) {
                    // 目录脚本按书指定的类型（如聚合源「听书」分类设 book.type=1）。
                    trace.mark("catalogKindRecordStart")
                    await BookRuntimeKindStore.shared.record(
                        sourceType: kind,
                        sourceID: source.alias,
                        urls: [inputURL, rootBookContext["bookUrl"], rootBookContext["url"]],
                        sourceDefaultType: source.sourceType
                    )
                    trace.mark("catalogKindRecordFinished")
                }
                for (nodeIndex, node) in nodes.enumerated() {
                    try Task.checkCancellation()
                    if nodeIndex % 100 == 0 {
                        trace.mark("catalogParsing", count: nodeIndex)
                    }
                    let chapterSession = chapterRuleSession(
                        node: node,
                        nodeIndex: nodeIndex,
                        responseURL: response.finalURL,
                        params: parseParams,
                        analyzer: tools.ruleAnalyzer,
                        tocInvocationID: tocInvocationID
                    )
                    var chapterForExpansion: ChapterItem?
                    var volumeExpansionURL: String?
                    do {
                        defer {
                            resetChapterRuleScope(
                                chapterScopeID: chapterSession.params.ruleScope.chapterScopeID,
                                analyzer: tools.ruleAnalyzer
                            )
                        }
                        guard let entry = try chapterEntry(
                            node: node,
                            nodeIndex: nodeIndex,
                            sourceAlias: source.alias,
                            responseURL: response.finalURL,
                            catalogURL: catalogContextURL,
                            bookURL: rootBookContext["bookUrl"] ?? rootBookContext["bookURL"] ?? rootBookContext["url"],
                            rule: parsingRule,
                            params: chapterSession.params,
                            analyzer: tools.ruleAnalyzer,
                            state: chapterSession.state
                        ) else {
                            continue
                        }
                        let chapter = entry.item.withRuleVariables(
                            tools.ruleAnalyzer.chapterRuleVariables(for: chapterSession.params)
                        )
                        guard appendChapter(chapter, to: &chapters, state: expansionState) else {
                            continue
                        }
                        chapterForExpansion = chapter
                        volumeExpansionURL = entry.expansionURL
                    }
                    guard let chapter = chapterForExpansion else {
                        continue
                    }
                    if publishesStablePrefix,
                       chapters.count <= 12 || ProcessInfo.processInfo.systemUptime - lastPrefixPublish >= 0.15 {
                        let prefix = LegadoChapterListOrderPipeline.finalizeChapters(
                            chapters, listRule: rule.chapterList, reverseToc: Self.isReverseToc(rootBookContext))
                        await Self.catalogProgress?(prefix)
                        lastPrefixPublish = ProcessInfo.processInfo.systemUptime
                        await Task.yield()
                    }
                    if let headLimit, chapters.count >= headLimit, !chapter.isVolume,
                       LegadoChapterListOrderPipeline.preservesRawOrder(
                           listRule: rule.chapterList,
                           reverseToc: Self.isReverseToc(rootBookContext)
                       ) {
                        headLimitReached = true
                        break
                    }
                    guard chapter.isVolume,
                          let volumeURL = volumeExpansionURL,
                          shouldExpandVolumeURL(volumeURL, state: expansionState) else {
                        continue
                    }
                    do {
                        let expansion = try await expandVolumeChapters(
                            source: source,
                            legado: legado,
                            runtimeContext: rootContext,
                            rule: parsingRule,
                            volumeURL: volumeURL,
                            rootInputURL: catalogContextURL,
                            tools: tools,
                            state: expansionState,
                            started: started,
                            wallClockBudgetSeconds: wallClockBudgetSeconds,
                            maxPages: maxPages,
                            depth: 1,
                            tocInvocationID: tocInvocationID,
                            progressBase: publishesStablePrefix ? chapters : nil
                        )
                        chapters.append(contentsOf: expansion.chapters)
                        if let expandedFinalURL = expansion.finalResponseURL {
                            finalResponseURL = expandedFinalURL
                        }
                        runtimeEngine = expansion.runtimeEngine ?? runtimeEngine
                        if expansion.truncatedByBudget {
                            truncatedByBudget = true
                        }
                        if partialError == nil {
                            partialError = expansion.partialError
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        await logger.log("[legado.chapterList] volume expansion failed: \(volumeURL.prefix(160)) \(error.localizedDescription)", category: "engine")
                        if partialError == nil {
                            partialError = "volume:\(error.localizedDescription)"
                        }
                    }
                }

                if headLimitReached { break }
                let root = LegadoRuleNode(
                    value: response.text ?? "",
                    baseURL: pageURL,
                    redirectURL: response.finalURL
                )
                let nextCandidates = try tools.ruleAnalyzer.strings(
                    rule: rule.nextTocUrl,
                    node: root,
                    params: parseParams,
                    isURL: true
                )
                let pageTransition = ChapterListPaginationResolver.nextPageURL(
                    from: nextCandidates,
                    currentURL: response.finalURL,
                    visited: expansionState.visitedPageKeys,
                    pending: pendingPageURLs,
                    knownChapterURLs: expansionState.seenChapterKeys
                )
                guard let next = pageTransition.next else {
                    break
                }
                pendingPageURLs = pageTransition.pending
                pageURL = next
                page += 1
            } catch let error as CancellationError {
                throw error
            } catch {
                guard !chapters.isEmpty else {
                    throw error
                }
                partialError = error.localizedDescription
                break
            }
        }

        visited = expansionState.visitedPageKeys
        let reverseToc = Self.isReverseToc(rootBookContext)
        chapters = LegadoChapterListOrderPipeline.finalizeChapters(
            chapters,
            listRule: rule.chapterList,
            reverseToc: reverseToc
        )
        chapters = applyChapterTitleFormatJSIfNeeded(
            rule.formatJs,
            chapters: chapters,
            source: legado,
            inputURL: inputURL,
            analyzer: tools.ruleAnalyzer
        )
        guard !chapters.isEmpty else {
            throw ReaderError.parserFailure("legado.chapterList：目录为空或 chapterList/chapterName/chapterUrl 未命中")
        }
        var messageParts = ["legado.chapterList chapters=\(chapters.count)", "pages=\(visited.count)"]
        if truncatedByBudget {
            messageParts.append("partial=timeout-budget")
        }
        if let partialError {
            messageParts.append("partial=error:\(partialError)")
        }
        attemptedRequestURLs = expansionState.attemptedRequestURLs
        trace.mark("catalogParsed", count: chapters.count)

        return (
            chapters,
            report(
                source: source,
                actionID: "chapterList",
                requestURL: inputURL,
                executedRequestURL: executedRequestURL,
                finalResponseURL: finalResponseURL,
                success: true,
                runtimeEngine: runtimeEngine,
                message: messageParts.joined(separator: ", "),
                attemptedRequestURLs: attemptedRequestURLs.isEmpty ? nil : attemptedRequestURLs,
                started: started
            )
        )
    }

    func runChapterReviews(
        source: NormalizedBookSource,
        chapterURL: String,
        title: String? = nil,
        nextChapterURL: String? = nil
    ) async throws -> ([LegadoChapterReviewItem], SourceRunReport) {
        let started = Date()
        let tools = makeRuleTools()
        let legado = executionSource(from: source)
        let rule = legado.ruleReview ?? LegadoReviewRule(
            reviewUrl: source.chapterContent.moreKeys["reviewUrl"],
            avatarRule: source.chapterContent.moreKeys["reviewAvatarRule"],
            contentRule: source.chapterContent.moreKeys["reviewContentRule"],
            postTimeRule: source.chapterContent.moreKeys["reviewPostTimeRule"],
            reviewQuoteUrl: source.chapterContent.moreKeys["reviewQuoteUrl"]
        )
        guard let reviewURLRule = rule.reviewUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !reviewURLRule.isEmpty else {
            throw ReaderError.parserFailure("legado.review：缺少 reviewUrl")
        }
        let context = actionContext(
            actionID: "chapterReview",
            source: legado,
            key: nil,
            page: 1,
            baseURLOverride: chapterURL,
            resultURL: chapterURL,
            book: legadoBookContext(url: chapterURL),
            chapter: chapterParams(url: chapterURL, title: title, nextChapterURL: nextChapterURL),
            extras: ["src": ""]
        )
        let request = try tools.requestBuilder.build(ruleURL: reviewURLRule, context: context)
        var response = try await loadPreparedResponse(request, stage: "chapterReview")
        response = try await applyLoginCheckIfNeeded(
            response,
            source: legado,
            context: context,
            analyzer: tools.ruleAnalyzer,
            stage: "chapterReview"
        )
        let parseContext = actionContext(
            actionID: "chapterReview.parse",
            source: legado,
            key: nil,
            page: 1,
            baseURLOverride: response.finalURL,
            resultURL: response.finalURL,
            book: legadoBookContext(url: chapterURL),
            chapter: chapterParams(url: chapterURL, title: title, nextChapterURL: nextChapterURL),
            extras: ["src": response.text ?? ""]
        )
        let items = try parseChapterReviews(
            rule: rule,
            responseText: response.text ?? "",
            responseURL: response.finalURL,
            params: parseContext.runtimeParams,
            analyzer: tools.ruleAnalyzer
        )
        return (
            items,
            report(
                source: source,
                actionID: "chapterReview",
                requestURL: request.url,
                executedRequestURL: request.url,
                finalResponseURL: response.finalURL,
                success: true,
                runtimeEngine: response.runtimeEngine,
                message: "legado.review count=\(items.count)",
                started: started
            )
        )
    }

    func runBatchContent(
        source: NormalizedBookSource,
        book: [String: String],
        chapters: [ChapterItem],
        batchContext: BatchContentContext?
    ) async throws -> ([ChapterItem], SourceRunReport) {
        guard !chapters.isEmpty else {
            return ([], SourceRunReport(
                sourceID: source.alias,
                sourceName: source.sourceName,
                actionID: "batchContent",
                success: true,
                runtimeEngine: RuntimeEngine.http.rawValue,
                requestURL: nil,
                message: "本批章节为空",
                elapsedMs: 0
            ))
        }
        let started = Date()
        let legado = executionSource(from: source)
        guard legado.supportContentBatch() else {
            return (chapters, SourceRunReport(
                sourceID: source.alias,
                sourceName: source.sourceName,
                actionID: "batchContent",
                success: false,
                runtimeEngine: RuntimeEngine.http.rawValue,
                requestURL: nil,
                message: "书源未配置批量正文规则或最大批量数<=1",
                elapsedMs: Int(Date().timeIntervalSince(started) * 1000)
            ))
        }
        guard let contentBatch = legado.ruleContent?.contentBatch?.trimmingCharacters(in: .whitespacesAndNewlines),
              !contentBatch.isEmpty else {
            return (chapters, SourceRunReport(
                sourceID: source.alias,
                sourceName: source.sourceName,
                actionID: "batchContent",
                success: false,
                runtimeEngine: RuntimeEngine.http.rawValue,
                requestURL: nil,
                message: "批量正文规则为空",
                elapsedMs: Int(Date().timeIntervalSince(started) * 1000)
            ))
        }

        let effectiveBatchContext = batchContext ?? BatchContentContext(
            bookSource: legado,
            book: book,
            chapters: chapters
        )
        defer {
            effectiveBatchContext.close()
        }

        let tocUrl = (book["tocUrl"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBaseUrl = !tocUrl.isEmpty ? tocUrl : legado.bookSourceUrl

        let firstChapter = chapters.first!
        var firstChapterDict: [String: String] = [
            "url": firstChapter.url,
            "chapterUrl": firstChapter.url,
            "title": firstChapter.title,
            "index": "\(firstChapter.index)"
        ]
        if let base = firstChapter.baseUrl { firstChapterDict["baseUrl"] = base }
        if let bUrl = firstChapter.bookUrl { firstChapterDict["bookUrl"] = bUrl }

        let chaptersPayload: [[String: Any]] = chapters.map { ch in
            var dict: [String: Any] = [
                "title": ch.title,
                "url": ch.url,
                "index": ch.index,
                "isVolume": ch.isVolume
            ]
            if let base = ch.baseUrl { dict["baseUrl"] = base }
            if let bUrl = ch.bookUrl { dict["bookUrl"] = bUrl }
            if !ch.ruleVariables.isEmpty { dict["variable"] = ch.ruleVariables }
            return dict
        }

        let extras: [String: Any] = [
            "batchContext": effectiveBatchContext,
            "chapters": chaptersPayload
        ]
        let runtimeParams = LegadoRuntimeParams(
            key: nil,
            page: 1,
            baseURL: effectiveBaseUrl,
            book: book,
            chapter: firstChapterDict,
            filters: [:],
            source: legado,
            extras: extras
        )

        let tools = makeRuleTools()
        var success = true
        var errorMessage: String? = nil

        do {
            let lowerScript = contentBatch.lowercased()
            if lowerScript.hasPrefix("<js>") || lowerScript.hasPrefix("@js:") {
                let rules = LegadoRuleParser().parseSourceRuleChain(contentBatch)
                for rule in rules {
                    guard rule.mode == .javaScript else {
                        throw ReaderError.invalidSource("批量正文规则只能包含 JavaScript")
                    }
                }
                for rule in rules {
                    _ = try tools.ruleAnalyzer.evaluateLegadoJS(
                        script: rule.backendRule,
                        result: chaptersPayload,
                        params: runtimeParams
                    )
                }
            } else {
                _ = try tools.ruleAnalyzer.evaluateLegadoJS(
                    script: contentBatch,
                    result: chaptersPayload,
                    params: runtimeParams
                )
            }
        } catch {
            success = false
            errorMessage = error.localizedDescription
            await logger.log("[legado.batchContent] execution failed: \(error.localizedDescription)", category: "engine")
        }

        let missing = effectiveBatchContext.missingChapters()
        let durationMs = Int(Date().timeIntervalSince(started) * 1000)
        let report = SourceRunReport(
            sourceID: source.alias,
            sourceName: source.sourceName,
            actionID: "batchContent",
            success: success,
            runtimeEngine: RuntimeEngine.http.rawValue,
            requestURL: nil,
            message: errorMessage ?? "saved=\(effectiveBatchContext.savedCount()), missing=\(missing.count)",
            elapsedMs: durationMs
        )
        return (missing, report)
    }

    func runChapterContent(
        source: NormalizedBookSource,
        inputURL: String,
        maxPageCount: Int,
        nextChapterURL: String? = nil,
        chapterTitle: String? = nil,
        book: [String: String] = [:]
    ) async throws -> (ChapterContentModel, SourceRunReport) {
        try await runChapterContent(
            source: source,
            inputURL: inputURL,
            maxPageCount: maxPageCount,
            nextChapterURL: nextChapterURL,
            chapterTitle: chapterTitle,
            book: book,
            chapterVariables: [:]
        )
    }

    func runChapterContent(
        source: NormalizedBookSource,
        inputURL: String,
        maxPageCount: Int,
        nextChapterURL: String? = nil,
        chapterTitle: String? = nil,
        book: [String: String] = [:],
        chapterVariables: [String: String]
    ) async throws -> (ChapterContentModel, SourceRunReport) {
        let trace = ReaderOpeningTrace(logger: logger)
        trace.mark("contentRulesStart")
        defer { trace.mark("contentRulesFinished") }
        let started = Date()
        let tools = makeRuleTools()
        let legado = executionSource(from: source)
        let paginationPolicy = ChapterPaginationPolicy(pageGuard: pageGuard, urlNormalizer: urlNormalizer)
        let baseRule = legado.ruleContent ?? LegadoContentRule(
            content: source.chapterContent.content,
            title: source.chapterContent.title,
            nextContentUrl: source.chapterContent.nextPageUrl,
            webJs: source.chapterContent.moreKeys["webJs"],
            sourceRegex: source.chapterContent.moreKeys["sourceRegex"],
            replaceRegex: source.chapterContent.moreKeys["replaceRegex"],
            imageStyle: source.chapterContent.moreKeys["imageStyle"],
            imageDecode: source.chapterContent.moreKeys["imageDecode"],
            payAction: source.chapterContent.moreKeys["payAction"]
        )
        let nextContentRules = LegadoContentPaginationRuleFallbacks.nextContentUrlRules(
            primaryRules: [
                baseRule.nextContentUrl,
                source.chapterContent.nextPageUrl
            ],
            sourceURLs: [
                source.sourceUrl,
                legado.bookSourceUrl
            ]
        )
        let rule = LegadoContentRule(
            content: baseRule.content,
            title: baseRule.title,
            nextContentUrl: nextContentRules.isEmpty ? nil : nextContentRules.joined(separator: "||"),
            webJs: baseRule.webJs,
            sourceRegex: baseRule.sourceRegex,
            replaceRegex: baseRule.replaceRegex,
            imageStyle: baseRule.imageStyle,
            imageDecode: baseRule.imageDecode,
            payAction: baseRule.payAction
        )
        let maxPages = min(max(maxPageCount, 1), 80)
        let chapterBaseURL = [
            book["chapterBaseUrl"],
            book["catalogUrl"],
            book["tocUrl"],
            book["chapterListUrl"],
            book["bookUrl"],
            legado.bookSourceUrl
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
         .first(where: { !$0.isEmpty })

        let requestURL = Self.chapterRequestURL(rawURL: inputURL, baseURL: chapterBaseURL)
        var pageURL = requestURL
        var visited = Set<String>()
        var segments: [String] = []
        // Android WebBook.getContent takes `bookChapter` verbatim: the
        // captured content-stage title keeps whatever whitespace the TOC
        // produced (ledger-sweep oracle: `第1章 蹭赵丽影 ` — trailing space
        // preserved). Pass the title through untrimmed; only a truly empty
        // title is dropped.
        var title = chapterTitle
        if title?.isEmpty == true {
            title = nil
        }
        let bookContext = chapterContentBookContext(book, inputURL: requestURL)
        // A content load owns its RuleData lifetime.  The chapter URL remains
        // observable through the runtime context, while the internal scope
        // token prevents overlapping loads of the same URL from sharing a
        // mutable java.put/get store.
        let contentScopeChapterID = "\(inputURL)#content-\(UUID().uuidString)"
        let scope = LegadoRuleScopeContext(
            sourceID: legado.bookSourceUrl,
            bookID: bookContext["bookUrl"]
                ?? bookContext["bookURL"]
                ?? bookContext["url"]
                ?? bookContext["bookName"]
                ?? bookContext["name"]
                ?? bookContext["title"],
            chapterID: contentScopeChapterID,
            hasBookContext: !bookContext.isEmpty,
            hasChapterContext: true
        )
        if let chapterScopeID = scope.chapterScopeID {
            javaScriptRuntime.beginChapterCommentReuseScope(chapterScopeID)
        }
        defer {
            if let chapterScopeID = scope.chapterScopeID {
                javaScriptRuntime.endChapterCommentReuseScope(chapterScopeID)
                javaScriptRuntime.resetLegadoVariableScope(sourceKey: chapterScopeID)
                tools.ruleAnalyzer.resetPutGetVariableScope(sourceKey: chapterScopeID)
            }
        }
        let rootContext = LegadoRuntimeContext(
            source: legado,
            actionID: "chapterContent",
            page: 1,
            baseURL: requestURL,
            responseURL: requestURL,
            book: bookContext,
            chapter: chapterParams(url: inputURL, title: title, nextChapterURL: nextChapterURL),
            extras: nextChapterURLExtras(nextChapterURL, src: ""),
            ruleScope: scope
        )
        if let chapterScopeID = scope.chapterScopeID {
            javaScriptRuntime.replaceLegadoVariables(
                sourceKey: chapterScopeID,
                values: chapterVariables
            )
        }
        var finalResponseURL: String?
        var executedRequestURL: String?
        var runtimeEngine: RuntimeEngine = .http
        var page = 1
        let contentRuleIsEmpty = rule.content?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
        var lastParseParams: LegadoRuntimeParams?

        while page <= maxPages {
            let normalizedPageURL = paginationPolicy.normalizedResourceKey(pageURL, baseURL: requestURL)
            guard !visited.contains(normalizedPageURL) else { break }
            visited.insert(normalizedPageURL)
            let chapterContext = chapterParams(url: inputURL, title: title, nextChapterURL: nextChapterURL)
            let context = LegadoActionContext(runtimeContext: rootContext.transitioning(
                to: "chapterContent",
                page: page,
                baseURL: pageURL,
                responseURL: pageURL,
                book: bookContext,
                chapter: chapterContext,
                extraValues: nextChapterURLExtras(nextChapterURL, src: "")
            ))
            var response: LoadedResponse
            let bookURL = (bookContext["bookUrl"] ?? bookContext["bookURL"] ?? bookContext["url"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let cachedHtml = (bookContext["tocHtml"] ?? bookContext["infoHtml"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedPageURL = pageURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if page == 1,
               !bookURL.isEmpty,
               trimmedPageURL == bookURL,
               let cachedHtml,
               !cachedHtml.isEmpty {
                response = LoadedResponse(
                    finalURL: pageURL,
                    statusCode: nil,
                    headers: [:],
                    rawData: Data(cachedHtml.utf8),
                    text: cachedHtml,
                    runtimeEngine: .http
                )
            } else {
                let request = try tools.requestBuilder.build(
                    ruleURL: pageURL,
                    context: context,
                    extraHeaders: inheritedChapterContentHeaders(
                        source: legado,
                        pageURL: pageURL,
                        inputURL: requestURL,
                        book: bookContext
                    ),
                    forcedWebJs: page == 1 ? rule.webJs : nil,
                    forcedSourceRegex: page == 1 ? rule.sourceRegex : nil
                )
                var networkResponse = try await loadPreparedResponse(request, stage: "chapterContent")
                networkResponse = try await applyLoginCheckIfNeeded(
                    networkResponse,
                    source: legado,
                    context: context,
                    analyzer: tools.ruleAnalyzer,
                    stage: "chapterContent"
                )
                response = networkResponse
                executedRequestURL = executedRequestURL ?? request.url
            }
            trace.mark("contentResponse")
            runtimeEngine = response.runtimeEngine
            finalResponseURL = response.finalURL
            let root = LegadoRuleNode(
                value: response.text ?? "",
                baseURL: pageURL,
                redirectURL: response.finalURL
            )
            var parseContext = context.transitioning(
                to: "chapterContent.parse",
                baseURL: pageURL,
                resultURL: response.finalURL,
                book: bookContext,
                chapter: chapterContext,
                extraValues: nextChapterURLExtras(nextChapterURL, src: response.text ?? "")
            )
            var parseParams = parseContext.runtimeParams
            let pageRuleState = tools.ruleAnalyzer.makeRuleEvaluationState(
                content: root.value,
                baseURL: root.baseURL,
                redirectURL: root.redirectURL,
                params: parseParams,
                markupMode: root.markupMode
            )
            if page == 1, rule.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                // Android attempts a declared content-title rule even when
                // the catalog already supplied a title; failure preserves it.
                do {
                    if let resolved = try emptyToNil(tools.ruleAnalyzer.string(rule: rule.title, node: root, params: parseParams, state: pageRuleState)) {
                        title = resolved
                    }
                } catch {
                    logger.logRuntime("[legado.chapterContent] title rule failed; retained catalog title", category: "engine")
                }
                parseContext = context.transitioning(
                    to: "chapterContent.parse",
                    baseURL: pageURL,
                    resultURL: response.finalURL,
                    book: bookContext,
                    chapter: chapterParams(url: inputURL, title: title, nextChapterURL: nextChapterURL),
                    extraValues: nextChapterURLExtras(nextChapterURL, src: response.text ?? "")
                )
                parseParams = parseContext.runtimeParams
            }
            lastParseParams = parseParams
            let content: String
            do {
                content = contentRuleIsEmpty ? pageURL
                    : try tools.ruleAnalyzer.string(rule: rule.content, node: root, params: parseParams, preferHTML: true, state: pageRuleState)
            } catch {
                if let failure = SourceAccessFailure.contentFailure(response: response) {
                    throw ReaderError.sourceAccessDenied(failure)
                }
                throw error
            }
            if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let failure = SourceAccessFailure.contentFailure(response: response) {
                throw ReaderError.sourceAccessDenied(failure)
            }
            var payload = jsonContentPayloadIfNeeded(content)
            #if canImport(UIKit)
            payload = ReaderInlineMedia.preservingNativeComments(
                in: payload,
                includeInteractiveImages: NativeCommentSourceProfile.preservesNativeComments(for: legado)
            )
            #endif
            let formattedContent = LegadoHtmlFormatter.formatKeepImg(payload, redirectURLString: response.finalURL)
            let unescapedContent = LegadoContentPostProcessor.html4UnescapedIfNeeded(formattedContent)
            if !unescapedContent.isEmpty {
                segments.append(unescapedContent)
            }
            let nextCandidates = try nextContentCandidates(
                rules: nextContentRules,
                root: root,
                params: parseParams,
                responseText: response.text,
                responseURL: response.finalURL,
                analyzer: tools.ruleAnalyzer
            )
            let allowedNextCandidates = paginationPolicy.resolvedAllowedCandidates(
                currentURL: response.finalURL,
                candidates: nextCandidates,
                responseURL: response.finalURL,
                visited: visited,
                nextChapterURL: nextChapterURL
            )
            if allowedNextCandidates.count > 1 {
                let remainingSlots = max(maxPages - page, 0)
                let parallelURLs = Array(allowedNextCandidates.prefix(remainingSlots))
                let pageResults = try await loadAdditionalContentPages(
                    urls: parallelURLs,
                    source: legado,
                    runtimeContext: rootContext,
                    rule: rule,
                    inputURL: inputURL,
                    startPage: page + 1,
                    nextChapterURL: nextChapterURL,
                    chapterTitle: title,
                    book: bookContext,
                    analyzer: tools.ruleAnalyzer,
                    requestBuilder: tools.requestBuilder
                )
                for result in pageResults.sorted(by: { $0.order < $1.order }) {
                    let normalized = paginationPolicy.normalizedResourceKey(result.pageURL, baseURL: inputURL)
                    guard !visited.contains(normalized) else { continue }
                    visited.insert(normalized)
                    if !result.content.isEmpty {
                        segments.append(result.content)
                    }
                    runtimeEngine = result.runtimeEngine
                    finalResponseURL = result.finalURL
                    executedRequestURL = executedRequestURL ?? result.executedRequestURL
                }
                break
            }
            guard let next = allowedNextCandidates.first else {
                break
            }
            pageURL = next
            page += 1
        }

        var rawContent = segments.joined(separator: "\n")
        rawContent = jsonContentPayloadIfNeeded(rawContent)
        var didApplyReplaceRegex = false
        if let replaceRule = rule.replaceRegex?.trimmingCharacters(in: .whitespacesAndNewlines), !replaceRule.isEmpty {
            rawContent = LegadoContentPostProcessor.trimLinesBeforeReplace(rawContent)
            let replaceParams = lastParseParams ?? runtimeParams(
                source: legado,
                key: nil,
                page: 1,
                book: bookContext,
                chapter: chapterParams(url: inputURL, title: title, nextChapterURL: nextChapterURL),
                baseURLOverride: inputURL
            )
            let replaced = try tools.ruleAnalyzer.replacingString(
                rule: replaceRule,
                input: rawContent,
                baseURL: finalResponseURL ?? inputURL,
                params: replaceParams
            )
            rawContent = LegadoContentPostProcessor.indentLinesAfterReplace(replaced)
            didApplyReplaceRegex = true
        }
        // PR-2：manifest 管线关闭内联图片下载/解码（TaskLocal），解析直接返回
        // 原始图片引用清单，不等待整章图片完成；小说路径保持原行为。
        if ChapterContentManifestOptions.decodeInlineImages {
            let materialization = await materializeDeferredInlineMediaIfNeeded(
                in: rawContent,
                source: legado,
                book: bookContext,
                inputURL: inputURL,
                finalURL: finalResponseURL,
                title: title,
                nextChapterURL: nextChapterURL,
                parseParams: lastParseParams,
                runtimeContext: rootContext,
                analyzer: tools.ruleAnalyzer
            )
            rawContent = await decodeInlineImagesIfNeeded(
                in: materialization.html,
                rule: rule,
                source: legado,
                book: bookContext,
                inputURL: inputURL,
                finalURL: finalResponseURL,
                title: title,
                nextChapterURL: nextChapterURL,
                originalSources: materialization.originalSources
            )
        }
        var cleanContent = rawContent
        cleanContent = LegadoContentPostProcessor.applyGlobalReplaceRules(cleanContent)
        if visited.count > 1 {
            cleanContent = stripContinuationMarkers(from: cleanContent)
        }
        cleanContent = jsonContentPayloadIfNeeded(cleanContent)
        if let blockedError = await sourceBlockedError(
            rawContent: rawContent,
            cleanContent: cleanContent,
            rule: rule,
            source: legado,
            inputURL: inputURL,
            finalURL: finalResponseURL,
            title: title,
            nextChapterURL: nextChapterURL,
            analyzer: tools.ruleAnalyzer,
            requestBuilder: tools.requestBuilder
        ) {
            throw blockedError
        }
        guard !cleanContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ReaderError.parserFailure("legado.chapterContent：正文为空或 content 规则未命中")
        }
        let content = ChapterContentModel(
            sourceID: source.alias,
            title: title,
            rawContent: rawContent,
            cleanContent: cleanContent,
            nextPageUrl: nil,
            finalURL: finalResponseURL
        )
        return (
            content,
            report(
                source: source,
                actionID: "chapterContent",
                requestURL: inputURL,
                executedRequestURL: executedRequestURL,
                finalResponseURL: finalResponseURL,
                success: true,
                runtimeEngine: runtimeEngine,
                message: "legado.chapterContent segments=\(segments.count), pages=\(visited.count)",
                started: started
            )
        )
    }

    private struct AdditionalContentPageResult {
        let order: Int
        let pageURL: String
        let finalURL: String
        let executedRequestURL: String
        let content: String
        let runtimeEngine: RuntimeEngine
    }

    struct InlineImageReference {
        let rawSource: String
        let sourceRange: NSRange
    }

    private struct InlineImageAttribute {
        let name: String
        let value: String
        let valueRange: NSRange
    }

    private struct AccessActionInfo {
        let requestURL: String
        let method: HTTPMethod
        let executed: Bool
        let finalURL: String?
        let errorMessage: String?
    }

    private static let inlineImageTagRegex = try! NSRegularExpression(
        pattern: #"(?is)<img\b[^>]*>"#
    )
    private static let preferredInlineImageSourceAttributes = [
        "data-src",
        "data-original",
        "data-original-src",
        "data-orig-src",
        "data-lazy-src",
        "data-url",
        "data-echo",
        "src"
    ]
    private static let maxInlineImageDecodeCount = 32
    private static let maxDeferredInlineMediaCount = 512
    private static let maxInlineDataImageDecodeCount = 512

    private func sourceBlockedError(
        rawContent: String,
        cleanContent: String,
        rule: LegadoContentRule,
        source: LegadoBookSource,
        inputURL: String,
        finalURL: String?,
        title: String?,
        nextChapterURL: String?,
        analyzer: LegadoRuleAnalyzer,
        requestBuilder: LegadoRequestBuilder
    ) async -> ReaderError? {
        let combined = "\(cleanContent)\n\(rawContent)"
        guard let kind = LegadoContentPostProcessor.accessWallKind(in: combined, readableContent: cleanContent) else {
            return nil
        }
        let actionBaseURL = finalURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? finalURL! : inputURL
        switch kind {
        case .login:
            guard source.loginUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                || source.loginUi?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                || source.loginCheckJs?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                return nil
            }
            let loginURL = await resolvedAccessActionInfo(
                ruleURL: source.loginUrl,
                source: source,
                actionID: "login",
                baseURL: actionBaseURL,
                title: title,
                nextChapterURL: nextChapterURL,
                executeRequest: false,
                analyzer: analyzer,
                requestBuilder: requestBuilder
            )?.requestURL ?? source.loginUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let loginUISuffix = source.loginUi?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? "，loginUi=available"
                : ""
            return .sourceBlocked("需要登录后才能读取。loginUrl=\(loginURL)\(loginUISuffix)")
        case .payment:
            guard rule.payAction?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                return nil
            }
            let actionInfo = await resolvedAccessActionInfo(
                ruleURL: rule.payAction,
                source: source,
                actionID: "payAction",
                baseURL: actionBaseURL,
                title: title,
                nextChapterURL: nextChapterURL,
                executeRequest: false,
                analyzer: analyzer,
                requestBuilder: requestBuilder
            )
            var suffix = ""
            if let actionInfo {
                suffix += " payUrl=\(actionInfo.requestURL)"
                suffix += " payMethod=\(actionInfo.method.rawValue)"
                if actionInfo.executed {
                    suffix += " payAction=executed"
                } else {
                    suffix += " payAction=ready"
                }
                if let finalURL = actionInfo.finalURL?.trimmingCharacters(in: .whitespacesAndNewlines), !finalURL.isEmpty {
                    suffix += " payFinalUrl=\(finalURL)"
                }
                if let errorMessage = actionInfo.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !errorMessage.isEmpty {
                    suffix += " payError=\(errorMessage)"
                }
            }
            return .sourceBlocked("该章节需要购买后才能读取。payAction=present\(suffix)")
        }
    }

    private func resolvedAccessActionInfo(
        ruleURL: String?,
        source: LegadoBookSource,
        actionID: String,
        baseURL: String,
        title: String?,
        nextChapterURL: String?,
        executeRequest: Bool,
        analyzer: LegadoRuleAnalyzer,
        requestBuilder: LegadoRequestBuilder
    ) async -> AccessActionInfo? {
        guard let ruleURL = ruleURL?.trimmingCharacters(in: .whitespacesAndNewlines), !ruleURL.isEmpty else {
            return nil
        }
        let context = actionContext(
            actionID: actionID,
            source: source,
            key: nil,
            page: 1,
            baseURLOverride: baseURL,
            resultURL: baseURL,
            book: legadoBookContext(url: baseURL),
            chapter: chapterParams(url: baseURL, title: title, nextChapterURL: nextChapterURL),
            extras: ["src": ""]
        )

        do {
            let request = try requestBuilder.build(ruleURL: ruleURL, context: context)
            guard executeRequest else {
                return AccessActionInfo(
                    requestURL: request.url,
                    method: request.method,
                    executed: false,
                    finalURL: nil,
                    errorMessage: nil
                )
            }
            let response = try await loadPreparedResponse(request, stage: actionID)
            let parseContext = actionContext(
                actionID: "\(actionID).parse",
                source: source,
                key: nil,
                page: 1,
                baseURLOverride: response.finalURL,
                resultURL: response.finalURL,
                book: legadoBookContext(url: baseURL),
                chapter: chapterParams(url: baseURL, title: title, nextChapterURL: nextChapterURL),
                extras: ["src": response.text ?? ""]
            )
            _ = try? analyzer.evaluateLegadoJS(
                script: source.loginCheckJs ?? "",
                result: response.text ?? "",
                params: parseContext.runtimeParams
            )
            return AccessActionInfo(
                requestURL: request.url,
                method: request.method,
                executed: true,
                finalURL: response.finalURL,
                errorMessage: nil
            )
        } catch {
            let resolvedURL = urlNormalizer.absoluteURL(base: baseURL, path: ruleURL) ?? ruleURL
            return AccessActionInfo(
                requestURL: resolvedURL,
                method: .get,
                executed: false,
                finalURL: nil,
                errorMessage: error.localizedDescription
            )
        }
    }

    private struct DeferredInlineMediaMaterialization {
        let html: String
        let originalSources: [String: String]
    }

    private func materializeDeferredInlineMediaIfNeeded(
        in html: String,
        source: LegadoBookSource,
        book: [String: String],
        inputURL: String,
        finalURL: String?,
        title: String?,
        nextChapterURL: String?,
        parseParams: LegadoRuntimeParams?,
        runtimeContext: LegadoRuntimeContext,
        analyzer: LegadoRuleAnalyzer
    ) async -> DeferredInlineMediaMaterialization {
        guard !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return DeferredInlineMediaMaterialization(html: html, originalSources: [:])
        }
        let references = Self.inlineImageReferences(in: html)
        guard !references.isEmpty else {
            return DeferredInlineMediaMaterialization(html: html, originalSources: [:])
        }

        let baseURL = finalURL ?? inputURL
        let effectiveBook = book.isEmpty ? ["bookUrl": inputURL] : book
        let evalParams = parseParams ?? runtimeContext.transitioning(
            to: "chapterContent.inlineMedia",
            baseURL: baseURL,
            responseURL: baseURL,
            book: effectiveBook,
            chapter: chapterParams(url: inputURL, title: title, nextChapterURL: nextChapterURL),
            extraValues: nextChapterURLExtras(nextChapterURL, src: "")
        ).runtimeParams

        var replacements: [(range: NSRange, value: String)] = []
        var originalSources: [String: String] = [:]
        var deferredCount = 0

        for reference in references {
            let (urlPart, rawOptions) = LegadoURLOptionSplitter.splitRawURLOptions(reference.rawSource)
            guard let rawOptions, !rawOptions.isEmpty,
                  Self.isDeferredInlineMediaPlaceholderURL(urlPart),
                  let parsedOptions = Self.parseInlineMediaOptions(rawOptions),
                  let jsScript = (parsedOptions.options["js"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !jsScript.isEmpty else {
                continue
            }
            guard deferredCount < Self.maxDeferredInlineMediaCount else {
                await logger.log(
                    "[legado.chapterImage] deferred inline media limited to \(Self.maxDeferredInlineMediaCount)",
                    category: "engine",
                    storeInMemory: false
                )
                break
            }
            deferredCount += 1

            do {
                let evaluated = try analyzer.evaluateLegadoJS(
                    script: jsScript,
                    result: urlPart,
                    params: evalParams,
                    executionContext: .analyzeRule
                )
                let outputText = String(describing: evaluated)
                guard !(evaluated is NSNull),
                      let normalizedDataURL = Self.normalizedInlineMediaDataURL(outputText) else {
                    continue
                }
                let updatedOptionsText = Self.rewrittenInlineMediaOptionsIfNeeded(
                    rawOptions: rawOptions,
                    options: parsedOptions.options,
                    wasHTMLEscaped: parsedOptions.wasHTMLEscaped,
                    fallbackJS: jsScript,
                    boundResultURL: urlPart
                )
                let materializedSource = "\(normalizedDataURL),\(updatedOptionsText)"
                replacements.append((reference.sourceRange, materializedSource))
                originalSources[materializedSource] = reference.rawSource
            } catch {
                await logger.log(
                    "[legado.chapterImage] deferred inline js failed: \(error.localizedDescription)",
                    category: "engine",
                    storeInMemory: false
                )
            }
        }

        guard !replacements.isEmpty else {
            return DeferredInlineMediaMaterialization(html: html, originalSources: [:])
        }
        let mutable = NSMutableString(string: html)
        for replacement in replacements.sorted(by: { $0.range.location > $1.range.location }) {
            mutable.replaceCharacters(in: replacement.range, with: replacement.value)
        }
        return DeferredInlineMediaMaterialization(
            html: mutable as String,
            originalSources: originalSources
        )
    }

    private func decodeInlineImagesIfNeeded(
        in html: String,
        rule: LegadoContentRule,
        source: LegadoBookSource,
        book: [String: String] = [:],
        inputURL: String,
        finalURL: String?,
        title: String?,
        nextChapterURL: String?,
        originalSources: [String: String] = [:]
    ) async -> String {
        guard let script = rule.imageDecode?.trimmingCharacters(in: .whitespacesAndNewlines),
              !script.isEmpty,
              !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return html
        }
        let references = Self.inlineImageReferences(in: html)
        guard !references.isEmpty else { return html }

        let baseURL = finalURL ?? inputURL
        let effectiveBook = book.isEmpty ? ["bookUrl": inputURL] : book
        let effectiveChapter = chapterParams(url: inputURL, title: title, nextChapterURL: nextChapterURL)
        let cacheSalt = imageDecoder.contentImageCacheSalt(source: source, script: script)
        var replacements: [(range: NSRange, value: String)] = []
        var remoteCount = 0
        var didLogRemoteLimit = false
        var inlineDataCount = 0

        for reference in references {
            let (urlPart, optionPart) = LegadoURLOptionSplitter.splitRawURLOptions(reference.rawSource)
            if let inlinePayload = Self.inlineImageDataPayload(from: urlPart) {
                guard inlineDataCount < Self.maxInlineDataImageDecodeCount else { continue }
                inlineDataCount += 1
                let effectiveSrc = originalSources[reference.rawSource] ?? reference.rawSource
                guard let decoded = await imageDecoder.decodeContentImageData(
                    source: source,
                    script: script,
                    src: effectiveSrc,
                    data: inlinePayload.data,
                    book: effectiveBook,
                    chapter: effectiveChapter,
                    baseURL: baseURL
                ), decoded != inlinePayload.data else {
                    continue
                }
                let updatedPrefix: String
                if inlinePayload.isSVG,
                   let utf8 = String(data: decoded, encoding: .utf8),
                   utf8.range(of: "<svg", options: .caseInsensitive) != nil {
                    updatedPrefix = "data:image/svg+xml;base64,"
                } else {
                    updatedPrefix = inlinePayload.prefix
                }
                let rebuiltURL = updatedPrefix + decoded.base64EncodedString()
                let replacement = optionPart.map { "\(rebuiltURL),\($0)" } ?? rebuiltURL
                replacements.append((reference.sourceRange, replacement))
                continue
            }

            guard let absoluteURL = resolvedRemoteImageURL(reference.rawSource, baseURL: baseURL) else {
                continue
            }
            guard remoteCount < Self.maxInlineImageDecodeCount else {
                if !didLogRemoteLimit {
                    didLogRemoteLimit = true
                    await logger.log(
                        "[legado.chapterImage] imageDecode limited to \(Self.maxInlineImageDecodeCount) remote inline images",
                        category: "engine",
                        storeInMemory: false
                    )
                }
                continue
            }
            remoteCount += 1

            if let cachedURL = await LegadoDecodedImageStore.shared.cachedFileURL(
                remoteURLString: absoluteURL,
                cacheKeySalt: cacheSalt
            ) {
                replacements.append((reference.sourceRange, cachedURL.absoluteString))
                continue
            }

            do {
                let imageData = try await loadImageData(url: absoluteURL, source: source)
                guard let decoded = await imageDecoder.decodeContentImageData(
                    source: source,
                    script: script,
                    src: absoluteURL,
                    data: imageData,
                    book: effectiveBook,
                    chapter: effectiveChapter,
                    baseURL: baseURL
                ), let storedURL = await LegadoDecodedImageStore.shared.store(
                    data: decoded,
                    remoteURLString: absoluteURL,
                    cacheKeySalt: cacheSalt
                ) else {
                    continue
                }
                replacements.append((reference.sourceRange, storedURL.absoluteString))
            } catch {
                await logger.log(
                    "[legado.chapterImage] \(absoluteURL.prefix(160)) failed: \(error.localizedDescription)",
                    category: "engine",
                    storeInMemory: false
                )
            }
        }

        guard !replacements.isEmpty else { return html }
        let mutable = NSMutableString(string: html)
        for replacement in replacements.sorted(by: { $0.range.location > $1.range.location }) {
            mutable.replaceCharacters(in: replacement.range, with: replacement.value)
        }
        return mutable as String
    }

    private static func isDeferredInlineMediaPlaceholderURL(_ urlPart: String) -> Bool {
        let trimmed = urlPart.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercased = trimmed.lowercased()
        if lowercased.hasPrefix("data:") {
            guard let comma = trimmed.firstIndex(of: ",") else { return true }
            return trimmed[trimmed.index(after: comma)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
        }
        return trimmed.hasPrefix("//-")
            || lowercased.hasPrefix("http://-")
            || lowercased.hasPrefix("https://-")
    }

    private static func parseInlineMediaOptions(
        _ rawOptions: String
    ) -> (options: [String: Any], wasHTMLEscaped: Bool)? {
        if let data = rawOptions.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return (object, false)
        }
        guard let unescaped = try? Entities.unescape(rawOptions),
              unescaped != rawOptions,
              let data = unescaped.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return (object, true)
    }

    private static func normalizedInlineMediaDataURL(_ rawOutput: String) -> String? {
        let trimmed = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let urlPart = LegadoURLOptionSplitter.splitRawURLOptions(trimmed).url
        let lowercased = urlPart.lowercased()
        guard lowercased.hasPrefix("data:"),
              let comma = urlPart.firstIndex(of: ",") else {
            return nil
        }
        let prefix = String(urlPart[...comma])
        let lowerPrefix = prefix.lowercased()
        let payload = String(urlPart[urlPart.index(after: comma)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty, lowerPrefix.contains(";base64") else {
            return nil
        }
        if lowerPrefix == "data:image/svg+xml;base64," {
            return "data:image/svg+xml;base64,\(payload)"
        }
        if lowerPrefix == "data:;base64,",
           let decoded = Data(base64Encoded: payload, options: .ignoreUnknownCharacters),
           let text = String(data: decoded, encoding: .utf8),
           text.range(of: "<svg", options: .caseInsensitive) != nil {
            return "data:image/svg+xml;base64,\(payload)"
        }
        if lowerPrefix.hasPrefix("data:image/") {
            return "\(prefix)\(payload)"
        }
        return nil
    }

    private static func rewrittenInlineMediaOptionsIfNeeded(
        rawOptions: String,
        options: [String: Any],
        wasHTMLEscaped: Bool,
        fallbackJS: String,
        boundResultURL: String
    ) -> String {
        let existingClick = (options["click"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let action = (existingClick?.isEmpty == false ? existingClick : nil) ?? fallbackJS
        let needsResultBinding = action.range(of: #"\bresult\b"#, options: .regularExpression) != nil
            && action.range(of: #"(?:var|let|const)\s+result\b"#, options: .regularExpression) == nil
        guard needsResultBinding,
              let encodedLiteralData = try? JSONEncoder().encode(boundResultURL),
              let encodedLiteral = String(data: encodedLiteralData, encoding: .utf8) else {
            return rawOptions
        }
        var updated = options
        updated["click"] = "var result = \(encodedLiteral); \(action)"
        guard let data = try? JSONSerialization.data(withJSONObject: updated, options: [.sortedKeys]),
              let serialized = String(data: data, encoding: .utf8) else {
            return rawOptions
        }
        return wasHTMLEscaped ? serialized.replacingOccurrences(of: "\"", with: "&quot;") : serialized
    }

    private static func inlineImageDataPayload(
        from urlPart: String
    ) -> (prefix: String, data: Data, isSVG: Bool)? {
        let trimmed = urlPart.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercased = trimmed.lowercased()
        guard lowercased.hasPrefix("data:"),
              let comma = trimmed.firstIndex(of: ",") else {
            return nil
        }
        let prefix = String(trimmed[...comma])
        let lowerPrefix = prefix.lowercased()
        guard lowerPrefix.contains(";base64") else { return nil }
        let payload = String(trimmed[trimmed.index(after: comma)...])
        guard !payload.isEmpty,
              let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters) else {
            return nil
        }
        let isSVG = lowerPrefix.contains("svg+xml")
            || (String(data: data, encoding: .utf8)?.range(of: "<svg", options: .caseInsensitive) != nil)
        return (prefix, data, isSVG)
    }

    static func inlineImageReferences(in html: String) -> [InlineImageReference] {
        let ns = html as NSString
        return inlineImageTagRegex.matches(
            in: html,
            range: NSRange(location: 0, length: ns.length)
        ).compactMap { tagMatch in
            inlineImageReference(in: ns, tagRange: tagMatch.range)
        }
    }

    private static func inlineImageReference(in html: NSString, tagRange: NSRange) -> InlineImageReference? {
        let attributes = scanInlineImageAttributes(in: html, tagRange: tagRange)
        for name in preferredInlineImageSourceAttributes {
            if let attribute = attributes.first(where: { $0.name == name }) {
                return InlineImageReference(rawSource: attribute.value, sourceRange: attribute.valueRange)
            }
        }
        return nil
    }

    private static func scanInlineImageAttributes(
        in html: NSString,
        tagRange: NSRange
    ) -> [InlineImageAttribute] {
        let tagEnd = tagRange.location + tagRange.length
        var pos = tagRange.location
        func isSpace(_ unit: unichar) -> Bool {
            switch unit {
            case 0x20, 0x09, 0x0A, 0x0D, 0x0C:
                return true
            default:
                return UnicodeScalar(unit).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
            }
        }
        func isNameStart(_ unit: unichar) -> Bool {
            (unit >= 0x41 && unit <= 0x5A)
                || (unit >= 0x61 && unit <= 0x7A)
                || unit == 0x5F
                || unit == 0x3A
        }
        func isNameChar(_ unit: unichar) -> Bool {
            isNameStart(unit)
                || (unit >= 0x30 && unit <= 0x39)
                || unit == 0x2D
                || unit == 0x2E
        }

        while pos < tagEnd, !isSpace(html.character(at: pos)) {
            pos += 1
        }
        var attributes: [InlineImageAttribute] = []
        while pos < tagEnd {
            while pos < tagEnd, isSpace(html.character(at: pos)) {
                pos += 1
            }
            guard pos < tagEnd else { break }
            let ch = html.character(at: pos)
            if ch == 0x3E || ch == 0x2F { // '>' or '/'
                pos += 1
                continue
            }
            guard isNameStart(ch) else {
                pos += 1
                continue
            }
            let nameStart = pos
            pos += 1
            while pos < tagEnd, isNameChar(html.character(at: pos)) {
                pos += 1
            }
            let name = html.substring(with: NSRange(location: nameStart, length: pos - nameStart)).lowercased()
            var eqScan = pos
            while eqScan < tagEnd, isSpace(html.character(at: eqScan)) {
                eqScan += 1
            }
            guard eqScan < tagEnd, html.character(at: eqScan) == 0x3D else { // '='
                pos = eqScan
                continue
            }
            pos = eqScan + 1
            while pos < tagEnd, isSpace(html.character(at: pos)) {
                pos += 1
            }
            guard pos < tagEnd else { break }

            let delimiter = html.character(at: pos)
            let valueRange: NSRange
            if delimiter == 0x22 || delimiter == 0x27 { // '"' or '\''
                let valueStart = pos + 1
                let closingIndex = findQuotedAttributeEnd(
                    in: html,
                    valueStart: valueStart,
                    limit: tagEnd,
                    quote: delimiter
                ) ?? tagEnd
                valueRange = NSRange(location: valueStart, length: max(0, closingIndex - valueStart))
                pos = min(closingIndex + 1, tagEnd)
            } else {
                let valueStart = pos
                while pos < tagEnd {
                    let c = html.character(at: pos)
                    if isSpace(c) || c == 0x3E {
                        break
                    }
                    pos += 1
                }
                valueRange = NSRange(location: valueStart, length: max(0, pos - valueStart))
            }

            let value = html.substring(with: valueRange).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                attributes.append(InlineImageAttribute(name: name, value: value, valueRange: valueRange))
            }
        }
        return attributes
    }

    private static func findQuotedAttributeEnd(
        in html: NSString,
        valueStart: Int,
        limit: Int,
        quote: unichar
    ) -> Int? {
        var i = valueStart
        while i < limit {
            let c = html.character(at: i)
            if c == 0x2C { // ','
                var lookahead = i + 1
                while lookahead < limit {
                    let w = html.character(at: lookahead)
                    if w == 0x20 || w == 0x09 || w == 0x0A || w == 0x0D {
                        lookahead += 1
                    } else {
                        break
                    }
                }
                if lookahead < limit, html.character(at: lookahead) == 0x7B, // '{'
                   let braceEnd = findMatchingBraceEnd(in: html, openBraceIndex: lookahead, limit: limit) {
                    var afterBrace = braceEnd
                    while afterBrace < limit {
                        let w = html.character(at: afterBrace)
                        if w == 0x20 || w == 0x09 || w == 0x0A || w == 0x0D {
                            afterBrace += 1
                        } else {
                            break
                        }
                    }
                    if afterBrace < limit, html.character(at: afterBrace) == quote {
                        return afterBrace
                    }
                }
            } else if c == quote {
                return i
            }
            i += 1
        }
        return nil
    }

    private static func findMatchingBraceEnd(in html: NSString, openBraceIndex: Int, limit: Int) -> Int? {
        var depth = 0
        var inQuote: unichar? = nil
        var escaped = false
        var idx = openBraceIndex
        while idx < limit {
            let c = html.character(at: idx)
            if let q = inQuote {
                if escaped {
                    escaped = false
                } else if c == 0x5C { // '\\'
                    escaped = true
                } else if c == q {
                    inQuote = nil
                }
                idx += 1
                continue
            }
            if c == 0x22 || c == 0x27 || c == 0x60 {
                inQuote = c
            } else if c == 0x7B { // '{'
                depth += 1
            } else if c == 0x7D { // '}'
                depth -= 1
                if depth == 0 {
                    return idx + 1
                }
            }
            idx += 1
        }
        return nil
    }

    private func resolvedRemoteImageURL(_ raw: String, baseURL: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowercased = trimmed.lowercased()
        guard !lowercased.hasPrefix("data:"),
              !lowercased.hasPrefix("file:"),
              !lowercased.hasPrefix("blob:") else {
            return nil
        }
        let resolved = urlNormalizer.absoluteURL(base: baseURL, path: trimmed) ?? trimmed
        guard let url = URL(string: resolved),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return resolved
    }

    private func loadImageData(url: String, source: LegadoBookSource) async throws -> Data {
        let request = Self.chapterImageRequest(url: url, source: source, headers: legadoHeaderDictionary(source.header))
        let response = try await responseLoader.load(request)
        return response.rawData
    }

    /// Chapter images read and write the source's own cookie partition. No
    /// `sourceConcurrencyKey`: that would turn them into AnalyzeURL requests.
    static func chapterImageRequest(url: String, source: LegadoBookSource, headers: [String: String]) -> RequestDescriptor {
        RequestDescriptor(
            url: url,
            method: .get,
            headers: headers,
            queryItems: [:],
            bodyParams: [:],
            bodyData: nil,
            retryCount: 1,
            forbidCookie: false,
            forbidCache: false,
            cacheTime: nil,
            sourceRegex: nil,
            useWebView: false,
            webViewJs: nil,
            webViewJsDelay: 0,
            webViewSkipUrls: [],
            webViewSkipUrlsUnless: [],
            webViewFinishOnCommit: false,
            cookieOwnerKey: source.bookSourceUrl,
            debugStage: "chapterImage",
            proxy: nil
        )
    }

    private func loadAdditionalContentPages(
        urls: [String],
        source: LegadoBookSource,
        runtimeContext: LegadoRuntimeContext,
        rule: LegadoContentRule,
        inputURL: String,
        startPage: Int,
        nextChapterURL: String?,
        chapterTitle: String?,
        book: [String: String],
        analyzer: LegadoRuleAnalyzer,
        requestBuilder: LegadoRequestBuilder
    ) async throws -> [AdditionalContentPageResult] {
        guard !urls.isEmpty else { return [] }
        return try await withThrowingTaskGroup(of: AdditionalContentPageResult.self) { group in
            for (offset, url) in urls.enumerated() {
                let order = offset
                let page = startPage + offset
                group.addTask {
                    try Task.checkCancellation()
                    let context = LegadoActionContext(runtimeContext: runtimeContext.transitioning(
                        to: "chapterContent",
                        page: page,
                        baseURL: url,
                        responseURL: url,
                        book: book,
                        chapter: self.chapterParams(url: url, title: chapterTitle, nextChapterURL: nextChapterURL),
                        extraValues: self.nextChapterURLExtras(nextChapterURL, src: "")
                    ))
                    let request = try requestBuilder.build(
                        ruleURL: url,
                        context: context,
                        extraHeaders: self.inheritedChapterContentHeaders(
                            source: source,
                            pageURL: url,
                            inputURL: inputURL,
                            book: book
                        ),
                        forcedWebJs: nil,
                        forcedSourceRegex: nil
                    )
                    var response = try await self.loadPreparedResponse(request, stage: "chapterContent")
                    response = try await self.applyLoginCheckIfNeeded(
                        response,
                        source: source,
                        context: context,
                        analyzer: analyzer,
                        stage: "chapterContent"
                    )
                    let root = LegadoRuleNode(
                        value: response.text ?? "",
                        baseURL: url,
                        redirectURL: response.finalURL
                    )
                    let parseContext = context.transitioning(
                        to: "chapterContent.parse",
                        page: page,
                        baseURL: url,
                        resultURL: response.finalURL,
                        book: book,
                        chapter: self.chapterParams(url: url, title: chapterTitle, nextChapterURL: nextChapterURL),
                        extraValues: self.nextChapterURLExtras(nextChapterURL, src: response.text ?? "")
                    )
                    let content: String
                    do {
                        content = try analyzer.string(rule: rule.content, node: root,
                            params: parseContext.runtimeParams, preferHTML: true)
                    } catch {
                        if let failure = SourceAccessFailure.contentFailure(response: response) {
                            throw ReaderError.sourceAccessDenied(failure)
                        }
                        throw error
                    }
                    if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let failure = SourceAccessFailure.contentFailure(response: response) {
                        throw ReaderError.sourceAccessDenied(failure)
                    }
                    var payload = self.jsonContentPayloadIfNeeded(content)
                    #if canImport(UIKit)
                    payload = ReaderInlineMedia.preservingNativeComments(
                        in: payload,
                        includeInteractiveImages: NativeCommentSourceProfile.preservesNativeComments(for: source)
                    )
                    #endif
                    let formattedContent = LegadoHtmlFormatter.formatKeepImg(payload, redirectURLString: response.finalURL)
                    let unescapedContent = LegadoContentPostProcessor.html4UnescapedIfNeeded(formattedContent)
                    return AdditionalContentPageResult(
                        order: order,
                        pageURL: url,
                        finalURL: response.finalURL,
                        executedRequestURL: request.url,
                        content: unescapedContent,
                        runtimeEngine: response.runtimeEngine
                    )
                }
            }

            var results: [AdditionalContentPageResult] = []
            for try await result in group {
                results.append(result)
            }
            return results
        }
    }

    private func chapterParams(url: String, title: String?, nextChapterURL: String?) -> [String: String] {
        var chapter = [
            "url": url,
            "chapterUrl": url,
            "chapterURL": url,
            "title": title ?? ""
        ]
        if let nextChapterURL, !nextChapterURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            chapter["nextChapterUrl"] = nextChapterURL
            chapter["nextChapterURL"] = nextChapterURL
        }
        return chapter
    }

    private func chapterContentBookContext(_ book: [String: String], inputURL: String) -> [String: String] {
        var context = book
        if context["bookUrl"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            context["bookUrl"] = inputURL
        }
        if context["tocUrl"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            context["tocUrl"] = context["chapterListUrl"] ?? context["bookUrl"] ?? inputURL
        }
        return context.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func inheritedChapterContentHeaders(
        source: LegadoBookSource,
        pageURL: String,
        inputURL: String,
        book: [String: String]
    ) -> [String: String] {
        guard !sourceHeaderContains("Referer", source: source) else {
            return [:]
        }
        let candidates = [
            book["tocUrl"],
            book["chapterListUrl"],
            book["bookUrl"],
            inputURL
        ]
        guard let referer = candidates
            .compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty && normalizedChapterURLMatchText($0) != normalizedChapterURLMatchText(pageURL) }),
            chapterContentRefererCanApply(referer: referer, pageURL: pageURL) else {
            return [:]
        }
        return ["Referer": referer]
    }

    private func sourceHeaderContains(_ name: String, source: LegadoBookSource) -> Bool {
        if source.header?.range(of: name, options: [.caseInsensitive]) != nil {
            return true
        }
        return legadoHeaderDictionary(source.header).keys.contains {
            $0.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    private func chapterContentRefererCanApply(referer: String, pageURL: String) -> Bool {
        guard let refererHost = URLComponents(string: referer)?.host?.lowercased(),
              let pageHost = URLComponents(string: pageURL)?.host?.lowercased() else {
            return false
        }
        return refererHost == pageHost
            || refererHost.hasSuffix(".\(pageHost)")
            || pageHost.hasSuffix(".\(refererHost)")
    }

    private func nextChapterURLExtras(_ nextChapterURL: String?, src: String) -> [String: String] {
        var extras = ["src": src]
        if let nextChapterURL, !nextChapterURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            extras["nextChapterUrl"] = nextChapterURL
            extras["nextChapterURL"] = nextChapterURL
        }
        return extras
    }

    private func parseChapterReviews(
        rule: LegadoReviewRule,
        responseText: String,
        responseURL: String,
        params: LegadoRuntimeParams,
        analyzer: LegadoRuleAnalyzer
    ) throws -> [LegadoChapterReviewItem] {
        let nodes = try reviewItemNodes(rule: rule, responseText: responseText, responseURL: responseURL, params: params, analyzer: analyzer)
        let parseNodes = nodes.isEmpty ? [LegadoRuleNode(value: responseText, baseURL: responseURL)] : nodes
        return try parseNodes.compactMap { node in
            let content = try analyzer.string(rule: rule.contentRule, node: node, params: params)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { return nil }
            let avatar = try analyzer.string(rule: rule.avatarRule, node: node, params: params, isURL: true)
            let quoteURL = try analyzer.string(rule: rule.reviewQuoteUrl, node: node, params: params, isURL: true)
            return LegadoChapterReviewItem(
                avatarURL: emptyToNil(avatar),
                content: content,
                postTime: try emptyToNil(analyzer.string(rule: rule.postTimeRule, node: node, params: params)),
                quoteURL: emptyToNil(quoteURL)
            )
        }
    }

    private func reviewItemNodes(
        rule: LegadoReviewRule,
        responseText: String,
        responseURL: String,
        params: LegadoRuntimeParams,
        analyzer: LegadoRuleAnalyzer
    ) throws -> [LegadoRuleNode] {
        guard let listRule = inferredReviewListRule(from: [rule.contentRule, rule.avatarRule, rule.postTimeRule, rule.reviewQuoteUrl]) else {
            return []
        }
        return try analyzer.nodes(rule: listRule, content: responseText, baseURL: responseURL, params: params)
    }

    private func inferredReviewListRule(from rules: [String?]) -> String? {
        for rawRule in rules {
            guard let rule = rawRule?.trimmingCharacters(in: .whitespacesAndNewlines), !rule.isEmpty else {
                continue
            }
            if let jsonListRule = inferredJSONReviewListRule(rule) {
                return jsonListRule
            }
        }
        return nil
    }

    private func inferredJSONReviewListRule(_ rule: String) -> String? {
        guard let wildcardRange = rule.range(of: "[*]") else { return nil }
        let prefix = String(rule[..<wildcardRange.upperBound])
        return prefix.hasPrefix("$.") || prefix.hasPrefix("$[") ? prefix : nil
    }

    private func initializedDetailRoot(
        initRule: String?,
        responseText: String,
        baseURL: String,
        responseURL: String,
        params: LegadoRuntimeParams,
        analyzer: LegadoRuleAnalyzer,
        state: LegadoRuleEvaluationState? = nil
    ) throws -> LegadoRuleNode {
        let root = LegadoRuleNode(value: responseText, baseURL: baseURL, redirectURL: responseURL)
        guard let initRule = initRule?.trimmingCharacters(in: .whitespacesAndNewlines), !initRule.isEmpty else {
            return root
        }
        if let first = try analyzer.nodes(
            rule: initRule,
            content: responseText,
            baseURL: baseURL,
            redirectURL: responseURL,
            params: params
        ).first {
            return normalizedDetailRoot(first, initRule: initRule)
        }
        let initialized = try analyzer.string(rule: initRule, node: root, params: params, preferHTML: true, state: state)
        if !initialized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return normalizedDetailRoot(
                LegadoRuleNode(value: initialized, baseURL: baseURL, redirectURL: responseURL),
                initRule: initRule
            )
        }
        return root
    }

    private func normalizedDetailRoot(_ node: LegadoRuleNode, initRule: String) -> LegadoRuleNode {
        LegadoRuleNode(
            value: normalizedDetailRootValue(node.value, initRule: initRule),
            baseURL: node.baseURL,
            redirectURL: node.redirectURL,
            index: node.index,
            markupMode: node.markupMode
        )
    }

    private func normalizedDetailRootValue(_ value: Any, initRule: String) -> Any {
        let object = decodedJSONValueIfNeeded(value)
        if let first = arrayValue(object)?.first {
            return first
        }
        if shouldUnwrapDetailDataArray(initRule),
           let dictionary = dictionaryValue(object),
           let first = arrayValue(dictionary["data"])?.first {
            return first
        }
        return object
    }

    private func decodedJSONValueIfNeeded(_ value: Any) -> Any {
        guard let text = value as? String,
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return value
        }
        return object
    }

    private func arrayValue(_ value: Any?) -> [Any]? {
        if let array = value as? [Any] {
            return array
        }
        if let array = value as? NSArray {
            return array.map { $0 }
        }
        return nil
    }

    private func shouldUnwrapDetailDataArray(_ initRule: String) -> Bool {
        let normalized = initRule
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return normalized.hasSuffix("$.data") || normalized.hasSuffix("@json:$.data")
    }

    private struct SearchDetailFallback {
        let items: [SearchBookItem]
        let executedRequestURL: String?
        let finalResponseURL: String
        let runtimeEngine: RuntimeEngine
        let attemptedRequestURLs: [String]
    }

    private func searchDetailFallback(
        source: NormalizedBookSource,
        legado: LegadoBookSource,
        runtimeContext: LegadoRuntimeContext,
        keyword: String,
        searchPage: Int,
        searchRequestURL: String?,
        searchResponse: LoadedResponse,
        analyzer: LegadoRuleAnalyzer,
        started _: Date
    ) async throws -> SearchDetailFallback? {
        let pattern = legado.bookUrlPattern?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard pattern.isEmpty || pattern.uppercased() == "NONE" else {
            logger.logRuntime(
                "[legado.search] fallback skipped: list rule missed and bookUrlPattern is present",
                category: "engine"
            )
            return nil
        }

        let detailURL = searchResponse.finalURL
        guard !shouldSkipSearchPageDetailFallback(
            searchRequestURL: searchRequestURL,
            finalURL: detailURL,
            keyword: keyword
        ) else {
            logger.logRuntime(
                "[legado.search] fallback skipped: final URL is still the search endpoint",
                category: "engine"
            )
            return nil
        }

        let book = legadoBookContext(url: detailURL)
        let detailParams = LegadoActionContext(runtimeContext: runtimeContext.transitioning(
            to: "detail",
            page: searchPage,
            baseURL: detailURL,
            responseURL: detailURL,
            book: book
        )).runtimeParams
        let detail = try parseBookDetail(
            source: source,
            legado: legado,
            response: searchResponse,
            inputURL: detailURL,
            params: detailParams,
            analyzer: analyzer
        )
        let title = detail.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !isWeakSearchDetailFallbackTitle(title) else {
            return nil
        }
        let item = SearchBookItem(
            sourceID: source.alias,
            sourceName: source.sourceName,
            sourceType: source.sourceType,
            weight: source.weight,
            bookName: title,
            author: detail.author,
            detailUrl: detailURL,
            url: detailURL,
            cover: detail.cover,
            desc: detail.desc,
            category: detail.category,
            status: detail.status,
            lastChapterTitle: detail.lastChapterTitle,
            wordCount: nil,
            infoHtml: searchResponse.text
        )
        return SearchDetailFallback(
            items: [item],
            executedRequestURL: searchRequestURL,
            finalResponseURL: searchResponse.finalURL,
            runtimeEngine: searchResponse.runtimeEngine,
            attemptedRequestURLs: [searchRequestURL].compactMap { $0 }
        )
    }

    private func shouldSkipSearchPageDetailFallback(
        searchRequestURL: String?,
        finalURL: String,
        keyword: String
    ) -> Bool {
        guard chapterURLMatches(searchRequestURL, finalURL) else {
            return false
        }
        guard let components = URLComponents(string: finalURL) else {
            return false
        }
        let path = components.path.lowercased()
        if path.contains("search") || path == "/s.php" || path.hasSuffix("/s.php") {
            return true
        }
        let searchKeys: Set<String> = ["q", "key", "kw", "keyword", "searchkey", "searchword", "searchname", "wd"]
        let normalizedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for item in components.queryItems ?? [] {
            let name = item.name.lowercased()
            if searchKeys.contains(name) {
                return true
            }
            if !normalizedKeyword.isEmpty,
               item.value?.lowercased().contains(normalizedKeyword) == true {
                return true
            }
        }
        return false
    }

    private func isWeakSearchDetailFallbackTitle(_ title: String) -> Bool {
        let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return true }
        let lowercased = normalized.lowercased()
        return normalized == "未命名书籍"
            || normalized.contains("\n")
            || lowercased.contains("charset=")
            || lowercased.contains("ie=edge")
            || lowercased.contains("viewport")
    }

    private final class ChapterListExpansionState {
        var visitedPageKeys = Set<String>()
        var seenChapterKeys = Set<String>()
        var expandedVolumeKeys = Set<String>()
        private(set) var attemptedRequestURLs: [String] = []

        func appendAttemptedURL(_ url: String) {
            guard !attemptedRequestURLs.contains(url) else { return }
            attemptedRequestURLs.append(url)
        }
    }

    private struct ChapterListEntry {
        let item: ChapterItem
        let expansionURL: String?
    }

    private struct ChapterListVolumeExpansion {
        let chapters: [ChapterItem]
        let finalResponseURL: String?
        let runtimeEngine: RuntimeEngine?
        let partialError: String?
        let truncatedByBudget: Bool
    }

    private func chapterListBookContext(_ book: [String: String], inputURL: String, pageURL: String) -> [String: String] {
        var context = book
        if context["bookUrl"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            context["bookUrl"] = context["url"] ?? inputURL
        }
        if context["tocUrl"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            context["tocUrl"] = context["chapterListUrl"] ?? inputURL
        }
        return context.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func chapterRuleSession(
        node: LegadoRuleNode,
        nodeIndex: Int,
        responseURL: String,
        params: LegadoRuntimeParams,
        analyzer: LegadoRuleAnalyzer,
        tocInvocationID: String
    ) -> (params: LegadoRuntimeParams, state: LegadoRuleEvaluationState) {
        // Android binds a BookChapter object before evaluating chapterName,
        // chapterUrl and volume flags. Keep that scope active even when the
        // parsed chapter dictionary is still empty.
        let chapterID = "\(responseURL)#toc-\(tocInvocationID)#chapter-\(nodeIndex)"
        let scope = LegadoRuleScopeContext(
            sourceID: params.source.bookSourceUrl,
            bookID: params.book["bookUrl"] ?? params.book["bookName"] ?? params.book["name"],
            chapterID: chapterID,
            hasBookContext: params.ruleScope.hasBookContext || !params.book.isEmpty,
            hasChapterContext: true
        )
        if let chapterScopeID = scope.chapterScopeID {
            javaScriptRuntime.resetLegadoVariableScope(sourceKey: chapterScopeID)
            analyzer.resetPutGetVariableScope(sourceKey: chapterScopeID)
        }
        let chapterParams = LegadoRuntimeParams(
            key: params.key,
            page: params.page,
            baseURL: params.baseURL,
            redirectURL: params.redirectURL,
            book: params.book,
            chapter: params.chapter,
            filters: params.filters,
            source: params.source,
            extras: params.extras,
            ruleScope: scope
        )
        let ruleState = analyzer.makeRuleEvaluationState(
            content: node.value,
            baseURL: node.baseURL,
            redirectURL: node.redirectURL,
            params: chapterParams,
            markupMode: node.markupMode,
            contentOrigin: node.contentOrigin,
            analyzeRuleIsJSON: node.analyzeRuleIsJSON
        )
        return (chapterParams, ruleState)
    }

    private func resetChapterRuleScope(
        chapterScopeID: String?,
        analyzer: LegadoRuleAnalyzer
    ) {
        guard let chapterScopeID else { return }
        javaScriptRuntime.resetLegadoVariableScope(sourceKey: chapterScopeID)
        analyzer.resetPutGetVariableScope(sourceKey: chapterScopeID)
    }

    private func bookRuleSession(
        node: LegadoRuleNode,
        nodeIndex: Int,
        responseURL: String,
        params: LegadoRuntimeParams,
        analyzer: LegadoRuleAnalyzer
    ) -> (params: LegadoRuntimeParams, state: LegadoRuleEvaluationState) {
        let scope = LegadoRuleScopeContext(
            sourceID: params.source.bookSourceUrl,
            bookID: "\(responseURL)#book-\(nodeIndex)",
            hasBookContext: true,
            hasChapterContext: false
        )
        let itemParams = LegadoRuntimeParams(
            key: params.key,
            page: params.page,
            baseURL: params.baseURL,
            redirectURL: params.redirectURL,
            book: params.book,
            chapter: params.chapter,
            filters: params.filters,
            source: params.source,
            extras: params.extras,
            ruleScope: scope
        )
        let ruleState = analyzer.makeRuleEvaluationState(
            content: node.value,
            baseURL: node.baseURL,
            redirectURL: node.redirectURL,
            params: itemParams,
            markupMode: node.markupMode,
            contentOrigin: node.contentOrigin,
            analyzeRuleIsJSON: node.analyzeRuleIsJSON
        )
        return (itemParams, ruleState)
    }

    private func chapterEntry(
        node: LegadoRuleNode,
        nodeIndex: Int,
        sourceAlias: String,
        responseURL: String,
        catalogURL: String,
        bookURL: String? = nil,
        rule: LegadoTocRule,
        params: LegadoRuntimeParams,
        analyzer: LegadoRuleAnalyzer,
        state: LegadoRuleEvaluationState? = nil
    ) throws -> ChapterListEntry? {
        var title = try analyzer.string(rule: rule.chapterName, node: node, params: params, state: state)
        var rawURL = try analyzer.string(
            rule: rule.chapterUrl,
            node: node,
            params: params,
            state: state
        )
        if title.isEmpty, (node.contentOrigin == .nativeObject || node.value is [String: Any] || node.value is NSDictionary) {
            let candidateKeys = ["title", "name", "text", "chapterTitle", "chapterName"]
            if let dict = node.value as? [String: Any] {
                for candidate in candidateKeys {
                    if let val = dict[candidate], !(val is NSNull) {
                        let candidateTitle = String(describing: val).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !candidateTitle.isEmpty {
                            title = candidateTitle
                            break
                        }
                    }
                }
            } else if let dict = node.value as? NSDictionary {
                for candidate in candidateKeys {
                    if let val = dict[candidate], !(val is NSNull) {
                        let candidateTitle = String(describing: val).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !candidateTitle.isEmpty {
                            title = candidateTitle
                            break
                        }
                    }
                }
            }
        }
        if rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, (node.contentOrigin == .nativeObject || node.value is [String: Any] || node.value is NSDictionary) {
            let candidateKeys = ["url", "detailUrl", "href", "link", "chapterUrl", "chapter_url"]
            if let dict = node.value as? [String: Any] {
                for candidate in candidateKeys {
                    if let val = dict[candidate], !(val is NSNull) {
                        let candidateURL = String(describing: val).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !candidateURL.isEmpty {
                            rawURL = candidateURL
                            break
                        }
                    }
                }
            } else if let dict = node.value as? NSDictionary {
                for candidate in candidateKeys {
                    if let val = dict[candidate], !(val is NSNull) {
                        let candidateURL = String(describing: val).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !candidateURL.isEmpty {
                            rawURL = candidateURL
                            break
                        }
                    }
                }
            }
        }
        // Preserve evaluation order and chapter-scoped side effects. Android
        // reads the updateTime rule per chapter before the volume/paid flags.
        let updateTime = try emptyToNil(analyzer.string(rule: rule.updateTime, node: node, params: params, state: state))
        let isVolume = try legadoTruthy(analyzer.string(rule: rule.isVolume, node: node, params: params, state: state))
        guard !title.isEmpty else { return nil }
        _ = try analyzer.string(rule: rule.isVip, node: node, params: params, state: state)
        _ = try analyzer.string(rule: rule.isPay, node: node, params: params, state: state)
        // 分页目录里「当前页」那一项的 href 常写成 "#"（如腐小说网：<li class="thisclass"><a href='#'>1</a>）。
        // Legado 把它解析成目录页自身的地址，所以第 1 页会留在目录里；这里只对排第一、
        // 标题不是导航词的 "#" 这样处理，其余 "#" 锚点仍当作无效链接丢弃。
        let isCurrentPagePlaceholder = !isVolume
            && nodeIndex == 0
            && rawURL.trimmingCharacters(in: .whitespacesAndNewlines) == "#"
            && !ChapterListPlausibility.isNavigationTitle(title)
        let rawURLIsEmpty = rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isCurrentPagePlaceholder
        let chapterURL = rawURLIsEmpty
            ? (isVolume ? "\(title)\(nodeIndex)" : responseURL)
            : rawURL
        guard isVolume || rawURLIsEmpty || isPlausibleChapterURL(chapterURL, rawURL: rawURL, responseURL: responseURL, chapterUrlRule: rule.chapterUrl) else {
            return nil
        }
        return ChapterListEntry(
            item: ChapterItem(
                sourceID: sourceAlias,
                title: title,
                url: chapterURL,
                baseUrl: responseURL,
                detailUrl: catalogURL,
                bookUrl: bookURL,
                index: 0,
                isVolume: isVolume,
                updateTime: updateTime
            ),
            expansionURL: isVolume && !rawURL.isEmpty ? rawURL : nil
        )
    }

    private func chapterListSelectionRule(from rule: String?) -> String? {
        guard var normalized = rule?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty else {
            return rule
        }
        if normalized.hasPrefix("-") || normalized.hasPrefix("+") {
            normalized.removeFirst()
        }
        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct ListRuleOrdering {
        let rule: String?
        let reverseOutput: Bool
    }

    private func listRuleOrdering(from rule: String?) -> ListRuleOrdering {
        guard var normalized = rule?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty else {
            return ListRuleOrdering(rule: rule, reverseOutput: false)
        }
        var reverseOutput = false
        if normalized.hasPrefix("-") || normalized.hasPrefix("+") {
            reverseOutput = normalized.hasPrefix("-")
            normalized.removeFirst()
        }
        return ListRuleOrdering(
            rule: normalized.trimmingCharacters(in: .whitespacesAndNewlines),
            reverseOutput: reverseOutput
        )
    }

    static func chapterRequestURL(rawURL: String, baseURL: String?) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        var methodMarker = ""
        var effectiveRaw = trimmed
        for marker in ["@post:", "@POST:", "@get:", "@GET:"] {
            if trimmed.hasPrefix(marker) {
                methodMarker = marker
                effectiveRaw = String(trimmed.dropFirst(marker.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }

        if effectiveRaw.hasPrefix("http://") || effectiveRaw.hasPrefix("https://") || effectiveRaw.hasPrefix("data:") {
            return "\(methodMarker)\(effectiveRaw)"
        }
        if effectiveRaw.hasPrefix("//") {
            if let baseURL {
                let (cleanBase, _) = LegadoURLOptionSplitter.splitRawURLOptions(baseURL)
                if let base = URL(string: cleanBase),
                   let scheme = base.scheme?.lowercased(),
                   scheme == "http" || scheme == "https" {
                    return "\(methodMarker)\(scheme):\(effectiveRaw)"
                }
            }
            return "\(methodMarker)https:\(effectiveRaw)"
        }
        if effectiveRaw.hasPrefix("@js:") || effectiveRaw.hasPrefix("<js>") || effectiveRaw.hasPrefix("javascript:") {
            return "\(methodMarker)\(effectiveRaw)"
        }
        guard let baseURL else {
            return "\(methodMarker)\(effectiveRaw)"
        }
        let (cleanBase, _) = LegadoURLOptionSplitter.splitRawURLOptions(baseURL)
        guard !cleanBase.isEmpty, let base = URL(string: cleanBase) else {
            return "\(methodMarker)\(effectiveRaw)"
        }
        let (urlBefore, urlOption) = LegadoURLOptionSplitter.splitRawURLOptions(effectiveRaw)
        if let resolved = URLNormalizer().absoluteURL(base: cleanBase, path: urlBefore) {
            if let urlOption, !urlOption.isEmpty {
                return "\(methodMarker)\(resolved),\(urlOption)"
            }
            return "\(methodMarker)\(resolved)"
        }
        return "\(methodMarker)\(effectiveRaw)"
    }

    private func isPlausibleChapterURL(
        _ chapterURL: String,
        rawURL: String,
        responseURL: String,
        chapterUrlRule: String? = nil
    ) -> Bool {
        let trimmedRaw = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty, trimmedRaw != "#" else { return false }
        return true
    }

    private func appendChapter(
        _ chapter: ChapterItem,
        to chapters: inout [ChapterItem],
        state: ChapterListExpansionState
    ) -> Bool {
        // 章节 url 存的是规则原值（Android getString，可能是相对地址），而下一页候选是绝对地址；
        // 按章节所在页补全后再记，否则「下一页指到章节链接」永远比不上，会把章节页当目录多抓一页。
        let key = normalizedChapterURLMatchText(LegadoModelURL.absolute(base: chapter.baseUrl ?? "", relative: chapter.url))
        if !key.isEmpty {
            state.seenChapterKeys.insert(key)
        }
        chapters.append(chapter)
        return true
    }

    private func shouldExpandVolumeURL(_ url: String, state: ChapterListExpansionState) -> Bool {
        let volumeKey = normalizedURLString(url)
        guard !volumeKey.isEmpty,
              state.expandedVolumeKeys.insert(volumeKey).inserted else {
            return false
        }
        let pageKey = ChapterListPaginationResolver.visitedKey(for: url)
        return !state.visitedPageKeys.contains(pageKey)
    }

    private func expandVolumeChapters(
        source: NormalizedBookSource,
        legado: LegadoBookSource,
        runtimeContext: LegadoRuntimeContext,
        rule: LegadoTocRule,
        volumeURL: String,
        rootInputURL: String,
        tools: (ruleAnalyzer: LegadoRuleAnalyzer, requestBuilder: LegadoRequestBuilder),
        state: ChapterListExpansionState,
        started: Date,
        wallClockBudgetSeconds: TimeInterval,
        maxPages: Int,
        depth: Int,
        tocInvocationID: String,
        progressBase: [ChapterItem]? = nil
    ) async throws -> ChapterListVolumeExpansion {
        guard depth <= 3 else {
            return ChapterListVolumeExpansion(
                chapters: [],
                finalResponseURL: nil,
                runtimeEngine: nil,
                partialError: "volume-depth-limit",
                truncatedByBudget: false
            )
        }

        var chapters: [ChapterItem] = []
        var lastPrefixPublish = ProcessInfo.processInfo.systemUptime
        var pageURL = volumeURL
        var page = 1
        var finalResponseURL: String?
        var runtimeEngine: RuntimeEngine?
        var partialError: String?
        var truncatedByBudget = false

        while page <= maxPages {
            try Task.checkCancellation()
            if Date().timeIntervalSince(started) >= wallClockBudgetSeconds {
                truncatedByBudget = true
                break
            }
            let pageKey = ChapterListPaginationResolver.visitedKey(for: pageURL)
            guard state.visitedPageKeys.insert(pageKey).inserted else { break }

            let volumeBookContext = chapterListBookContext(
                runtimeContext.book,
                inputURL: rootInputURL,
                pageURL: pageURL
            )
            let context = LegadoActionContext(runtimeContext: runtimeContext.transitioning(
                to: "chapterList.volume",
                page: page,
                baseURL: pageURL,
                responseURL: pageURL,
                book: volumeBookContext
            ))
            let request = try tools.requestBuilder.build(ruleURL: pageURL, context: context)
            state.appendAttemptedURL(request.url)
            var response = try await loadPreparedResponse(request, stage: "chapterList.volume")
            response = try await applyLoginCheckIfNeeded(
                response,
                source: legado,
                context: context,
                analyzer: tools.ruleAnalyzer,
                stage: "chapterList.volume"
            )
            runtimeEngine = response.runtimeEngine
            finalResponseURL = response.finalURL
            state.visitedPageKeys.insert(ChapterListPaginationResolver.visitedKey(for: response.finalURL))

            let parseParams = context.transitioning(
                to: "chapterList.volume.parse",
                page: page,
                baseURL: pageURL,
                resultURL: response.finalURL,
                book: volumeBookContext
            ).runtimeParams
            let nodes = try tools.ruleAnalyzer.nodes(
                rule: rule.chapterList,
                content: response.text ?? "",
                baseURL: pageURL,
                redirectURL: response.finalURL,
                params: parseParams
            )
            for (nodeIndex, node) in nodes.enumerated() {
                try Task.checkCancellation()
                let chapterSession = chapterRuleSession(
                    node: node,
                    nodeIndex: nodeIndex,
                    responseURL: response.finalURL,
                    params: parseParams,
                    analyzer: tools.ruleAnalyzer,
                    tocInvocationID: tocInvocationID
                )
                var chapterForExpansion: ChapterItem?
                var nestedExpansionURL: String?
                do {
                    defer {
                        resetChapterRuleScope(
                            chapterScopeID: chapterSession.params.ruleScope.chapterScopeID,
                            analyzer: tools.ruleAnalyzer
                        )
                    }
                    guard let entry = try chapterEntry(
                        node: node,
                        nodeIndex: nodeIndex,
                        sourceAlias: source.alias,
                        responseURL: response.finalURL,
                        catalogURL: rootInputURL,
                        bookURL: volumeBookContext["bookUrl"] ?? volumeBookContext["bookURL"] ?? volumeBookContext["url"],
                        rule: rule,
                        params: chapterSession.params,
                        analyzer: tools.ruleAnalyzer,
                        state: chapterSession.state
                    ) else {
                        continue
                    }
                    let chapter = entry.item.withRuleVariables(
                        tools.ruleAnalyzer.chapterRuleVariables(for: chapterSession.params)
                    )
                    guard appendChapter(chapter, to: &chapters, state: state) else {
                        continue
                    }
                    chapterForExpansion = chapter
                    nestedExpansionURL = entry.expansionURL
                }
                guard let chapter = chapterForExpansion else {
                    continue
                }
                if let progressBase,
                   chapters.count <= 12 || ProcessInfo.processInfo.systemUptime - lastPrefixPublish >= 0.15 {
                    let prefix = LegadoChapterListOrderPipeline.finalizeChapters(
                        progressBase + chapters, listRule: rule.chapterList,
                        reverseToc: Self.isReverseToc(runtimeContext.runtimeParams.book))
                    await Self.catalogProgress?(prefix)
                    lastPrefixPublish = ProcessInfo.processInfo.systemUptime
                    await Task.yield()
                }
                guard chapter.isVolume,
                      let nestedURL = nestedExpansionURL,
                      shouldExpandVolumeURL(nestedURL, state: state) else {
                    continue
                }
                do {
                    let nested = try await expandVolumeChapters(
                        source: source,
                        legado: legado,
                        runtimeContext: runtimeContext,
                        rule: rule,
                        volumeURL: nestedURL,
                        rootInputURL: rootInputURL,
                        tools: tools,
                        state: state,
                        started: started,
                        wallClockBudgetSeconds: wallClockBudgetSeconds,
                        maxPages: maxPages,
                        depth: depth + 1,
                        tocInvocationID: tocInvocationID,
                        progressBase: progressBase.map { $0 + chapters }
                    )
                    chapters.append(contentsOf: nested.chapters)
                    finalResponseURL = nested.finalResponseURL ?? finalResponseURL
                    runtimeEngine = nested.runtimeEngine ?? runtimeEngine
                    if partialError == nil {
                        partialError = nested.partialError
                    }
                    if nested.truncatedByBudget {
                        truncatedByBudget = true
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    await logger.log("[legado.chapterList] nested volume expansion failed: \(nestedURL.prefix(160)) \(error.localizedDescription)", category: "engine")
                    if partialError == nil {
                        partialError = "nested-volume:\(error.localizedDescription)"
                    }
                }
            }

            let root = LegadoRuleNode(
                value: response.text ?? "",
                baseURL: pageURL,
                redirectURL: response.finalURL
            )
            let nextCandidates = try tools.ruleAnalyzer.strings(
                rule: rule.nextTocUrl,
                node: root,
                params: parseParams,
                isURL: true
            )
            guard let next = ChapterListPaginationResolver.nextURL(
                from: nextCandidates,
                currentURL: response.finalURL,
                visited: state.visitedPageKeys,
                knownChapterURLs: state.seenChapterKeys
            ) else {
                break
            }
            pageURL = next
            page += 1
        }

        return ChapterListVolumeExpansion(
            chapters: chapters,
            finalResponseURL: finalResponseURL,
            runtimeEngine: runtimeEngine,
            partialError: partialError,
            truncatedByBudget: truncatedByBudget
        )
    }

    private func parseBookDetail(
        source: NormalizedBookSource,
        legado: LegadoBookSource,
        response: LoadedResponse,
        inputURL: String,
        params: LegadoRuntimeParams,
        analyzer: LegadoRuleAnalyzer,
        initialBook: [String: String] = [:]
    ) throws -> BookDetailModel {
        let rule = legado.ruleBookInfo ?? LegadoBookInfoRule(
            init: nil,
            name: source.bookDetail.bookName ?? source.bookDetail.title,
            author: source.bookDetail.author,
            intro: source.bookDetail.desc,
            kind: source.bookDetail.cat,
            lastChapter: source.bookDetail.lastChapterTitle,
            updateTime: source.bookDetail.updateTime,
            coverUrl: source.bookDetail.cover,
            tocUrl: source.bookDetail.chapterListUrl,
            wordCount: nil,
            canReName: nil,
            downloadUrls: nil
        )
        let responseText = response.text ?? ""
        let ruleState = analyzer.makeRuleEvaluationState(
            content: responseText,
            baseURL: inputURL,
            redirectURL: response.finalURL,
            params: params,
            markupMode: .auto
        )
        let root = try initializedDetailRoot(
            initRule: rule.`init`,
            responseText: responseText,
            baseURL: inputURL,
            responseURL: response.finalURL,
            params: params,
            analyzer: analyzer,
            state: ruleState
        )
        ruleState.setContent(root.value, baseURL: root.baseURL, markupMode: root.markupMode)
        let detailName = LegadoBookHelpFormatter.name(
            try analyzer.string(rule: rule.name, node: root, params: params, state: ruleState)
        )
        let originalName = originalBookName(from: params)
        let shouldUseDetailName = (originalName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
            || (rule.canReName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        let finalName = resolvedBookDetailName(
            detailName: detailName,
            originalName: originalName,
            shouldUseDetailName: shouldUseDetailName
        )
        let rawTocURL = try firstURLValue(
            rule: rule.tocUrl,
            node: root,
            params: params,
            analyzer: analyzer,
            state: ruleState
        )
        // Some sources put the TOC request itself in the search result's
        // bookUrl (including AnalyzeURL options such as POST method/body).
        // Android retains that request URL as Book.tocUrl when ruleBookInfo
        // does not override it, so keep the raw options for parity and for
        // the subsequent request builder.
        let tocURLSource = rawTocURL.isEmpty
            ? detailRequestURL(from: params.book, fallback: inputURL)
            : rawTocURL
        let tocURL = Self.repairedChapterListURL(
            tocURLSource,
            inputURL: inputURL,
            responseURL: response.finalURL,
            params: params
        )
        let detailAuthor = LegadoBookHelpFormatter.author(
            try analyzer.string(rule: rule.author, node: root, params: params, state: ruleState)
        )
        let resolvedAuthor = detailAuthor.isEmpty
            ? originalBookValue(from: params, keys: ["author", "bookAuthor"]) ?? ""
            : detailAuthor
        let previousCover = originalBookInfoValue(
            from: params,
            initialBook: initialBook,
            keys: ["coverUrl", "cover"]
        )
        let cover = retainedBookInfoValue(
            field: "coverUrl",
            previous: previousCover
        ) {
            let raw = try analyzer.string(
                rule: rule.coverUrl,
                node: root,
                params: params,
                state: ruleState
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return "" }
            return LegadoModelURL.absolute(base: response.finalURL, relative: raw)
        }
        // Android evaluates the last-chapter rule before description rules.
        // Sources can populate RuleData in that rule and read it later from
        // intro formatting; evaluating intro first also reverses observable
        // java.ajax request order (JJWXC: chapterList precedes getnovelOtherInfo).
        let previousLatestChapterTitle = originalBookInfoValue(
            from: params,
            initialBook: initialBook,
            keys: ["latestChapterTitle", "lastChapterTitle"]
        )
        let latestChapterTitle = retainedBookInfoValue(
            field: "latestChapterTitle",
            previous: previousLatestChapterTitle
        ) {
            try analyzer.string(rule: rule.lastChapter, node: root, params: params, state: ruleState)
        }
        let previousIntro = originalBookInfoValue(
            from: params,
            initialBook: initialBook,
            keys: ["intro", "desc"]
        )
        let intro = retainedBookInfoValue(
            field: "intro",
            previous: previousIntro,
            transform: { LegadoHtmlFormatter.format($0) }
        ) {
            // BookInfo calls Android getString with its default HTML4
            // unescape=true before HtmlFormatter. Do not change the generic
            // analyzer default or getStringList's raw entity surface.
            try analyzer.string(rule: rule.intro, node: root, params: params, unescape: true, state: ruleState)
        }
        let previousKind = originalBookInfoValue(
            from: params,
            initialBook: initialBook,
            keys: ["kind", "category"]
        )
        let kind = retainedBookInfoValue(
            field: "kind",
            previous: previousKind
        ) {
            guard let kindRule = rule.kind,
                  !kindRule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return ""
            }
            return try analyzer.strings(
                rule: kindRule,
                node: root,
                params: params,
                state: ruleState
            ).joined(separator: ",")
        }
        let rawDetailRequestURL = detailRequestURL(from: params.book, fallback: inputURL)
        let statistics = evaluatedDetailStatistics(
            rules: rule.statisticsRules,
            node: root,
            params: params,
            analyzer: analyzer,
            state: ruleState
        )
        return BookDetailModel(
            sourceID: source.alias,
            sourceName: source.sourceName,
            title: finalName,
            bookName: emptyToNil(finalName),
            author: resolvedAuthor,
            cover: cover,
            desc: intro,
            category: kind,
            status: nil,
            lastChapterTitle: latestChapterTitle,
            updateTime: try emptyToNil(analyzer.string(rule: rule.updateTime, node: root, params: params, state: ruleState))
                ?? originalBookValue(from: params, keys: ["updateTime"]),
            chapterListUrl: tocURL.isEmpty ? inputURL : tocURL,
            url: response.finalURL,
            infoHtml: responseText,
            tocHtml: (tocURL.isEmpty || tocURL == inputURL || tocURL == rawDetailRequestURL) && !responseText.isEmpty ? responseText : nil,
            statistics: statistics
        )
    }

    /// 求值 `ruleBookInfo.statistics` 中的统计规则：单项规则失败不影响其他项和详情本体。
    private func evaluatedDetailStatistics(
        rules: [String: String],
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        analyzer: LegadoRuleAnalyzer,
        state: LegadoRuleEvaluationState
    ) -> [String: String]? {
        guard !rules.isEmpty else { return nil }
        var statistics: [String: String] = [:]
        for (key, rule) in rules {
            guard let raw = try? analyzer.string(rule: rule, node: node, params: params, state: state) else { continue }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                statistics[key] = value
            }
        }
        return statistics.isEmpty ? nil : statistics
    }

    /// Parse an already materialized Book.infoHtml while the caller still
    /// owns the current JS evaluation thread.  This is intentionally limited
    /// to the synchronous refresh re-entry boundary; network-backed refreshes
    /// continue through the existing app handler outside this path.
    private func refreshTocURLFromCachedBook(
        source: NormalizedBookSource,
        sourceKey: String,
        inputURL: String,
        book: [String: String],
        analyzer: LegadoRuleAnalyzer
    ) -> String? {
        let expectedSourceKey = executionSource(from: source).bookSourceUrl
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard sourceKey.trimmingCharacters(in: .whitespacesAndNewlines) == expectedSourceKey else {
            return nil
        }
        guard let infoHtml = book["infoHtml"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !infoHtml.isEmpty else {
            return nil
        }

        let legado = executionSource(from: source)
        let bookContext = mergingBookContext(book, url: inputURL)
        let context = actionContext(
            actionID: "detail.refreshTocUrl",
            source: legado,
            key: nil,
            page: 1,
            baseURLOverride: inputURL,
            resultURL: inputURL,
            book: bookContext
        )
        let response = LoadedResponse(
            finalURL: inputURL,
            statusCode: nil,
            headers: [:],
            rawData: Data(infoHtml.utf8),
            text: infoHtml,
            runtimeEngine: .http
        )
        do {
            let detail = try parseBookDetail(
                source: source,
                legado: legado,
                response: response,
                inputURL: inputURL,
                params: context.runtimeParams,
                analyzer: analyzer,
                initialBook: book
            )
            let refreshed = (detail.chapterListUrl ?? detail.url)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let refreshed, !refreshed.isEmpty else { return nil }
            return refreshed
        } catch {
            logger.logRuntime(
                "[legado.refreshTocUrl] same-thread cached detail re-entry failed: \(error.localizedDescription)",
                category: "engine"
            )
            return nil
        }
    }

    private func applyLoginCheckIfNeeded(
        _ response: LoadedResponse,
        source: LegadoBookSource,
        context: LegadoActionContext,
        analyzer: LegadoRuleAnalyzer,
        stage: String
    ) async throws -> LoadedResponse {
        guard let script = source.loginCheckJs?.trimmingCharacters(in: .whitespacesAndNewlines),
              !script.isEmpty else {
            return response
        }
        let output: Any
        do {
            output = try analyzer.evaluateLegadoJS(script: script,
                result: legadoResponsePayload(response), params: context.runtimeParams)
        } catch {
            if stage == "chapterContent", let failure = SourceAccessFailure.contentFailure(response: response) {
                throw ReaderError.sourceAccessDenied(failure)
            }
            throw error
        }
        let checked = loadedResponse(fromLoginCheckOutput: output, fallback: response)
        if checked.text != response.text || checked.finalURL != response.finalURL {
            await logger.log(
                "[legado.\(stage)] loginCheckJs applied final=\(checked.finalURL.prefix(160)), textLen=\(checked.text?.count ?? 0)",
                category: "engine"
            )
        }
        return checked
    }

    private func legadoResponsePayload(_ response: LoadedResponse) -> [String: Any] {
        let bodyText = response.text ?? ""
        return [
            "__legadoResponse": true,
            "body": bodyText,
            "bodyText": bodyText,
            "text": bodyText,
            "url": response.finalURL,
            "urlText": response.finalURL,
            "statusCode": response.statusCode ?? 0,
            "__headers": response.headers,
            "headersMap": response.headers
        ]
    }

    private func loadedResponse(fromLoginCheckOutput output: Any, fallback: LoadedResponse) -> LoadedResponse {
        if let text = output as? String {
            let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { return fallback }
            return LoadedResponse(
                finalURL: fallback.finalURL,
                statusCode: fallback.statusCode,
                headers: fallback.headers,
                rawData: Data(text.utf8),
                text: text,
                runtimeEngine: fallback.runtimeEngine
            )
        }
        guard let object = dictionaryValue(output) else {
            return fallback
        }
        let body = firstString(in: object, keys: ["bodyText", "body", "text"])
        let finalURL = firstString(in: object, keys: ["urlText", "url", "finalURL"]) ?? fallback.finalURL
        let statusCode = intValue(object["statusCode"] ?? object["code"]) ?? fallback.statusCode
        let outputHeaders = dictionaryValue(object["headers"])
            ?? dictionaryValue(object["__headers"])
            ?? dictionaryValue(object["headersMap"])
        let headers = outputHeaders?.reduce(into: [String: String]()) { partial, pair in
            partial[pair.key] = stringValue(pair.value)
        }
        guard let body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return LoadedResponse(
                finalURL: finalURL,
                statusCode: statusCode,
                headers: headers?.isEmpty == false ? headers! : fallback.headers,
                rawData: fallback.rawData,
                text: fallback.text,
                runtimeEngine: fallback.runtimeEngine
            )
        }
        return LoadedResponse(
            finalURL: finalURL,
            statusCode: statusCode,
            headers: headers?.isEmpty == false ? headers! : fallback.headers,
            rawData: Data(body.utf8),
            text: body,
            runtimeEngine: fallback.runtimeEngine
        )
    }

    private func firstString(in object: [String: Any], keys: [String]) -> String? {
        for key in keys {
            guard let value = object[key] else { continue }
            let text = stringValue(value)
            if !text.isEmpty {
                return text
            }
        }
        return nil
    }

    private func dictionaryValue(_ value: Any?) -> [String: Any]? {
        if let object = value as? [String: Any] {
            return object
        }
        if let object = value as? NSDictionary {
            var result: [String: Any] = [:]
            object.forEach { key, value in
                result[String(describing: key)] = value
            }
            return result
        }
        return nil
    }

    private func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            return number.intValue
        case let text as String:
            return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    private func applyChapterTitleFormatJSIfNeeded(
        _ formatJs: String?,
        chapters: [ChapterItem],
        source: LegadoBookSource,
        inputURL: String,
        analyzer: LegadoRuleAnalyzer
    ) -> [ChapterItem] {
        guard let formatJs = formatJs?.trimmingCharacters(in: .whitespacesAndNewlines), !formatJs.isEmpty else {
            return chapters
        }
        // Android BookChapterList wraps each chapter in runCatching and only
        // assigns a non-null eval result via toString(): a failing chapter
        // keeps its title, null/undefined keep it too, and a
        // whitespace-padded string is assigned verbatim. An empty result also
        // keeps the title here: the iOS completion scanner yields "" for
        // grammars where Rhino returns undefined or a value, so blanking the
        // title would be the worse divergence (see
        // docs/LEGADO_TOC_FORMATJS_ORACLE.md).
        return chapters.enumerated().map { offset, chapter in
            let oneBasedIndex = offset + 1
            let context = actionContext(
                actionID: "chapterList.formatJs",
                source: source,
                key: nil,
                page: oneBasedIndex,
                baseURLOverride: chapter.url,
                resultURL: chapter.url,
                book: chapterListBookContext([:], inputURL: inputURL, pageURL: inputURL),
                chapter: chapterParams(url: chapter.url, title: chapter.title, nextChapterURL: nil),
                extras: [
                    "index": oneBasedIndex,
                    "title": chapter.title,
                    "gInt": offset
                ]
            )
            let output: Any
            do {
                output = try analyzer.evaluateLegadoJS(script: formatJs, result: chapter.title, params: context.runtimeParams)
            } catch {
                logger.logRuntime(
                    "[legado.chapterList] formatJs failed at index \(oneBasedIndex): \(error.localizedDescription)",
                    category: "engine"
                )
                return chapter
            }
            guard !(output is NSNull) else { return chapter }
            let formatted = stringValue(output)
            guard !formatted.isEmpty else { return chapter }
            return ChapterItem(
                sourceID: chapter.sourceID,
                title: formatted,
                url: chapter.url,
                baseUrl: chapter.baseUrl,
                detailUrl: chapter.detailUrl,
                bookUrl: chapter.bookUrl,
                index: chapter.index,
                isVolume: chapter.isVolume,
                updateTime: chapter.updateTime,
                ruleVariables: chapter.ruleVariables
            )
        }
    }

    static func resolvedLineStyleExploreURL(_ raw: String?, category: String) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !isLegadoExploreJavaScript(trimmed),
              trimmed.contains("::") else {
            return trimmed
        }
        return lineStyleExploreURL(from: trimmed, category: category)
    }

    /// True only when `raw` is a still-unexpanded explore menu (a JSON array/object of kinds).
    ///
    /// A leading `{{` is Legado's inline-template syntax (`{{source.getBookSourceUrl()}}path`), which
    /// is a perfectly valid category URL, so a bare `hasPrefix("{")` check rejects real sources.
    static func isUnresolvedExploreMenu(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("[") || trimmed.hasPrefix("{"), !trimmed.hasPrefix("{{") else {
            return false
        }
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return false
        }
        return object is [Any] || object is [String: Any]
    }

    private static func isLegadoExploreJavaScript(_ value: String) -> Bool {
        let lowered = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered.hasPrefix("@js:") || lowered.hasPrefix("<js>")
    }

    private static func lineStyleExploreURL(from raw: String, category: String) -> String? {
        let normalizedCategory = category.trimmingCharacters(in: .whitespacesAndNewlines)
        var firstValidURL: String?

        for line in raw.components(separatedBy: .newlines) {
            let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let separator = line.range(of: "::") else { continue }

            let title = line[..<separator.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let url = line[separator.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty else { continue }

            if firstValidURL == nil {
                firstValidURL = String(url)
            }
            if title == normalizedCategory {
                return String(url)
            }
        }

        return firstValidURL
    }

    func jsonContentPayloadIfNeeded(_ content: String) -> String {
        Self.jsonContentPayloadIfNeeded(content)
    }

    static func jsonContentPayloadIfNeeded(_ content: String) -> String {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return content
        }
        let values = jsonContentStrings(from: object)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !values.isEmpty else {
            return content
        }
        return values.joined(separator: "\n")
    }

    private static func jsonContentStrings(from value: Any) -> [String] {
        if let dictionary = value as? [String: Any] {
            var output: [String] = []
            for (key, child) in dictionary {
                if key.caseInsensitiveCompare("content") == .orderedSame,
                   let text = child as? String {
                    output.append(text)
                    continue
                }
                output.append(contentsOf: jsonContentStrings(from: child))
            }
            return output
        }
        if let dictionary = value as? NSDictionary {
            var output: [String] = []
            for (key, child) in dictionary {
                if String(describing: key).caseInsensitiveCompare("content") == .orderedSame,
                   let text = child as? String {
                    output.append(text)
                    continue
                }
                output.append(contentsOf: jsonContentStrings(from: child))
            }
            return output
        }
        if let array = value as? [Any] {
            return array.flatMap(jsonContentStrings)
        }
        if let array = value as? NSArray {
            return array.flatMap(jsonContentStrings)
        }
        return []
    }

    private func stripContinuationMarkers(from content: String) -> String {
        let patterns = [
            #"（?本章未完[^。\n]{0,120}(?:下一页|点击下一页继续阅读)[^）\n]{0,80}）?"#,
            #"阅读网址\s*[:：]\s*(?:www\.)?shukuge\.com"#,
            #"(?m)^\s*[（(]?(?:本章未完|未完待续)[^\n]{0,120}(?:下一页|点击下一页继续阅读)[^）)\n]*[）)]?\s*$"#,
            #"(?m)^\s*.*第[（(]\d+\s*/\s*\d+[）)]页\s*$"#,
            #"(?m)^\s*.*第[（(]?\d+\s*/\s*\d+[）)]?页[，,、\s]*点击下一页继续阅读[。.]?\s*$"#,
            #"(?m)^\s*[（(]?\d+\s*/\s*\d+[）)]?\s*页[，,、\s]*点击下一页继续阅读\s*$"#,
            #"(?m)^\s*[（(]?点击下一页继续阅读[）)]?\s*$"#
        ]
        return patterns.reduce(content) { partial, pattern in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return partial }
            let range = NSRange(partial.startIndex..., in: partial)
            return regex.stringByReplacingMatches(in: partial, range: range, withTemplate: "")
        }
        .replacingOccurrences(of: #"[ \t\r\n]+$"#, with: "", options: .regularExpression)
    }

    private func nextContentCandidates(
        rules: [String],
        root: LegadoRuleNode,
        params: LegadoRuntimeParams,
        responseText: String?,
        responseURL: String,
        analyzer: LegadoRuleAnalyzer
    ) throws -> [String] {
        var seen = Set<String>()
        var candidates: [String] = []
        func appendCandidate(_ url: String) {
            let normalized = url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty, !seen.contains(normalized) else { return }
            candidates.append(normalized)
            seen.insert(normalized)
        }

        for rule in rules {
            let urls = try analyzer.strings(rule: rule, node: root, params: params, isURL: true)
            for url in urls {
                appendCandidate(url)
            }
        }
        if !rules.isEmpty {
            for url in LegadoContentPaginationLinkExtractor.nextContentURLs(
                html: responseText ?? "",
                baseURL: responseURL,
                urlNormalizer: urlNormalizer
            ) {
                appendCandidate(url)
            }
        }
        return candidates
    }

    private func loadPreparedResponse(
        _ request: RequestDescriptor,
        stage: String,
        source: LegadoBookSource? = nil,
        params: LegadoRuntimeParams? = nil
    ) async throws -> LoadedResponse {
        logger.logRuntime("[legado.\(stage)] request \(request.method.rawValue) \(request.url.prefix(180))", category: "engine")
        let response = try await responseLoader.load(request)
        var prepared = request.useWebView
            ? response
            : try applySourceRegexIfNeeded(response, regex: request.sourceRegex)
        if !request.useWebView && !request.binaryResponseMode,
           let bodyJs = request.bodyJs?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bodyJs.isEmpty {
            prepared = try applyBodyJs(bodyJs, response: prepared, request: request, source: source, params: params)
        }
        let responseContext = LegacySourcePipelineAdapter.responseContext(
            request: request,
            response: prepared
        )
        logger.logRuntime("[legado.\(stage)] loaded final=\(responseContext.responseURL.prefix(160)), engine=\(responseContext.runtimeEngine), textLen=\(responseContext.text?.count ?? 0)", category: "engine")
        return prepared
    }

    private func applyBodyJs(
        _ bodyJs: String,
        response: LoadedResponse,
        request: RequestDescriptor,
        source: LegadoBookSource?,
        params: LegadoRuntimeParams?
    ) throws -> LoadedResponse {
        guard let text = response.text else { return response }
        let effectiveParams: LegadoRuntimeParams
        if let params {
            effectiveParams = params
        } else {
            let effectiveSource = source ?? LegadoBookSource(
                bookSourceUrl: request.sourceConcurrencyKey ?? request.url,
                bookSourceName: ""
            )
            effectiveParams = LegadoRuntimeParams(
                key: "",
                page: 1,
                baseURL: response.finalURL.isEmpty ? request.url : response.finalURL,
                redirectURL: nil,
                book: [:],
                chapter: [:],
                filters: [:],
                source: effectiveSource,
                ruleScope: LegadoRuleScopeContext(
                    sourceID: effectiveSource.bookSourceUrl,
                    bookID: nil,
                    chapterID: nil,
                    hasBookContext: false,
                    hasChapterContext: false
                )
            )
        }
        let analyzer = makeRuleTools().ruleAnalyzer
        let result = try analyzer.evaluateLegadoJS(
            script: bodyJs,
            result: text,
            params: effectiveParams,
            executionContext: .analyzeURL
        )
        let transformedText: String
        switch result {
        case is NSNull:
            transformedText = ""
        case let str as String:
            transformedText = str
        default:
            transformedText = String(describing: result)
        }
        return LoadedResponse(
            finalURL: response.finalURL,
            statusCode: response.statusCode,
            headers: response.headers,
            rawData: response.rawData,
            text: transformedText,
            runtimeEngine: response.runtimeEngine,
            overrideURL: response.overrideURL
        )
    }

    private func makeRuleTools() -> (ruleAnalyzer: LegadoRuleAnalyzer, requestBuilder: LegadoRequestBuilder) {
        let analyzer = LegadoRuleAnalyzer(
            htmlXPathParser: htmlXPathParser,
            jsonPathParser: jsonPathParser,
            javaScriptRuntime: javaScriptRuntime,
            urlNormalizer: urlNormalizer
        )
        let builder = LegadoRequestBuilder(
            javaScriptRuntime: javaScriptRuntime,
            urlNormalizer: urlNormalizer,
            analyzer: analyzer
        )
        return (analyzer, builder)
    }

    private func applySourceRegexIfNeeded(_ response: LoadedResponse, regex: String?) throws -> LoadedResponse {
        guard let regex = regex?.trimmingCharacters(in: .whitespacesAndNewlines), !regex.isEmpty else {
            return response
        }
        if looksLikeLegadoSourceSelectorRule(regex) {
            return response
        }
        guard let text = response.text, !text.isEmpty else {
            throw ReaderError.parserFailure("legado.sourceRegex：响应为空")
        }
        guard let expression = try? NSRegularExpression(pattern: regex, options: [.dotMatchesLineSeparators]) else {
            throw ReaderError.parserFailure("legado.sourceRegex：正则无效")
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = expression.firstMatch(in: text, range: range) else {
            throw ReaderError.parserFailure("legado.sourceRegex：未匹配到内容")
        }
        let captureRange = match.numberOfRanges > 1 ? match.range(at: 1) : match.range(at: 0)
        guard let swiftRange = Range(captureRange, in: text) else {
            throw ReaderError.parserFailure("legado.sourceRegex：匹配区间不可读取")
        }
        let extracted = String(text[swiftRange])
        return LoadedResponse(
            finalURL: response.finalURL,
            statusCode: response.statusCode,
            headers: response.headers,
            rawData: Data(extracted.utf8),
            text: extracted,
            runtimeEngine: response.runtimeEngine
        )
    }

    private func looksLikeLegadoSourceSelectorRule(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("@js:") || lowered.hasPrefix("<js>") {
            return true
        }
        if lowered == "$" || lowered.hasPrefix("$.") || lowered.hasPrefix("$..") || lowered.hasPrefix("$[") {
            return true
        }
        guard trimmed.contains("@") else {
            return false
        }
        return trimmed.hasPrefix("#")
            || trimmed.hasPrefix(".")
            || lowered.hasPrefix("class.")
            || lowered.hasPrefix("id.")
            || lowered.hasPrefix("tag.")
            || lowered.contains("@href")
            || lowered.contains("@html")
            || lowered.contains("@text")
    }

    private func executionSource(from source: NormalizedBookSource) -> LegadoBookSource {
        LegadoExecutionSourceFactory.make(from: source)
    }

    private func runtimeParams(
        source: LegadoBookSource,
        key: String?,
        page: Int,
        book: [String: String] = [:],
        chapter: [String: String] = [:],
        filters: [String: String] = [:],
        baseURLOverride: String? = nil,
        extras: [String: Any] = [:]
    ) -> LegadoRuntimeParams {
        let resolvedBaseURL = baseURLOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ruleScope = LegadoRuleScopeContext.compatibility(
            sourceID: source.bookSourceUrl,
            book: book,
            chapter: chapter
        )
        return LegadoRuntimeParams(
            key: key,
            page: page,
            baseURL: resolvedBaseURL?.isEmpty == false ? resolvedBaseURL! : source.bookSourceUrl,
            book: book,
            chapter: chapter,
            filters: filters,
            source: source,
            extras: extras,
            ruleScope: ruleScope
        )
    }

    private func actionContext(
        actionID: String,
        source: LegadoBookSource,
        key: String?,
        page: Int,
        baseURLOverride: String? = nil,
        resultURL: String? = nil,
        book: [String: String] = [:],
        chapter: [String: String] = [:],
        filters: [String: String] = [:],
        extras: [String: Any] = [:],
        modelObjects: LegadoRuntimeModelObjects? = nil
    ) -> LegadoActionContext {
        let resolvedBaseURL = baseURLOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        let executionContext = LegacySourcePipelineAdapter.executionContext(
            sourceID: source.bookSourceUrl,
            source: source,
            actionID: actionID,
            key: key,
            page: page,
            baseURL: resolvedBaseURL,
            responseURL: resultURL,
            book: book,
            chapter: chapter,
            filters: filters,
            extras: extras
        )
        return LegadoActionContext(
            actionID: actionID,
            source: source,
            key: key,
            page: page,
            baseURL: executionContext.baseURL,
            resultURL: executionContext.responseURL,
            book: book,
            chapter: chapter,
            filters: filters,
            extras: extras,
            modelObjects: modelObjects
        )
    }

    private func report(
        source: NormalizedBookSource,
        actionID: String,
        requestURL: String?,
        executedRequestURL: String?,
        finalResponseURL: String?,
        success: Bool,
        runtimeEngine: RuntimeEngine,
        message: String?,
        attemptedRequestURLs: [String]? = nil,
        bookWorldParseDiagnostics: BookWorldParseDiagnostics? = nil,
        started: Date
    ) -> SourceRunReport {
        SourceRunReport(
            sourceID: source.alias,
            sourceName: source.sourceName,
            actionID: actionID,
            success: success,
            runtimeEngine: runtimeEngine.rawValue,
            requestURL: requestURL,
            executedRequestURL: executedRequestURL,
            finalResponseURL: finalResponseURL,
            attemptedRequestURLs: attemptedRequestURLs,
            resolvedSourceAlias: source.alias,
            message: message,
            elapsedMs: Int(Date().timeIntervalSince(started) * 1_000),
            bookWorldParseDiagnostics: bookWorldParseDiagnostics
        )
    }

    private static func bookWorldParseFailureKind(
        responseText: String?,
        listRule: String?,
        nodesCount: Int,
        parsedNameCount: Int,
        droppedNodeCount: Int,
        itemsCount: Int,
        fallbackDetailURLCount: Int
    ) -> BookWorldParseFailureKind? {
        if itemsCount > 0 {
            return itemsCount < 5 && fallbackDetailURLCount == itemsCount ? .weakFallbackOnly : nil
        }

        // An explicit API failure is not a selector failure. Keep the
        // category visible and avoid tripping the structural-rule fuse.
        if let data = responseText?.data(using: .utf8),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let code = object["code"] as? NSNumber,
           CFGetTypeID(code) != CFBooleanGetTypeID(),
           code.intValue != 0, code.intValue != 200,
           object["data"] == nil || object["data"] is NSNull,
           let message = (object["msg"] ?? object["message"]) as? String,
           !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .apiRejected
        }

        let listRuleLooksJSON = containsJSONRule(listRule)
        let bodyLooksJSON = looksLikeJSON(responseText)
        if nodesCount == 0 {
            if listRuleLooksJSON || bodyLooksJSON {
                return .jsonRuleMismatch
            }
            if containsLikelyXPathPredicate(listRule) {
                return .invalidXPathPredicate
            }
            return .emptyNodes
        }
        if parsedNameCount == 0 || droppedNodeCount >= nodesCount {
            return .unsupportedRule
        }
        return .emptyConfirmed
    }

    private static func containsJSONRule(_ rule: String?) -> Bool {
        let normalized = rule?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !normalized.isEmpty else { return false }
        return normalized
            .components(separatedBy: .newlines)
            .contains { line in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed == "$"
                    || trimmed.hasPrefix("$.")
                    || trimmed.hasPrefix("$[")
                    || trimmed.lowercased().hasPrefix("@json:")
            }
    }

    private static func looksLikeJSON(_ text: String?) -> Bool {
        let normalized = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let first = normalized.first else { return false }
        return first == "{" || first == "["
    }

    private static func containsLikelyXPathPredicate(_ rule: String?) -> Bool {
        let normalized = rule?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !normalized.isEmpty else { return false }
        let lowered = normalized.lowercased()
        return (lowered.contains("@xpath:") || normalized.contains("//"))
            && normalized.contains("[")
            && normalized.contains("]")
    }

    private func normalizedURLString(_ rawURL: String) -> String {
        guard var components = URLComponents(string: rawURL) else {
            return rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        components.fragment = nil
        return components.url?.absoluteString ?? rawURL
    }

    private func fallbackBookWorldDetailURL(
        node: LegadoRuleNode,
        name: String,
        author: String?,
        category: String,
        responseURL: String
    ) -> String {
        if let url = bookWorldNodeURLCandidate(node.value, baseURL: responseURL) {
            return url
        }
        let semanticKey = bookWorldNodeSemanticKey(node.value)
        let fingerprintSource = [semanticKey, name, author, category, stableNodeString(node.value), String(node.index)]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\u{1f}")
        let fingerprint = SHA256.hash(data: Data(fingerprintSource.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
        let baseURL = normalizedURLString(responseURL)
        guard var components = URLComponents(string: baseURL) else {
            return "\(baseURL)#bookWorld-\(fingerprint)"
        }
        components.fragment = "bookWorld-\(fingerprint)"
        return components.url?.absoluteString ?? "\(baseURL)#bookWorld-\(fingerprint)"
    }

    private func bookWorldNodeURLCandidate(_ value: Any, baseURL: String) -> String? {
        guard let dictionary = dictionary(from: value) else {
            return nil
        }
        for key in ["bookUrl", "bookURL", "detailUrl", "detailURL", "url", "href", "link", "book_url", "detail_url"] {
            guard let candidate = dictionary[key].map(stableNodeString),
                  let url = urlNormalizer.absoluteURL(base: baseURL, path: candidate),
                  URL(string: url)?.scheme?.hasPrefix("http") == true else {
                continue
            }
            return url
        }
        return nil
    }

    private func bookWorldNodeSemanticKey(_ value: Any) -> String? {
        guard let dictionary = dictionary(from: value) else {
            return nil
        }
        for key in ["bookId", "bookID", "book_id", "bookid", "itemId", "itemID", "item_id", "id", "aid", "bid"] {
            if let value = dictionary[key].map(stableNodeString), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "\(key)=\(value)"
            }
        }
        return nil
    }

    private func dictionary(from value: Any) -> [String: Any]? {
        if let dictionary = value as? [String: Any] {
            return dictionary
        }
        if let dictionary = value as? NSDictionary {
            var output: [String: Any] = [:]
            for (key, value) in dictionary {
                output[String(describing: key)] = value
            }
            return output
        }
        return nil
    }

    private func stableNodeString(_ value: Any) -> String {
        if let dictionary = dictionary(from: value) {
            return dictionary.keys.sorted().map { key in
                "\(key):\(stableNodeString(dictionary[key] ?? ""))"
            }.joined(separator: "|")
        }
        if let array = value as? [Any] {
            return array.map(stableNodeString).joined(separator: ",")
        }
        if let array = value as? NSArray {
            return array.map(stableNodeString).joined(separator: ",")
        }
        return String(describing: value)
    }

    private func emptyToNil(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func firstURLValue(
        rule: String?,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        analyzer: LegadoRuleAnalyzer,
        state: LegadoRuleEvaluationState? = nil
    ) throws -> String {
        guard rule?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return ""
        }
        let single = try analyzer.string(
            rule: rule,
            node: node,
            params: params,
            isURL: true,
            state: state
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        if !single.isEmpty {
            return single
        }
        return try analyzer.strings(
            rule: rule,
            node: node,
            params: params,
            isURL: true,
            state: state
        ).first ?? ""
    }

    /// BookList (Search/Explore) assigns successful empty strings, but leaves
    /// nullable fields unset when evaluation throws. BookInfo retention differs.
    private func optionalSearchField(
        _ rule: String?,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        analyzer: LegadoRuleAnalyzer,
        state: LegadoRuleEvaluationState? = nil,
        transform: (String) -> String? = { $0 }
    ) -> String? {
        guard let value = try? analyzer.string(rule: rule, node: node, params: params, state: state) else {
            return nil
        }
        return transform(value)
    }

    private func searchBookCover(
        _ rule: String?,
        baseURL: String,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        analyzer: LegadoRuleAnalyzer,
        state: LegadoRuleEvaluationState? = nil
    ) -> String? {
        // Android BookList gets the raw string first. isURL:true on an empty
        // selection would turn it into the current page before the empty guard.
        guard let raw = try? analyzer.string(rule: rule, node: node, params: params, state: state),
              !raw.isEmpty else { return nil }
        return LegadoModelURL.absolute(base: baseURL, relative: raw)
    }

    private func optionalSearchListField(
        _ rule: String?,
        node: LegadoRuleNode,
        params: LegadoRuntimeParams,
        analyzer: LegadoRuleAnalyzer,
        state: LegadoRuleEvaluationState? = nil
    ) -> String? {
        // Android getStringList(null/"") returns null, unlike getString.
        // An existing rule with no matches returns an empty list, joined as "".
        guard let rule, !rule.isEmpty,
              let values = try? analyzer.strings(rule: rule, node: node, params: params, state: state) else {
            return nil
        }
        return values.joined(separator: ",")
    }

    private func retainedBookInfoValue(
        field: String,
        previous: String?,
        transform: (String) -> String = { $0 },
        evaluate: () throws -> String
    ) -> String? {
        do {
            let value = transform(try evaluate())
            return value.isEmpty ? previous : value
        } catch {
            logger.logRuntime(
                "[legado.detail] \(field) evaluation failed; retaining previous value: \(error.localizedDescription)",
                category: "engine"
            )
            return previous
        }
    }

    private func deduplicatedSearchItems(_ items: [SearchBookItem]) -> [SearchBookItem] {
        var seen = Set<SearchBookItem>()
        var output: [SearchBookItem] = []
        for item in items where seen.insert(item).inserted {
            output.append(item)
        }
        return output
    }

    private func mergingBookContext(_ book: [String: String], url: String) -> [String: String] {
        var merged = Self.urlParameterContext(from: url)
        merged.merge(book) { _, new in new }
        for key in ["detailRequestUrl", "detailRequestURL", "requestUrl", "requestURL"] {
            guard let requestURL = merged[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !requestURL.isEmpty else {
                continue
            }
            let requestContext = legadoRequestURLContext(from: requestURL)
            merged.merge(requestContext) { current, _ in current }
        }
        let currentURL = merged["bookUrl"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if currentURL.isEmpty {
            merged["bookUrl"] = url
        }
        return merged.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private struct DetailURLResolution {
        let displayURL: String
        let requestURL: String?
    }

    private func detailURLResolution(from rawURL: String, baseURL: String) -> DetailURLResolution {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let (urlPart, optionPart) = splitLegadoURLRequestOptions(trimmed)
        let displayURL = LegadoModelURL.absolute(base: baseURL, relative: urlPart)
        guard let optionPart else {
            return DetailURLResolution(displayURL: displayURL, requestURL: nil)
        }
        let requestURL = "\(displayURL),\(optionPart)"
        return DetailURLResolution(displayURL: displayURL, requestURL: requestURL == displayURL ? nil : requestURL)
    }

    private func detailRequestURL(from book: [String: String], fallback: String) -> String {
        for key in ["detailRequestUrl", "detailRequestURL", "requestUrl", "requestURL"] {
            if let value = book[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return fallback
    }

    private func splitLegadoURLRequestOptions(_ raw: String) -> (String, String?) {
        guard let range = raw.range(of: #"\s*,\s*(?=\{)"#, options: .regularExpression) else {
            return (raw.trimmingCharacters(in: .whitespacesAndNewlines), nil)
        }
        let url = raw[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let options = raw[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (String(url), String(options))
    }

    private func legadoRequestURLContext(from raw: String) -> [String: String] {
        let (urlPart, optionPart) = splitLegadoURLRequestOptions(raw)
        var values = Self.urlParameterContext(from: urlPart)
        guard let optionPart,
              let data = optionPart.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return values
        }
        if let body = object["body"] as? String {
            values.merge(urlEncodedFormContext(from: body)) { current, _ in current }
        } else if let body = object["body"] as? [String: Any] {
            values.merge(stringContext(from: body)) { current, _ in current }
        }
        return values
    }

    private func urlEncodedFormContext(from body: String) -> [String: String] {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return [:]
        }
        // AnalyzeUrl treats JSON/XML as raw bodies, not form fields. In
        // particular, an ampersand inside one must not create book parameters.
        if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}"))
            || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]"))
            || (trimmed.hasPrefix("<") && trimmed.hasSuffix(">")) {
            return [:]
        }
        // Source bodies need not already be URL-encoded. Assigning them to
        // percentEncodedQuery traps on Unicode, spaces or malformed percent
        // escapes before any fallback can run. Split first, then decode each
        // component once, retaining malformed components verbatim.
        let query = trimmed.hasPrefix("?") ? String(trimmed.dropFirst()) : trimmed
        let pairs = query.split(separator: "&")
        var values: [String: String] = [:]
        for pair in pairs {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawKey = parts.first else {
                continue
            }
            let key = String(rawKey).removingPercentEncoding ?? String(rawKey)
            let value = parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? String(parts[1])) : ""
            addContextValue(value, for: key, into: &values)
        }
        return values
    }

    private func stringContext(from dictionary: [String: Any]) -> [String: String] {
        var values: [String: String] = [:]
        for (key, value) in dictionary {
            addContextValue(stringValue(value), for: key, into: &values)
        }
        return values
    }

    private func addContextValue(_ rawValue: String, for rawKey: String, into values: inout [String: String]) {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !value.isEmpty else {
            return
        }
        values[key] = value
        if let alias = Self.urlParameterAlias(for: key), values[alias] == nil {
            values[alias] = value
        }
    }

    private func legadoBookContext(url: String, name: String? = nil, author: String? = nil) -> [String: String] {
        var book = Self.urlParameterContext(from: url)
        book["bookUrl"] = url
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            book["bookName"] = name
            book["name"] = name
            book["title"] = name
        }
        if let author = author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            book["author"] = author
        }
        return book
    }

    private static func urlParameterContext(from url: String) -> [String: String] {
        guard let components = URLComponents(string: url) else {
            return [:]
        }
        var values: [String: String] = [:]
        for item in components.queryItems ?? [] {
            let key = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !key.isEmpty, !value.isEmpty else { continue }
            values[key] = value
            if let alias = Self.urlParameterAlias(for: key), values[alias] == nil {
                values[alias] = value
            }
        }
        if let pathID = Self.inferredBookIdentifier(fromPath: components.percentEncodedPath) {
            for key in ["id", "bookId", "bookID", "bookid", "novelId", "novelID", "articleId", "articleID"] where values[key] == nil {
                values[key] = pathID
            }
        }
        return values
    }

    static func repairedChapterListURL(
        _ rawURL: String,
        inputURL: String,
        responseURL: String,
        params: LegadoRuntimeParams
    ) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        guard let bookID = Self.preferredBookIdentifier(inputURL: inputURL, responseURL: responseURL, params: params) else {
            return trimmed
        }
        guard var components = URLComponents(string: trimmed) else {
            return trimmed
        }
        let path = components.percentEncodedPath
        let normalizedPath = path.replacingOccurrences(of: #"/{2,}"#, with: "/", options: .regularExpression)
        guard Self.chapterListPathLooksMissingIdentifier(normalizedPath) else {
            return trimmed
        }
        // A source may already return `/book/<id>/toc`.  The legacy repair is
        // only for bare `/toc`/`/chapter/list` endpoints; appending the id to
        // an URL that already contains it produces `/toc/<id>` and breaks the
        // subsequent request.
        let encodedBookID = bookID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? bookID
        let decodedPath = normalizedPath.removingPercentEncoding ?? normalizedPath
        let decodedBookID = encodedBookID.removingPercentEncoding ?? bookID
        let pathComponents = decodedPath.split(separator: "/").map(String.init)
        guard !pathComponents.contains(decodedBookID),
              !pathComponents.contains(bookID) else {
            return trimmed
        }
        let base = normalizedPath.hasSuffix("/") ? String(normalizedPath.dropLast()) : normalizedPath
        components.percentEncodedPath = "\(base)/\(bookID)"
        return components.url?.absoluteString ?? trimmed
    }

    private static func preferredBookIdentifier(
        inputURL: String,
        responseURL: String,
        params: LegadoRuntimeParams
    ) -> String? {
        let keys = ["id", "bookId", "bookID", "bookid", "novelId", "novelID", "articleId", "articleID"]
        for key in keys {
            if let value = params.book[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               Self.isLikelyPathIdentifier(value) {
                return value
            }
        }
        let inputContext = Self.urlParameterContext(from: inputURL)
        for key in keys {
            if let value = inputContext[key], Self.isLikelyPathIdentifier(value) {
                return value
            }
        }
        let responseContext = Self.urlParameterContext(from: responseURL)
        for key in keys {
            if let value = responseContext[key], Self.isLikelyPathIdentifier(value) {
                return value
            }
        }
        return nil
    }

    private static func chapterListPathLooksMissingIdentifier(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        return path.range(of: #"(^|/)chapter/list/?$"#, options: .regularExpression) != nil
            || path.range(of: #"(^|/)chapters/list/?$"#, options: .regularExpression) != nil
            || path.range(of: #"(^|/)chapterlist/?$"#, options: .regularExpression) != nil
            || path.range(of: #"(^|/)toc/?$"#, options: .regularExpression) != nil
    }

    private static func inferredBookIdentifier(fromPath path: String) -> String? {
        let rawSegments = path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard !rawSegments.isEmpty else { return nil }

        let markerSegments = Set(["book", "novel", "detail", "info", "comic", "manga"])
        for index in rawSegments.indices.dropFirst() {
            let previous = rawSegments[rawSegments.index(before: index)].lowercased()
            guard markerSegments.contains(previous) else { continue }
            let segment = Self.sanitizedPathIdentifier(rawSegments[index])
            if Self.isLikelyPathIdentifier(segment) {
                return segment
            }
        }

        for index in rawSegments.indices.reversed() {
            let segment = Self.sanitizedPathIdentifier(rawSegments[index])
            guard Self.isLikelyPathIdentifier(segment) else { continue }
            if segment.rangeOfCharacter(from: .decimalDigits) != nil {
                return segment
            }
        }
        return nil
    }

    private static func sanitizedPathIdentifier(_ segment: String) -> String {
        let decoded = segment.removingPercentEncoding ?? segment
        let withoutExtension = decoded
            .replacingOccurrences(of: #"\.(html?|php|aspx|jsp)$"#, with: "", options: .regularExpression)
        return withoutExtension.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isLikelyPathIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        let lowered = value.lowercased()
        guard !["api", "book", "novel", "detail", "info", "chapter", "list", "search", "index"].contains(lowered) else {
            return false
        }
        return value.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
    }

    private static func urlParameterAlias(for key: String) -> String? {
        switch key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "bookid", "book_id", "novelid", "novel_id":
            return "bookId"
        case "chapterid", "chapter_id":
            return "chapterId"
        default:
            return nil
        }
    }

    private func originalBookName(from params: LegadoRuntimeParams) -> String? {
        for key in ["bookName", "name", "title"] {
            if let value = params.book[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private func originalBookValue(from params: LegadoRuntimeParams, keys: [String]) -> String? {
        for key in keys {
            if let value = params.book[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private func originalBookInfoValue(
        from params: LegadoRuntimeParams,
        initialBook: [String: String],
        keys: [String]
    ) -> String? {
        for key in keys {
            if let value = initialBook[key] {
                return value
            }
        }
        return originalBookValue(from: params, keys: keys)
    }

    private func resolvedBookDetailName(
        detailName: String,
        originalName: String?,
        shouldUseDetailName: Bool
    ) -> String {
        let trimmedDetailName = detailName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOriginalName = originalName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if shouldUseDetailName, !trimmedDetailName.isEmpty {
            return trimmedDetailName
        }
        if !shouldUseDetailName, !trimmedOriginalName.isEmpty {
            return trimmedOriginalName
        }
        if !trimmedDetailName.isEmpty {
            return trimmedDetailName
        }
        if !trimmedOriginalName.isEmpty {
            return trimmedOriginalName
        }
        return "未命名书籍"
    }

    private func legadoTruthy(_ value: String) -> Bool {
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return ["true", "1", "yes", "y", "是", "真"].contains(normalized)
    }

    private func stringValue(_ value: Any?) -> String {
        switch value {
        case let text as String:
            return text
        case let number as NSNumber:
            return number.stringValue
        case let bool as Bool:
            return bool ? "true" : "false"
        case let array as [Any]:
            return array.map(stringValue).joined(separator: "\n")
        case let object as [String: Any]:
            if let text = JSONSafeValue.string(from: object) {
                return text
            }
            return ""
        case let object as NSDictionary:
            let dictionary = object.reduce(into: [String: Any]()) { partial, pair in
                partial[String(describing: pair.key)] = pair.value
            }
            if let text = JSONSafeValue.string(from: dictionary) {
                return text
            }
            return ""
        case is NSNull:
            return ""
        case nil:
            return ""
        default:
            return value.map { String(describing: $0) } ?? ""
        }
    }

    private func legadoHeaderDictionary(_ rawHeader: String?) -> [String: String] {
        guard let text = rawHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return [:]
        }
        if let dictionary = object as? [String: Any] {
            return dictionary.reduce(into: [String: String]()) { partial, pair in
                partial[pair.key] = stringValue(pair.value)
            }
        }
        if let array = object as? [[String: Any]], let first = array.first {
            return first.reduce(into: [String: String]()) { partial, pair in
                partial[pair.key] = stringValue(pair.value)
            }
        }
        return [:]
    }

}

struct BookUrlPatternMatcher {
    static func matches(_ url: String, pattern rawPattern: String?) -> Bool {
        guard let rawPattern else { return false }
        let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty, pattern.uppercased() != "NONE" else {
            return false
        }
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return false
        }
        let range = NSRange(url.startIndex..<url.endIndex, in: url)
        guard let match = regex.firstMatch(in: url, range: range) else {
            return false
        }
        return match.range.location == 0 && match.range.length == range.length
    }
}

struct ChapterListPaginationResolver {
    static func nextPageURL(
        from candidates: [String],
        currentURL: String,
        visited: Set<String>,
        pending: [String],
        knownChapterURLs: Set<String> = []
    ) -> (next: String?, pending: [String]) {
        let pendingURLs = nextURLs(
            from: pending,
            currentURL: currentURL,
            visited: visited,
            knownChapterURLs: knownChapterURLs
        )
        let pendingKeys = Set(pendingURLs.map { visitedKey(for: $0) })
        let candidateURLs = nextURLs(
            from: candidates,
            currentURL: currentURL,
            visited: visited,
            knownChapterURLs: knownChapterURLs,
            excluding: pendingKeys
        )

        if let next = pendingURLs.first {
            // Android consumes additional URLs returned by one pagination
            // rule as a stack after the first URL. Preserve the observed
            // sibling-page order while allowing a page to enqueue new URLs.
            return (next, Array(pendingURLs.dropFirst()) + Array(candidateURLs.reversed()))
        }
        guard let next = candidateURLs.first else {
            return (nil, [])
        }
        return (next, Array(candidateURLs.dropFirst().reversed()))
    }

    static func nextURL(
        from candidates: [String],
        currentURL: String,
        visited: Set<String>,
        knownChapterURLs: Set<String> = []
    ) -> String? {
        nextURLs(
            from: candidates,
            currentURL: currentURL,
            visited: visited,
            knownChapterURLs: knownChapterURLs
        ).first
    }

    private static func nextURLs(
        from candidates: [String],
        currentURL: String,
        visited: Set<String>,
        knownChapterURLs: Set<String>,
        excluding excluded: Set<String> = []
    ) -> [String] {
        let currentKey = visitedKey(for: currentURL)
        var seen = excluded
        seen.insert(currentKey)
        var output: [String] = []
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = visitedKey(for: trimmed)
            guard seen.insert(key).inserted, !visited.contains(key) else { continue }
            let chapterKey = normalizedChapterURLMatchText(trimmed)
            guard chapterKey.isEmpty || !knownChapterURLs.contains(chapterKey) else { continue }
            output.append(trimmed)
        }
        return output
    }

    static func visitedKey(for rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed) else {
            return normalizeIndexFirstPage(trimmed.lowercased())
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil
        components.path = normalizeIndexFirstPage(components.path)
        return components.url?.absoluteString ?? normalizeIndexFirstPage(trimmed.lowercased())
    }

    private static func normalizeIndexFirstPage(_ value: String) -> String {
        value.replacingOccurrences(
            of: #"/index(?:[_-]?1)?\.(?:html|htm)$"#,
            with: "/",
            options: [.regularExpression, .caseInsensitive]
        )
    }
}

struct ChapterListOrderNormalizer {
    private static let arabicChapterRegex = try! NSRegularExpression(pattern: #"第?\s*(\d{1,7})\s*[章节回卷话集部篇]"#)
    private static let chineseChapterRegex = try! NSRegularExpression(pattern: #"第\s*([零〇一二三四五六七八九十百千万两]{1,12})\s*[章节回卷话集部篇]"#)
    private static let leadingNumberRegex = try! NSRegularExpression(pattern: #"^(\d{1,7})(?:[\.、\s]|$)"#)
    private static let leadingCatalogOrdinalRegex = try! NSRegularExpression(pattern: #"^\s*(\d{1,7})\s*[\.、,，]\s*"#)
    private static let urlChapterRegex = try! NSRegularExpression(pattern: #"/(\d+)(?:_\d+)?\.(?:html|htm)(?:\?|$)"#)

    /// 通用书源只校正整表倒序，保留其余章节的原始索引。
    static func normalizeDescendingOnly(_ items: [ChapterItem]) -> [ChapterItem] {
        guard items.count >= 5, isDescending(chapterKeys(in: items), count: items.count) else { return items }
        return reindexed(Array(items.reversed()))
    }

    static func normalize(_ items: [ChapterItem]) -> [ChapterItem] {
        guard items.count >= 5 else { return reindexed(items) }
        let start: Int
        if let earlyStart = earlyFormalCatalogStartIndex(in: items) {
            start = earlyStart
        } else {
            let keys = chapterKeys(in: items)
            guard let formalStart = formalCatalogStart(in: keys, count: items.count) else {
                return reindexed(isDescending(keys, count: items.count) ? Array(items.reversed()) : items)
            }
            start = formalStart
        }
        let latest = chronologicalLatestBlock(Array(items.prefix(start)))
        let relocated = Array(items.dropFirst(start)) + latest
        return reindexed(normalizeDescendingOnly(relocated))
    }

    private static func formalCatalogStart(in keyed: [(index: Int, number: Int)], count: Int) -> Int? {
        guard keyed.count >= max(5, count / 3) else { return nil }
        let run = longestAscendingRun(in: keyed)
        let first = keyed[run.start]
        guard run.length >= max(4, keyed.count / 2),
              first.index > 0, first.number <= 3, first.index <= max(12, count / 3),
              keyed[..<run.start].contains(where: { $0.number >= first.number + 20 }) else { return nil }
        return first.index
    }

    private static func earlyFormalCatalogStartIndex(in items: [ChapterItem]) -> Int? {
        let searchLimit = min(items.count, max(12, min(40, items.count / 3)))
        guard searchLimit > 1 else { return nil }

        for index in 1 ..< searchLimit {
            guard let startNumber = catalogSequenceNumber(for: items[index]), startNumber <= 3 else { continue }
            let prefixNumbers = items[..<index].compactMap { chapterSortKey(for: $0) }
            guard prefixNumbers.contains(where: { $0 >= startNumber + 20 }) else { continue }
            guard ascendingCatalogRunLength(from: index, in: items) >= min(4, items.count - index) else { continue }
            return index
        }
        return nil
    }

    private static func ascendingCatalogRunLength(from startIndex: Int, in items: [ChapterItem]) -> Int {
        guard startIndex < items.count,
              var previous = catalogSequenceNumber(for: items[startIndex]) else {
            return 0
        }

        var length = 1
        // 调用方只需确认最多四章连续递增。
        for index in (startIndex + 1) ..< min(startIndex + 4, items.count) {
            guard let current = catalogSequenceNumber(for: items[index]) else { break }
            guard current > previous, current - previous <= 3 else { break }
            length += 1
            previous = current
        }
        return length
    }

    private static func isDescending(_ keyed: [(index: Int, number: Int)], count: Int) -> Bool {
        guard keyed.count >= max(4, count / 3) else { return false }
        var ascending = 0
        var descending = 0
        for index in 1 ..< keyed.count {
            let previous = keyed[index - 1].number
            let current = keyed[index].number
            if current > previous {
                ascending += 1
            } else if current < previous {
                descending += 1
            }
        }

        return descending >= max(3, ascending * 2)
    }

    private static func chapterKeys(in items: [ChapterItem]) -> [(index: Int, number: Int)] {
        items.enumerated().compactMap { index, item in
            guard let number = chapterSortKey(for: item), number > 0 else { return nil }
            return (index, number)
        }
    }

    private static func longestAscendingRun(
        in keyed: [(index: Int, number: Int)]
    ) -> (start: Int, length: Int) {
        var best = (start: 0, length: 0)
        var start = 0
        for end in keyed.indices {
            if end > 0 {
                let delta = keyed[end].number - keyed[end - 1].number
                if !(1...3).contains(delta) { start = end }
            }
            let length = end - start + 1
            if length > best.length || (length == best.length && keyed[start].number < keyed[best.start].number) {
                best = (start, length)
            }
        }
        return best
    }

    private static func chapterSortKey(for item: ChapterItem) -> Int? {
        chapterNumberFromTitle(item.title) ?? chapterNumberFromURL(item.url)
    }

    private static func catalogSequenceNumber(for item: ChapterItem) -> Int? {
        leadingCatalogOrdinal(in: item.title) ?? chapterSortKey(for: item)
    }

    private static func leadingCatalogOrdinal(in rawTitle: String) -> Int? {
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        guard let match = leadingCatalogOrdinalRegex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
              let range = Range(match.range(at: 1), in: title),
              let value = Int(title[range]),
              value > 0 else {
            return nil
        }
        return value
    }

    private static func chapterNumberFromTitle(_ rawTitle: String) -> Int? {
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        if let match = arabicChapterRegex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
           let range = Range(match.range(at: 1), in: title),
           let value = Int(title[range]), value > 0 {
            return value
        }

        if let match = chineseChapterRegex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
           let range = Range(match.range(at: 1), in: title),
           let value = chineseNumeralValue(String(title[range])),
           value > 0 {
            return value
        }

        if let match = leadingNumberRegex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
           let range = Range(match.range(at: 1), in: title),
           let value = Int(title[range]), value > 0 {
            return value
        }

        return nil
    }

    private static let chapterQueryKeys: Set<String> = ["chapterid", "chapter_id", "cid", "chapter", "readid", "id"]

    private static func chapterNumberFromURL(_ rawURL: String) -> Int? {
        let lower = rawURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }

        if let match = urlChapterRegex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let range = Range(match.range(at: 1), in: lower),
           let value = Int(lower[range]), value > 0 {
            return value
        }

        guard let components = URLComponents(string: lower) else { return nil }
        for item in components.queryItems ?? [] where chapterQueryKeys.contains(item.name.lowercased()) {
            guard let value = item.value, let number = Int(value), number > 0 else { continue }
            return number
        }
        return nil
    }

    private static func chronologicalLatestBlock(_ items: [ChapterItem]) -> [ChapterItem] {
        var numbered: [(number: Int, item: ChapterItem)] = []
        var seen = Set<Int>()
        for item in items {
            guard let number = chapterNumberFromURL(item.url), seen.insert(number).inserted else {
                return Array(items.reversed())
            }
            numbered.append((number, item))
        }
        return numbered.sorted { $0.number < $1.number }.map(\.item)
    }

    private static let digits: [Character: Int] = [
        "零": 0, "〇": 0,
        "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
        "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
    ]
    private static let units: [Character: Int] = ["十": 10, "百": 100, "千": 1_000]

    private static func chineseNumeralValue(_ text: String) -> Int? {
        var total = 0
        var section = 0
        var number = 0
        var consumed = false

        for char in text {
            if let digit = digits[char] {
                number = digit
                consumed = true
                continue
            }
            if let unit = units[char] {
                let base = number == 0 ? 1 : number
                section += base * unit
                number = 0
                consumed = true
                continue
            }
            if char == "万" {
                let base = section + number
                total += (base == 0 ? 1 : base) * 10_000
                section = 0
                number = 0
                consumed = true
                continue
            }
            return nil
        }

        guard consumed else { return nil }
        return total + section + number
    }

    static func reindexed(_ items: [ChapterItem]) -> [ChapterItem] {
        guard items.indices.contains(where: { items[$0].index != $0 }) else { return items }
        return items.enumerated().map { index, item in
            ChapterItem(
                sourceID: item.sourceID,
                title: item.title,
                url: item.url,
                baseUrl: item.baseUrl,
                detailUrl: item.detailUrl,
                bookUrl: item.bookUrl,
                index: index,
                isVolume: item.isVolume,
                updateTime: item.updateTime,
                ruleVariables: item.ruleVariables
            )
        }
    }
}

/// Mirrors Android Legado's BookChapterList.analyzeChapterList ordering & deduplication pipeline:
///
/// 1. If listRule does not start with "-", reverse raw chapters.
/// 2. LinkedHashSet deduplication based on chapter.url equality (retaining the first seen in current order).
/// 3. If !book.reverseToc, reverse chapters.
/// 4. Re-index: assign index = 0..<count.
struct LegadoChapterListOrderPipeline {
    /// 最终目录顺序是否与原始解析顺序一致（规则带 "-" 与 reverseToc 恰好一个成立时会整体反转）。
    /// 只有顺序一致时，原始结果的前几章才是书的开头，懒加载入口才能只取前缀。
    static func preservesRawOrder(listRule: String?, reverseToc: Bool) -> Bool {
        let ruleReverses = (listRule ?? "").trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("-")
        return ruleReverses == reverseToc
    }

    static func finalizeChapters(
        _ rawChapters: [ChapterItem],
        listRule: String?,
        reverseToc: Bool = false
    ) -> [ChapterItem] {
        guard !rawChapters.isEmpty else { return [] }
        var list = rawChapters

        var reverse = false
        var trimmedRule = (listRule ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedRule.hasPrefix("-") {
            reverse = true
            trimmedRule.removeFirst()
        }
        if trimmedRule.hasPrefix("+") {
            trimmedRule.removeFirst()
        }

        if !reverse {
            list.reverse()
        }

        var seenURLs = Set<String>()
        var deduplicated: [ChapterItem] = []
        for chapter in list {
            // Android BookChapter.equals compares the stored URL verbatim.
            // Fragment URLs can represent distinct chapters (for example,
            // replies within one forum thread), so cache-identity normalization
            // must not be used for the catalog's LinkedHashSet semantics.
            if seenURLs.insert(chapter.url).inserted {
                deduplicated.append(chapter)
            }
        }

        if !reverseToc {
            deduplicated.reverse()
        }

        return ChapterListOrderNormalizer.reindexed(deduplicated)
    }
}
