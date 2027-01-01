//
//  XBSActionPipeline.swift
//  mtsk
//
//  一个动作从请求到成品：请求构造 → 传输 → 响应预处理 → 解析 → 自动翻页合并 → 清洗、校验、整理。
//
//  自动翻页对应 `-[LPNetWork2 queryConfigSuccess:config:userInfo:fromCache:]`（2.56.1，`0x10008819c`）：
//  解析结果带 `autoRequestMore`（配了 `nextPageUrl` 且取到了值）才翻页；列表追加，正文以 `\n` 相接，其余键取最新一页。
//  停止条件：
//  1. 本页（未合并的）与上一页完全相同；
//  2. 带 `more` 且为假；
//  3. `total >= 1` 且合并后的条数已够；
//  4. 没有显式 `more` 时看 `maxPage`，都没给时第 51 页结束；
//  5. 下一页的请求构造返回 nil（`nextPageUrl` 以 `#` 开头）。
//  同一地址可返回不同页。调用方可指定页数，未指定时每次动作最多读 100 页。
//

import Foundation

/// App search can disable keyword matching while keeping the input intact for source scripts.
enum XBSSearchKeywordFilter {
    @TaskLocal static var isEnabled = true
}

/// 一个动作的成品，以及运行报告要用的信息。
struct XBSActionOutput {
    let value: Any
    /// 最后一页响应的地址（`response` 短路时为 nil）。
    let finalURL: String?
    let pages: Int
    let rawListNodes: Int
    let firstFieldError: XBSRuleErrorSample?
    let lastResponseText: String?

    init(
        value: Any,
        finalURL: String?,
        pages: Int,
        rawListNodes: Int = 0,
        firstFieldError: XBSRuleErrorSample? = nil,
        lastResponseText: String? = nil
    ) {
        self.value = value
        self.finalURL = finalURL
        self.pages = pages
        self.rawListNodes = rawListNodes
        self.firstFieldError = firstFieldError
        self.lastResponseText = lastResponseText
    }
}

/// 动作执行完成或列表为空时的诊断快照，供 `bookWorld` 区分 API 失败、空节点与字段报错。
struct XBSActionDiagnosticSnapshot {
    let finalURL: String?
    let pages: Int
    let rawListNodes: Int
    let firstFieldError: XBSRuleErrorSample?
    let lastResponseText: String?
    var statusCode: Int? = nil
    var stoppedAtPageLimit = false
}

struct XBSActionOutcome {
    let output: XBSActionOutput?
    let diagnostics: XBSActionDiagnosticSnapshot
    let invalidResponseReason: String?
}

struct XBSActionPipeline {
    private struct NetworkAttempt {
        let request: XBSRequest
        let fetched: XBSFetchedResponse
    }

    private enum PageStep {
        case respond(Any)
        case network(NetworkAttempt)
    }

    let transport: XBSTransport
    /// 书源的 Cookie 分区，传输层与 `nativeTool` 共用。
    let cookieOwnerKey: String?
    var fileRoot: URL = XBSNativeTool.defaultFileRoot
    var anonymousSession: XBSAnonymousScriptSession?

    /// 本次动作独占一个脚本会话。DOM 共用上下文，旧式命名函数每次调用有自己的上下文。
    func run(
        config: XBSActionConfig,
        source: XBSSource,
        params: XBSParserParams,
        js: XBSJSRunning,
        pageLimit: Int? = nil,
        usesKeywordPrefilter: Bool = true
    ) async throws -> XBSActionOutput {
        let outcome = try await runOutcome(
            config: config,
            source: source,
            params: params,
            js: js,
            pageLimit: pageLimit,
            usesKeywordPrefilter: usesKeywordPrefilter
        )
        if let output = outcome.output {
            return output
        }
        throw XBSActionError.invalidResponse(outcome.invalidResponseReason ?? "没有返回数据")
    }

