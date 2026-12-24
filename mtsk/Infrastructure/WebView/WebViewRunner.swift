//
//  WebViewRunner.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation
#if canImport(WebKit)
import WebKit
#endif

enum BackstageWebViewMode: Equatable, Sendable {
    case html
    case sniffer

    init(sourceRegex: String?, overrideURLRegex: String?) {
        let hasSourceRegex = sourceRegex?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasOverrideRegex = overrideURLRegex?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        self = hasSourceRegex || hasOverrideRegex ? .sniffer : .html
    }
}

struct WebViewTimingPolicy: Sendable, Equatable {
    let overallTimeout: TimeInterval
    let initialDelay: TimeInterval
    let retryDelay: TimeInterval
    let normalRetryLimit: Int

    static let legado = WebViewTimingPolicy(
        overallTimeout: 60,
        initialDelay: 1,
        retryDelay: 1,
        normalRetryLimit: 30
    )
}

enum WebViewRunnerDiagnosticPhase: String, Sendable {
    case requestStarted
    case requestEnded
    case webViewReady
    case cookieSyncStarted
    case cookieSyncFinished
    case navigationLoadStarted
    case navigationCommitted
    case navigationFinished
    case navigationFailed
    case provisionalNavigationFailed
    case navigationWaitStarted
    case navigationWaitFinished
    case snifferWaitStarted
    case snifferWaitFinished
    case snifferJavaScriptScheduled
    case snifferJavaScriptDelayStarted
    case snifferJavaScriptDelayFinished
    case snifferJavaScriptStarted
    case snifferJavaScriptFinished
    case performanceResourceScanStarted
    case performanceResourceScanFinished
    case resourceObserved
    case pageJavaScriptDelayStarted
    case pageJavaScriptDelayFinished
    case pageJavaScriptStarted
    case pageJavaScriptFinished
    case overallTimeout
}

struct WebViewRunnerDiagnosticEvent: Sendable {
    let timestampNanos: UInt64
    let requestID: String
    let mode: BackstageWebViewMode
    let phase: WebViewRunnerDiagnosticPhase
    let attempt: Int?
    let value: Int?
}

protocol WebViewRunnerDiagnosticObserver: AnyObject, Sendable {
    func recordEvent(_ event: WebViewRunnerDiagnosticEvent)
}

enum WebViewJavaScriptResultNormalizer {
    static func shouldRetry(_ value: Any?) -> Bool {
        value == nil || value is NSNull
    }

    static func text(from value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        if let number = value as? NSNumber {
            if String(cString: number.objCType) == "c" {
                return number.boolValue ? "true" : "false"
            }
            return jsonText(from: number) ?? number.stringValue
        }
        if let string = value as? String {
            return string
        }
        if let bool = value as? Bool {
            return bool ? "true" : "false"
        }
        if value is NSArray || value is NSDictionary || value is [Any] || value is [String: Any] {
            return JSONSafeValue.string(from: value) ?? ""
        }
        return String(describing: value)
    }

    private static func jsonText(from number: NSNumber) -> String? {
        guard let json = JSONSafeValue.string(from: [number]),
              json.count >= 2 else {
            return nil
        }
        return String(json.dropFirst().dropLast())
    }
}

enum WebViewSourceRegexMatcher {
    static func matches(_ url: String, regex: NSRegularExpression) -> Bool {
        let range = NSRange(location: 0, length: (url as NSString).length)
        guard let match = regex.firstMatch(in: url, range: range) else {
            return false
        }
        return match.range == range
    }

    static func matchedResponse(sourceURL: URL, backstageURL: URL) -> LoadedResponse {
        let sourceText = sourceURL.absoluteString
        return LoadedResponse(
            finalURL: backstageURL.absoluteString,
            statusCode: nil,
            headers: [:],
            rawData: Data(sourceText.utf8),
            text: sourceText,
            runtimeEngine: .webView
        )
    }
}

/// 一次 `WebViewRunner.load` 的取消桥：请求建立之前就被取消也不会丢失信号。
@MainActor
final class WebViewCancellationBridge {
    private var teardown: (() -> Void)?
    private var isCancelled = false

    /// 请求已经有 webView / delegate 可拆了。若取消先到，立刻执行。
    func arm(_ teardown: @escaping () -> Void) {
        if isCancelled {
            teardown()
            return
        }
        self.teardown = teardown
    }

    /// 请求正常结束，不要再拆一次。
    func disarm() {
        teardown = nil
    }

    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        let teardown = self.teardown
        self.teardown = nil
        teardown?()
    }
}

@MainActor
final class WebViewRunner: NSObject {
    private let environment: AppEnvironment
    private let logger: AppLogger
    private let cookieManager: CookieManager
    private let resourceSession: URLSession
    private let timingPolicy: WebViewTimingPolicy
    /// Each source's WebKit store, and the per-source pool of idle WebViews.
    let dataStores: SourceWebsiteDataStoreProvider
    weak var diagnosticObserver: (any WebViewRunnerDiagnosticObserver)?

    init(
        environment: AppEnvironment,
        logger: AppLogger,
        cookieManager: CookieManager = .shared,
        resourceSession: URLSession = .shared,
        timingPolicy: WebViewTimingPolicy = .legado,
        dataStores: SourceWebsiteDataStoreProvider? = nil
    ) {
        self.environment = environment
        self.logger = logger
        self.cookieManager = cookieManager
        self.resourceSession = resourceSession
        self.timingPolicy = timingPolicy
        self.dataStores = dataStores ?? .shared
    }

