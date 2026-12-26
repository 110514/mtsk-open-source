import Foundation

/// The transport policy is deliberately independent from text decoding.  The
/// source runtime first receives HTTP bytes and only then interprets charset,
/// binary response mode, HTML, JSON, or JavaScript output.
struct LegadoHTTPPolicy: Hashable, Sendable {
    let timeout: TimeInterval
    let followRedirects: Bool
    let forbidCookie: Bool
    let forbidCache: Bool
    let forbidStoredHTTPAuthentication: Bool
    let allowsInsecureSSL: Bool
    let retryCount: Int
    let retryOnHTTPStatus: Bool
    let sourceKey: String?
    /// Cookie partition for requests that have no `sourceKey`. `sourceKey`
    /// also switches on the Legado default headers and the credential checks,
    /// so it cannot stand in for the owner there. Falls back to `sourceKey`.
    let cookieOwnerKey: String?
    let cookieAccessAllowed: Bool
    let allowsInsecureHTTPCookies: Bool
    let applyCookies: Bool
    /// Whether cookies already stored for the source may be attached to the
    /// outgoing request. Kept separate from response persistence because
    /// Android AnalyzeUrl always reads the cookie store, while the
    /// `enabledCookieJar` flag only controls saving Set-Cookie responses.
    let sendStoredCookies: Bool
    /// Whether Set-Cookie response headers are persisted for the source.
    let persistResponseCookies: Bool
    let proxyURL: String?
    let commentReuseScopeID: String?
    let maximumResponseBytes: Int?
    let initialResponseTimeout: TimeInterval?
    let readTimeout: TimeInterval?

    init(
        timeout: TimeInterval = 30,
        followRedirects: Bool = true,
        forbidCookie: Bool = false,
        forbidCache: Bool = false,
        forbidStoredHTTPAuthentication: Bool = false,
        allowsInsecureSSL: Bool = false,
        retryCount: Int = 0,
        retryOnHTTPStatus: Bool = false,
        sourceKey: String? = nil,
        cookieOwnerKey: String? = nil,
        cookieAccessAllowed: Bool = true,
        allowsInsecureHTTPCookies: Bool = AppEnvironment.current.buildFlavor == .capability,
        applyCookies: Bool = true,
        sendStoredCookies: Bool? = nil,
        persistResponseCookies: Bool? = nil,
        proxyURL: String? = nil,
        commentReuseScopeID: String? = nil,
        maximumResponseBytes: Int? = nil,
        initialResponseTimeout: TimeInterval? = nil,
        readTimeout: TimeInterval? = nil
    ) {
        self.timeout = max(timeout, maximumResponseBytes == nil ? 0.1 : 0.001)
        self.followRedirects = followRedirects
        self.forbidCookie = forbidCookie
        self.forbidCache = forbidCache
        self.forbidStoredHTTPAuthentication = forbidStoredHTTPAuthentication
        self.allowsInsecureSSL = allowsInsecureSSL
        self.retryCount = max(retryCount, 0)
        self.sourceKey = sourceKey
        self.cookieOwnerKey = cookieOwnerKey
        self.cookieAccessAllowed = cookieAccessAllowed
        self.allowsInsecureHTTPCookies = allowsInsecureHTTPCookies
        self.applyCookies = applyCookies
        self.sendStoredCookies = sendStoredCookies ?? applyCookies
        self.persistResponseCookies = persistResponseCookies ?? applyCookies
        self.retryOnHTTPStatus = retryOnHTTPStatus
        self.proxyURL = proxyURL
        self.commentReuseScopeID = commentReuseScopeID
        self.maximumResponseBytes = maximumResponseBytes.map { max(1, $0) }
        self.initialResponseTimeout = initialResponseTimeout
        self.readTimeout = readTimeout
    }

    /// The explicit owner key, else the source key, else no source.
    var cookieOwner: CookieOwner {
        let explicit = cookieOwnerKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return CookieOwner(sourceKey: explicit.isEmpty ? sourceKey : explicit)
    }
}

struct LegadoHTTPRequest: Sendable {
    let url: URL
    let method: String
    let headers: [String: String]
    let body: Data?
    let policy: LegadoHTTPPolicy
    var verifiesAnonymousHTTP = false

    init(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        policy: LegadoHTTPPolicy = LegadoHTTPPolicy()
    ) {
        self.url = url
        self.method = method.uppercased()
        self.headers = headers
        self.body = body
        self.policy = policy
    }

    init(urlRequest: URLRequest, policy: LegadoHTTPPolicy = LegadoHTTPPolicy()) throws {
        guard let url = urlRequest.url else {
            throw ReaderError.networkFailure("HTTP request URL is missing")
        }
        self.init(
            url: url,
            method: urlRequest.httpMethod ?? "GET",
            headers: urlRequest.allHTTPHeaderFields ?? [:],
            body: urlRequest.httpBody,
            policy: policy
        )
    }

    var urlRequest: URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = min(policy.timeout, policy.readTimeout ?? policy.timeout)
        request.httpBody = body
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        if policy.forbidCache {
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        }
        return request
    }
}

/// A receipt contains no URL, header name or value. A missing transaction cannot prove anonymity.
enum HTTPRequestPrivacy: Int, Sendable {
    case unverified, displayPreferencesOnly, anonymous, repeatedAnonymousRefusal, redirectedAnonymousRefusal

    var permitsRefusalCallback: Bool {
        self == .anonymous || self == .repeatedAnonymousRefusal || self == .redirectedAnonymousRefusal
    }

    init(cookieHeader: String?, url: URL) {
        guard let cookieHeader else { self = .anonymous; return }
        let pairs = cookieHeader.components(separatedBy: ";")
        guard let host = url.host, cookieHeader.utf8.count <= 2048, (1...16).contains(pairs.count),
              pairs.allSatisfy({ pair in
                  let parts = pair.trimmingCharacters(in: .whitespaces).components(separatedBy: "=")
                  guard parts.count == 2,
                        let cookie = HTTPCookie(properties: [.name: parts[0], .value: parts[1], .domain: host, .path: "/"]),
                        cookie.name == parts[0], cookie.value == parts[1] else { return false }
                  return XBSSitePreferenceStore.isDisplayPreference(cookie)
              }) else { self = .unverified; return }
        self = .displayPreferencesOnly
    }

    init(request: URLRequest) {
        let standard = ["user-agent", "accept", "accept-language", "accept-encoding", "connection", "host", "referer", "cookie", "cache-control"]
        guard let url = request.url, ["http", "https"].contains(url.scheme?.lowercased()),
              url.user == nil, url.password == nil, request.httpMethod == "GET",
              request.httpBody == nil, request.httpBodyStream == nil,
              (request.allHTTPHeaderFields ?? [:]).keys.allSatisfy({ standard.contains($0.lowercased()) }) else {
            self = .unverified
            return
        }
        if let cacheControl = request.value(forHTTPHeaderField: "Cache-Control"),
           !["no-cache", "no-store", "max-age=0"].contains(cacheControl.lowercased()) {
            self = .unverified
            return
        }
        self.init(cookieHeader: request.value(forHTTPHeaderField: "Cookie"), url: url)
    }

    /// Removing Cookie is only for classifying a local copy of an observed request. It is
    /// never sent and cannot grant the request an anonymous receipt.
    static func isOrdinaryGETIgnoringCookie(_ request: URLRequest) -> Bool {
        var fields = request
        fields.setValue(nil, forHTTPHeaderField: "Cookie")
        return HTTPRequestPrivacy(request: fields) == .anonymous
    }
}

/// Client authentication can attach to a connection without an Authorization header.
struct HTTPConnectionPrivacy {
    private(set) var allowsAnonymousReceipts = true

    mutating func observedSessionChallenge(method: String) {
        if method != NSURLAuthenticationMethodServerTrust { allowsAnonymousReceipts = false }
    }
}

/// A single anonymous GET to a simple child path. This observation is usable only for a
/// terminal public refusal; it never certifies the redirect or its destination for sharing.
private struct HTTPRefusalRedirect {
    let source: URL
    let destination: URL

    init?(_ response: HTTPURLResponse, next: URLRequest) {
        guard response.statusCode == 302, let source = response.url, let destination = next.url,
              HTTPRequestPrivacy(request: next) == .anonymous, Self.isPublicPath(source), Self.isPublicPath(destination),
              SourceOriginPolicy.allowsCredentialAccess(to: destination, sourceKey: source.absoluteString),
              let location = response.value(forHTTPHeaderField: "Location"),
              URL(string: location, relativeTo: source)?.absoluteURL == destination,
              response.value(forHTTPHeaderField: "Content-Length") == "0",
              Self.hasOnlyHeaders(response, names: ["location", "content-length", "content-type", "cache-control", "connection", "date"])
        else { return nil }
        let original = source.pathComponents.filter { $0 != "/" }
        let nextParts = destination.pathComponents.filter { $0 != "/" }
        guard nextParts.count == original.count + 1, nextParts.starts(with: original) else { return nil }
        self.source = source
        self.destination = destination
    }

    private static func isPublicPath(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath.range(of: #"\A/[A-Za-z0-9_./~-]*\z"#, options: .regularExpression) != nil else { return false }
        let privatePaths: Set<String> = ["login", "signin", "sign-in", "auth", "authorize", "authentication", "oauth", "oauth2",
                                         "account", "session", "token", "challenge", "captcha", "verify", "password", "mfa"]
        return parts.percentEncodedPath.split(separator: "/").allSatisfy { component in
            let path = component.lowercased().replacingOccurrences(of: "sign-in", with: "signin")
            guard path != ".", path != "..", !privatePaths.contains(path) else { return false }
            return path.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).allSatisfy { !privatePaths.contains(String($0)) }
        }
    }