    /// 跑完一个动作并保留列表校验失败时的诊断快照；真实请求/脚本错误仍直接抛出。
    func runOutcome(
        config: XBSActionConfig,
        source: XBSSource,
        params: XBSParserParams,
        js: XBSJSRunning,
        pageLimit: Int? = nil,
        usesKeywordPrefilter: Bool = true
    ) async throws -> XBSActionOutcome {
        try await runOutcome(
            config: config,
            source: source,
            params: params,
            js: js,
            pageLimit: pageLimit,
            usesKeywordPrefilter: usesKeywordPrefilter,
            allowsStaleCacheRecovery: true
        )
    }

    private func runOutcome(
        config: XBSActionConfig,
        source: XBSSource,
        params: XBSParserParams,
        js: XBSJSRunning,
        pageLimit: Int? = nil,
        usesKeywordPrefilter: Bool = true,
        allowsStaleCacheRecovery: Bool
    ) async throws -> XBSActionOutcome {
        let outcome = try await fetchPagesWithAttempt(config: config, source: source, params: params, js: js, pageLimit: pageLimit)
        let snapshot = XBSActionDiagnosticSnapshot(
            finalURL: outcome.finalURL,
            pages: outcome.pages,
            rawListNodes: outcome.diagnostics.rawListNodes,
            firstFieldError: outcome.diagnostics.firstFieldError,
            lastResponseText: outcome.lastAttempt.flatMap(Self.decodedText(from:)),
            statusCode: outcome.lastAttempt?.fetched.statusCode,
            stoppedAtPageLimit: outcome.stoppedAtPageLimit
        )
        do {
            let matchKeyword = (usesKeywordPrefilter && XBSSearchKeywordFilter.isEnabled) ? params.keyWord : nil
            let value = try XBSActionFormatter.finish(outcome.value, config: config, source: source, keyWord: matchKeyword)
            let output = XBSActionOutput(
                value: value,
                finalURL: outcome.finalURL,
                pages: outcome.pages,
                rawListNodes: snapshot.rawListNodes,
                firstFieldError: snapshot.firstFieldError,
                lastResponseText: snapshot.lastResponseText
            )
            return XBSActionOutcome(output: output, diagnostics: snapshot, invalidResponseReason: nil)
        } catch let error as XBSActionError {
            if let attempt = outcome.lastAttempt {
                // 解析结果不符合要求（如正文为空、列表为空）时立即淘汰磁盘缓存，避免异常页或空壳长期毒化缓存。
                transport.invalidateCache(for: attempt.request, cookieOwnerKey: cookieOwnerKey)
                if let failure = Self.detectAccessFailure(attempt: attempt, source: source) {
                    throw ReaderError.sourceAccessDenied(failure)
                }
                // 命中历史脏缓存导致校验失败且允许联网时，清缓存后自动绕过读取重拉一次完成自愈。
                if allowsStaleCacheRecovery,
                   attempt.fetched.isFromCache,
                   attempt.request.cachePolicy != .cacheOnly {
                    return try await XBSRequestCacheContext.withBypassRead {
                        try await self.runOutcome(
                            config: config,
                            source: source,
                            params: params,
                            js: js,
                            pageLimit: pageLimit,
                            usesKeywordPrefilter: usesKeywordPrefilter,
                            allowsStaleCacheRecovery: false
                        )
                    }
                }
            }
            if case .invalidResponse(let reason) = error {
                return XBSActionOutcome(output: nil, diagnostics: snapshot, invalidResponseReason: reason)
            }
            throw error
        }
    }

    /// 请求并解析所有页，返回合并后的结果（尚未清洗、校验）。
    func fetchPages(
        config: XBSActionConfig,
        source: XBSSource,
        params initial: XBSParserParams,
        js: XBSJSRunning,
        pageLimit: Int? = nil
    ) async throws -> (value: Any?, finalURL: String?, pages: Int) {
        let outcome = try await fetchPagesWithAttempt(
            config: config,
            source: source,
            params: initial,
            js: js,
            pageLimit: pageLimit
        )
        return (outcome.value, outcome.finalURL, outcome.pages)
    }

