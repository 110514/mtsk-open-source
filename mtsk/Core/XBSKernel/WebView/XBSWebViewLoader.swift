//
//  XBSWebViewLoader.swift
//  mtsk
//
//  `LPWebViewManager` + `LPWebView`（白皮书第 6 章，细节以本地二进制为准，见计划 §9）：
//  按书源分区借用后台 WKWebView。普通池与嗅探池各 10 个名额，排队的请求可以取消。
//
//  时序照原版：
//  - 开始时排一个 60 秒的收尾；首页 `didFinish` 后再排一个 `scriptDelay` 秒的，首页加载失败排 1 秒的，谁先到谁收尾；
//  - 首页加载完（或失败）就摘掉导航代理，之后的导航不再过跳过名单（嗅探池的子资源照常检查）；
//  - 收尾：配了 `sourceRegex` 的直接判未命中，否则执行 `webViewJs`，结果就是响应；
//  - 任何时候命中 `sourceRegex`，立刻把那个网址当响应交出。
//

#if canImport(WebKit)
import Foundation
import WebKit
#if canImport(UIKit)
import UIKit
#endif

@MainActor
final class XBSWebViewLoader: XBSWebViewLoading {
    /// `getIdleWebView:` 的上限，两个池各自计数。
    static let poolSize = 10

    private let runner: WebViewRunner
    private let environment: AppEnvironment
    private let cookieManager: CookieManager
    private let timeout: TimeInterval
    private var ruleLists: [String: WKContentRuleList] = [:]
    /// 测试用：给配置挂自定义协议的页面。
    var configure: ((WKWebViewConfiguration) -> Void)?
    /// 每次加载记开始与结果（嗅探命中的地址、脚本结果长度、错误、耗时、排队等名额的时间）。
    private let logger: AppLogger?

    /// - Parameter runner: 只借它的 WebKit 存储与 Cookie 同步，加载流程是香色自己的。
    init(
        runner: WebViewRunner,
        environment: AppEnvironment = .current,
        cookieManager: CookieManager = .shared,
        timeout: TimeInterval = XBSWebViewTiming.overall,
        logger: AppLogger? = nil
    ) {
        self.runner = runner
        self.environment = environment
        self.cookieManager = cookieManager
        self.timeout = timeout
        self.logger = logger
    }

    func load(_ request: XBSWebViewRequest) async throws -> XBSWebViewResponse {
        let started = Date()
        let mode = request.options.sourceRegex != nil ? "sniff" : (request.options.script != nil ? "script" : "page")
        func elapsed() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
        do {
            let response = try await perform(request, onStart: { [logger] queuedMs in
                logger?.logRuntime(
                    "[xbs.webview] start mode=\(mode) post=\(request.postFields != nil) url=\(request.url) queued=\(queuedMs)ms",
                    category: "webview", level: .debug
                )
            })
            let outcome = mode == "sniff"
                ? "matched=\(String(decoding: response.data.prefix(200), as: UTF8.self))"
                : "bytes=\(response.data.count)"
            logger?.logRuntime("[xbs.webview] done mode=\(mode) \(outcome) final=\(response.finalURL) \(elapsed())ms",
                               category: "webview", level: .info)
            return response
        } catch {
            logger?.logRuntime("[xbs.webview] failed mode=\(mode) url=\(request.url) \(elapsed())ms error=\(error.localizedDescription)",
                               category: "webview", level: .warning)
            throw error
        }
    }