    fileprivate static func hasOnlyHeaders(_ response: HTTPURLResponse, names: Set<String>) -> Bool {
        response.allHeaderFields.keys.allSatisfy { key in
            guard let name = key as? String else { return false }
            return names.contains(name.lowercased())
        }
    }

    func verifies(_ metrics: URLSessionTaskMetrics, original: URL?) -> Bool {
        let transactions = metrics.transactionMetrics
        guard source == original, metrics.redirectCount == 1, (2...3).contains(transactions.count),
              let first = transactions.first, let response = first.response as? HTTPURLResponse,
              first.request.url == source, response.url == source, response.statusCode == 302,
              first.countOfResponseBodyBytesReceived == 0,
              let next = transactions.dropFirst().first, HTTPRefusalRedirect(response, next: next.request)?.destination == destination,
              let terminal = transactions.last?.response as? HTTPURLResponse,
              transactions.allSatisfy({ $0.resourceFetchType == .networkLoad && !$0.isProxyConnection && HTTPRequestPrivacy(request: $0.request) == .anonymous })
        else { return false }
        return transactions.dropFirst().allSatisfy { transaction in
            guard transaction.request.url == destination, let denial = transaction.response as? HTTPURLResponse,
                  denial.url == destination, denial.statusCode == 401, denial.value(forHTTPHeaderField: "WWW-Authenticate") != nil,
                  denial.value(forHTTPHeaderField: "WWW-Authenticate") == terminal.value(forHTTPHeaderField: "WWW-Authenticate"),
                  denial.value(forHTTPHeaderField: "Content-Type") == terminal.value(forHTTPHeaderField: "Content-Type") else { return false }
            return Self.hasOnlyHeaders(denial, names: ["www-authenticate", "content-type", "content-length", "content-language", "cache-control", "connection", "date"])
        }
    }
}

struct LegadoHTTPResponse: Hashable, Sendable {
    let data: Data
    let statusCode: Int?
    let headers: [String: String]
    let finalURL: String
    var truncated = false
    var requestPrivacy: HTTPRequestPrivacy = .unverified
    var directHTTP401ForFormatting = false
}

private typealias LegadoHTTPCompletion = @Sendable (Data?, URLResponse?, Error?, Bool) -> Void

enum LegadoHTTPTransportDiagnosticKind: String, Sendable {
    case started
    case completed
    case networkPhases
}

enum LegadoHTTPTransportDiagnosticChannel: String, Sendable {
    case asynchronous
    case synchronousBridge
}

/// Test-only request timing data. It deliberately omits URLs, headers, and
/// payloads so performance profiles can be retained without source content.
struct LegadoHTTPTransportDiagnosticEvent: Sendable {
    let requestID: String
    let startedAtNanos: UInt64
    let timestampNanos: UInt64
    let attempt: Int
    let method: String
    let channel: LegadoHTTPTransportDiagnosticChannel
    let kind: LegadoHTTPTransportDiagnosticKind
    let statusCode: Int?
    let responseByteCount: Int?
    let dnsLookupMs: Double?
    let tcpConnectMs: Double?
    let tlsHandshakeMs: Double?
    let requestToFirstByteMs: Double?
    let transactionCount: Int?
    let reusedConnectionCount: Int?

    init(
        requestID: String,
        startedAtNanos: UInt64,
        timestampNanos: UInt64,
        attempt: Int,
        method: String,
        channel: LegadoHTTPTransportDiagnosticChannel,
        kind: LegadoHTTPTransportDiagnosticKind,
        statusCode: Int?,
        responseByteCount: Int?,
        dnsLookupMs: Double? = nil,
        tcpConnectMs: Double? = nil,
        tlsHandshakeMs: Double? = nil,
        requestToFirstByteMs: Double? = nil,
        transactionCount: Int? = nil,
        reusedConnectionCount: Int? = nil
    ) {
        self.requestID = requestID
        self.startedAtNanos = startedAtNanos
        self.timestampNanos = timestampNanos
        self.attempt = attempt
        self.method = method
        self.channel = channel
        self.kind = kind
        self.statusCode = statusCode
        self.responseByteCount = responseByteCount
        self.dnsLookupMs = dnsLookupMs
        self.tcpConnectMs = tcpConnectMs
        self.tlsHandshakeMs = tlsHandshakeMs
        self.requestToFirstByteMs = requestToFirstByteMs
        self.transactionCount = transactionCount
        self.reusedConnectionCount = reusedConnectionCount
    }
}

protocol LegadoHTTPTransportDiagnosticObserver: AnyObject, Sendable {
    func recordEvent(_ event: LegadoHTTPTransportDiagnosticEvent)
}

/// One low-level HTTP implementation shared by ordinary source requests and
/// the synchronous JavaScript bridge.
final class LegadoHTTPTransport: @unchecked Sendable {
    private struct DiagnosticRequestObservation {
        let requestID: String
        let startedAtNanos: UInt64
        let attempt: Int
        let method: String
        let channel: LegadoHTTPTransportDiagnosticChannel
        let observer: any LegadoHTTPTransportDiagnosticObserver
    }

    private struct SessionKey: Hashable {
        let timeout: TimeInterval
        let boundedBody: Bool
        let followRedirects: Bool
        let allowsInsecureSSL: Bool
        let forbidCache: Bool
        let proxyURL: String?
        let persistResponseCookies: Bool
        let cookieAccessAllowed: Bool
        let allowsInsecureHTTPCookies: Bool
        let sendStoredCookies: Bool
        let forbidCookie: Bool
        let forbidStoredHTTPAuthentication: Bool
        let sourceKey: String?
        let cookieOwner: CookieOwner
        let capturesNetworkMetrics: Bool
    }

    private let commentReuseLock = NSLock()
    private var commentReuseScopes: [String: ChapterCommentRequestReuse] = [:]

    func beginCommentReuseScope(_ id: String) {
        commentReuseLock.lock()
        defer { commentReuseLock.unlock() }
        commentReuseScopes[id] = ChapterCommentRequestReuse()
    }

    func endCommentReuseScope(_ id: String) {
        commentReuseLock.lock()
        defer { commentReuseLock.unlock() }
        commentReuseScopes.removeValue(forKey: id)
    }

    private func commentReuseScope(_ id: String?) -> ChapterCommentRequestReuse? {
        guard let id else { return nil }
        commentReuseLock.lock()
        defer { commentReuseLock.unlock() }
        return commentReuseScopes[id]
    }

    private let timeout: TimeInterval
    /// 书源流量全局不校验证书（对齐 Legado 的 unsafeTrustManager，由容器按
    /// `AppEnvironment.allowsInsecureCertificates` 注入）。规则自己写的 `forbidCert` 仍然有效。
    private let trustsInvalidCertificates: Bool
    private let cookieManager: CookieManager
    private let sharedSession: URLSession?
    private let sessionFactory: @Sendable (URLSessionConfiguration) -> URLSession
    private let configurationTransform: @Sendable (URLSessionConfiguration) -> URLSessionConfiguration
    private let callbackQueue: OperationQueue
    /// 慢请求（≥ `LegadoSlowRequestSummary.threshold`）的连接明细写到这里；
    /// 由容器接到诊断日志，用来区分「服务器不回」和「连接卡在本地/网络」。
    private let slowRequestLog: (@Sendable (String) -> Void)?
    private let tlsActivity = LegadoTLSActivityTracker()
    private let inFlight = LegadoHostInFlightCounter()
    private let lock = NSLock()
    private var sessions: [SessionKey: URLSession] = [:]
    private var pathObserverID: UUID?
    private let diagnosticObserverLock = NSLock()
    private var _diagnosticObserver: (any LegadoHTTPTransportDiagnosticObserver)?

    /// Opt-in instrumentation used by live performance profiles only.
    var diagnosticObserver: (any LegadoHTTPTransportDiagnosticObserver)? {
        get {
            diagnosticObserverLock.lock()
            defer { diagnosticObserverLock.unlock() }
            return _diagnosticObserver
        }
        set {
            diagnosticObserverLock.lock()
            defer { diagnosticObserverLock.unlock() }
            _diagnosticObserver = newValue
        }
    }

    init(
        timeout: TimeInterval = 30,
        cookieManager: CookieManager = .shared,
        sharedSession: URLSession? = nil,
        sessionFactory: @escaping @Sendable (URLSessionConfiguration) -> URLSession = { URLSession(configuration: $0) },
        configurationTransform: @escaping @Sendable (URLSessionConfiguration) -> URLSessionConfiguration = { $0 },
        callbackQueue: OperationQueue? = nil,
        trustsInvalidCertificates: Bool = false,
        slowRequestLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.timeout = max(timeout, 0.1)
        self.slowRequestLog = slowRequestLog
        self.trustsInvalidCertificates = trustsInvalidCertificates
        self.cookieManager = cookieManager
        self.sharedSession = sharedSession
        self.sessionFactory = sessionFactory
        self.configurationTransform = configurationTransform
        if let callbackQueue {
            self.callbackQueue = callbackQueue
        } else {
            // 回调必须跑在自建串行队列上：普通 OperationQueue 用的是受限线程池（宽度 = 核心数），
            // 2 核的 SE 上同步等网络的脚本线程一占满，回调就排不上——SE 实测（10-30）响应早已收齐
            // （state=completed、10232 字节）完成回调却 60 秒没开始，新连接的证书校验回调也排不上，
            // 整个书源的请求连环超时。自建串行队列不受这个上限约束，总能拿到线程；回调都是毫秒级。
            let queue = OperationQueue()
            queue.name = "mtsk.legado.http.transport"
            queue.underlyingQueue = DispatchQueue(label: "mtsk.legado.http.transport.callbacks", qos: .userInitiated)
            self.callbackQueue = queue
        }
        self.pathObserverID = NetworkPathGenerationMonitor.shared.addObserver { [weak self] _, _ in
            self?.invalidateAllSessionsForNetworkChange()
        }
    }