    private func fetchPagesWithAttempt(
        config: XBSActionConfig,
        source: XBSSource,
        params initial: XBSParserParams,
        js: XBSJSRunning,
        pageLimit: Int? = nil
    ) async throws -> (
        value: Any?,
        finalURL: String?,
        pages: Int,
        lastAttempt: NetworkAttempt?,
        diagnostics: XBSParseDiagnosticsRecorder,
        stoppedAtPageLimit: Bool
    ) {
        let scriptConfig = XBSRequestBuilder.scriptConfig(config, source: source)
        let diagnostics = XBSParseDiagnosticsRecorder()
        let maximumPages = max(1, pageLimit ?? 100)
        var params = initial
        // 首页页码缺省为 1（§7.4.2），脚本里的 `params.pageIndex` 不能是 undefined。
        if params.pageIndex == nil { params.pageIndex = 1 }
        var merged: Any?
        var previousPage: [String: Any]?
        var requestURLs = params.extra["requestUrls"] as? [String] ?? []
        params.extra["requestUrls"] = requestURLs
        var pagesFetched = 0
        var finalURL: String?
        var lastAttempt: NetworkAttempt?

        while true {
            try Task.checkCancellation()
            anonymousSession?.reset()
            guard let prepared = try await pageStep(config: config, source: source, params: &params, js: js,
                                                    requestURLs: &requestURLs) else {
                // `#` 哨兵：已有的页就是结果。第一页就遇到说明调用方给的上一页本身就是尾页。
                return (merged, finalURL, pagesFetched, lastAttempt, diagnostics, false)
            }
            let response: Any
            switch prepared {
            case .respond(let value):
                if config.usesLegacyJavaScript {
                    // 原版直接交给 queryConfigFinish:。即使有 autoRequestMore，也不会进入网络分页。
                    return (value, finalURL, pagesFetched + 1, lastAttempt, diagnostics, false)
                }
                response = value
            case .network(let attempt):
                let request = attempt.request
                let fetched = attempt.fetched
                lastAttempt = attempt
                if fetched.requiresIsolatedNoticeFormatter {
                    let notice = await XBSRestrictedRefusalFormatter.format(
                        config: config, body: fetched.data, headers: fetched.responseHeaders ?? [:],
                        pageIndex: params.pageIndex, offset: params.offset, responseFormatType: request.responseFormatType
                    )
                    try Task.checkCancellation()
                    if let notice, Self.isTerminalNoticeText(notice.renderedText) {
                        return (notice.renderedText, fetched.finalURL, pagesFetched + 1, attempt, diagnostics, false)
                    }
                    if let failure = Self.detectAccessFailure(attempt: attempt, source: source) {
                        throw ReaderError.sourceAccessDenied(failure)
                    }
                    throw XBSTransportError.httpStatus(401)
                }
                var decoding = request
                if fetched.isWebViewText { decoding.responseEncode = 0 }
                do {
                    response = try XBSResponseProcessor.process(fetched.data, request: decoding, fileRoot: fileRoot)
                    anonymousSession?.received(fetched, request: request, output: response)
                } catch {
                    let failure = Self.detectAccessFailure(attempt: attempt, source: source)
                    if fetched.isFromCache || failure != nil {
                        transport.invalidateCache(for: attempt.request, cookieOwnerKey: cookieOwnerKey)
                    }
                    if let failure {
                        throw ReaderError.sourceAccessDenied(failure)
                    }
                    throw error
                }
                if config.actionID == .chapterContent,
                   let failure = Self.qingtianGuestLimit(response, finalURL: fetched.finalURL) {
                    transport.invalidateCache(for: request, cookieOwnerKey: cookieOwnerKey)
                    throw ReaderError.sourceAccessDenied(failure)
                }
                params.extra["responseUrl"] = fetched.finalURL
                params.extra["responseHeaders"] = fetched.responseHeaders
                finalURL = fetched.finalURL
            }
            pagesFetched += 1

            let context = XBSRuleContext(
                actionID: config.actionID.rawValue,
                config: scriptConfig,
                params: params.dictionary,
                removeHtmlRegex: source.removeHtmlRegex,
                js: js,
                diagnostics: diagnostics
            )
            let parsed: Any?
            do {
                parsed = try XBSResponseParser.parse(response, config: config, context: context)
            } catch {
                if let attempt = lastAttempt {
                    let failure = Self.detectAccessFailure(attempt: attempt, source: source)
                    if attempt.fetched.isFromCache || error is XBSActionError || failure != nil {
                        transport.invalidateCache(for: attempt.request, cookieOwnerKey: cookieOwnerKey)
                    }
                    if let failure {
                        throw ReaderError.sourceAccessDenied(failure)
                    }
                }
                throw error
            }
            // `checkParserResponse:`（0x10008a094）：带 `error` 或 `success` 为假的结果算解析失败。
            // 若底层返回的是鉴权失败信封或跳转到登录页，直接抛出访问拒绝信号供上层触发登录与重跑。
            if Self.reportsParserFailure(parsed) {
                if let errorText = (parsed as? [String: Any])?["error"].map(XBSRuleEvaluator.stringValue) {
                    diagnostics.recordFieldError(ruleKey: "parser", message: errorText)
                }
                if let attempt = lastAttempt,
                   let failure = Self.detectAccessFailure(attempt: attempt, source: source) {
                    transport.invalidateCache(for: attempt.request, cookieOwnerKey: cookieOwnerKey)
                    throw ReaderError.sourceAccessDenied(failure)
                }
                return (merged, finalURL, pagesFetched, lastAttempt, diagnostics, false)
            }
            let result = config.actionID == .chapterContent
                ? XBSMediaContent.chapterPage(parsed, type: source.sourceType) : parsed
            guard let page = result as? [String: Any] else {
                // JSParser 的最后一组漫画可直接返回换行地址，不能遗漏前面已取到的页。
                if config.actionID == .chapterContent, source.sourceType == "comic", !config.usesLegacyJavaScript,
                   let earlier = merged as? [String: Any], let text = result as? String, !text.isEmpty {
                    let combined = Self.merge(["content": text], into: earlier)
                    return (combined, finalURL, pagesFetched, lastAttempt, diagnostics, false)
                }
                // 旧式正文可先返回请求下一步的字典，最后一包直接返回正文字符串。
                let completed = config.usesLegacyJavaScript ? parsed : (merged ?? parsed)
                return (completed, finalURL, pagesFetched, lastAttempt, diagnostics, false)
            }
            let combined = Self.merge(page, into: merged as? [String: Any])
            merged = combined

            guard XBSValue.bool(page["autoRequestMore"]) else { break }
            if let previousPage, NSDictionary(dictionary: previousPage).isEqual(to: page) { break }
            // 0x100088ba4：有 `more` 就只看它——为真直接翻下一页，不再看 total / maxPage；为假停。
            let more = page["more"].flatMap { $0 is NSNull ? nil : XBSValue.bool($0) }
            if more == false { break }
            let count = (combined["list"] as? [Any])?.count ?? 0
            let pageIndex = params.pageIndex ?? 1
            if more == nil {
                if let total = XBSValue.double(page["total"]), total >= 1, Double(count) >= total { break }
                // 只看这一页的结果（parse1 已经按 `moreKeys.maxPage` 填好；JSParser 不带回来就按 50 页封顶）。
                let maxPage = XBSValue.double(page["maxPage"]) ?? 0
                if maxPage >= 1 ? Double(pageIndex) >= maxPage : pageIndex > 50 { break }
            }
            if pagesFetched >= maximumPages {
                return (merged, finalURL, pagesFetched, lastAttempt, diagnostics, true)
            }
            guard pageIndex < Int.max else { break }

            // A public refusal can be parsed once. Before actually scheduling another request,
            // hand control back to access recovery rather than following a link from a 401.
            if let attempt = lastAttempt, attempt.fetched.statusCode == 401,
               let failure = Self.detectAccessFailure(attempt: attempt, source: source) {
                throw ReaderError.sourceAccessDenied(failure)
            }
            params.pageIndex = pageIndex + 1
            params.offset = count
            params.lastResponse = page
            previousPage = page
        }
        return (merged, finalURL, pagesFetched, lastAttempt, diagnostics, false)
    }