    /// 把调用方的任务取消递进 WKWebView。
    ///
    /// `NavigationDelegate` 的几个续体都是裸的 `withCheckedThrowingContinuation`，
    /// 取消标记本身不会让它们提前恢复：单源搜索超时（约 20s）调用 `work.cancel()` 之后，
    /// 请求仍然会跑满 `timingPolicy.overallTimeout`（60s）。而准入名额是在
    /// `SourcePipelineAdmission.withPermit` 的 `defer` 里归还的，于是名额被多扣 40 秒，
    /// 漏进下一轮搜索。模拟器实测：搜索结束 36 秒后 `青豆小说网` / `要撸小说`
    /// 仍持有名额，`held 60.3s` / `held 60.6s`。
    func load(_ request: RequestDescriptor) async throws -> LoadedResponse {
        let cancellation = WebViewCancellationBridge()
        return try await withTaskCancellationHandler {
            try await performLoad(request, cancellation: cancellation)
        } onCancel: {
            Task { @MainActor in cancellation.cancel() }
        }
    }

    private func performLoad(
        _ request: RequestDescriptor,
        cancellation: WebViewCancellationBridge
    ) async throws -> LoadedResponse {
        let diagnosticRequestID = UUID().uuidString
        let diagnosticMode = BackstageWebViewMode(
            sourceRegex: request.sourceRegex,
            overrideURLRegex: request.overrideURLRegex
        )
        recordDiagnostic(.requestStarted, requestID: diagnosticRequestID, mode: diagnosticMode)
        defer { recordDiagnostic(.requestEnded, requestID: diagnosticRequestID, mode: diagnosticMode) }
        #if canImport(WebKit)
        let targetURL = try buildURL(for: request)
        let allowsCredentials = SourceCredentialPolicy.allowsCredentialAccess(
            to: targetURL,
            request: request,
            environment: environment,
            cookieManager: cookieManager
        )
        let mode = diagnosticMode
        let delegate = NavigationDelegate(
            skipURLs: request.webViewSkipUrls,
            skipUnless: request.webViewSkipUrlsUnless,
            finishOnCommit: request.webViewFinishOnCommit,
            sourceRegex: request.sourceRegex,
            overrideURLRegex: request.overrideURLRegex,
            diagnosticEventHandler: { [weak self] phase, value in
                self?.recordDiagnostic(
                    phase,
                    requestID: diagnosticRequestID,
                    mode: mode,
                    value: value
                )
            }
        )
        let configuration = WKWebViewConfiguration()
        if mode == .sniffer {
            configuration.userContentController.addUserScript(
                WKUserScript(
                    source: WebViewResourceReporter.script,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: false
                )
            )
            configuration.userContentController.add(delegate, name: WebViewResourceReporter.messageName)
        }
        configuration.websiteDataStore = websiteDataStore(for: request, allowsCredentials: allowsCredentials)
        let poolKey = webViewPoolKey(for: request, allowsCredentials: allowsCredentials, mode: mode)
        let webView = poolKey.map { dataStores.pool.acquire(key: $0, configuration: configuration) }
            ?? WKWebView(frame: .zero, configuration: configuration)
        recordDiagnostic(.webViewReady, requestID: diagnosticRequestID, mode: mode)
        webView.customUserAgent = request.headers["User-Agent"]
            ?? defaultUserAgent(for: targetURL)
        webView.navigationDelegate = delegate
        delegate.setPageFinishedHandler { [weak self, weak webView] pageURL in
            guard let self, let webView, !request.forbidCookie else { return }
            let pageURL = pageURL ?? webView.url ?? targetURL
            let cookieURLs = self.credentialEligibleCookieURLs([pageURL], request: request)
            guard !cookieURLs.isEmpty else { return }
            await self.storeCookiesFromWebView(
                for: cookieURLs,
                webView: webView,
                dataStore: webView.configuration.websiteDataStore,
                owner: request.cookieOwner
            )
        }
        let timeoutSeconds = timingPolicy.overallTimeout
        let timeoutTask = Task { @MainActor [weak webView, weak delegate] in
            do {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            } catch {
                return
            }
            guard let webView, let delegate else { return }
            self.recordDiagnostic(.overallTimeout, requestID: diagnosticRequestID, mode: mode)
            delegate.cancel(
                webView: webView,
                error: ReaderError.networkFailure("WebView 请求超时（\(timeoutSeconds)s）")
            )
        }
        // 取消和超时共用同一条拆除路径（`delegate.cancel` 会把续体用错误恢复）。
        cancellation.arm { [weak webView, weak delegate] in
            guard let webView, let delegate else { return }
            delegate.cancel(webView: webView, error: CancellationError())
        }
        defer {
            cancellation.disarm()
            timeoutTask.cancel()
            if let poolKey {
                dataStores.pool.release(webView, key: poolKey)
            } else {
                webView.stopLoading()
                webView.navigationDelegate = nil
                webView.uiDelegate = nil
            }
        }

        var urlRequest = URLRequest(url: targetURL)
        // BackstageWebView has its own fixed 60-second contract; do not reuse
        // the ordinary HTTP request timeout here.
        urlRequest.timeoutInterval = timeoutSeconds
        urlRequest.httpMethod = request.method.rawValue
        if request.forbidCache {
            urlRequest.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        }

        var headers = defaultHeaders(for: targetURL)
        request.headers.forEach { headers[$0] = $1 }
        removeInternalCookieJarHeader(from: &headers)
        headers = SourceCredentialPolicy.sanitizedHeaders(
            headers,
            for: request,
            targetURL: targetURL,
            environment: environment,
            cookieManager: cookieManager
        )
        headers.forEach { urlRequest.setValue($1, forHTTPHeaderField: $0) }
        if allowsCredentials {
            cookieManager.jar(for: request.cookieOwner).applyCookies(to: &urlRequest, for: targetURL)
            try await measureDiagnosticInterval(
                .cookieSyncStarted,
                .cookieSyncFinished,
                requestID: diagnosticRequestID,
                mode: mode
            ) {
                await self.syncCookiesToWebViewStore(
                    for: targetURL,
                    dataStore: webView.configuration.websiteDataStore,
                    owner: request.cookieOwner
                )
            }
        }

        if request.method == .post {
            if let body = request.bodyData {
                urlRequest.httpBody = body
            } else if !request.bodyParams.isEmpty {
                let encodedBody = percentEncoded(request.bodyParams)
                urlRequest.httpBody = encodedBody.data(using: .utf8)
            }
            if urlRequest.value(forHTTPHeaderField: "Content-Type") == nil {
                urlRequest.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            }
        }

        delegate.attach(webView: webView)
        if mode == .sniffer {
            delegate.configureSniffer(
                javascript: request.webViewJs,
                delay: max(request.webViewJsDelay, 0),
                timingPolicy: timingPolicy
            )
        }

        if let html = request.webViewHTML, !html.isEmpty {
            if mode == .html {
                try await measureDiagnosticInterval(
                    .navigationWaitStarted,
                    .navigationWaitFinished,
                    requestID: diagnosticRequestID,
                    mode: mode
                ) {
                    try await delegate.loadHTML(html, baseURL: targetURL, in: webView, waitForNavigation: true)
                }
            } else {
                try await delegate.loadHTML(html, baseURL: targetURL, in: webView, waitForNavigation: false)
            }
        } else if mode == .sniffer {
            webView.load(urlRequest)
        } else {
            try await measureDiagnosticInterval(
                .navigationWaitStarted,
                .navigationWaitFinished,
                requestID: diagnosticRequestID,
                mode: mode
            ) {
                try await delegate.load(urlRequest, in: webView)
            }
        }

        if mode == .sniffer {
            try await measureDiagnosticInterval(
                .snifferWaitStarted,
                .snifferWaitFinished,
                requestID: diagnosticRequestID,
                mode: mode
            ) {
                try await delegate.waitForSnifferMatch()
            }
            try delegate.throwIfCancelled()
            if let overrideURL = delegate.matchedOverrideURL {
                return LoadedResponse(
                    finalURL: targetURL.absoluteString,
                    statusCode: nil,
                    headers: [:],
                    rawData: Data(overrideURL.utf8),
                    text: overrideURL,
                    runtimeEngine: .webView,
                    overrideURL: overrideURL
                )
            }
            if let sourceURL = delegate.matchedSourceURL.flatMap({ resolvedSniffedSourceURL($0, baseURL: targetURL) }) {
                if !request.forbidCookie {
                    let cookieURLs = credentialEligibleCookieURLs(
                        [webView.url ?? targetURL, sourceURL],
                        request: request
                    )
                    if !cookieURLs.isEmpty {
                        await storeCookiesFromWebView(
                            for: cookieURLs,
                            webView: webView,
                            dataStore: webView.configuration.websiteDataStore,
                            owner: request.cookieOwner
                        )
                    }
                }
                logger.log("webview sourceRegex matched \(sourceURL.absoluteString)", category: "webview")
                return WebViewSourceRegexMatcher.matchedResponse(
                    sourceURL: sourceURL,
                    backstageURL: targetURL
                )
            }
            throw ReaderError.networkFailure("WebView sniffer 未匹配到 URL")
        }

        let initialDelay = timingPolicy.initialDelay + max(request.webViewJsDelay, 0)
        try await measureDiagnosticInterval(
            .pageJavaScriptDelayStarted,
            .pageJavaScriptDelayFinished,
            requestID: diagnosticRequestID,
            mode: mode
        ) {
            try await Task.sleep(nanoseconds: UInt64(initialDelay * 1_000_000_000))
        }
        try delegate.throwIfCancelled()

        let js = request.webViewJs?.isEmpty == false ? request.webViewJs! : "document.documentElement.outerHTML"
        var evaluatedText = ""
        for attempt in 0...(timingPolicy.normalRetryLimit + 1) {
            let evaluated = try await measureDiagnosticInterval(
                .pageJavaScriptStarted,
                .pageJavaScriptFinished,
                requestID: diagnosticRequestID,
                mode: mode,
                attempt: attempt
            ) {
                try await delegate.evaluate(script: js, in: webView)
            }
            evaluatedText = WebViewJavaScriptResultNormalizer.text(from: evaluated)
            guard WebViewJavaScriptResultNormalizer.shouldRetry(evaluated) else {
                break
            }
            // Android retries only when evaluateJavascript returns null/undefined.
            // A JavaScript string such as "", "   ", or "null" is a successful result.
            if attempt > timingPolicy.normalRetryLimit {
                throw ReaderError.jsTimeout("js执行超时")
            }
            try await Task.sleep(nanoseconds: UInt64(timingPolicy.retryDelay * 1_000_000_000))
            try delegate.throwIfCancelled()
        }

        logger.log("webview loaded \(request.url)", category: "webview")
        return LoadedResponse(
            finalURL: webView.url?.absoluteString ?? request.url,
            statusCode: nil,
            headers: [:],
            rawData: Data(evaluatedText.utf8),
            text: evaluatedText,
            runtimeEngine: .webView,
            overrideURL: nil
        )
        #else
        throw ReaderError.webViewUnavailable
        #endif
    }