    deinit {
        if let pathObserverID {
            NetworkPathGenerationMonitor.shared.removeObserver(pathObserverID)
        }
        lock.lock()
        let sessions = self.sessions.values
        self.sessions.removeAll()
        lock.unlock()
        sessions.forEach { $0.finishTasksAndInvalidate() }
    }

    func invalidateAllSessionsForNetworkChange() {
        tlsActivity.clearAll()
        lock.lock()
        let retired = Array(sessions.values)
        sessions.removeAll()
        lock.unlock()
        guard !retired.isEmpty else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.retiredSessionGrace) {
            retired.forEach { $0.finishTasksAndInvalidate() }
        }
    }

    func load(_ request: LegadoHTTPRequest) async throws -> LegadoHTTPResponse {
        var attempt = 0
        while true {
            let observation = beginDiagnosticObservation(
                for: request,
                channel: .asynchronous,
                attempt: attempt + 1
            )
            var observationFinished = false
            do {
                let response = try await loadOnce(request, observation: observation)
                finishDiagnosticObservation(
                    observation,
                    statusCode: response.statusCode,
                    responseByteCount: response.data.count
                )
                observationFinished = true
                guard shouldRetry(response: response, policy: request.policy),
                      attempt < request.policy.retryCount else {
                    return response
                }
                attempt += 1
                try await retryDelay(attempt: attempt)
                continue
            } catch is CancellationError {
                if !observationFinished {
                    finishDiagnosticObservation(observation, statusCode: nil, responseByteCount: nil)
                }
                throw CancellationError()
            } catch {
                if !observationFinished {
                    finishDiagnosticObservation(observation, statusCode: nil, responseByteCount: nil)
                }
                guard attempt < request.policy.retryCount, isRecoverable(error) else {
                    throw error
                }
                attempt += 1
                let delay = UInt64(Double(250_000_000) * pow(2, Double(attempt - 1)))
                try await Task.sleep(nanoseconds: delay)
            }
        }
    }

    /// Synchronous facade used by JavaScriptCore's blocking `java.*` bridge.
    func performSync(
        _ request: LegadoHTTPRequest, checkCancellation: (() throws -> Void)? = nil
    ) throws -> LegadoHTTPResponse {
        var attempt = 0
        while true {
            let observation = beginDiagnosticObservation(
                for: request,
                channel: .synchronousBridge,
                attempt: attempt + 1
            )
            do {
                try checkCancellation?()
                let response = try performSyncOnce(request, observation: observation, checkCancellation: checkCancellation)
                finishDiagnosticObservation(
                    observation,
                    statusCode: response.statusCode,
                    responseByteCount: response.data.count
                )
                guard shouldRetry(response: response, policy: request.policy),
                      attempt < request.policy.retryCount else {
                    return response
                }
                attempt += 1
                retryDelaySync(attempt: attempt)
                continue
            } catch is CancellationError {
                finishDiagnosticObservation(observation, statusCode: nil, responseByteCount: nil)
                throw CancellationError()
            } catch {
                finishDiagnosticObservation(observation, statusCode: nil, responseByteCount: nil)
                guard attempt < request.policy.retryCount, isRecoverable(error) else {
                    throw error
                }
                attempt += 1
                let delay = UInt32(min(Double(250_000_000) * pow(2, Double(attempt - 1)) / 1_000_000, 2_000))
                Thread.sleep(forTimeInterval: Double(delay) / 1_000)
            }
        }
    }

    private func beginDiagnosticObservation(
        for request: LegadoHTTPRequest,
        channel: LegadoHTTPTransportDiagnosticChannel,
        attempt: Int
    ) -> DiagnosticRequestObservation? {
        guard let sourceKey = request.policy.sourceKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sourceKey.isEmpty,
              let observer = diagnosticObserver else {
            return nil
        }
        let startedAtNanos = DispatchTime.now().uptimeNanoseconds
        let observation = DiagnosticRequestObservation(
            requestID: UUID().uuidString,
            startedAtNanos: startedAtNanos,
            attempt: attempt,
            method: request.method,
            channel: channel,
            observer: observer
        )
        observer.recordEvent(
            LegadoHTTPTransportDiagnosticEvent(
                requestID: observation.requestID,
                startedAtNanos: startedAtNanos,
                timestampNanos: startedAtNanos,
                attempt: attempt,
                method: request.method,
                channel: channel,
                kind: .started,
                statusCode: nil,
                responseByteCount: nil
            )
        )
        return observation
    }

    private func finishDiagnosticObservation(
        _ observation: DiagnosticRequestObservation?,
        statusCode: Int?,
        responseByteCount: Int?
    ) {
        guard let observation else { return }
        observation.observer.recordEvent(
            LegadoHTTPTransportDiagnosticEvent(
                requestID: observation.requestID,
                startedAtNanos: observation.startedAtNanos,
                timestampNanos: DispatchTime.now().uptimeNanoseconds,
                attempt: observation.attempt,
                method: observation.method,
                channel: observation.channel,
                kind: .completed,
                statusCode: statusCode,
                responseByteCount: responseByteCount
            )
        )
    }

    private func loadOnce(
        _ request: LegadoHTTPRequest,
        observation: DiagnosticRequestObservation?
    ) async throws -> LegadoHTTPResponse {
        let session = session(for: request.policy)
        let preparedRequest = makeURLRequest(from: request)
        let host = preparedRequest.url?.host
        let stallHost: String? = (session.delegate is LegadoHTTPRedirectDelegate
            && preparedRequest.url?.scheme?.lowercased() == "https"
            && request.policy.timeout >= LegadoStalledConnectionPolicy.stallInterval * 2) ? host : nil

        let startedAt = Date()
        let stallState = stallHost == nil ? nil : AsyncStallReplayState()
        let watchdogTask: Task<Void, Never>? = stallHost.flatMap { host in
            guard let stallState else { return nil }
            return Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(LegadoStalledConnectionPolicy.stallInterval * 1_000_000_000))
                guard let self, !Task.isCancelled,
                      let currentTask = stallState.activeTask,
                      currentTask.response == nil,
                      currentTask.countOfBytesReceived == 0,
                      LegadoStalledConnectionPolicy.shouldRetry(
                          url: preparedRequest.url, startedAt: startedAt, now: Date(),
                          lastHandshake: self.tlsActivity.lastHandshake(host: host),
                          lastResponse: self.tlsActivity.lastResponse(host: host),
                          timeout: request.policy.timeout
                      ) else { return }
                let fresh = self.replaceSession(session, for: request.policy)
                self.tlsActivity.clear(host: host)
                if LegadoStalledConnectionPolicy.isReplaySafe(method: preparedRequest.httpMethod),
                   let taskToCancel = stallState.beginReplay(on: fresh) {
                    self.slowRequestLog?("[net.retry] async host=\(host) no response for \(Int(LegadoStalledConnectionPolicy.stallInterval))s; replaced the session and retrying on a fresh connection")
                    taskToCancel.cancel()
                } else {
                    self.slowRequestLog?("[net.retry] async host=\(host) no response for \(Int(LegadoStalledConnectionPolicy.stallInterval))s; replaced the session, \(preparedRequest.httpMethod ?? "?") not replayed")
                }
            }
        }
        defer { watchdogTask?.cancel() }

        do {
            let response = try await performDataTaskOnce(
                on: session,
                preparedRequest: preparedRequest,
                request: request,
                observation: observation,
                onTaskCreated: { stallState?.install($0) }
            )
            stallState?.finish()
            return response
        } catch {
            watchdogTask?.cancel()
            if !Task.isCancelled, let freshSession = stallState?.consumeReplaySession() {
                let elapsed = Date().timeIntervalSince(startedAt)
                let remainingTimeout = max(12, request.policy.timeout - elapsed)
                var replayRequest = preparedRequest
                replayRequest.timeoutInterval = remainingTimeout
                do {
                    return try await performDataTaskOnce(
                        on: freshSession,
                        preparedRequest: replayRequest,
                        request: request,
                        observation: observation
                    )
                } catch {
                    invalidateSessionIfConnectionFailure(freshSession, policy: request.policy, host: host, error: error)
                    throw error
                }
            }
            stallState?.finish()
            invalidateSessionIfConnectionFailure(session, policy: request.policy, host: host, error: error)
            throw error
        }
    }

    private func performDataTaskOnce(
        on session: URLSession,
        preparedRequest: URLRequest,
        request: LegadoHTTPRequest,
        observation: DiagnosticRequestObservation?,
        onTaskCreated: ((URLSessionDataTask) -> Void)? = nil
    ) async throws -> LegadoHTTPResponse {
        let cancellation = HTTPTaskCancellation()
        let credentials = session.configuration.urlCredentialStorage
        let privacyDelegate = request.verifiesAnonymousHTTP && Self.hasNoSessionCredentials(credentials)
            && (session.configuration.httpAdditionalHeaders ?? [:]).isEmpty && request.policy.proxyURL == nil
            ? session.delegate as? LegadoHTTPRedirectDelegate : nil
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let task = dataTask(on: session, request: preparedRequest, policy: request.policy) { [weak self] data, response, error, truncated in
                    // 只有调用方真的取消了才算取消；会话被 invalidate 等其他原因的 .cancelled
                    // 仍要作为网络错误上报，否则阅读器会静默卡住。
                    let receipt = privacyDelegate?.finishPrivacyCheck(for: cancellation.taskIdentifier)
                    guard let self, !cancellation.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        var result = try self.makeResponse(
                            data: data,
                            response: response,
                            error: error,
                            request: request,
                            truncated: truncated
                        )
                        if let receipt, Self.hasNoSessionCredentials(credentials) {
                            result.requestPrivacy = receipt.privacy
                            result.directHTTP401ForFormatting = receipt.directHTTP401ForFormatting
                                && !session.configuration.httpShouldSetCookies && session.configuration.httpCookieStorage == nil
                        }
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                registerNetworkMetrics(for: task, observation: observation, in: session)
                cancellation.install(task)
                onTaskCreated?(task)
                privacyDelegate?.beginPrivacyCheck(for: task, prepared: preparedRequest)
                task.resume()
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// A private ephemeral store can be checked without enumerating any account, realm or
    /// credential. A shared store is never inspected; either way HTTP authentication proceeds normally.
    private static func hasNoSessionCredentials(_ storage: URLCredentialStorage?) -> Bool {
        guard let storage else { return true }
        return storage !== URLCredentialStorage.shared && storage.allCredentials.isEmpty
    }

    private func performSyncOnce(
        _ request: LegadoHTTPRequest,
        observation: DiagnosticRequestObservation?,
        checkCancellation: (() throws -> Void)?
    ) throws -> LegadoHTTPResponse {
        let session = session(for: request.policy)
        let preparedRequest = makeURLRequest(from: request)
        let reuse = commentReuseScope(request.policy.commentReuseScopeID)
        let reuseKey = ChapterCommentRequestReuse.key(for: preparedRequest, policy: request.policy)
        if let reuseKey, let cached = reuse?.response(for: reuseKey) { return cached }
        let inFlightHost = preparedRequest.url?.host ?? "?"
        func start(on session: URLSession) -> (URLSessionDataTask, SyncResponseBox) {
            let box = SyncResponseBox()
            inFlight.begin(inFlightHost)
            let task = dataTask(on: session, request: preparedRequest, policy: request.policy) { [weak self, inFlight] data, response, error, truncated in
                inFlight.end(inFlightHost)
                guard let self else {
                    box.set(.failure(CancellationError()))
                    return
                }
                // 完成回调跑在 callbackQueue（最多 4 个线程）上，里面会写 Cookie（锁内整库写 Keychain）。
                // SE 上回调队列被占满时，新连接的证书校验回调也排不上，握手卡死；这里记下慢的那几次。
                let callbackStart = Date()
                do {
                    box.set(.success(try self.makeResponse(
                        data: data,
                        response: response,
                        error: error,
                        request: request,
                        truncated: truncated
                    )))
                } catch {
                    box.set(.failure(error))
                }
                let callbackMs = Int(Date().timeIntervalSince(callbackStart) * 1000)
                if callbackMs >= 300 {
                    let setCookies = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Set-Cookie") != nil
                    self.slowRequestLog?("[net.callback] host=\(inFlightHost) makeResponse=\(callbackMs)ms setCookie=\(setCookies) callbackQueue=\(self.callbackQueue.operationCount)")
                }
            }
            registerNetworkMetrics(for: task, observation: observation, in: session)
            task.resume()
            return (task, box)
        }
        var activeSession = session
        var (task, box) = start(on: activeSession)
        let startedAt = Date()
        // 只有带我们 delegate 的会话才看得到握手和响应记录；看不到就不判定，免得把慢服务器当成死连接。
        var canDetectStall = activeSession.delegate is LegadoHTTPRedirectDelegate

        // 分片等待：脚本在规则引擎里同步执行时，调用它的 Swift 任务被取消（用户切换书源/分类）后，
        // 不能傻等满超时（默认 60 秒）——被取消却仍在阻塞的脚本会占着协作线程池的线程，
        // 快速切换几次就能把池子占满，新的加载拿不到线程，表现为卡死。
        let waitStartedAt = DispatchTime.now()
        let deadline = waitStartedAt + request.policy.timeout
        // URLSession exposes response headers as the first observable
        // connection milestone. The per-request timeout also covers read idle.
        let initialDeadline = request.policy.initialResponseTimeout.map { waitStartedAt + $0 }
        let readTimeout = request.policy.readTimeout
        var readDeadline = readTimeout.map { waitStartedAt + $0 }
        var receivedBytes: Int64 = 0
        var receivedHeaders = false
        while true {
            let responseDeadline = task.response == nil ? initialDeadline ?? deadline : deadline
            let slice = min(DispatchTime.now() + .milliseconds(100), deadline, responseDeadline, readDeadline ?? deadline)
            if box.wait(timeout: slice) { break }
            do {
                try Task.checkCancellation()
                try checkCancellation?()
            } catch {
                task.cancel()
                throw error
            }
            if let initialDeadline, task.response == nil, DispatchTime.now() >= initialDeadline {
                task.cancel()
                throw URLError(.timedOut)
            }
            if let readTimeout {
                let bytes = task.countOfBytesReceived
                let headers = task.response != nil
                if bytes != receivedBytes || headers != receivedHeaders {
                    readDeadline = .now() + readTimeout
                    receivedBytes = bytes
                    receivedHeaders = headers
                } else if let readDeadline, DispatchTime.now() >= readDeadline {
                    task.cancel()
                    throw URLError(.timedOut)
                }
            }
            if DispatchTime.now() >= deadline {
                // 在调用线程上记，不依赖回调队列：已收到响应却超时，说明回调没送达（回调队列被堵）。
                slowRequestLog?("[net.timeout] host=\(preparedRequest.url?.host ?? "?") state=\(task.state.rawValue) response=\(task.response != nil) received=\(task.countOfBytesReceived) sent=\(task.countOfBytesSent) callbackQueue=\(callbackQueue.operationCount) inFlightHost=\(inFlight.count(inFlightHost)) inFlightAll=\(inFlight.total)")
                task.cancel()
                _ = replaceSession(activeSession, for: request.policy)
                if let host = preparedRequest.url?.host { tlsActivity.clear(host: host) }
                throw ReaderError.jsTimeout("HTTP transport timed out")
            }
            // 已收到响应头或任何字节：连接是活的（可能只是正文下得慢），不再判定。
            if canDetectStall, task.response != nil || task.countOfBytesReceived > 0 {
                canDetectStall = false
            }
            if canDetectStall, let host = preparedRequest.url?.host,
               LegadoStalledConnectionPolicy.shouldRetry(
                   url: preparedRequest.url, startedAt: startedAt, now: Date(),
                   lastHandshake: tlsActivity.lastHandshake(host: host),
                   lastResponse: tlsActivity.lastResponse(host: host),
                   timeout: request.policy.timeout
               ) {
                // 连接没有任何回应：换掉整个会话（连同那条死连接），后续请求不再排到它上面。
                // 只重放幂等请求：时间戳证明不了服务器没处理过，POST 重放可能重复执行（如按次计数的正文）。
                canDetectStall = false
                let fresh = replaceSession(activeSession, for: request.policy)
                tlsActivity.clear(host: host)
                if LegadoStalledConnectionPolicy.isReplaySafe(method: preparedRequest.httpMethod) {
                    task.cancel()
                    activeSession = fresh
                    (task, box) = start(on: fresh)
                    slowRequestLog?("[net.retry] host=\(host) no response for \(Int(LegadoStalledConnectionPolicy.stallInterval))s; replaced the session and retrying on a fresh connection")
                } else {
                    slowRequestLog?("[net.retry] host=\(host) no response for \(Int(LegadoStalledConnectionPolicy.stallInterval))s; replaced the session, \(preparedRequest.httpMethod ?? "?") not replayed")
                }
            }
        }
        let response: LegadoHTTPResponse
        do {
            response = try box.result.get()
        } catch {
            invalidateSessionIfConnectionFailure(activeSession, policy: request.policy, host: preparedRequest.url?.host, error: error, checkTaskCancellation: false)
            throw error
        }
        if let reuseKey { reuse?.store(response, for: reuseKey) }
        return response
    }

    private func dataTask(
        on session: URLSession, request: URLRequest, policy: LegadoHTTPPolicy,
        completion: @escaping LegadoHTTPCompletion
    ) -> URLSessionDataTask {
        if let maximum = policy.maximumResponseBytes,
           let delegate = session.delegate as? LegadoHTTPRedirectDelegate {
            let task = session.dataTask(with: request)
            delegate.limitBody(for: task, to: maximum, completion: completion)
            return task
        }
        return session.dataTask(with: request) { data, response, error in
            completion(data, response, error, false)
        }
    }

    private func registerNetworkMetrics(
        for task: URLSessionTask,
        observation: DiagnosticRequestObservation?,
        in session: URLSession
    ) {
        guard let observation,
              let delegate = session.delegate as? LegadoHTTPRedirectDelegate else {
            return
        }
        delegate.observeNetworkMetrics(
            for: task,
            requestID: observation.requestID,
            startedAtNanos: observation.startedAtNanos,
            attempt: observation.attempt,
            method: observation.method,
            channel: observation.channel,
            observer: observation.observer
        )
    }

    private func makeURLRequest(from request: LegadoHTTPRequest) -> URLRequest {
        var urlRequest = request.urlRequest
        let headers = SourceCredentialPolicy.sanitizedHeaders(
            request.headers, sourceKey: request.policy.sourceKey, targetURL: request.url,
            forbidCookie: request.policy.forbidCookie || !request.policy.cookieAccessAllowed,
            allowsInsecureHTTP: request.policy.allowsInsecureHTTPCookies,
            cookieManager: cookieManager
        )
        for name in request.headers.keys where headers[name] == nil {
            urlRequest.setValue(nil, forHTTPHeaderField: name)
        }
        headers.forEach { urlRequest.setValue($1, forHTTPHeaderField: $0) }
        applyLegadoDefaultHeaders(to: &urlRequest, policy: request.policy)
        if !request.policy.forbidCookie,
           request.policy.sendStoredCookies,
           request.policy.cookieAccessAllowed,
           canAccessCredentials(for: request.url, policy: request.policy) {
            cookieJar(for: request.policy).applyCookies(to: &urlRequest, for: request.url)
        }
        return urlRequest
    }

    /// AnalyzeUrl requests and `java.ajax` share this transport boundary, so
    /// defaults belong here rather than in either caller. Android adds its
    /// default User-Agent only when a source did not provide one. Accept is
    /// kept at the app's existing `*/*` value; language and Referer remain
    /// source-controlled headers.
    private func applyLegadoDefaultHeaders(to request: inout URLRequest, policy: LegadoHTTPPolicy) {
        guard let sourceKey = policy.sourceKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sourceKey.isEmpty else {
            return
        }
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(HTTPUserAgent.legado, forHTTPHeaderField: "User-Agent")
        }
        if request.value(forHTTPHeaderField: "Accept") == nil {
            request.setValue("*/*", forHTTPHeaderField: "Accept")
        }
        if request.value(forHTTPHeaderField: "Connection") == nil {
            request.setValue("keep-alive", forHTTPHeaderField: "Connection")
        }
    }

    /// The source's own cookie partition (or the shared jar while isolation is off).
    private func cookieJar(for policy: LegadoHTTPPolicy) -> ScopedCookieJar {
        cookieManager.jar(for: policy.cookieOwner)
    }

    private func makeResponse(
        data: Data?,
        response: URLResponse?,
        error: Error?,
        request: LegadoHTTPRequest,
        truncated: Bool
    ) throws -> LegadoHTTPResponse {
        if let error {
            throw error
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ReaderError.networkFailure("HTTP transport response is not HTTP")
        }

        let responseURL = httpResponse.url ?? request.url
        let headers = httpResponse.allHeaderFields.reduce(into: [String: String]()) { partial, entry in
            partial[String(describing: entry.key)] = String(describing: entry.value)
        }
        if !request.policy.forbidCookie,
           request.policy.persistResponseCookies,
           request.policy.cookieAccessAllowed,
           canAccessCredentials(for: responseURL, policy: request.policy),
           let normalizedResponse = HTTPURLResponse(
               url: responseURL,
               statusCode: httpResponse.statusCode,
               httpVersion: "HTTP/1.1",
               headerFields: headers
           ) {
            // URLSession may expose Set-Cookie values as non-String objects
            // in allHeaderFields. Rebuilding the response with normalized
            // fields keeps CookieManager's parser deterministic.
            cookieJar(for: request.policy).extractAndStoreCookies(from: normalizedResponse, for: responseURL)
        }
        return LegadoHTTPResponse(
            data: data ?? Data(),
            statusCode: httpResponse.statusCode,
            headers: headers,
            finalURL: responseURL.absoluteString,
            truncated: truncated
        )
    }

    private func canAccessCredentials(for url: URL, policy: LegadoHTTPPolicy) -> Bool {
        return SourceCookiePolicy.allowsAccess(
            to: url, sourceKey: policy.sourceKey,
            allowsInsecureHTTP: policy.allowsInsecureHTTPCookies, cookieManager: cookieManager
        )
    }

    /// 这次请求用不用「不校验证书」的会话：规则显式要求，或者全局开关打开。
    private func allowsInsecureSSL(for policy: LegadoHTTPPolicy) -> Bool {
        policy.allowsInsecureSSL || trustsInvalidCertificates
    }

    /// 注入的共享会话若挂了自定义 URLProtocol（测试桩、回放夹具），按策略新建的会话也挂上它们。
    /// 否则带 Cookie、关重定向、禁缓存的请求会绕过桩直连网络。生产环境的共享会话只有系统默认协议，这里不加任何东西。
    static func inheritCustomProtocolClasses(from sharedSession: URLSession?, into configuration: URLSessionConfiguration) {
        let base = configuration.protocolClasses ?? []
        let known = Set(base.map { ObjectIdentifier($0) })
        let custom = (sharedSession?.configuration.protocolClasses ?? []).filter { !known.contains(ObjectIdentifier($0)) }
        guard !custom.isEmpty else { return }
        configuration.protocolClasses = custom + base
    }

    private func sessionKey(
        for policy: LegadoHTTPPolicy,
        insecureSSL: Bool,
        metricsObserver: (any LegadoHTTPTransportDiagnosticObserver)?
    ) -> SessionKey {
        SessionKey(
            timeout: policy.maximumResponseBytes == nil ? policy.timeout : timeout,
            boundedBody: policy.maximumResponseBytes != nil,
            followRedirects: policy.followRedirects,
            allowsInsecureSSL: insecureSSL,
            forbidCache: policy.forbidCache,
            proxyURL: policy.proxyURL,
            persistResponseCookies: policy.persistResponseCookies,
            cookieAccessAllowed: policy.cookieAccessAllowed,
            allowsInsecureHTTPCookies: policy.allowsInsecureHTTPCookies,
            sendStoredCookies: policy.sendStoredCookies,
            forbidCookie: policy.forbidCookie,
            forbidStoredHTTPAuthentication: policy.forbidStoredHTTPAuthentication,
            sourceKey: policy.sourceKey,
            cookieOwner: cookieManager.isolatesByOwner ? policy.cookieOwner : .unscoped,
            capturesNetworkMetrics: metricsObserver != nil
        )
    }

    private func session(for policy: LegadoHTTPPolicy) -> URLSession {
        let metricsObserver = diagnosticObserver
        let insecureSSL = allowsInsecureSSL(for: policy)
        let key = sessionKey(for: policy, insecureSSL: insecureSSL, metricsObserver: metricsObserver)
        if let sharedSession,
           policy.maximumResponseBytes == nil,
           policy.followRedirects,
           !insecureSSL,
           !policy.forbidCache,
           !policy.forbidStoredHTTPAuthentication,
           policy.proxyURL == nil,
           !policy.persistResponseCookies,
           !policy.sendStoredCookies {
            return sharedSession
        }

        lock.lock()
        if let existing = sessions[key] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let session = makeSession(for: policy, insecureSSL: insecureSSL, metricsObserver: metricsObserver)

        lock.lock()
        if let existing = sessions[key] {
            lock.unlock()
            session.finishTasksAndInvalidate()
            return existing
        }
        sessions[key] = session
        lock.unlock()
        return session
    }

    /// 判定连接已死后，用新会话（自带连接池）替换缓存里的旧会话：iOS 会把同主机的后续请求
    /// 继续塞进那条死掉的 HTTP/2 连接，不换会话就一个接一个卡满超时。旧会话里还在等的请求各自走完。
    private func replaceSession(_ stale: URLSession, for policy: LegadoHTTPPolicy) -> URLSession {
        let metricsObserver = diagnosticObserver
        let insecureSSL = allowsInsecureSSL(for: policy)
        let key = sessionKey(for: policy, insecureSSL: insecureSSL, metricsObserver: metricsObserver)
        lock.lock()
        if let current = sessions[key], current !== stale {
            lock.unlock()
            return current
        }
        let fresh = makeSession(for: policy, insecureSSL: insecureSSL, metricsObserver: metricsObserver)
        let replaced = sessions[key] != nil
        sessions[key] = fresh
        lock.unlock()
        // 别立刻作废旧会话：并发调用方可能刚从缓存拿到它、还没建任务，作废后建任务会失败。
        // 拿到会话到建任务只隔几行代码，晚几秒再收尾足够；旧会话里在跑的任务各自走完。
        if replaced {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.retiredSessionGrace) {
                stale.finishTasksAndInvalidate()
            }
        }
        return fresh
    }

    private static let retiredSessionGrace: TimeInterval = 5

    private func makeSession(
        for policy: LegadoHTTPPolicy,
        insecureSSL: Bool,
        metricsObserver: (any LegadoHTTPTransportDiagnosticObserver)?
    ) -> URLSession {
        var configuration = URLSessionConfiguration.ephemeral
        let sessionTimeout = policy.maximumResponseBytes == nil ? policy.timeout : timeout
        configuration.timeoutIntervalForRequest = sessionTimeout
        configuration.timeoutIntervalForResource = sessionTimeout
        configuration.httpMaximumConnectionsPerHost = 2
        // 连不上（含 DNS 解析失败）要立刻失败，与 Android OkHttp 一致。等连通会让坏线路
        // 白等满超时：书源的「线路故障自动切换」逐条试，SE 实测 8 条线路共卡 9 分钟。
        configuration.waitsForConnectivity = false
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        if policy.forbidCache {
            configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            configuration.urlCache = nil
        }
        if let proxyURL = policy.proxyURL, let proxy = ProxyConfig(url: proxyURL).authenticatedURL {
            ProxySupport.configure(configuration, with: ProxyConfig(url: proxy.absoluteString))
        }
        Self.inheritCustomProtocolClasses(from: sharedSession, into: configuration)
        configuration = configurationTransform(configuration)
        if policy.forbidStoredHTTPAuthentication { configuration.urlCredentialStorage = nil }

        if policy.maximumResponseBytes != nil || !policy.followRedirects || insecureSSL
            || policy.persistResponseCookies || policy.sendStoredCookies || metricsObserver != nil {
            let delegate = LegadoHTTPRedirectDelegate(
                followRedirects: policy.followRedirects,
                allowsInsecureSSL: insecureSSL,
                cookieManager: cookieManager,
                cookiePolicy: policy,
                slowRequestLog: slowRequestLog,
                tlsActivity: tlsActivity
            )
            return URLSession(configuration: configuration, delegate: delegate, delegateQueue: callbackQueue)
        }
        return sessionFactory(configuration)
    }

    private func isRecoverable(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        return [
            NSURLErrorTimedOut,
            NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorDNSLookupFailed
        ].contains(nsError.code)
    }

    /// 传输层连接故障（含断网、丢连接、超时、TLS 失败）：淘汰缓存会话并清除主机活跃时间戳，
    /// 避免网络恢复后重试继续排到旧连接池的死 HTTP/2 连接上。
    private func invalidateSessionIfConnectionFailure(
        _ session: URLSession,
        policy: LegadoHTTPPolicy,
        host: String?,
        error: Error,
        checkTaskCancellation: Bool = true
    ) {
        if checkTaskCancellation, Task.isCancelled { return }
        let nsError = error as NSError
        let isFailure = isRecoverable(error)
            || (nsError.domain == NSURLErrorDomain && [NSURLErrorNotConnectedToInternet, NSURLErrorSecureConnectionFailed].contains(nsError.code))
        guard isFailure else { return }
        _ = replaceSession(session, for: policy)
        if let host { tlsActivity.clear(host: host) }
    }

    private func shouldRetry(response: LegadoHTTPResponse, policy: LegadoHTTPPolicy) -> Bool {
        guard policy.retryOnHTTPStatus, let statusCode = response.statusCode else { return false }
        return !(200 ... 299).contains(statusCode)
    }

    private func retryDelay(attempt: Int) async throws {
        let delay = UInt64(Double(250_000_000) * pow(2, Double(max(attempt - 1, 0))))
        try await Task.sleep(nanoseconds: delay)
    }

    private func retryDelaySync(attempt: Int) {
        let delay = UInt32(min(Double(250_000_000) * pow(2, Double(max(attempt - 1, 0))) / 1_000_000, 2_000))
        Thread.sleep(forTimeInterval: Double(delay) / 1_000)
    }
}