    /// 2.56.1 重试时再次运行请求脚本；脚本可以依据失败地址历史改用另一个入口。
    private func pageStep(config: XBSActionConfig, source: XBSSource, params: inout XBSParserParams,
                          js: XBSJSRunning, requestURLs: inout [String]) async throws -> PageStep? {
        var attempts = 0
        var limit = 1
        var lastError: String?
        while true {
            try Task.checkCancellation()
            guard let step = try XBSRequestBuilder.prepare(config: config, source: source, params: params, js: js) else { return nil }
            switch step {
            case .respond(let value):
                return .respond(value)
            case .fetch(let request):
                if attempts == 0 { limit = request.tryCount }
                attempts += 1
                requestURLs.append(request.url)
                params.extra["requestUrls"] = requestURLs
                var once = request
                once.tryCount = 1
                var publicDenial: (body: Data, headers: [String: String])?
                do {
                    let login = source.loginDescriptor
                    let hasResponseScript = config.usesLegacyJavaScript
                        ? config.rule("responseFunction") != nil && config.rule("responseJavascript") != nil
                        : config.jsParser != nil && !XBSResponseParser.hasFieldRules(config)
                    let mayFormat = config.actionID == .chapterContent && source.sourceType == "text" && hasResponseScript
                        && source.loginUrl == nil && once.responseDecryptType == nil
                        && ["json", "text", "string", ""].contains(once.responseFormatType ?? "")
                    let capture: ((Data, [String: String]) -> Void)? = mayFormat ? { publicDenial = ($0, $1) } : nil
                    var fetched = try await transport.fetch(once, cookieOwnerKey: cookieOwnerKey,
                                                            includeResponseHeaders: true, sourceOrigin: source.sourceUrl,
                                                            allowsAnonymousPublicRefusal: source.loginUrl == nil || login != nil,
                                                            declaredLogin: login,
                                                            onPublicBodyDenied: capture,
                                                            permitsPublicVerificationNotice: mayFormat && requestURLs.count == 1)
                    fetched.requestCount = attempts
                    fetched.lastNetworkError = lastError
                    return .network(NetworkAttempt(request: request, fetched: fetched))
                } catch {
                    if let publicDenial, let denial = error as? ReaderError, case .sourceAccessDenied(var failure) = denial {
                        failure.xbsRefusalFormat = await XBSRestrictedRefusalFormatter.format(
                            config: config, body: publicDenial.body, headers: publicDenial.headers,
                            pageIndex: params.pageIndex, offset: params.offset, responseFormatType: request.responseFormatType
                        )
                        try Task.checkCancellation()
                        throw ReaderError.sourceAccessDenied(failure)
                    }
                    if error is CancellationError || request.webView != nil || attempts >= limit { throw error }
                    if let unavailable = error as? XBSTransportError, !unavailable.allowsRetry { throw error }
                    if let denial = error as? ReaderError, case .sourceAccessDenied = denial { throw error }
                    lastError = (error as? XBSTransportError)?.failureReason ?? error.localizedDescription
                }
            }
        }
    }