    private func perform(_ request: XBSWebViewRequest, onStart: (Int) -> Void) async throws -> XBSWebViewResponse {
        let queuedAt = Date()
        guard let url = URL(sourceString: request.url) else { throw URLError(.badURL) }
        let slots = request.options.sniff ? runner.dataStores.xbsSniffSlots : runner.dataStores.xbsPageSlots
        try await slots.acquire()
        defer { slots.release() }
        try Task.checkCancellation()
        onStart(Int(Date().timeIntervalSince(queuedAt) * 1000))

        let owner = CookieOwner(sourceKey: request.cookieOwnerKey)
        let allowsInsecureHTTP = environment.buildFlavor == .capability
        // 与 HTTP 那条路同一个判定（`SourceCredentialPolicy`，香色请求没有 `sourceConcurrencyKey`）。
        let allowsCredentials = !request.forbidCookie && SourceCookiePolicy.allowsAccess(
            to: url, sourceKey: nil, allowsInsecureHTTP: allowsInsecureHTTP, cookieManager: cookieManager
        )
        let dataStore = allowsCredentials ? runner.dataStores.dataStore(for: owner) : .nonPersistent()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configure?(configuration)
        let pool = request.options.sniff ? runner.dataStores.xbsSniffPool : runner.dataStores.xbsPagePool
        let canReuse = allowsCredentials && !owner.partitionKey.isEmpty && configure == nil
        let webView = canReuse
            ? pool.acquire(key: owner.partitionKey, configuration: configuration)
            : WKWebView(frame: .zero, configuration: configuration)
        webView.stopLoading()
        let policy = XBSWebViewURLPolicy(options: request.options)
        let session = XBSWebViewSession(policy: policy, options: request.options, timeout: timeout)
        // WKWebView copies its configuration at creation. A reused view has its own controller.
        let userContent = webView.configuration.userContentController
        webView.customUserAgent = request.headers.first { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame }?.value
        #if canImport(UIKit)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.first(where: { $0.activationState == .foregroundActive })?.windows.first(where: \.isKeyWindow)
            ?? (UIApplication.shared.delegate?.window ?? nil)
        if let window {
            webView.frame = window.bounds
            webView.isHidden = true
            webView.isUserInteractionEnabled = false
            webView.accessibilityElementsHidden = true
            window.insertSubview(webView, at: 0)
        }
        #endif
        defer {
            webView.navigationDelegate = nil
            userContent.removeScriptMessageHandler(forName: session.messageHandler)
            userContent.removeAllUserScripts()
            userContent.removeAllContentRuleLists()
            webView.removeFromSuperview()
            if canReuse {
                pool.release(webView, key: owner.partitionKey)
            } else {
                webView.stopLoading()
            }
        }
        if allowsCredentials {
            await runner.syncCookiesToWebViewStore(for: url, dataStore: dataStore, owner: owner)
        }

        for json in XBSWebViewContentRules.compiledRules(for: request.options) {
            if let list = await ruleList(json) { userContent.add(list) }
        }
        if request.options.sniff, policy.sourceRegex != nil {
            userContent.addUserScript(WKUserScript(
                source: XBSWebViewScripts.resourceReporter(handler: session.messageHandler),
                injectionTime: .atDocumentStart, forMainFrameOnly: false
            ))
            userContent.add(session, name: session.messageHandler)
        } else if !request.options.sniff, request.options.sourceRegex == nil {
            userContent.addUserScript(WKUserScript(
                source: XBSWebViewScripts.domReadyReporter(handler: session.messageHandler),
                injectionTime: .atDocumentEnd, forMainFrameOnly: true
            ))
            userContent.add(session, name: session.messageHandler)
        }

        let start: XBSWebViewSession.Start
        if let fields = request.postFields {
            start = .post(XBSWebViewScripts.post(url: request.url, charset: request.postCharset, fields: fields), baseURL: url)
        } else {
            var urlRequest = URLRequest(url: url, timeoutInterval: timeout)
            let headers = SourceCredentialPolicy.sanitizedHeaders(
                request.headers, sourceKey: nil, targetURL: url, forbidCookie: request.forbidCookie,
                allowsInsecureHTTP: allowsInsecureHTTP, cookieManager: cookieManager
            )
            for (name, value) in headers where name.caseInsensitiveCompare("User-Agent") != .orderedSame {
                urlRequest.setValue(value, forHTTPHeaderField: name)
            }
            start = .get(urlRequest)
        }
        let response = try await session.run(in: webView, start: start, fallbackURL: request.url)
        if allowsCredentials {
            let pageURL = URL(string: response.finalURL) ?? url
            await storeCookies(from: dataStore, for: Array(Set([url, pageURL])), owner: owner)
        }
        return response
    }