/// Cancellation may arrive before a URLSession task has been installed.
private final class HTTPTaskCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    var taskIdentifier: Int? { lock.withLock { task?.taskIdentifier } }

    func install(_ task: URLSessionTask) {
        lock.lock()
        self.task = task
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = task
        lock.unlock()
        task?.cancel()
    }
}

/// Coordinates async 15s stall detection with `loadOnce` without double-resuming a continuation.
private final class AsyncStallReplayState: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var replaySession: URLSession?
    private var finished = false

    var activeTask: URLSessionDataTask? { lock.withLock { finished ? nil : task } }

    func install(_ task: URLSessionDataTask) {
        lock.withLock { if !finished { self.task = task } }
    }

    func beginReplay(on session: URLSession) -> URLSessionDataTask? {
        lock.withLock {
            guard !finished, replaySession == nil, let current = task else { return nil }
            replaySession = session
            return current
        }
    }

    func consumeReplaySession() -> URLSession? {
        lock.withLock {
            let pending = replaySession
            replaySession = nil; finished = true; task = nil
            return pending
        }
    }

    func finish() {
        lock.withLock { finished = true; task = nil; replaySession = nil }
    }
}

private final class SyncResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var storedResult: Result<LegadoHTTPResponse, Error>?

    func set(_ result: Result<LegadoHTTPResponse, Error>) {
        lock.lock()
        guard storedResult == nil else {
            lock.unlock()
            return
        }
        storedResult = result
        lock.unlock()
        semaphore.signal()
    }

    func wait(timeout: DispatchTime) -> Bool {
        semaphore.wait(timeout: timeout) == .success
    }

    var result: Result<LegadoHTTPResponse, Error> {
        lock.lock()
        defer { lock.unlock() }
        return storedResult ?? .failure(ReaderError.networkFailure("HTTP transport request did not complete"))
    }
}