    private static func decodedText(from attempt: NetworkAttempt) -> String? {
        var decodingRequest = attempt.request
        if attempt.fetched.isWebViewText { decodingRequest.responseEncode = 0 }
        return XBSTransport.decodedText(from: attempt.fetched.data, request: decodingRequest)
    }

    private static func isTerminalNoticeText(_ text: String) -> Bool {
        let forbidden = #"[\\/<>]|(?:^|\s)[a-z][a-z0-9+.-]*:|\b[a-z0-9_-]+\.(?:[a-z]{2,12})\b"#
        return text.range(of: forbidden, options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// 晴天把访客限额提示同时放进 msg 和 content，HTTP 200 仍能通过正文规则。
    /// 核对响应地址和错误信封，避免把小说中提到登录的段落当成账号失效。
    private static func qingtianGuestLimit(_ response: Any, finalURL: String) -> SourceAccessFailure? {
        guard let object = response as? [String: Any], object["code"] as? Int == -1,
              let message = object["msg"] as? String, object["content"] as? String == message,
              message.hasPrefix("您今日免登录访问次数已达上限"),
              message.hasSuffix("继续阅读请登录后刷新页面。"),
              let url = URL(string: finalURL), url.path == "/content",
              let host = url.host?.lowercased(), host == "qingtian618.com" || host.hasSuffix(".qingtian618.com")
        else { return nil }
        return SourceAccessFailure(kind: .authentication, statusCode: 401, message: "晴天的免登录阅读次数已用完，请登录书源后重试。")
    }

    private static func detectAccessFailure(attempt: NetworkAttempt, source: XBSSource) -> SourceAccessFailure? {
        let text = decodedText(from: attempt)
        let response = LoadedResponse(
            finalURL: attempt.fetched.finalURL,
            statusCode: attempt.fetched.statusCode,
            headers: [:],
            rawData: attempt.fetched.data,
            text: text,
            runtimeEngine: attempt.fetched.isWebViewText ? .webView : .http
        )
        if let envelopeFailure = SourceAccessFailure.contentFailure(response: response) {
            return envelopeFailure
        }
        if isLoginRedirect(
            requestedURL: attempt.request.url,
            finalURL: attempt.fetched.finalURL,
            source: source,
            responseFormatType: attempt.request.responseFormatType,
            text: text
        ) {
            return SourceAccessFailure(
                kind: .authentication,
                statusCode: 401,
                message: "请求已跳转至登录页，请重新登录后重试。"
            )
        }
        return nil
    }

    private static func isLoginRedirect(
        requestedURL: String,
        finalURL: String,
        source: XBSSource,
        responseFormatType: String?,
        text: String?
    ) -> Bool {
        guard let reqURL = URL(string: requestedURL),
              let destURL = URL(string: finalURL),
              let destHost = destURL.host?.lowercased(), !destHost.isEmpty,
              ["http", "https"].contains(destURL.scheme?.lowercased() ?? "") else {
            return false
        }
        let reqPath = normalizedPath(reqURL)
        let destPath = normalizedPath(destURL)
        if let configuredRaw = source.loginDescriptor?.url,
           let baseURL = URL(string: source.sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)),
           let configuredURL = URL(string: configuredRaw, relativeTo: baseURL)?.standardized,
           let configuredHost = configuredURL.host?.lowercased() {
            let configuredPath = normalizedPath(configuredURL)
            if destHost == configuredHost,
               destPath == configuredPath,
               reqPath != configuredPath {
                return true
            }
        }
        let hostChanged = destHost != (reqURL.host?.lowercased() ?? "")
        let pathChanged = destPath != reqPath
        guard hostChanged || pathChanged else { return false }
        let loginPaths = ["/login", "/signin", "/user/login", "/auth/login", "/passport/login", "/account/login"]
        let isCommonLoginPath = loginPaths.contains { destPath == $0 || destPath.hasSuffix($0) }
        let requestedWasLogin = loginPaths.contains { reqPath == $0 || reqPath.hasSuffix($0) }
        guard isCommonLoginPath, !requestedWasLogin else { return false }
        if responseFormatType == "json" { return true }
        let lowerHTML = text?.lowercased() ?? ""
        return lowerHTML.contains("<form") || lowerHTML.contains("type=\"password\"") || lowerHTML.contains("type='password'")
    }

    private static func normalizedPath(_ url: URL) -> String {
        let trimmed = url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "/" + trimmed
    }

    static func reportsParserFailure(_ parsed: Any?) -> Bool {
        guard let dict = parsed as? [String: Any] else { return false }
        if dict["error"] != nil { return true }
        if let success = dict["success"] { return !XBSValue.bool(success) }
        return false
    }

    /// 列表追加，正文以换行相接（不是直接拼接，§7.4.1），其余键取本页。
    static func merge(_ page: [String: Any], into previous: [String: Any]?) -> [String: Any] {
        guard let previous else { return page }
        var combined = page
        if let earlier = previous["list"] as? [Any], let current = page["list"] as? [Any] {
            combined["list"] = earlier + current
        }
        if let earlier = previous["content"] as? String, let current = page["content"] as? String {
            combined["content"] = earlier + "\n" + current
        }
        return combined
    }
}