    /// 收尾时页面早已加载完，Cookie 都在 WebKit 存储里，读一遍就够（不像 `WebViewRunner` 在 `didFinish` 时要轮询等待）。
    private func storeCookies(from dataStore: WKWebsiteDataStore, for urls: [URL], owner: CookieOwner) async {
        let hosts = urls.compactMap { $0.host?.lowercased() }
        guard !hosts.isEmpty, let anchorURL = urls.first(where: { $0.host != nil }) else { return }
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            dataStore.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        let matching = cookies.filter { cookie in
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return hosts.contains { host in
                host == domain || host.hasSuffix("." + domain)
            }
        }
        if !matching.isEmpty {
            cookieManager.storeCookies(matching, for: anchorURL, owner: owner)
        }
    }

    /// 编译一次，进程内复用；系统的规则库落盘，下次启动直接查到。编不过的规则（书源手写的）跳过，不拦请求。
    private func ruleList(_ json: String) async -> WKContentRuleList? {
        if let cached = ruleLists[json] { return cached }
        guard let store = WKContentRuleListStore.default() else { return nil }
        let identifier = "xbs-" + XBSDigest.md5(json)
        let found: WKContentRuleList? = await withCheckedContinuation { continuation in
            store.lookUpContentRuleList(forIdentifier: identifier) { list, _ in continuation.resume(returning: list) }
        }
        let list: WKContentRuleList?
        if let found {
            list = found
        } else {
            list = await withCheckedContinuation { continuation in
                store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, _ in
                    continuation.resume(returning: list)
                }
            }
        }
        if let list { ruleLists[json] = list }
        return list
    }
}

/// 一个池的名额。排队按先来后到；排队时被取消的立刻退出，不占名额。
@MainActor
final class XBSWebViewSlots {
    private let limit: Int
    private(set) var inUse = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(limit: Int) {
        self.limit = max(limit, 1)
    }

    var waiting: Int { waiters.count }