/// OkHttp-compatible redirect normalization.
///
/// Static Swift mirror of OkHttp 5.3.2
/// `RetryAndFollowUpInterceptor.buildRedirectRequest`
/// (square/okhttp@parent-5.3.2,
/// `okhttp/src/commonJvmAndroid/kotlin/okhttp3/internal/http/RetryAndFollowUpInterceptor.kt`,
/// `HttpMethod.permitsRequestBody/redirectsToGet/redirectsWithBody` in `HttpMethod.kt`)
/// pinned by the empirical table in
/// `oracle/http-redirect/redirect-method-oracle.md`:
/// POST + 301/302/303 -> GET with the body dropped; POST + 307/308 ->
/// same method with the byte-identical body.
///
/// Foundation/CFNetwork re-sends POST on 301/302 (the n096 divergence), so
/// the delegate must normalize explicitly instead of forwarding the
/// proposed request verbatim.
enum LegadoHTTPRedirectNormalization {
    /// OkHttp `HttpMethod.permitsRequestBody`: everything except GET/HEAD.
    private static func permitsRequestBody(_ method: String) -> Bool {
        method != "GET" && method != "HEAD"
    }

    /// The OkHttp follow-up method for one redirect hop.
    /// GET/HEAD are never rewritten; PROPFIND keeps its method on every
    /// status; 307/308 preserve the method; every other method becomes GET
    /// on 300/301/302/303 (and any other 3xx).
    static func followUpMethod(statusCode: Int, previousMethod: String) -> String {
        let method = previousMethod.uppercased()
        guard method != "GET" && method != "HEAD" else { return method }
        if method != "PROPFIND" && statusCode != 307 && statusCode != 308 {
            return "GET"
        }
        return method
    }