    private func recordDiagnostic(
        _ phase: WebViewRunnerDiagnosticPhase,
        requestID: String,
        mode: BackstageWebViewMode,
        attempt: Int? = nil,
        value: Int? = nil
    ) {
        guard let diagnosticObserver else { return }
        diagnosticObserver.recordEvent(
            WebViewRunnerDiagnosticEvent(
                timestampNanos: DispatchTime.now().uptimeNanoseconds,
                requestID: requestID,
                mode: mode,
                phase: phase,
                attempt: attempt,
                value: value
            )
        )
    }

    private func measureDiagnosticInterval<T>(
        _ startPhase: WebViewRunnerDiagnosticPhase,
        _ endPhase: WebViewRunnerDiagnosticPhase,
        requestID: String,
        mode: BackstageWebViewMode,
        attempt: Int? = nil,
        operation: () async throws -> T
    ) async throws -> T {
        recordDiagnostic(startPhase, requestID: requestID, mode: mode, attempt: attempt)
        defer { recordDiagnostic(endPhase, requestID: requestID, mode: mode, attempt: attempt) }
        return try await operation()
    }

    private func buildURL(for request: RequestDescriptor) throws -> URL {
        guard var components = URLComponents(sourceString: request.url) else {
            throw ReaderError.networkFailure("URL 无效：\(request.url)")
        }
        if !request.queryItems.isEmpty {
            var existing = components.queryItems ?? []
            existing.append(contentsOf: request.queryItems.map { URLQueryItem(name: $0.key, value: $0.value) })
            components.queryItems = existing
        }
        guard let url = components.url else {
            throw ReaderError.networkFailure("无法构造 URL：\(request.url)")
        }
        return url
    }