    func acquire() async throws {
        try Task.checkCancellation()
        if inUse < limit {
            inUse += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelWaiter(id) }
        }
    }

    /// 有人排队就把名额直接交给队首，`inUse` 不变。
    func release() {
        if waiters.isEmpty {
            inUse = max(inUse - 1, 0)
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

/// 一次请求的状态：导航代理、嗅探消息、几个收尾计时。只交一次结果。
@MainActor
final class XBSWebViewSession: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    /// A queued message from the previous document cannot finish this request.
    let messageHandler = "xbsMsg" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    enum Start {
        case get(URLRequest)
        /// 先打开以目标网址为基准的空白页（同源，Cookie 照带），再执行表单提交脚本。
        case post(String, baseURL: URL)
    }

    private let policy: XBSWebViewURLPolicy
    private let options: XBSWebViewOptions
    private let timeout: TimeInterval
    private weak var webView: WKWebView?
    private var initialNavigation: WKNavigation?
    private var continuation: CheckedContinuation<XBSWebViewResponse, Error>?
    private var finished = false
    private var completing = false
    private var openingBlankPage = false
    private var failedProvisionalNavigation = false
    private var postScript: String?
    private var timers: [Task<Void, Never>] = []
    private var domReadyTimer: Task<Void, Never>?
    private var responseURL: String?
    private var fallbackURL = ""

    init(policy: XBSWebViewURLPolicy, options: XBSWebViewOptions, timeout: TimeInterval) {
        self.policy = policy
        self.options = options
        self.timeout = timeout
    }

    func run(in webView: WKWebView, start: Start, fallbackURL: String) async throws -> XBSWebViewResponse {
        self.webView = webView
        self.fallbackURL = fallbackURL
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                webView.navigationDelegate = self
                schedule(after: timeout)
                switch start {
                case .get(let request):
                    initialNavigation = webView.load(request)
                case .post(let script, let baseURL):
                    openingBlankPage = true
                    postScript = script
                    initialNavigation = webView.loadHTMLString("<html><head></head><body></body></html>", baseURL: baseURL)
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    // MARK: - 收尾

    private func makeTimer(after seconds: TimeInterval) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(min(max(seconds.isFinite ? seconds : 0, 0), 600) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.complete()
        }
    }

    private func schedule(after seconds: TimeInterval) {
        timers.append(makeTimer(after: seconds))
    }

    private func cancelDOMReadyTimer() {
        domReadyTimer?.cancel()
        domReadyTimer = nil
    }

    private func cancelAllTimers() {
        cancelDOMReadyTimer()
        timers.forEach { $0.cancel() }
        timers.removeAll()
    }

    /// `onLoadCompletion`：先撤掉其余的收尾计时，只收一次尾（等脚本结果期间仍可能被嗅探抢先交卷）。
    private func complete() {
        guard !finished, !completing, let webView else { return }
        completing = true
        cancelAllTimers()
        webView.navigationDelegate = nil
        if options.sourceRegex != nil {
            finish(.failure(XBSWebViewError.sniffMissed))
            return
        }
        webView.evaluateJavaScript(options.script ?? "document.documentElement.outerHTML") { [weak self] value, error in
            Task { @MainActor in
                guard let self else { return }
                if error != nil {
                    self.finish(.failure(XBSWebViewError.noResult))
                } else {
                    self.finish(Result { try XBSWebViewResult.data(from: value) })
                }
            }
        }
    }

    private func finish(matchedURL url: String) {
        finish(.success(Data(url.utf8)))
    }

    private func finish(_ result: Result<Data, Error>) {
        guard !finished else { return }
        finished = true
        cancelAllTimers()
        let finalURL = responseURL ?? webView?.url?.absoluteString ?? fallbackURL
        webView?.stopLoading()
        let continuation = continuation
        self.continuation = nil
        let isProvisionalFailureFallback = failedProvisionalNavigation
        continuation?.resume(with: result.map {
            XBSWebViewResponse(data: $0, finalURL: finalURL, isProvisionalFailureFallback: isProvisionalFailureFallback)
        })
    }

    // MARK: - 脚本消息（嗅探命中 / 普通页主文档 DOM 就绪）

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !finished, message.name == messageHandler else { return }
        if options.sourceRegex != nil {
            if let url = message.body as? String, policy.decide(url) == .matched {
                finish(matchedURL: url)
            }
            return
        }
        guard !openingBlankPage, !completing, domReadyTimer == nil else { return }
        domReadyTimer = makeTimer(after: XBSWebViewTiming.domReadyFallbackDelay(scriptDelay: options.scriptDelay))
    }

    // MARK: - 导航

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        // 页面在 DOM 就绪后触发主框架新跳转（如客户端重定向 / JS Challenge）时，取消旧页宽限计时，等新页就绪。
        guard !openingBlankPage, navigation !== initialNavigation else { return }
        cancelDOMReadyTimer()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard !finished else { return .cancel }
        if openingBlankPage { return .allow }
        let url = navigationAction.request.url?.absoluteString ?? ""
        switch policy.decide(url) {
        case .allow:
            return .allow
        case .block:
            return .cancel
        case .matched:
            finish(matchedURL: url)
            return .cancel
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if navigationResponse.isForMainFrame, !openingBlankPage {
            responseURL = navigationResponse.response.url?.absoluteString
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard initialNavigation == nil || initialNavigation === navigation else { return }
        if openingBlankPage {
            openingBlankPage = false
            initialNavigation = nil
            if let postScript { webView.evaluateJavaScript(postScript) { _, _ in } }
            return
        }
        cancelDOMReadyTimer()
        webView.navigationDelegate = nil
        schedule(after: options.scriptDelay)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !openingBlankPage, initialNavigation == nil || initialNavigation === navigation else { return }
        failedProvisionalNavigation = true
        cancelDOMReadyTimer()
        webView.navigationDelegate = nil
        schedule(after: XBSWebViewTiming.afterProvisionalFailure)
    }

    /// 证书放行与 `WebViewRunner` 一致（由 `allowsInsecureCertificates` 控制）。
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
}
#endif
