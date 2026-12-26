//
//  XBSRequestBuilder.swift
//  mtsk
//
//  `-[DomModelParser getRequestInfoForConfig:parserParams:error:]`（2.56.1，`0x1000c8b64`）：
//  1. 推导上游 `result`：翻页时取上一页的 `nextPageUrl`（以 `#` 开头就不再请求），否则按动作从 `queryInfo` 取；
//  2. `requestInfo` 没配就直接用 `result`；
//  3. 含 `@js:` 就交给脚本，返回 URL 字符串或请求配置字典；
//  4. 否则按固定顺序替换 5 个占位符，只有 `%@filter`、`%@keyWord` 做百分号编码。
//

import Foundation

/// `parserParams`：请求构造与规则求值共用的上下文，脚本里是 `params`。
struct XBSParserParams {
    var actionID: XBSActionID
    var keyWord: String?
    /// `moreKeys.requestFilters` 单组时选中的值，填 `%@filter`。
    var filter: String?
    var pageIndex: Int?
    var offset: Int?
    /// 上一环节产出的书籍 / 章节 / 书单字典。
    var queryInfo: [String: Any] = [:]
    /// 翻页时上一页的解析结果。
    var lastResponse: [String: Any]?
    /// 其余由编排层注入的字段（`filters`、`responseUrl`、`requestUrls` 等）。
    var extra: [String: Any] = [:]

    /// 交给脚本的字典。
    var dictionary: [String: Any] {
        var result = extra
        result["actionID"] = actionID.rawValue
        result["queryInfo"] = queryInfo
        if let keyWord { result["keyWord"] = keyWord }
        if let filter { result["filter"] = filter }
        if let pageIndex { result["pageIndex"] = NSNumber(value: pageIndex) }
        if let offset { result["offset"] = NSNumber(value: offset) }
        if let lastResponse { result["lastResponse"] = lastResponse }
        return result
    }
}

enum XBSRequestBuilder {
    /// 脚本里的 `config`：动作配置，加上编排层注入的 `host`（`sourceUrl`）与 `httpHeaders`，动作自己写了的优先。
    /// 语料里 `config.host` 1646 处、`config.httpHeaders` 1447 处。
    static func scriptConfig(_ config: XBSActionConfig, source: XBSSource) -> [String: Any] {
        var result = config.raw.mapValues(\.foundationValue)
        if config.rule("host") == nil { result["host"] = source.sourceUrl }
        if config.setting("httpHeaders") == nil, let headers = source.raw["httpHeaders"], headers != .null {
            result["httpHeaders"] = XBSValue.headers(headers.foundationValue)
        }
        return result
    }

    enum Upstream {
        /// 上一页的 `nextPageUrl` 以 `#` 开头（尾页的 `href="#"` 之类），不再请求（§11.3 第 8 条）。
        case stop
        case result(Any?)
    }

    /// 第 1 步：上游 `result`。
    static func upstreamResult(_ params: XBSParserParams) -> Upstream {
        if let next = params.lastResponse?["nextPageUrl"] as? String, !next.isEmpty {
            return next.hasPrefix("#") ? .stop : .result(next)
        }
        let key: String
        switch params.actionID {
        case .chapterContent, .paraCount: key = "url"
        case .bookDetail, .chapterList: key = "detailUrl"
        case .searchShudan, .shudanDetail, .shupingList, .shupingHome: key = "id"
        case .searchBook, .bookWorld, .shudanList, .relatedWord: return .result(nil)
        }
        guard let value = params.queryInfo[key], !(value is NSNull) else { return .result(nil) }
        return .result(value)
    }