    /// Whether OkHttp resends the previous hop's body: only PROPFIND and
    /// 307/308 keep it (`redirectsWithBody` / `HTTP_PERM_REDIRECT` /
    /// `HTTP_TEMP_REDIRECT`). Every other hop drops the body and strips the
    /// entity headers, even when the previous hop carried no body.
    static func preservesBody(statusCode: Int, previousMethod: String) -> Bool {
        let method = previousMethod.uppercased()
        if method == "GET" || method == "HEAD" { return true }
        return method == "PROPFIND" || statusCode == 307 || statusCode == 308
    }

    /// OkHttp drops `Authorization` when the redirect target cannot reuse the
    /// previous connection (different scheme/host/effective port).
    static func stripsAuthorization(from previousURL: URL?, to targetURL: URL?) -> Bool {
        guard let previousURL, let targetURL else { return false }
        guard previousURL.scheme?.lowercased() == targetURL.scheme?.lowercased(),
              previousURL.host?.lowercased() == targetURL.host?.lowercased() else {
            return true
        }
        func effectivePort(of url: URL) -> Int {
            if let port = url.port { return port }
            return url.scheme?.lowercased() == "https" ? 443 : 80
        }
        return effectivePort(of: previousURL) != effectivePort(of: targetURL)
    }

    /// Normalize Foundation's proposed redirect request to OkHttp semantics.
    /// `previousMethod` must be the method of the hop that received the
    /// redirect (URLSessionTask.currentRequest), not the original request:
    /// OkHttp evaluates every hop independently.
    static func normalizedRequest(
        proposed: URLRequest,
        response: HTTPURLResponse,
        previousMethod: String?
    ) -> URLRequest {
        var request = proposed
        let method = (previousMethod ?? proposed.httpMethod ?? "GET").uppercased()
        // Bodyless methods pass through untouched, exactly like OkHttp
        // (no method rewrite, no header strip).
        if permitsRequestBody(method) && !preservesBody(statusCode: response.statusCode, previousMethod: method) {
            // The GET-conversion branch: drop the body and strip entity
            // headers unconditionally, mirroring OkHttp.
            request.httpMethod = "GET"
            request.httpBody = nil
            request.httpBodyStream = nil
            for header in ["Content-Length", "Content-Type", "Transfer-Encoding"] {
                request.setValue(nil, forHTTPHeaderField: header)
            }
        } else {
            request.httpMethod = followUpMethod(statusCode: response.statusCode, previousMethod: method)
        }
        let previousURL = response.url
        if stripsAuthorization(from: previousURL, to: request.url) {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return request
    }
}

private final class LegadoHTTPRedirectDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct LimitedBody {
        let limit: Int
        let completion: LegadoHTTPCompletion
        var response: URLResponse? = nil
        var data = Data()
        var truncated = false
    }

    private let bodyLock = NSLock()
    private var limitedBodies: [Int: LimitedBody] = [:]