    func loadSniffedSourceResource(
        sourceURL: URL,
        request: RequestDescriptor,
        refererURL: URL
    ) async throws -> LoadedResponse {
        if sourceURL.isFileURL {
            let data = try Data(contentsOf: sourceURL)
            let text = LoadedResponse.decodeText(from: data) ?? String(decoding: data, as: UTF8.self)
            return LoadedResponse(
                finalURL: sourceURL.absoluteString,
                statusCode: nil,
                headers: [:],
                rawData: data,
                text: text,
                runtimeEngine: .webView
            )
        }

        var urlRequest = URLRequest(url: sourceURL)
        urlRequest.httpMethod = HTTPMethod.get.rawValue
        urlRequest.timeoutInterval = environment.requestTimeout
        if request.forbidCache {
            urlRequest.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        }

        var headers = defaultHeaders(for: sourceURL)
        request.headers.forEach { key, value in
            guard key.caseInsensitiveCompare("Referer") != .orderedSame else { return }
            headers[key] = value
        }
        headers["Referer"] = refererURL.absoluteString
        removeInternalCookieJarHeader(from: &headers)
        headers = SourceCredentialPolicy.sanitizedHeaders(
            headers,
            for: request,
            targetURL: sourceURL,
            environment: environment,
            cookieManager: cookieManager
        )
        headers.forEach { urlRequest.setValue($1, forHTTPHeaderField: $0) }
        let allowsResourceCredentials = SourceCredentialPolicy.allowsCredentialAccess(
            to: sourceURL,
            request: request,
            environment: environment,
            cookieManager: cookieManager
        )
        if allowsResourceCredentials {
            cookieManager.jar(for: request.cookieOwner).applyCookies(to: &urlRequest, for: sourceURL)
        }

        let (data, response) = try await resourceSession.data(for: urlRequest)
        let httpResponse = response as? HTTPURLResponse
        let responseURL = httpResponse?.url ?? sourceURL
        let responseHeaders = httpResponse?.allHeaderFields.reduce(into: [String: String]()) { partial, entry in
            partial[String(describing: entry.key)] = String(describing: entry.value)
        } ?? [:]
        if SourceCredentialPolicy.allowsCredentialAccess(
            to: responseURL,
            request: request,
            environment: environment,
            cookieManager: cookieManager
        ) {
            cookieManager.jar(for: request.cookieOwner).extractAndStoreCookies(from: response, for: responseURL)
        }
        if let statusCode = httpResponse?.statusCode, !(200 ... 299).contains(statusCode) {
            throw ReaderError.networkFailure("WebView 资源请求失败（HTTP \(statusCode)）")
        }
        guard !data.isEmpty else {
            throw ReaderError.networkFailure("WebView 资源返回为空")
        }
        let text = LoadedResponse.decodeText(from: data, headers: responseHeaders)
            ?? LoadedResponse.decodeText(from: data)
            ?? String(decoding: data, as: UTF8.self)
        return LoadedResponse(
            finalURL: responseURL.absoluteString,
            statusCode: httpResponse?.statusCode,
            headers: responseHeaders,
            rawData: data,
            text: text,
            runtimeEngine: .webView
        )
    }