    /// nil：`#` 哨兵，不发请求。没有任何可请求的东西时抛 `missingRequest`。
    static func requestInfo(
        config: XBSActionConfig,
        source: XBSSource,
        params: XBSParserParams,
        js: XBSJSRunning?
    ) throws -> XBSRequestInfo? {
        // LPNetWork1 existConfig: 检查键是否存在，NSNull、false 和空串都是有效标记。
        guard config.raw["validConfig"] != nil else { throw XBSRequestError.invalidConfig }
        if config.usesLegacyJavaScript {
            // LPNetWork1 先按 parserID 分流；DOM 的 result 推导和 # 哨兵不参与这个调用。
            guard let js else { throw XBSRequestError.scriptUnavailable }
            var context = params.dictionary
            if context["pageIndex"] == nil { context["pageIndex"] = 1 }
            if context["requestUrls"] == nil { context["requestUrls"] = [String]() }
            let value = try js.call(
                script: config.rule("requestJavascript") ?? "",
                arguments: [scriptConfig(config, source: source), context],
                legacyFunction: config.rule("requestFunction") ?? ""
            )
            if let url = value as? String { return .url(url) }
            if let options = value as? [String: Any] { return .dictionary(options) }
            throw XBSRequestError.legacyURLNotFound(requestInfoPresent: false, requestURLs: context["requestUrls"] as? [String] ?? [])
        }
        guard case .result(let result) = upstreamResult(params) else { return nil }
        let resultText = result.map(XBSRuleEvaluator.stringValue)

        guard let template = config.requestInfo ?? resultText, !template.isEmpty else {
            throw XBSRequestError.missingRequest
        }

        if let marker = template.range(of: "@js:") {
            guard let js else { throw XBSRequestError.scriptUnavailable }
            let body = String(template[marker.upperBound...])
            let value = try js.call(
                script: XBSJSFunction.source(for: body),
                // `getRequestInfoForConfig:parserParams:error:`（0x1000c920c）只在有上游结果时才传第 3 个参数：
                // 首次请求时脚本里的 `result` 是 undefined，不是 null。
                arguments: [scriptConfig(config, source: source), params.dictionary] + (result.map { [$0] } ?? [])
            )
            // XBSPlus 的两个派生动作也接受 method/body，按原生请求参数送入同一传输层。
            if config.actionID == .paraCount || config.isParagraphList,
               var info = value as? [String: Any], let method = (info["method"] as? String)?.uppercased(),
               method == "POST" || method == "GET" {
                info["POST"] = method == "POST"
                // 显式指定的方法只应使用这次的参数。空字典阻止请求层回落到正文的 httpParams。
                if info["httpParams"] == nil {
                    if method == "POST", let body = info["body"] {
                        info["httpParams"] = body
                        if body is String { info["requestCreateType"] = 1 }
                    } else {
                        info["httpParams"] = [String: Any]()
                    }
                }
                return .dictionary(info)
            }
            return try requestInfo(fromScriptResult: value)
        }

        return .url(fill(template, result: resultText, params: params, encoding: requestParamsEncode(config, source: source)))
    }

    private static func requestInfo(fromScriptResult value: Any?) throws -> XBSRequestInfo {
        switch value {
        case let url as String: return .url(url)
        case let dict as [String: Any]: return .dictionary(dict)
        case nil: throw XBSRequestError.invalidScriptResult("undefined")
        case let other?: throw XBSRequestError.invalidScriptResult(String(describing: type(of: other)))
        }
    }

    /// 第 4 步。`%@result` 先换，所以它的值里若恰好含其它占位符会被再换一次——原版就是这样。
    static func fill(_ template: String, result: String?, params: XBSParserParams, encoding: UInt) -> String {
        guard template.contains("%@") else { return template }
        return template
            .replacingOccurrences(of: "%@result", with: result ?? "")
            .replacingOccurrences(of: "%@filter", with: XBSPercentEncoding.placeholder(params.filter ?? "", encoding: encoding))
            .replacingOccurrences(of: "%@keyWord", with: XBSPercentEncoding.placeholder(params.keyWord ?? "", encoding: encoding))
            .replacingOccurrences(of: "%@pageIndex", with: String(params.pageIndex ?? 1))
            .replacingOccurrences(of: "%@offset", with: String(params.offset ?? 0))
    }

    /// 模板替换时 `requestInfo` 还没求出来，`requestParamsEncode` 只能从动作配置、`moreKeys`、书源顶层取。
    private static func requestParamsEncode(_ config: XBSActionConfig, source: XBSSource) -> UInt {
        let value = config.setting("requestParamsEncode") ?? source.raw["requestParamsEncode"]
        return XBSValue.encoding(value?.foundationValue)
    }

    /// 1–4 步加上合成请求，一步到位。nil 同 `requestInfo`。
    static func prepare(
        config: XBSActionConfig,
        source: XBSSource,
        params: XBSParserParams,
        js: XBSJSRunning?
    ) throws -> XBSPreparedRequest? {
        guard let info = try requestInfo(config: config, source: source, params: params, js: js) else { return nil }
        do {
            return try XBSRequest.prepare(info, config: config, source: source)
        } catch XBSRequestError.missingURL where config.usesLegacyJavaScript {
            let suppliedURL: String?
            switch info {
            case .url(let text): suppliedURL = text
            case .dictionary(let options): suppliedURL = options["url"] as? String
            }
            var history = params.extra["requestUrls"] as? [String] ?? []
            // 2.56.1 records an explicitly empty address as a failed attempt even though no HTTP was sent.
            if suppliedURL == "" { history.append("--->fail") }
            throw XBSRequestError.legacyURLNotFound(requestInfoPresent: true, requestURLs: history)
        }
    }
}