    fileprivate func limitBody(for task: URLSessionDataTask, to limit: Int, completion: @escaping LegadoHTTPCompletion) {
        bodyLock.lock()
        limitedBodies[task.taskIdentifier] = LimitedBody(limit: limit, completion: completion)
        bodyLock.unlock()
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        bodyLock.lock()
        limitedBodies[dataTask.taskIdentifier]?.response = response
        bodyLock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        bodyLock.lock()
        var stop = false
        if let limit = limitedBodies[id]?.limit, let count = limitedBodies[id]?.data.count {
            let remaining = limit - count
            limitedBodies[id]?.data.append(contentsOf: data.prefix(remaining))
            stop = data.count > remaining
            if stop { limitedBodies[id]?.truncated = true }
        }
        bodyLock.unlock()
        if stop { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        bodyLock.lock()
        let body = limitedBodies.removeValue(forKey: task.taskIdentifier)
        bodyLock.unlock()
        guard let body else { return }
        body.completion(body.data, body.response ?? task.response, body.truncated ? nil : error, body.truncated)
    }

    private struct MetricsObservation {
        let requestID: String
        let startedAtNanos: UInt64
        let attempt: Int
        let method: String
        let channel: LegadoHTTPTransportDiagnosticChannel
        let observer: any LegadoHTTPTransportDiagnosticObserver
    }

    private let followRedirects: Bool
    private let allowsInsecureSSL: Bool
    private let cookieManager: CookieManager
    private let cookiePolicy: LegadoHTTPPolicy
    private let metricsLock = NSLock()
    private var metricsObservations: [Int: MetricsObservation] = [:]
    private var connectionPrivacy = HTTPConnectionPrivacy()
    private var privacyChecks: [Int: (prepared: HTTPRequestPrivacy, result: HTTPRequestPrivacy, redirect: HTTPRefusalRedirect?,
                                     cookieOnlyCandidate: Bool, directForFormatting: Bool)] = [:]

    func beginPrivacyCheck(for task: URLSessionTask, prepared: URLRequest) {
        let expected = HTTPRequestPrivacy(request: prepared)
        let cookieOnly = prepared.allHTTPHeaderFields?.keys.contains { $0.caseInsensitiveCompare("Cookie") == .orderedSame } == true
            && HTTPRequestPrivacy.isOrdinaryGETIgnoringCookie(prepared)
        guard expected != .unverified || cookieOnly else { return }
        metricsLock.withLock { privacyChecks[task.taskIdentifier] = (expected, .unverified, nil, cookieOnly, false) }
    }

    func finishPrivacyCheck(for taskID: Int?) -> (privacy: HTTPRequestPrivacy, directHTTP401ForFormatting: Bool)? {
        guard let taskID else { return nil }
        return metricsLock.withLock {
            guard let result = privacyChecks.removeValue(forKey: taskID), connectionPrivacy.allowsAnonymousReceipts else { return nil }
            return (result.result, result.directForFormatting)
        }
    }
    private let slowRequestLog: (@Sendable (String) -> Void)?
    private let tlsActivity: LegadoTLSActivityTracker?

    init(
        followRedirects: Bool,
        allowsInsecureSSL: Bool,
        cookieManager: CookieManager,
        cookiePolicy: LegadoHTTPPolicy,
        slowRequestLog: (@Sendable (String) -> Void)? = nil,
        tlsActivity: LegadoTLSActivityTracker? = nil
    ) {
        self.followRedirects = followRedirects
        self.allowsInsecureSSL = allowsInsecureSSL
        self.cookieManager = cookieManager
        self.cookiePolicy = cookiePolicy
        self.slowRequestLog = slowRequestLog
        self.tlsActivity = tlsActivity
    }

    func observeNetworkMetrics(
        for task: URLSessionTask,
        requestID: String,
        startedAtNanos: UInt64,
        attempt: Int,
        method: String,
        channel: LegadoHTTPTransportDiagnosticChannel,
        observer: any LegadoHTTPTransportDiagnosticObserver
    ) {
        metricsLock.lock()
        metricsObservations[task.taskIdentifier] = MetricsObservation(
            requestID: requestID,
            startedAtNanos: startedAtNanos,
            attempt: attempt,
            method: method,
            channel: channel,
            observer: observer
        )
        metricsLock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        if let slowRequestLog {
            LegadoSlowRequestSummary.lines(for: metrics, url: task.originalRequest?.url).forEach(slowRequestLog)
        }
        if let host = task.originalRequest?.url?.host,
           metrics.transactionMetrics.contains(where: { $0.responseStartDate != nil }) {
            tlsActivity?.recordResponse(host: host)
        }
        metricsLock.lock()
        let observation = metricsObservations.removeValue(forKey: task.taskIdentifier)
        if let pending = privacyChecks[task.taskIdentifier], metrics.redirectCount == 0 {
            let transactions = metrics.transactionMetrics
            let direct = (1...2).contains(transactions.count) && transactions.allSatisfy {
                $0.resourceFetchType == .networkLoad && !$0.isProxyConnection
                    && $0.response is HTTPURLResponse && $0.request.url == task.originalRequest?.url
            }
            if direct, pending.cookieOnlyCandidate, let final = transactions.last?.response as? HTTPURLResponse {
                // Credential-bearing exchanges can only feed a host-isolated error formatter. Every
                // observed transaction must be this same GET/401, including a possible Basic replay.
                privacyChecks[task.taskIdentifier]?.directForFormatting = transactions.allSatisfy {
                    guard let response = $0.response as? HTTPURLResponse, response.statusCode == 401,
                          response.url == task.originalRequest?.url, HTTPRequestPrivacy.isOrdinaryGETIgnoringCookie($0.request),
                          response.value(forHTTPHeaderField: "WWW-Authenticate") == final.value(forHTTPHeaderField: "WWW-Authenticate"),
                          response.value(forHTTPHeaderField: "Content-Type") == final.value(forHTTPHeaderField: "Content-Type") else { return false }
                    return HTTPRefusalRedirect.hasOnlyHeaders(response, names: ["www-authenticate", "content-type", "content-length",
                                                                              "content-language", "cache-control", "connection", "date"])
                }
            }
            if direct, transactions.count == 1, let transaction = transactions.first {
                // CFNetwork can omit Cookie in metrics. Keep the stricter of the post-jar
                // request and the transaction's own request.
                let observed = HTTPRequestPrivacy(request: transaction.request)
                privacyChecks[task.taskIdentifier]?.result = pending.prepared.rawValue < observed.rawValue ? pending.prepared : observed
            } else if direct, transactions.count == 2, pending.prepared == .anonymous, transactions.allSatisfy({
                ($0.response as? HTTPURLResponse)?.statusCode == 401 && HTTPRequestPrivacy(request: $0.request) == .anonymous
            }) {
                // CFNetwork may repeat an unauthenticated Basic challenge without a redirect.
                // A pair of refusals can certify only this error callback, never reusable content.
                privacyChecks[task.taskIdentifier]?.result = .repeatedAnonymousRefusal
            }
        } else if let pending = privacyChecks[task.taskIdentifier], pending.prepared == .anonymous,
                  pending.redirect?.verifies(metrics, original: task.originalRequest?.url) == true {
            privacyChecks[task.taskIdentifier]?.result = .redirectedAnonymousRefusal
        }
        metricsLock.unlock()
        guard let observation else { return }

        let transactions = metrics.transactionMetrics
        observation.observer.recordEvent(
            LegadoHTTPTransportDiagnosticEvent(
                requestID: observation.requestID,
                startedAtNanos: observation.startedAtNanos,
                timestampNanos: DispatchTime.now().uptimeNanoseconds,
                attempt: observation.attempt,
                method: observation.method,
                channel: observation.channel,
                kind: .networkPhases,
                statusCode: nil,
                responseByteCount: nil,
                dnsLookupMs: Self.totalDuration(
                    transactions,
                    start: \.domainLookupStartDate,
                    end: \.domainLookupEndDate
                ),
                tcpConnectMs: Self.totalDuration(
                    transactions,
                    start: \.connectStartDate,
                    end: \.connectEndDate
                ),
                tlsHandshakeMs: Self.totalDuration(
                    transactions,
                    start: \.secureConnectionStartDate,
                    end: \.secureConnectionEndDate
                ),
                requestToFirstByteMs: Self.totalDuration(
                    transactions,
                    start: \.requestStartDate,
                    end: \.responseStartDate
                ),
                transactionCount: transactions.count,
                reusedConnectionCount: transactions.filter(\.isReusedConnection).count
            )
        )
    }

    private static func totalDuration(
        _ transactions: [URLSessionTaskTransactionMetrics],
        start: KeyPath<URLSessionTaskTransactionMetrics, Date?>,
        end: KeyPath<URLSessionTaskTransactionMetrics, Date?>
    ) -> Double? {
        let durations = transactions.compactMap { transaction -> Double? in
            guard let startDate = transaction[keyPath: start],
                  let endDate = transaction[keyPath: end],
                  endDate >= startDate else {
                return nil
            }
            return endDate.timeIntervalSince(startDate) * 1_000
        }
        guard !durations.isEmpty else { return nil }
        return durations.reduce(0, +)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let responseURL = response.url ?? task.currentRequest?.url ?? request.url
        if let responseURL,
           !cookiePolicy.forbidCookie,
           cookiePolicy.persistResponseCookies,
           cookiePolicy.cookieAccessAllowed,
           canAccessCredentials(for: responseURL, policy: cookiePolicy) {
            let headers = response.allHeaderFields.reduce(into: [String: String]()) { partial, entry in
                partial[String(describing: entry.key)] = String(describing: entry.value)
            }
            if let normalizedResponse = HTTPURLResponse(
                url: responseURL,
                statusCode: response.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            ) {
                cookieManager.jar(for: cookiePolicy.cookieOwner)
                    .extractAndStoreCookies(from: normalizedResponse, for: responseURL)
            }
        }
        // Normalize Foundation's proposed redirect to OkHttp semantics BEFORE
        // applying cookies: CFNetwork re-sends POST on 301/302 (n096), while
        // OkHttp converts POST + 301/302/303 to GET and preserves method +
        // body only on 307/308. `currentRequest` is the hop that received
        // this redirect (OkHttp evaluates every hop independently).
        var redirectedRequest = LegadoHTTPRedirectNormalization.normalizedRequest(
            proposed: request,
            response: response,
            previousMethod: task.currentRequest?.httpMethod
        )
        // Foundation may carry the preceding hop's Cookie/custom login
        // headers forward. Rebuild cookies for the new URL and never forward
        // account headers across origins, even between two permitted hosts.
        redirectedRequest.setValue(nil, forHTTPHeaderField: "Cookie")
        if let targetURL = redirectedRequest.url {
            var headers = redirectedRequest.allHTTPHeaderFields ?? [:]
            if LegadoHTTPRedirectNormalization.stripsAuthorization(from: responseURL, to: targetURL) {
                let sensitiveNames = SourceCredentialPolicy.sensitiveHeaderNames(
                    sourceKey: cookiePolicy.sourceKey, cookieManager: cookieManager
                )
                headers = headers.filter { !sensitiveNames.contains($0.key.lowercased()) }
            }
            headers = SourceCredentialPolicy.sanitizedHeaders(
                headers, sourceKey: cookiePolicy.sourceKey, targetURL: targetURL,
                forbidCookie: cookiePolicy.forbidCookie || !cookiePolicy.cookieAccessAllowed,
                allowsInsecureHTTP: cookiePolicy.allowsInsecureHTTPCookies, cookieManager: cookieManager
            )
            for name in (redirectedRequest.allHTTPHeaderFields ?? [:]).keys where headers[name] == nil {
                redirectedRequest.setValue(nil, forHTTPHeaderField: name)
            }
            headers.forEach { redirectedRequest.setValue($1, forHTTPHeaderField: $0) }
        }
        if !cookiePolicy.forbidCookie,
           cookiePolicy.sendStoredCookies,
           cookiePolicy.cookieAccessAllowed,
           let targetURL = redirectedRequest.url,
           canAccessCredentials(for: targetURL, policy: cookiePolicy) {
            cookieManager.jar(for: cookiePolicy.cookieOwner).applyCookies(to: &redirectedRequest, for: targetURL)
        }
        // Foundation may redact cookie values in metrics. Also inspect the final request after
        // the ordinary redirect delegate has added the target's own cookie partition.
        if followRedirects, !session.configuration.httpShouldSetCookies, session.configuration.httpCookieStorage == nil {
            metricsLock.withLock {
                if privacyChecks[task.taskIdentifier]?.prepared == .anonymous {
                    privacyChecks[task.taskIdentifier]?.redirect = HTTPRefusalRedirect(response, next: redirectedRequest)
                }
            }
        }
        completionHandler(followRedirects ? redirectedRequest : nil)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        // Preserve the normal challenge disposition. A client certificate, NTLM or Negotiate
        // challenge also taints future tasks on this session, including reused connections.
        metricsLock.withLock { connectionPrivacy.observedSessionChallenge(method: challenge.protectionSpace.authenticationMethod) }
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            tlsActivity?.recordHandshake(host: challenge.protectionSpace.host)
        }
        guard allowsInsecureSSL,
              challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    private func canAccessCredentials(for url: URL, policy: LegadoHTTPPolicy) -> Bool {
        return SourceCookiePolicy.allowsAccess(
            to: url, sourceKey: policy.sourceKey,
            allowsInsecureHTTP: policy.allowsInsecureHTTPCookies, cookieManager: cookieManager
        )
    }
}

/// 慢请求的连接明细：每次尝试（transaction）的协议、远端地址、是否复用连接，
/// 以及 DNS / 建连 / TLS / 首字节各段耗时。只记主机，不记路径、参数和正文。
enum LegadoSlowRequestSummary {
    static let threshold: TimeInterval = 5