    private func resolvedSniffedSourceURL(_ source: String, baseURL: URL) -> URL? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: trimmed, relativeTo: baseURL)?.absoluteURL
    }

    private func defaultHeaders(for url: URL) -> [String: String] {
        var headers: [String: String] = [
            "User-Agent": defaultUserAgent(for: url),
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "zh-CN,zh-Hans;q=0.9,en;q=0.8",
            "Connection": "keep-alive"
        ]
        if let scheme = url.scheme, let host = url.host {
            headers["Referer"] = "\(scheme)://\(host)/"
        }
        return headers
    }

    private func defaultUserAgent(for url: URL?) -> String {
        HTTPUserAgent.defaultUserAgent(forHost: url?.host)
    }

    private func percentEncoded(_ parameters: [String: String]) -> String {
        parameters
            .sorted { $0.key < $1.key }
            .map { key, value in
                let encodedKey = key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? key
                let encodedValue = value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
                return "\(encodedKey)=\(encodedValue)"
            }
            .joined(separator: "&")
    }

    private func removeInternalCookieJarHeader(from headers: inout [String: String]) {
        let internalKeys = headers.keys.filter {
            $0.caseInsensitiveCompare(CookieManager.cookieJarHeader) == .orderedSame
        }
        for key in internalKeys {
            headers.removeValue(forKey: key)
        }
    }

    func credentialEligibleCookieURLs(
        _ urls: [URL],
        request: RequestDescriptor
    ) -> [URL] {
        urls.filter {
            SourceCredentialPolicy.allowsCredentialAccess(
                to: $0,
                request: request,
                environment: environment,
                cookieManager: cookieManager
            )
        }
    }

    #if canImport(WebKit)
    /// The WebKit store a backstage WebView for `request` runs in: a credentialed,
    /// cacheable request runs in its source's own store, so one source's cookies
    /// and site data never reach another source's pages or partition; anything
    /// else (and a request without a source) gets a throwaway store.
    func websiteDataStore(for request: RequestDescriptor, allowsCredentials: Bool) -> WKWebsiteDataStore {
        (allowsCredentials && !request.forbidCache)
            ? dataStores.dataStore(for: request.cookieOwner)
            : .nonPersistent()
    }

    /// Which pool an idle WebView for `request` may come from and go back to, or
    /// nil for a fresh one. Only a source's credentialed, cacheable html requests
    /// reuse WebViews, and only that source's. A sniffer request has
    /// request-specific matching state; Android creates a fresh BackstageWebView.
    func webViewPoolKey(
        for request: RequestDescriptor,
        allowsCredentials: Bool,
        mode: BackstageWebViewMode
    ) -> String? {
        guard allowsCredentials, !request.forbidCache, mode == .html,
              case .source = request.cookieOwner else {
            return nil
        }
        let key = request.cookieOwner.partitionKey
        return key.isEmpty ? nil : key
    }

    /// Puts the owner's cookies for `url` into the WebKit store, which belongs to
    /// the owner too (see `websiteDataStore(for:allowsCredentials:)`).
    func syncCookiesToWebViewStore(
        for url: URL,
        dataStore: WKWebsiteDataStore,
        owner: CookieOwner = .unscoped
    ) async {
        let cookies = cookieManager.jar(for: owner).httpCookies(for: url)
        guard !cookies.isEmpty else { return }
        let store = dataStore.httpCookieStore
        for cookie in cookies {
            await setCookie(cookie, in: store)
        }
    }

    func storeCookiesFromWebViewStore(
        for urls: [URL],
        dataStore: WKWebsiteDataStore,
        owner: CookieOwner = .unscoped
    ) async {
        let jar = cookieManager.jar(for: owner)
        for attempt in 0..<20 {
            let cookies = await allCookies(in: dataStore.httpCookieStore)
            let matchingBatches: [(URL, [HTTPCookie])] = urls.compactMap { url in
                let matching = cookies.filter { cookieMatches($0, url: url) }
                return matching.isEmpty ? nil : (url, matching)
            }
            if !matchingBatches.isEmpty {
                // 写入与持久化队列调度移出 @MainActor，避免主线程等待后台锁或持久化队列。
                await Task.detached(priority: .userInitiated) {
                    for (url, matching) in matchingBatches {
                        jar.storeCookies(matching, for: url)
                    }
                }.value
                return
            }
            if attempt == 19 {
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func storeCookiesFromWebView(
        for urls: [URL],
        webView: WKWebView,
        dataStore: WKWebsiteDataStore,
        owner: CookieOwner = .unscoped
    ) async {
        let jar = cookieManager.jar(for: owner)
        let store = dataStore.httpCookieStore
        for attempt in 0..<20 {
            let cookies = await allCookies(in: store)
            let matchingBatches: [(URL, [HTTPCookie])] = urls.compactMap { url in
                let matching = cookies.filter { cookieMatches($0, url: url) }
                return matching.isEmpty ? nil : (url, matching)
            }

            let visibleCookies = await visibleCookiePairs(in: webView, for: urls)
            let visibleEntries = visibleCookies.map { (urlString: $0.0.absoluteString, cookieString: $0.1) }
            var didStoreMatchingCookies = false
            // 一次写入、只落盘一次：逐条 setCookie 每条都把全部 Cookie 排序、转 JSON、写钥匙串。
            // 同步事务内部会执行 cookiePersistenceQueue.sync 与 Keychain IPC，必须移出 @MainActor，
            // 避免主线程同步阻塞于后台持久化队列引发看门狗强杀（0x8BADF00D）。
            if !matchingBatches.isEmpty || !visibleEntries.isEmpty {
                didStoreMatchingCookies = await Task.detached(priority: .userInitiated) {
                    var stored = false
                    for (url, matching) in matchingBatches {
                        jar.storeCookies(matching, for: url)
                        stored = true
                    }
                    if !visibleEntries.isEmpty, jar.setCookies(visibleEntries) {
                        stored = true
                    }
                    return stored
                }.value
            }

            if didStoreMatchingCookies || attempt == 19 {
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func visibleCookiePairs(
        in webView: WKWebView,
        for urls: [URL]
    ) async -> [(URL, String)] {
        guard let cookieString = await evaluateVisibleCookieString(in: webView) else {
            return []
        }
        guard !cookieString.isEmpty else { return [] }
        return urls.flatMap { url in
            cookieString
                .split(separator: ";")
                .compactMap { pair -> (URL, String)? in
                    let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    guard parts.count == 2 else { return nil }
                    let name = String(parts[0]).trimmingCharacters(in: .whitespaces)
                    let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
                    guard !name.isEmpty else { return nil }
                    return (url, "\(name)=\(value)")
                }
        }
    }

    private func evaluateVisibleCookieString(in webView: WKWebView) async -> String? {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript("document.cookie") { value, _ in
                continuation.resume(returning: value as? String)
            }
        }
    }

    private func cookieMatches(_ cookie: HTTPCookie, url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        return host == domain || host.hasSuffix(".\(domain)")
    }

    private func setCookie(_ cookie: HTTPCookie, in store: WKHTTPCookieStore) async {
        await withCheckedContinuation { continuation in
            store.setCookie(cookie) {
                continuation.resume()
            }
        }
    }

    private func allCookies(in store: WKHTTPCookieStore) async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            store.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }
    #endif
}

#if canImport(WebKit)
/// Idle backstage WebViews, kept per source. A WebView's website data store is
/// fixed when it is created, so handing one source's WebView to another would
/// share the store; each idle WebView remembers its source's partition key and
/// only goes back to that source.
@MainActor
final class WebViewPool {
    enum ReusePolicy {
        case mostRecentlyReleased
        case oldestAfterBlankNavigation
    }

    private let maxIdle: Int
    private let reusePolicy: ReusePolicy
    /// Oldest first; the cap is shared by every source.
    private var idle: [(key: String, webView: WKWebView)] = []
    /// A source can sign out while a page is loading. An evicted loan never returns to the pool.
    private let inUse = NSMapTable<WKWebView, NSString>.weakToStrongObjects()

    init(maxIdle: Int, reusePolicy: ReusePolicy = .mostRecentlyReleased) {
        self.maxIdle = max(0, maxIdle)
        self.reusePolicy = reusePolicy
    }

    var idleCount: Int { idle.count }

    func idleCount(forKey key: String) -> Int {
        idle.filter { $0.key == key }.count
    }

    func acquire(key: String, configuration: WKWebViewConfiguration) -> WKWebView {
        let index: Int?
        switch reusePolicy {
        case .mostRecentlyReleased:
            index = idle.lastIndex { $0.key == key }
        case .oldestAfterBlankNavigation:
            // A continuation may request the next page while its previous browsing context
            // is still closing. Reuse the oldest available context for this owner.
            let available = idle.firstIndex(where: { $0.key == key }).flatMap { oldest -> Int? in
                let view = idle[oldest].webView
                // If another context has since returned, the oldest document's callback
                // has ended. Its blank navigation may be throttled offscreen and can stop.
                let anotherReturned = idle[(oldest + 1)...].contains { $0.key == key }
                return anotherReturned || (!view.isLoading && view.url?.absoluteString == "about:blank") ? oldest : nil
            }
            if available == nil, inUse.count + idle.count >= maxIdle, !idle.isEmpty {
                // A full pool can cancel an outstanding blank navigation. Other owners'
                // views can be discarded, but their browsing contexts cannot be reassigned.
                if let sameOwner = idle.firstIndex(where: { $0.key == key }) {
                    index = sameOwner
                } else {
                    idle.removeFirst()
                    index = nil
                }
            } else {
                index = available
            }
        }
        let webView: WKWebView
        if let index {
            webView = idle.remove(at: index).webView
        } else {
            webView = WKWebView(frame: .zero, configuration: configuration)
        }
        inUse.setObject(key as NSString, forKey: webView)
        return webView
    }

    func release(_ webView: WKWebView, key: String) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.customUserAgent = nil
        webView.loadHTMLString("", baseURL: nil)
        let validLoan = inUse.object(forKey: webView) as String? == key
        inUse.removeObject(forKey: webView)
        guard maxIdle > 0, validLoan else { return }
        idle.append((key, webView))
        if idle.count > maxIdle {
            idle.removeFirst(idle.count - maxIdle)
        }
    }

    /// Drops a source's idle WebViews, e.g. on sign-out: the old page's script
    /// state must not be reused.
    func evict(key: String) {
        idle.removeAll { $0.key == key }
        for case let webView as WKWebView in inUse.keyEnumerator().allObjects
        where inUse.object(forKey: webView) as String? == key {
            inUse.removeObject(forKey: webView)
        }
    }

    /// 释放全部空闲 WebView 实例（内存压力回收），不影响正处于在用状态的实例。
    func clearIdle() {
        for item in idle {
            item.webView.stopLoading()
            item.webView.navigationDelegate = nil
            item.webView.uiDelegate = nil
        }
        idle.removeAll()
    }
}

private enum WebViewResourceReporter {
    static let messageName = "legadoWebViewResource"

    static let script = #"""
    (function() {
      if (window.__legadoResourceReporterInstalled) return;
      window.__legadoResourceReporterInstalled = true;
      function report(url) {
        if (!url) return;
        try { window.webkit.messageHandlers.legadoWebViewResource.postMessage(String(url)); } catch (_) {}
      }
      function reportEntries() {
        try {
          performance.getEntriesByType('resource').forEach(function(entry) { report(entry.name); });
        } catch (_) {}
      }
      try {
        new PerformanceObserver(function(list) {
          list.getEntries().forEach(function(entry) { report(entry.name); });
        }).observe({ type: 'resource', buffered: true });
      } catch (_) {}
      reportEntries();
      var NativeXHR = window.XMLHttpRequest;
      if (NativeXHR) {
        window.XMLHttpRequest = function() {
          var xhr = new NativeXHR();
          var open = xhr.open;
          xhr.open = function(method, url) { report(url); return open.apply(xhr, arguments); };
          return xhr;
        };
        window.XMLHttpRequest.prototype = NativeXHR.prototype;
      }
      var nativeFetch = window.fetch;
      if (nativeFetch) {
        window.fetch = function(input) {
          try { report(typeof input === 'string' ? input : input && input.url); } catch (_) {}
          return nativeFetch.apply(this, arguments);
        };
      }
    })();
    """#
}

@MainActor
private final class NavigationDelegate: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private let skipURLs: [String]
    private let skipUnless: [String]
    private let finishOnCommit: Bool
    private let sourceRegex: NSRegularExpression?
    private let overrideURLRegex: NSRegularExpression?
    private let diagnosticEventHandler: ((WebViewRunnerDiagnosticPhase, Int?) -> Void)?
    private var navigationContinuation: CheckedContinuation<Void, Error>?
    private var evaluationContinuation: CheckedContinuation<Any?, Error>?
    private var snifferContinuation: CheckedContinuation<Void, Error>?
    private weak var snifferWebView: WKWebView?
    private var snifferMode = false
    private var snifferStopped = false
    private var snifferJavaScript: String?
    private var snifferDelay: TimeInterval = 0
    private var snifferTimingPolicy = WebViewTimingPolicy.legado
    private var snifferJavaScriptScheduled = false
    private var cancellationError: Error?
    private(set) var matchedSourceURL: String?
    private(set) var matchedOverrideURL: String?
    private var pageFinishedHandler: ((URL?) async -> Void)?
    private var observedResourceCount = 0
    private var resourceScanCount = 0

    init(
        skipURLs: [String],
        skipUnless: [String],
        finishOnCommit: Bool,
        sourceRegex: String?,
        overrideURLRegex: String?,
        diagnosticEventHandler: ((WebViewRunnerDiagnosticPhase, Int?) -> Void)? = nil
    ) {
        self.skipURLs = skipURLs
        self.skipUnless = skipUnless
        let sourcePattern = sourceRegex?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sourceRegex = sourcePattern?.isEmpty == false ? try? NSRegularExpression(pattern: sourcePattern!) : nil
        let overridePattern = overrideURLRegex?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.overrideURLRegex = overridePattern?.isEmpty == false ? try? NSRegularExpression(pattern: overridePattern!) : nil
        self.finishOnCommit = finishOnCommit
        self.diagnosticEventHandler = diagnosticEventHandler
    }

    func attach(webView: WKWebView) {
        snifferWebView = webView
    }

    func setPageFinishedHandler(_ handler: @escaping (URL?) async -> Void) {
        pageFinishedHandler = handler
    }

    func configureSniffer(
        javascript: String?,
        delay: TimeInterval,
        timingPolicy: WebViewTimingPolicy
    ) {
        snifferMode = true
        snifferJavaScript = javascript?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? javascript
            : nil
        snifferDelay = delay
        snifferTimingPolicy = timingPolicy
    }

    func waitForSnifferMatch() async throws {
        if matchedSourceURL != nil || matchedOverrideURL != nil {
            return
        }
        try throwIfCancelled()
        try await withCheckedThrowingContinuation { continuation in
            if matchedSourceURL != nil || matchedOverrideURL != nil {
                continuation.resume()
            } else if let cancellationError {
                continuation.resume(throwing: cancellationError)
            } else {
                snifferContinuation = continuation
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == WebViewResourceReporter.messageName else { return }
        let resourceURL: String?
        if let value = message.body as? String {
            resourceURL = value
        } else if let value = message.body as? [String: Any] {
            resourceURL = value["url"] as? String
        } else {
            resourceURL = nil
        }
        guard let resourceURL else { return }
        observedResourceCount += 1
        diagnosticEventHandler?(.resourceObserved, observedResourceCount)
        handleResourceURL(resourceURL)
    }

    private func resolveSnifferWait() {
        guard snifferContinuation != nil else { return }
        let continuation = snifferContinuation
        snifferContinuation = nil
        continuation?.resume()
    }

    private func handleNavigationURL(_ url: String) {
        guard !snifferStopped, overrideURLMatches(url) else { return }
        matchedOverrideURL = url
        snifferStopped = true
        snifferWebView?.stopLoading()
        resolveSnifferWait()
    }

    private func handleResourceURL(_ url: String) {
        guard !snifferStopped, sourceURLMatches(url) else { return }
        matchedSourceURL = url
        snifferStopped = true
        snifferWebView?.stopLoading()
        resolveSnifferWait()
    }

    private func scanPerformanceResourcesIfNeeded(in webView: WKWebView) {
        guard sourceRegex != nil, matchedSourceURL == nil else { return }
        resourceScanCount += 1
        let scanID = resourceScanCount
        let script = "performance.getEntriesByType('resource').map(function(e){return e.name || '';}).filter(Boolean)"
        diagnosticEventHandler?(.performanceResourceScanStarted, scanID)
        webView.evaluateJavaScript(script) { value, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.diagnosticEventHandler?(.performanceResourceScanFinished, scanID)
                guard self.matchedSourceURL == nil else { return }
                guard let resources = value as? [String] else { return }
                for resourceURL in resources {
                    self.handleResourceURL(resourceURL)
                    if self.matchedSourceURL != nil { break }
                }
            }
        }
    }

    private func scheduleSnifferJavaScriptIfNeeded() {
        guard !snifferJavaScriptScheduled,
              let webView = snifferWebView,
              let script = snifferJavaScript,
              !script.isEmpty else { return }
        snifferJavaScriptScheduled = true
        let delay = snifferTimingPolicy.initialDelay + snifferDelay
        diagnosticEventHandler?(.snifferJavaScriptScheduled, nil)
        Task { @MainActor [weak self, weak webView] in
            self?.diagnosticEventHandler?(.snifferJavaScriptDelayStarted, nil)
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 0) * 1_000_000_000))
            self?.diagnosticEventHandler?(.snifferJavaScriptDelayFinished, nil)
            guard let self, let webView, self.cancellationError == nil else { return }
            // Android SnifferWebClient uses loadUrl("javascript:...") once
            // and intentionally ignores its result.
            self.diagnosticEventHandler?(.snifferJavaScriptStarted, nil)
            webView.evaluateJavaScript(script) { [weak self, weak webView] _, _ in
                Task { @MainActor [weak self, weak webView] in
                    guard let self else { return }
                    self.diagnosticEventHandler?(.snifferJavaScriptFinished, nil)
                    guard let webView, !self.snifferStopped else { return }
                    self.scanPerformanceResourcesIfNeeded(in: webView)
                }
            }
        }
    }

    func load(
        _ request: URLRequest,
        in webView: WKWebView
    ) async throws {
        try throwIfCancelled()
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            if let cancellationError {
                continuation.resume(throwing: cancellationError)
                return
            }
            navigationContinuation = continuation
            diagnosticEventHandler?(.navigationLoadStarted, nil)
            webView.load(request)
        }
    }

    func loadHTML(
        _ html: String,
        baseURL: URL,
        in webView: WKWebView,
        waitForNavigation: Bool = true
    ) async throws {
        guard waitForNavigation else {
            diagnosticEventHandler?(.navigationLoadStarted, nil)
            webView.loadHTMLString(html, baseURL: baseURL)
            return
        }
        try await withCheckedThrowingContinuation { continuation in
            navigationContinuation = continuation
            diagnosticEventHandler?(.navigationLoadStarted, nil)
            webView.loadHTMLString(html, baseURL: baseURL)
        }
    }

    func evaluate(script: String, in webView: WKWebView) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            evaluationContinuation = continuation
            webView.evaluateJavaScript(script) { value, error in
                Task { @MainActor in
                    guard self.evaluationContinuation != nil else { return }
                    self.evaluationContinuation = nil
                    if let error {
                        continuation.resume(throwing: ReaderError.networkFailure(error.localizedDescription))
                    } else {
                        continuation.resume(returning: value)
                    }
                }
            }
        }
    }

    func throwIfCancelled() throws {
        if let cancellationError {
            throw cancellationError
        }
    }

    func cancel(webView: WKWebView, error: Error) {
        guard cancellationError == nil else { return }
        cancellationError = error
        webView.stopLoading()
        if let continuation = navigationContinuation {
            navigationContinuation = nil
            continuation.resume(throwing: error)
        }
        if let continuation = evaluationContinuation {
            evaluationContinuation = nil
            continuation.resume(throwing: error)
        }
        if let continuation = snifferContinuation {
            snifferContinuation = nil
            continuation.resume(throwing: error)
        }
    }

    /// 书源页面的证书错误放行，和 Android Legado 的 WebView 一致：它的三个 WebViewClient
    /// （`WebViewActivity` / `ReadRssActivity` / `BottomWebViewDialog`）在 `onReceivedSslError`
    /// 里都是直接 `handler.proceed()`。HTTP 那条链路由 `AppEnvironment.allowsInsecureCertificates`
    /// 控制，WebView 这条以前漏了——带 `"webView": true` 的书源（如老8站）照样连不上。
    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              AppEnvironment.current.allowsInsecureCertificates,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        diagnosticEventHandler?(.navigationFinished, nil)
        Task { @MainActor [weak self, weak webView] in
            guard let self, let webView, !self.snifferStopped else { return }
            if let pageFinishedHandler = self.pageFinishedHandler {
                await pageFinishedHandler(webView.url)
            }
            if self.snifferMode {
                self.scanPerformanceResourcesIfNeeded(in: webView)
                guard self.snifferJavaScript != nil else { return }
                self.scheduleSnifferJavaScriptIfNeeded()
                return
            }
            guard let continuation = self.navigationContinuation else { return }
            self.navigationContinuation = nil
            continuation.resume()
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        diagnosticEventHandler?(.navigationCommitted, nil)
        guard !snifferMode,
              finishOnCommit,
              let continuation = navigationContinuation else { return }
        navigationContinuation = nil
        continuation.resume()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        diagnosticEventHandler?(.navigationFailed, nil)
        let failure = ReaderError.networkFailure(error.localizedDescription)
        if let continuation = snifferContinuation {
            snifferContinuation = nil
            continuation.resume(throwing: failure)
        }
        guard let continuation = navigationContinuation else { return }
        navigationContinuation = nil
        continuation.resume(throwing: failure)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        diagnosticEventHandler?(.provisionalNavigationFailed, nil)
        let failure = ReaderError.networkFailure(error.localizedDescription)
        if let continuation = snifferContinuation {
            snifferContinuation = nil
            continuation.resume(throwing: failure)
        }
        guard let continuation = navigationContinuation else { return }
        navigationContinuation = nil
        continuation.resume(throwing: failure)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url?.absoluteString else {
            return .allow
        }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        if isMainFrame, overrideURLMatches(url) {
            handleNavigationURL(url)
            return .cancel
        }
        if !isMainFrame, sourceURLMatches(url) {
            handleResourceURL(url)
            return .cancel
        }
        if skipURLs.contains(where: { url.localizedCaseInsensitiveContains($0) }) {
            return .cancel
        }
        if !skipUnless.isEmpty, !skipUnless.contains(where: { url.localizedCaseInsensitiveContains($0) }) {
            return .cancel
        }
        return .allow
    }

    private func sourceURLMatches(_ url: String) -> Bool {
        guard let sourceRegex else { return false }
        return WebViewSourceRegexMatcher.matches(url, regex: sourceRegex)
    }

    private func overrideURLMatches(_ url: String) -> Bool {
        guard let overrideURLRegex else { return false }
        return WebViewSourceRegexMatcher.matches(url, regex: overrideURLRegex)
    }
}
#endif