    /// 每次尝试一行：诊断日志单行超过 300 字会被截断，多次尝试挤一行会丢信息。
    static func lines(for metrics: URLSessionTaskMetrics, url: URL?) -> [String] {
        let total = metrics.taskInterval.duration
        guard total >= threshold else { return [] }
        let prefix = "[net.slow] host=\(url?.host ?? "?") total=\(seconds(total)) tx=\(metrics.transactionMetrics.count)"
        guard !metrics.transactionMetrics.isEmpty else { return [prefix + " (no transaction)"] }
        return metrics.transactionMetrics.enumerated().map { index, transaction in
            prefix + " " + describe(transaction, index: index)
        }
    }

    private static func describe(_ transaction: URLSessionTaskTransactionMetrics, index: Int) -> String {
        var parts = ["#\(index)"]
        parts.append("proto=\(transaction.networkProtocolName ?? "-")")
        parts.append(transaction.isReusedConnection ? "reused" : "new")
        if transaction.isProxyConnection { parts.append("proxy") }
        if transaction.isCellular { parts.append("cellular") }
        if let address = transaction.remoteAddress {
            parts.append("remote=\(address):\(transaction.remotePort.map(String.init) ?? "-")")
        }
        parts.append("dns=\(milliseconds(transaction.domainLookupStartDate, transaction.domainLookupEndDate))")
        parts.append("connect=\(milliseconds(transaction.connectStartDate, transaction.connectEndDate))")
        parts.append("tls=\(milliseconds(transaction.secureConnectionStartDate, transaction.secureConnectionEndDate))")
        parts.append("ttfb=\(milliseconds(transaction.requestStartDate, transaction.responseStartDate))")
        parts.append("fetch=\(milliseconds(transaction.fetchStartDate, transaction.responseEndDate))")
        return parts.joined(separator: " ")
    }

    private static func milliseconds(_ start: Date?, _ end: Date?) -> String {
        guard let start else { return "-" }
        guard let end else { return "open" }
        return "\(Int(end.timeIntervalSince(start) * 1000))ms"
    }

    private static func seconds(_ interval: TimeInterval) -> String {
        String(format: "%.1fs", interval)
    }
}

/// 按主机记最近一次 TLS 握手走到验证证书、以及最近一次收到响应的时间，供死连接判定用。
final class LegadoTLSActivityTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var handshakes: [String: Date] = [:]
    private var responses: [String: Date] = [:]

    func recordHandshake(host: String, at date: Date = Date()) {
        lock.lock()
        handshakes[host.lowercased()] = date
        lock.unlock()
    }

    func recordResponse(host: String, at date: Date = Date()) {
        lock.lock()
        responses[host.lowercased()] = date
        lock.unlock()
    }

    func lastHandshake(host: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return handshakes[host.lowercased()]
    }

    func lastResponse(host: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return responses[host.lowercased()]
    }

    /// 断网或传输层连接故障后清掉该主机的历史活跃时间戳，避免重连后踩中死连接被 60s 窗口误判为“连接尚活”。
    func clear(host: String) {
        let key = host.lowercased()
        lock.lock()
        handshakes.removeValue(forKey: key)
        responses.removeValue(forKey: key)
        lock.unlock()
    }

    /// 网络路径切换或断线恢复时清空全部主机活跃记录，防止旧网络响应压制新连接的停滞检测。
    func clearAll() {
        lock.lock()
        handshakes.removeAll()
        responses.removeAll()
        lock.unlock()
    }
}

/// SE 实测（10-30）：同一主机的请求一个接一个卡满 60 秒，诊断显示连接已用 HTTP/2 建好、
/// 请求发出后毫无回应；换个会话访问同一服务器 2 秒就回。手机网络会悄悄丢掉空闲连接，
/// iOS 不知道，还把后续请求塞进这条死连接（*.langge.uk 共用证书和 IP，连「换线路」也在同一条上）。
/// Android OkHttp 有 15 秒连接超时并换连接重试，iOS 没有。这里在「15 秒毫无回应（没收到响应头
/// 或任何字节）、本次请求期间该主机没有新的握手、且最近 60 秒该主机没回过任何响应」时判定连接已死，
/// 换掉会话；只有幂等请求会在新连接上重放。连接活着、只是服务器慢的情况都不处理。
enum LegadoStalledConnectionPolicy {
    static let stallInterval: TimeInterval = 15
    static let recentResponseWindow: TimeInterval = 60

    static func shouldRetry(
        url: URL?, startedAt: Date, now: Date,
        lastHandshake: Date?, lastResponse: Date?, timeout: TimeInterval
    ) -> Bool {
        guard url?.scheme?.lowercased() == "https",
              timeout >= stallInterval * 2,
              now.timeIntervalSince(startedAt) >= stallInterval else { return false }
        if let lastHandshake, lastHandshake >= startedAt { return false }
        if let lastResponse, startedAt.timeIntervalSince(lastResponse) < recentResponseWindow { return false }
        return true
    }

    /// 只有幂等方法才自动重放；POST 等只换会话，让后续请求走新连接。
    static func isReplaySafe(method: String?) -> Bool {
        ["GET", "HEAD", "OPTIONS"].contains((method ?? "GET").uppercased())
    }
}

/// 按主机数同步请求的在途数（建任务 +1，完成回调 -1）：超时时一起记下，用来区分「请求在本地排队
/// （同主机连接数被别的卡住请求占满）」和「回调没送达」（完成回调不跑，计数就不降）。
final class LegadoHostInFlightCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    func begin(_ host: String) {
        lock.lock()
        counts[host, default: 0] += 1
        lock.unlock()
    }

    func end(_ host: String) {
        lock.lock()
        counts[host] = max((counts[host] ?? 1) - 1, 0)
        lock.unlock()
    }

    func count(_ host: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[host] ?? 0
    }

    var total: Int {
        lock.lock()
        defer { lock.unlock() }
        return counts.values.reduce(0, +)
    }
}
