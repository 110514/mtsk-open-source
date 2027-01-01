//
//  XBSTransport.swift
//  mtsk
//
//  `LPNetWork` 的调度部分（白皮书 §5.1、§5.3）：缓存策略、请求前延时、失败重试，
//  真正的 HTTP 交给共享的 `ResponseLoader`（Cookie 分区、证书、代理、限流都在那里）。
//
//  与原版的差别：
//  - 三种普通通道共用 HTTP 客户端，按各自的状态码处理方式返回数据或重试；
//  - 缓存按 Cookie 属主分区：Cookie 按书源隔离（有意偏离），同一 URL 在两个书源下可能是两份内容；
//  - WebView 请求交给 `XBSWebViewLoader`，同样过缓存与请求前延时；只试一次（失败要等满收尾时间，重试代价太大）。
//    没有装 WebView 的传输层直接报错，不悄悄当普通请求发。
//

import Foundation

/// 发 HTTP 的那一层。`ResponseLoader` 直接满足，测试里换成桩。
protocol XBSHTTPLoading {
    func load(_ request: RequestDescriptor) async throws -> LoadedResponse
}

extension ResponseLoader: XBSHTTPLoading {}

enum XBSTransportError: Error, Equatable, LocalizedError {
    /// 原版香色 `LPNetWork` 遇到非 2xx HTTP 状态码时的内部回调文案，仅用于 `xbsConfigError` 兼容契约。
    static let httpStatusConfigError = "无内容1"

    case cacheMiss
    case webViewUnavailable
    case httpStatus(Int)
    case comicRetryAfter(status: Int, seconds: TimeInterval)

    var errorDescription: String? {
        switch self {
        case .cacheMiss: return "找不到缓存"
        case .webViewUnavailable: return "香色内核没有可用的 WebView"
        case .httpStatus(let status): return "书源请求失败（HTTP \(status)）"
        case .comicRetryAfter(let status, _): return "书源请求限流（HTTP \(status)），请稍后重试"
        }
    }

    var failureReason: String? {
        switch self {
        case .httpStatus(let status), .comicRetryAfter(let status, _): return "HTTP \(status)"
        default: return nil
        }
    }

    var allowsRetry: Bool {
        if case .httpStatus = self { return true }
        return false
    }
}

struct XBSFetchedResponse: Sendable, Equatable {
    let data: Data
    let finalURL: String
    let isFromCache: Bool
    /// WebView 交回的是页面里已经解好的文本（按 UTF-8 编码成字节），不能再按 `responseEncode` 解一次。
    var isWebViewText = false
    /// HTTP 响应状态码（缓存兼容旧条目时可为 nil）。
    var statusCode: Int? = nil
    var responseHeaders: [String: String]? = nil
    var requestCount = 1
    var lastNetworkError: String?
    var allowsAnonymousScriptValues = false
    var requiresIsolatedNoticeFormatter = false
    var requestPrivacy: HTTPRequestPrivacy = .unverified
    var verifiedAnonymousHTTP: Bool { requestPrivacy == .anonymous }
    var verifiedDisplayOnlyHTTP: Bool { requestPrivacy == .anonymous || requestPrivacy == .displayPreferencesOnly }
    var verifiedAnonymousRefusalHTTP: Bool { statusCode == 401 && requestPrivacy.permitsRefusalCallback }
}

/// The only cookie information retained with a script response is a validated, host-only display preference.
struct XBSResponseDisplayPreference: Codable, Equatable {
    enum SameSite: String, Codable { case strict = "Strict", lax = "Lax", none = "None" }
    enum AnonymousScope: String, Codable { case displayDirectory, undisclosed }

    let name: String
    let value: String
    /// Older owner cache entries were only ever recorded for the root path.
    let path: String?
    let maxAge: UInt32?
    let expires: Date?
    let singleDisplayField: Bool?
    let anonymousScope: AnonymousScope?
    let sameSite: SameSite?
    let secure: Bool

    private enum CodingKeys: String, CodingKey {
        case name, value, path, maxAge, expires, sameSite, secure, anonymousScope
        // Preserve existing owner-cache entries written for a standalone language declaration.
        case singleDisplayField = "singleLanguageField"
    }

    init?(headers: [String: String], url: URL, declaredSource: URL? = nil, verifiedAnonymous: Bool = false,
          visibleResource: URL? = nil, allowsDisplayDirectory: Bool = false) {
        let fields = headers.filter { $0.key.caseInsensitiveCompare("Set-Cookie") == .orderedSame }
        guard fields.count == 1, let field = fields.first?.value, field.utf8.count <= 2048,
              !headers.keys.contains(where: { $0.caseInsensitiveCompare("Set-Cookie2") == .orderedSame }),
              field.rangeOfCharacter(from: .controlCharacters) == nil,
              let declaration = Self.publicDeclaration(in: field, for: url), declaration.utf8.count <= 512 else { return nil }
        let parts = declaration.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        let pair = parts[0].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard pair.count == 2 else { return nil }
        name = String(pair[0]); value = String(pair[1])
        var cookiePath: String?, age: UInt32?, expiry: Date?, site: SameSite?, secureFlag = false
        var attributes = Set<String>()
        for part in parts.dropFirst() {
            let pieces = part.components(separatedBy: "=")
            let key = pieces[0].lowercased()
            guard attributes.insert(key).inserted else { return nil }
            switch (key, pieces.count) {
            case ("path", 2): cookiePath = pieces[1]
            case ("expires", 2):
                guard let date = Self.date(pieces[1]) else { return nil }
                expiry = date
            case ("max-age", 2):
                guard pieces[1].utf8.allSatisfy({ (48...57).contains($0) }),
                      let seconds = UInt32(pieces[1]), seconds > 0 else { return nil }
                age = seconds
            case ("samesite", 2):
                guard let policy = SameSite(rawValue: pieces[1].capitalized) else { return nil }
                site = policy
            case ("secure", 1): secureFlag = true
            default: return nil
            }
        }
        guard let cookiePath else { return nil }
        expires = expiry; maxAge = age; sameSite = site; secure = secureFlag
        singleDisplayField = declaration == field
        if Self.pathIsKnown(cookiePath, to: url, declaredSource: singleDisplayField == true ? declaredSource : nil)
            || (singleDisplayField == true && Self.publicReferenceContains(cookiePath, at: url, reference: visibleResource)) {
            path = cookiePath
            anonymousScope = nil
        } else {
            // A Cookie Path controls future transmissions. Only separately verified, standalone
            // display preferences can contribute a public response field from an unrelated scope.
            let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": field], for: url)
            guard singleDisplayField == true, cookies.count == 1, let cookie = cookies.first,
                  cookie.name == name, cookie.value == value, cookie.path == cookiePath,
                  cookie.domain.caseInsensitiveCompare(url.host ?? "") == .orderedSame,
                  XBSSitePreferenceStore.isDisplayPreference(cookie) else { return nil }
            if Self.isDisplayDirectory(cookiePath, for: cookie) {
                guard verifiedAnonymous || allowsDisplayDirectory else { return nil }
                path = cookiePath
                anonymousScope = .displayDirectory
            } else {
                // No unrecognized directory string goes to a script or the response cache.
                // Omit the attribute only for a simple directory, never for an account-like path.
                guard verifiedAnonymous, Self.isUnidentifiedDirectory(cookiePath) else { return nil }
                path = nil
                anonymousScope = .undisclosed
            }
        }
        guard fieldValue(for: url, declaredSource: declaredSource, visibleResource: visibleResource) != nil else { return nil }
    }

    private static let httpDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        formatter.isLenient = false
        return formatter
    }()

    private static func date(_ text: String) -> Date? {
        guard text.utf8.count == 29, let date = httpDate.date(from: text),
              httpDate.string(from: date) == text else { return nil }
        return date
    }

    private static func publicDeclaration(in field: String, for url: URL) -> String? {
        guard field.contains(",") else { return field }
        // URLSession folds repeated fields. A standard cookie date contains one comma of its own.
        // Foundation must assign a dated declaration to the same cookie in isolation and in the fold.
        guard !field.contains("\""), !field.contains("\\") else { return nil }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": field], for: url)
        guard (1...8).contains(cookies.count), Set(cookies.map { $0.name.lowercased() }).count == cookies.count else { return nil }
        let parsed = Dictionary(uniqueKeysWithValues: cookies.map { ($0.name.lowercased(), $0) })
        var parts: [String: String] = [:]
        var commaParts = field.components(separatedBy: ",").makeIterator()
        while let piece = commaParts.next() {
            var declaration = piece.trimmingCharacters(in: .whitespaces)
            let name = String(declaration.prefix { $0 != "=" }).lowercased()
            guard let cookie = parsed[name], parts[name] == nil else { return nil }
            var attributes = declaration.components(separatedBy: ";").dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }
            if let last = attributes.last, last.lowercased().hasPrefix("expires=") {
                guard let rest = commaParts.next() else { return nil }
                declaration += "," + rest
                attributes = declaration.components(separatedBy: ";").dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }
            }
            let dates = attributes.filter { $0.lowercased().hasPrefix("expires=") }
            if let attribute = dates.first {
                // Foundation may cap future expiries. Compare the platform's effective dates
                // for this declaration alone and inside the folded response.
                let isolated = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": declaration], for: url)
                let timestamp = String(attribute.dropFirst(8))
                let syntax = #"\A(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), [0-9]{2} (?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) [0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2} GMT\z"#
                guard dates.count == 1, date(timestamp) != nil || (cookie.isHTTPOnly && timestamp.range(of: syntax, options: .regularExpression) != nil),
                      isolated.count == 1, let single = isolated.first, single.name == cookie.name,
                      single.isHTTPOnly == cookie.isHTTPOnly, single.domain == cookie.domain,
                      single.path == cookie.path, single.isSecure == cookie.isSecure else { return nil }
                switch (single.expiresDate, cookie.expiresDate) {
                case let (one?, folded?) where abs(one.timeIntervalSince(folded)) <= 1: break
                case (nil, nil) where cookie.isHTTPOnly: break
                default: return nil
                }
            }
            if parts.count + 1 < cookies.count {
                guard let end = attributes.last?.lowercased() else { return nil }
                let fixed = ["httponly", "secure", "samesite=lax", "samesite=strict", "samesite=none"].contains(end)
                let age = end.dropFirst(8)
                let maxAge = end.hasPrefix("max-age=") && age.utf8.allSatisfy { (48...57).contains($0) } && UInt32(age) != nil
                guard fixed || maxAge || end.hasPrefix("expires=") && !dates.isEmpty else { return nil }
            }
            parts[name] = declaration
        }
        guard parts.count == cookies.count else { return nil }
        let readable = cookies.filter { !$0.isHTTPOnly }
        guard readable.count == 1, let cookie = readable.first, XBSSitePreferenceStore.isDisplayPreference(cookie) else { return nil }
        return parts[cookie.name.lowercased()]
    }

    func pathIsKnown(to url: URL, declaredSource: URL? = nil, visibleResource: URL? = nil) -> Bool {
        if let anonymousScope {
            guard singleDisplayField == true else { return false }
            switch anonymousScope {
            case .undisclosed: return path == nil
            case .displayDirectory:
                guard let path, let host = url.host,
                      let cookie = HTTPCookie(properties: [.name: name, .value: value, .domain: host, .path: path]),
                      XBSSitePreferenceStore.isDisplayPreference(cookie) else { return false }
                return Self.isDisplayDirectory(path, for: cookie)
            }
        }
        let scope = path ?? "/"
        return Self.pathIsKnown(scope, to: url, declaredSource: singleDisplayField == true ? declaredSource : nil)
            || (singleDisplayField == true && Self.publicReferenceContains(scope, at: url, reference: visibleResource))
    }

    private static func isDisplayDirectory(_ scope: String, for cookie: HTTPCookie) -> Bool {
        let language = ["lang", "language", "locale", "reader_lang", "reader_language"].contains(cookie.name.lowercased())
        let directories = language ? ["languages", "locales", "i18n"] : ["themes", "appearance"]
        return directories.contains { name in
            scope == "/\(name)/" || scope == "/\(name)/\(cookie.value)/"
        }
    }

    private static func isUnidentifiedDirectory(_ path: String) -> Bool {
        guard path.range(of: #"\A/[a-z]{2,14}(?:-[a-z]{2,14}){0,2}/\z"#, options: .regularExpression) != nil else { return false }
        let privateNames: Set<Substring> = ["user", "users", "account", "accounts", "private", "member", "members", "session",
                                            "token", "profile", "profiles", "login", "auth", "admin", "id", "key", "secret"]
        return path.dropFirst().dropLast().split(separator: "-").allSatisfy { !privateNames.contains($0) }
    }

    private static func publicReferenceContains(_ scope: String, at recipient: URL, reference: URL?) -> Bool {
        guard let reference, scope.hasPrefix("/"), scope.utf8.count <= 128, !scope.contains("//") else { return false }
        let parts = scope.split(separator: "/")
        guard (1...3).contains(parts.count), parts.allSatisfy({ isUnidentifiedDirectory("/" + $0 + "/") }) else { return false }
        return SourceOriginPolicy.allowsCredentialAccess(to: reference, sourceKey: recipient.absoluteString)
            && Self.pathIsKnown(scope, to: reference, declaredSource: nil)
    }

    /// This public URL is independently visible to the rule in the filtered response headers.
    static func visibleContentLocation(for request: XBSRequest, finalURL: String, visibleHeaders: [String: String]?) -> URL? {
        guard let visibleHeaders else { return nil }
        let matches = visibleHeaders.filter { $0.key.caseInsensitiveCompare("Content-Location") == .orderedSame }
        guard matches.count == 1, let text = matches.first?.value, !text.isEmpty, text.utf8.count <= 512,
              allowsPublicDirectory(for: request, finalURL: finalURL), let endpoint = URL(string: finalURL) else { return nil }
        let invalid = CharacterSet(charactersIn: ",?#%@\\").union(.whitespacesAndNewlines).union(.controlCharacters)
        guard text.rangeOfCharacter(from: invalid) == nil, !text.hasPrefix("//"), let parts = URLComponents(string: text),
              parts.user == nil, parts.password == nil,
              !parts.percentEncodedPath.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let url = URL(string: text, relativeTo: endpoint)?.absoluteURL,
              SourceOriginPolicy.allowsCredentialAccess(to: url, sourceKey: finalURL) else { return nil }
        return url
    }

    static func allowsPublicDirectory(for request: XBSRequest, finalURL: String) -> Bool {
        guard request.url == finalURL, !request.isPOST, request.httpParams == nil, request.headers.isEmpty,
              let address = URLComponents(string: finalURL) else { return false }
        return address.user == nil && address.password == nil && address.query == nil && address.fragment == nil
    }

    private static func pathIsKnown(_ scope: String, to url: URL, declaredSource: URL?) -> Bool {
        if scope == "/" { return true }
        guard scope.hasPrefix("/"), scope.utf8.count <= 128, !scope.contains("//"),
              scope.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 47, 95].contains($0) }),
              !scope.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return false }
        func containsPath(_ address: URL) -> Bool {
            guard let actual = URLComponents(url: address, resolvingAgainstBaseURL: false)?.percentEncodedPath else { return false }
            return actual == scope || actual.hasPrefix(scope.hasSuffix("/") ? scope : scope + "/")
        }
        if containsPath(url) { return true }
        guard let declaredSource,
              SourceOriginPolicy.allowsCredentialAccess(to: url, sourceKey: declaredSource.absoluteString) else { return false }
        return containsPath(declaredSource)
    }

    func fieldValue(for url: URL, declaredSource: URL? = nil, visibleResource: URL? = nil) -> String? {
        let scope = path ?? "/"
        guard let host = url.host, pathIsKnown(to: url, declaredSource: declaredSource, visibleResource: visibleResource),
              !secure || url.scheme?.lowercased() == "https",
              sameSite != SameSite.none || secure, maxAge != 0,
              let cookie = HTTPCookie(properties: [.name: name, .value: value, .domain: host, .path: scope]),
              cookie.name == name, cookie.value == value, XBSSitePreferenceStore.isDisplayPreference(cookie) else { return nil }
        var fields = ["\(cookie.name)=\(cookie.value)"]
        if anonymousScope != .undisclosed { fields.append("Path=\(scope)") }
        if let maxAge { fields.append("Max-Age=\(maxAge)") }
        if let expires { fields.append("Expires=\(Self.httpDate.string(from: expires))") }
        if let sameSite { fields.append("SameSite=\(sameSite.rawValue)") }
        if secure { fields.append("Secure") }
        return fields.joined(separator: "; ")
    }
}

enum XBSRequestCacheContext {
    /// 用户主动重试或登录后恢复期间置为 true：跳过 XBS 盘缓存读取，网络成功后仍写回最新缓存。
    @TaskLocal static var bypassRead = false

    /// 统一封装绕过 XBS 磁盘缓存读取的作用域（继承调用方隔离域）。
    /// iOS 16.0–16.3 的 `TaskLocal.withValue` 存在运行时崩溃风险，旧系统降级为默认缓存策略。
    static func withBypassRead<T>(
        isolation: isolated (any Actor)? = #isolation,
        _ operation: () async throws -> T
    ) async rethrows -> T {
        if #available(iOS 17.0, *) {
            return try await $bypassRead.withValue(true, operation: operation, isolation: isolation)
        }
        return try await operation()
    }
}

/// 不可变；`loader` 是全 App 共用、本来就被并发调用的 `ResponseLoader`（测试里是加锁的桩）。
struct XBSTransport: @unchecked Sendable {
    let loader: XBSHTTPLoading
    let cache: XBSResponseCache
    var webView: (any XBSWebViewLoading)?
    var cookieManager: CookieManager = .shared
    var readingPreferences: XBSSitePreferenceAccess?
    var copyCacheGrant: XBSAnonymousCacheGrant?
    var anonymousCopy: XBSAnonymousRuleCopy?
    var now: @Sendable () -> Date = { Date() }
    var sleep: @Sendable (TimeInterval) async throws -> Void = { seconds in
        // 书源给的 requestDelay 不可信：超大值换算成纳秒会让 UInt64(_:) 崩溃，最多等一分钟。
        guard seconds.isFinite, seconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(min(seconds, 60) * 1_000_000_000))
    }

    /// - Parameter cookieOwnerKey: 书源的 Cookie 分区；`nativeTool.cookieByKey` 读的是同一个分区。
    func fetch(_ request: XBSRequest, cookieOwnerKey: String?, includeResponseHeaders: Bool = false,
               sourceOrigin: String? = nil, allowsAnonymousPublicRefusal: Bool = false,
               declaredLogin: XBSLoginDescriptor? = nil,
               onPublicBodyDenied: ((Data, [String: String]) -> Void)? = nil,
               permitsPublicVerificationNotice: Bool = false) async throws -> XBSFetchedResponse {
        let key = Self.ownerCacheKey(for: request, owner: cookieOwnerKey)
        if let cached = cachedResponse(for: request, key: key, ownerKey: cookieOwnerKey,
                                       includeResponseHeaders: includeResponseHeaders, sourceOrigin: sourceOrigin,
                                       allowsAnonymousScope: declaredLogin == nil) {
            return cached
        }
        let guestCopy = anonymousCopy.flatMap {
            $0.guestURL(for: request, owner: cookieOwnerKey, manager: cookieManager) == nil ? nil : $0
        }
        let anonymousCache = XBSAnonymousResponseCache(request: request, owner: cookieOwnerKey, cache: cache, clock: now,
                                                      copyGrant: copyCacheGrant, anonymousCopy: guestCopy)
        if let entry = anonymousCache?.entry(for: request) {
            return XBSFetchedResponse(data: entry.data, finalURL: entry.finalURL, isFromCache: true,
                                      statusCode: entry.statusCode,
                                      responseHeaders: includeResponseHeaders ? entry.responseHeaders.map { scriptResponseHeaders($0, ownerKey: cookieOwnerKey) } : nil)
        }
        if request.cachePolicy == .cacheOnly { throw XBSTransportError.cacheMiss }

        let cacheWriteToken = cache.writeToken(forOwnerKey: cookieOwnerKey)

        if request.requestDelay > 0 { try await sleep(request.requestDelay) }

        if let options = request.webView {
            guard let webView else { throw XBSTransportError.webViewUnavailable }
            // 页面在 WebKit 自己的进程里加载，这几秒不占协作线程，准入名额先让出去——HTTP 那条路
            // （`ResponseLoader.load`）一直如此。原来整页加载期间都占着名额（4 核余量里的一个），
            // 搜索时 WebView 车道一开，普通源解析就要排队。
            let webViewRequest = Self.webViewRequest(for: request, options: options, cookieOwnerKey: cookieOwnerKey)
            let loaded = try await SourcePipelineAdmission.yieldingPermit {
                try await webView.load(webViewRequest)
            }
            if request.cacheTime > 0, !loaded.isProvisionalFailureFallback {
                cache.store(XBSResponseCache.Entry(data: loaded.data, finalURL: loaded.finalURL, storedAt: now(), isWebViewText: true),
                            key: key, ownerKey: cookieOwnerKey, writeToken: cacheWriteToken)
            }
            return XBSFetchedResponse(data: loaded.data, finalURL: loaded.finalURL, isFromCache: false, isWebViewText: true)
        }

        var lastError: Error = XBSTransportError.cacheMiss
        var lastNetworkError: String?
        for attempt in 0..<max(0, request.tryCount) {
            try Task.checkCancellation()
            do {
                var descriptor = Self.descriptor(for: withReadingPreferences(request, owner: cookieOwnerKey), cookieOwnerKey: cookieOwnerKey)
                let anonymousRefusal = allowsAnonymousPublicRefusal && canObserveAnonymousRequest(
                    request, owner: cookieOwnerKey, sourceOrigin: sourceOrigin, declaredLogin: declaredLogin
                )
                let mayFormatDenial = onPublicBodyDenied != nil && allowsAnonymousPublicRefusal && declaredLogin == nil
                    && canFormatDeniedRequest(request, owner: cookieOwnerKey, sourceOrigin: sourceOrigin)
                if anonymousCache != nil || guestCopy != nil || anonymousRefusal || mayFormatDenial {
                    descriptor.verifiesAnonymousHTTP = true
                }
                let loaded = try await loader.load(descriptor)
                if var failure = Self.accessFailure(for: loaded, request: request) {
                    invalidateCache(for: request, cookieOwnerKey: cookieOwnerKey)
                    if anonymousRefusal, loaded.verifiedAnonymousRefusalHTTP,
                       permitsRefusalDestination(loaded, request: request, initialURL: descriptor.url, owner: cookieOwnerKey,
                                                 sourceOrigin: sourceOrigin, declaredLogin: declaredLogin),
                       let publicHeaders = Self.publicRefusalHeaders(loaded) {
                        guard request.acceptsHTTPErrorResponses else { throw XBSTransportError.httpStatus(401) }
                        return XBSFetchedResponse(data: loaded.rawData, finalURL: loaded.finalURL, isFromCache: false,
                                                  statusCode: 401, responseHeaders: includeResponseHeaders ? scriptResponseHeaders(publicHeaders, ownerKey: cookieOwnerKey, validatedRefusal: true) : nil,
                                                  requestCount: attempt + 1, lastNetworkError: lastNetworkError, requestPrivacy: loaded.requestPrivacy)
                    }
                    if loaded.statusCode == 401 {
                        let sameOrigin = sourceOrigin.map {
                            SourceOriginPolicy.allowsCredentialAccess(to: descriptor.url, sourceKey: $0)
                                && SourceOriginPolicy.allowsCredentialAccess(to: loaded.finalURL, sourceKey: $0)
                        } ?? false
                        failure.xbsHTTPRefusal = .init(publicScheme: sameOrigin ? Self.publicRefusalScheme(loaded.headers) : nil)
                        if !request.acceptsHTTPErrorResponses {
                            failure.xbsConfigError = XBSTransportError.httpStatusConfigError
                        } else if let onPublicBodyDenied, declaredLogin == nil, sameOrigin, loaded.finalURL == descriptor.url {
                            let directAnonymous = anonymousRefusal && loaded.verifiedAnonymousRefusalHTTP && loaded.requestPrivacy != .redirectedAnonymousRefusal
                            if (mayFormatDenial && loaded.directHTTP401ForFormatting) || directAnonymous,
                               let publicHeaders = Self.publicRefusalHeaders(loaded, permitsVerificationNotice: directAnonymous) {
                                // Only these validated public fields enter the one-shot formatter.
                                // The caller still receives the same protected host error.
                                let fields = publicHeaders.filter { ["www-authenticate", "content-type"].contains($0.key.lowercased()) }
                                let visible = scriptResponseHeaders(fields, ownerKey: cookieOwnerKey, validatedRefusal: true)
                                if visible.count == 2, permitsPublicVerificationNotice, directAnonymous,
                                   Self.isPlainVerificationNotice(loaded), Self.publicRefusalScheme(loaded.headers) != nil {
                                    return XBSFetchedResponse(data: loaded.rawData, finalURL: loaded.finalURL, isFromCache: false,
                                                              statusCode: 401, responseHeaders: visible, requestCount: attempt + 1,
                                                              requiresIsolatedNoticeFormatter: true, requestPrivacy: loaded.requestPrivacy)
                                }
                                if visible.count == 2 { onPublicBodyDenied(loaded.rawData, visible) }
                            }
                        }
                    }
                    throw ReaderError.sourceAccessDenied(failure)
                }
                if !request.acceptsHTTPErrorResponses, let status = loaded.statusCode,
                   !(200...299).contains(status), status != 401, status != 403 {
                    if ChapterContentManifestOptions.preservesXBSConnectionErrors, !request.isPOST,
                       status == 429 || status == 503,
                       let field = loaded.headers.first(where: { $0.key.caseInsensitiveCompare("Retry-After") == .orderedSame })?.value,
                       let seconds = Self.comicRetryDelay(field, now: now()) {
                        throw XBSTransportError.comicRetryAfter(status: status, seconds: seconds)
                    }
                    throw XBSTransportError.httpStatus(status)
                }
                let headers = request.cacheTime > 0 || includeResponseHeaders
                    ? scriptResponseHeaders(loaded.headers, ownerKey: cookieOwnerKey) : nil
                let visibleResource = declaredLogin == nil ? XBSResponseDisplayPreference.visibleContentLocation(
                    for: request, finalURL: loaded.finalURL, visibleHeaders: headers
                ) : nil
                let preference = headers == nil ? nil : responsePreference(loaded, request: request, owner: cookieOwnerKey,
                                                                           sourceOrigin: sourceOrigin, allowsAnonymousScope: declaredLogin == nil,
                                                                           visibleResource: visibleResource)
                anonymousCache?.update(from: loaded, request: request, headers: headers)
                if !request.forbidCookie, anonymousCopy == nil || (guestCopy != nil && loaded.verifiedDisplayOnlyHTTP) {
                    readingPreferences?.receive(loaded.headers, for: descriptor.url, finalURL: loaded.finalURL)
                }
                // 共享层可能因 JS Challenge 把原生请求转到 WebView，交回的是已解好的
                // UTF-8 文本；标记必须跟着走，否则会按 responseEncode 再解一次乱码。
                let isWebViewText = loaded.runtimeEngine == .webView
                if request.cacheTime > 0, loaded.statusCode.map({ (200...299).contains($0) }) ?? true {
                    cache.store(
                        XBSResponseCache.Entry(
                            data: loaded.rawData,
                            finalURL: loaded.finalURL,
                            storedAt: now(),
                            isWebViewText: isWebViewText,
                            statusCode: loaded.statusCode,
                            responseHeaders: headers, displayPreference: preference
                        ),
                        key: key,
                        ownerKey: cookieOwnerKey,
                        writeToken: cacheWriteToken
                    )
                }
                return XBSFetchedResponse(
                    data: loaded.rawData,
                    finalURL: loaded.finalURL,
                    isFromCache: false,
                    isWebViewText: isWebViewText,
                    statusCode: loaded.statusCode,
                    responseHeaders: includeResponseHeaders ? Self.addingPreference(preference, to: headers, finalURL: loaded.finalURL,
                                                                                     sourceOrigin: sourceOrigin, visibleResource: visibleResource) : nil,
                    requestCount: attempt + 1,
                    lastNetworkError: lastNetworkError,
                    allowsAnonymousScriptValues: guestCopy != nil && loaded.verifiedDisplayOnlyHTTP && Self.hasPlainDocumentHeaders(loaded.headers),
                    requestPrivacy: loaded.requestPrivacy
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as XBSTransportError {
                if case .comicRetryAfter = error { throw error }
                lastError = error
            } catch let error as ReaderError {
                if case .sourceAccessDenied = error {
                    throw error
                }
                if let mapped = Self.accessDeniedError(from: error) {
                    invalidateCache(for: request, cookieOwnerKey: cookieOwnerKey)
                    throw mapped
                }
                lastError = error
            } catch {
                lastError = error
            }
            lastNetworkError = (lastError as? XBSTransportError)?.failureReason ?? lastError.localizedDescription
        }
        throw lastError
    }

    /// Keep only the server's permitted delay when a native comic GET is temporarily unavailable.
    static func comicRetryDelay(_ field: String, now: Date) -> TimeInterval? {
        let text = field.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.utf8.allSatisfy({ (48...57).contains($0) }) {
            return UInt64(text).map { TimeInterval($0) } ?? .greatestFiniteMagnitude
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.isLenient = false
        for format in ["EEE, dd MMM yyyy HH:mm:ss 'GMT'", "EEEE, dd-MMM-yy HH:mm:ss 'GMT'", "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return max(0, date.timeIntervalSince(now)) }
        }
        return nil
    }

    func invalidateCache(for request: XBSRequest, cookieOwnerKey: String?) {
        XBSAnonymousResponseCache(request: request, owner: cookieOwnerKey, cache: cache, clock: now,
                                  copyGrant: copyCacheGrant, anonymousCopy: anonymousCopy)?.remove()
        guard request.cacheTime > 0 else { return }
        let key = Self.ownerCacheKey(for: request, owner: cookieOwnerKey)
        cache.remove(key: key, ownerKey: cookieOwnerKey)
    }

    private static func ownerCacheKey(for request: XBSRequest, owner: String?) -> String {
        // A cookie-free request cannot reuse an older response acquired with the owner's session.
        let key = (owner ?? "") + "\n" + request.cacheKey
        return XBSDigest.md5(request.forbidCookie ? key + "\nforbid-cookie" : key)
    }

    private func withReadingPreferences(_ request: XBSRequest, owner: String?) -> XBSRequest {
        guard let readingPreferences, !request.forbidCookie, let url = URL(string: request.url),
              !request.headers.keys.contains(where: { $0.caseInsensitiveCompare("Cookie") == .orderedSame }) else { return request }
        if let anonymousCopy, anonymousCopy.guestURL(for: request, owner: owner, manager: cookieManager) == nil { return request }
        let shared = readingPreferences.cookies(for: url)
        guard !shared.isEmpty else { return request }
        let own = cookieManager.httpCookies(for: url, owner: CookieOwner(sourceKey: owner))
        let approved = shared.filter { p in !own.contains { $0.name == p.name && !XBSSitePreferenceStore.isDisplayPreference($0) } }
        guard !approved.isEmpty, let value = HTTPCookie.requestHeaderFields(with: approved)["Cookie"] else { return request }
        var updated = request
        updated.headers["Cookie"] = value
        return updated
    }

    private static func hasPlainDocumentHeaders(_ headers: [String: String]) -> Bool {
        let names: Set<String> = ["content-type", "content-length", "content-language", "content-encoding", "cache-control",
                                  "date", "expires", "last-modified", "etag", "age", "server", "connection", "transfer-encoding"]
        return headers.allSatisfy { name, value in
            names.contains(name.lowercased()) && (name.lowercased() != "cache-control" || !value.lowercased().contains("private"))
        }
    }

    static func decodedText(from data: Data, request: XBSRequest) -> String? {
        var payload = data
        if request.responseDecryptType == "encryptType1" {
            guard let plain = XBSResponseDecryptor.decrypt(payload) else { return nil }
            payload = plain
        }
        return XBSTextDecoder.decode(payload, encoding: request.responseEncode)
    }

    private static func accessFailure(for loaded: LoadedResponse, request: XBSRequest) -> SourceAccessFailure? {
        guard loaded.statusCode == 401 || loaded.statusCode == 403 else { return nil }
        let text = decodedText(from: loaded.rawData, request: request) ?? loaded.text
        let normalizedResponse = LoadedResponse(
            finalURL: loaded.finalURL,
            statusCode: loaded.statusCode,
            headers: loaded.headers,
            rawData: loaded.rawData,
            text: text,
            runtimeEngine: loaded.runtimeEngine
        )
        return SourceAccessFailure.contentFailure(response: normalizedResponse)
    }

    private static func accessDeniedError(from error: ReaderError) -> ReaderError? {
        guard case .networkFailure(let message) = error else { return nil }
        if message.contains("HTTP 401") {
            return .sourceAccessDenied(SourceAccessFailure(
                kind: .authentication,
                statusCode: 401,
                message: "登录凭证已失效，请重新登录后重试。"
            ))
        }
        if message.contains("HTTP 403") {
            return .sourceAccessDenied(SourceAccessFailure(
                kind: .siteRefused,
                statusCode: 403,
                message: "站点拒绝了访问（HTTP 403），可能限制了当前网络或需要人机验证。"
            ))
        }
        return nil
    }

    // A source can save ordinary request controls alongside its login headers. These names
    // have independent meanings on an HTTP response, including when that response is cached.
    private static let publicResponseMetadata: Set<String> = [
        "accept", "accept-ranges", "age", "allow", "cache-control", "content-encoding", "content-language",
        "content-length", "content-range", "content-type", "date", "etag", "expires", "last-modified",
        "retry-after", "server-timing", "vary", "www-authenticate"
    ]
    private static let protectedResponseNames: Set<String> = [
        "set-cookie", "set-cookie2", "cookie2", "authentication-info", "proxy-authentication-info", "proxy-authenticate"
    ]

    private static func isCredentialHeader(_ name: String) -> Bool {
        protectedResponseNames.contains(name) || name.contains("token") || name.hasSuffix("api-key") || name.hasSuffix("apikey")
    }
    // A public scheme/realm advertises an authentication method. Other challenges can carry credentials.
    private static let publicChallenge = #"\A[ \t]*(?:Basic|Bearer)(?:[ \t]+realm=(?:"[^"\\\r\n]*"|[A-Za-z0-9._~-]+)(?:[ \t]*,[ \t]*charset=(?:"UTF-8"|UTF-8))?)?[ \t]*\z"#

    /// RFC 7617 gives Basic's realm and UTF-8 charset independent parameter positions.
    /// Values outside this public realm grammar are not treated as display-only.
    private static func hasPublicRefusalChallenge(_ challenge: String) -> Bool {
        guard challenge.utf8.count <= 512, challenge.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { return false }
        let parts = challenge.trimmingCharacters(in: .whitespaces).split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
        guard let scheme = parts.first?.lowercased(), ["basic", "bearer"].contains(scheme) else { return false }
        guard parts.count == 2 else { return true }
        let params = parts[1].split(separator: ",", omittingEmptySubsequences: false)
        guard (1...2).contains(params.count) else { return false }
        var hasRealm = false, hasCharset = false
        for part in params {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return false }
            let name = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            switch name {
            case "realm":
                guard !hasRealm, value.range(of: #"\A(?:"[A-Za-z][A-Za-z -]{0,63}"|[A-Za-z]{1,32})\z"#, options: .regularExpression) != nil else { return false }
                hasRealm = true
            case "charset":
                guard scheme == "basic", !hasCharset, ["utf-8", "\"utf-8\""].contains(value.lowercased()) else { return false }
                hasCharset = true
            default: return false
            }
        }
        return hasRealm
    }

    private static func publicRefusalScheme(_ headers: [String: String]) -> SourceAccessFailure.XBSHTTPRefusal.Scheme? {
        let challenges = headers.filter { $0.key.caseInsensitiveCompare("WWW-Authenticate") == .orderedSame }
        guard challenges.count == 1, let challenge = challenges.first?.value, challenge.utf8.count <= 512,
              hasPublicRefusalChallenge(challenge),
              let scheme = challenge.split(whereSeparator: { $0.isWhitespace }).first?.lowercased() else { return nil }
        return scheme == "basic" ? .basic : .bearer
    }

    /// The source keeps its normal cookie and authentication behavior.
    /// Only a separately verified anonymous HTTP exchange can enter the public refusal parser.
    private func canObserveAnonymousRequest(_ request: XBSRequest, owner: String?, sourceOrigin: String?, declaredLogin: XBSLoginDescriptor?) -> Bool {
        guard !request.isPOST, request.httpParams == nil, request.headers.isEmpty, let owner, !owner.isEmpty,
              let sourceOrigin, let site = URLComponents(string: sourceOrigin), let start = URLComponents(string: request.url),
              site.user == nil, site.password == nil, site.query == nil, site.fragment == nil,
              start.user == nil, start.password == nil, start.query == nil, start.fragment == nil, let url = start.url,
              SourceOriginPolicy.allowsCredentialAccess(to: url, sourceKey: sourceOrigin),
              cookieManager.getLoginHeaderMap(for: owner).isEmpty, cookieManager.getLoginInfoMap(for: owner).isEmpty else { return false }
        let partition = CookieOwner(sourceKey: owner)
        if let declaredLogin {
            guard request.acceptsHTTPErrorResponses, declaredLogin.httpHeaders.isEmpty, let base = site.url,
                  let login = URL(string: declaredLogin.url, relativeTo: base)?.absoluteURL.standardized,
                  login.user == nil, login.password == nil, login.query == nil, login.fragment == nil,
                  SourceOriginPolicy.allowsCredentialAccess(to: login, sourceKey: sourceOrigin) else { return false }
            let trim = CharacterSet(charactersIn: "/")
            let loginPath = login.path.trimmingCharacters(in: trim).lowercased()
            let resourcePath = url.standardized.path.trimmingCharacters(in: trim).lowercased()
            guard !loginPath.isEmpty, resourcePath != loginPath, !resourcePath.hasPrefix(loginPath + "/"),
                  cookieManager.httpCookies(for: base, owner: partition).allSatisfy(XBSSitePreferenceStore.isDisplayPreference),
                  cookieManager.httpCookies(for: login, owner: partition).allSatisfy(XBSSitePreferenceStore.isDisplayPreference)
            else { return false }
        }
        return cookieManager.httpCookies(for: url, owner: partition).allSatisfy(XBSSitePreferenceStore.isDisplayPreference)
    }

    private func permitsRefusalDestination(_ loaded: LoadedResponse, request: XBSRequest, initialURL: String,
                                          owner: String?, sourceOrigin: String?, declaredLogin: XBSLoginDescriptor?) -> Bool {
        if loaded.finalURL == initialURL {
            guard loaded.requestPrivacy != .redirectedAnonymousRefusal else { return false }
            return declaredLogin == nil || canObserveAnonymousRequest(request, owner: owner, sourceOrigin: sourceOrigin, declaredLogin: declaredLogin)
        }
        guard request.acceptsHTTPErrorResponses, declaredLogin == nil, loaded.requestPrivacy == .redirectedAnonymousRefusal else { return false }
        var destination = request
        destination.url = loaded.finalURL
        return canObserveAnonymousRequest(destination, owner: owner, sourceOrigin: sourceOrigin, declaredLogin: nil)
    }

    private func canFormatDeniedRequest(_ request: XBSRequest, owner: String?, sourceOrigin: String?) -> Bool {
        guard !request.isPOST, request.httpParams == nil, !request.forbidCookie, request.acceptsHTTPErrorResponses,
              request.headers.keys.allSatisfy({ $0.caseInsensitiveCompare("Cookie") == .orderedSame }),
              let owner, !owner.isEmpty, let sourceOrigin, let origin = URLComponents(string: sourceOrigin),
              origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
              let parts = URLComponents(string: request.url), let url = parts.url,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              SourceOriginPolicy.allowsCredentialAccess(to: url, sourceKey: sourceOrigin),
              cookieManager.getLoginHeaderMap(for: owner).isEmpty, cookieManager.getLoginInfoMap(for: owner).isEmpty else { return false }
        return !request.headers.isEmpty || !cookieManager.httpCookies(for: url, owner: CookieOwner(sourceKey: owner)).isEmpty
    }

    /// A recognized scheme may advertise opaque parameters. Only its scheme can accompany a
    /// separately verified generic 401. Interactive and account-specific challenges stay in the host.
    private static func projectedChallenge(_ raw: String) -> String? {
        guard raw.utf8.count <= 512, raw.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { return nil }
        let parts = raw.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        guard parts.count == 2, ["basic", "bearer"].contains(parts[0].lowercased()) else { return nil }
        let scheme = parts[0].lowercased() == "basic" ? "Basic" : "Bearer"
        let payload = String(parts[1]).trimmingCharacters(in: .whitespaces)
        let lower = payload.lowercased()
        let interactive = ["captcha", "turnstile", "verification", "interaction_required", "login_required", "invalid_token", "insufficient_scope"]
        guard !interactive.contains(where: { lower.contains($0) }) else { return nil }
        if scheme == "Bearer", payload.range(of: #"\A[A-Za-z0-9._~+/-]+={0,2}\z"#, options: .regularExpression) != nil { return scheme }
        let params = payload.split(separator: ",", omittingEmptySubsequences: false)
        guard (2...8).contains(params.count) else { return nil }
        let pattern = #"\A([A-Za-z][A-Za-z0-9_-]{0,31})[ \t]*=[ \t]*(?:"[ A-Za-z0-9._~-]{1,64}"|[A-Za-z0-9._~-]{1,64})\z"#
        let accountNames = ["auth", "captcha", "challenge", "code", "credential", "error", "interactive", "login",
                            "nonce", "password", "permission", "scope", "session", "state", "token", "user", "verify"]
        var names = Set<String>()
        for part in params {
            let parameter = String(part).trimmingCharacters(in: .whitespaces)
            guard parameter.range(of: pattern, options: .regularExpression) != nil,
                  let rawName = parameter.split(separator: "=", maxSplits: 1).first else { return nil }
            let name = rawName.trimmingCharacters(in: .whitespaces).lowercased()
            guard !accountNames.contains(where: { name.contains($0) }), names.insert(name).inserted else { return nil }
        }
        return names.contains("realm") && !names.subtracting(["realm", "charset"]).isEmpty ? scheme : nil
    }

    private static func publicRefusalHeaders(_ response: LoadedResponse, permitsVerificationNotice: Bool = false) -> [String: String]? {
        if isGenericRefusal(response, headers: response.headers, permitsVerificationNotice: permitsVerificationNotice) { return response.headers }
        let challenges = response.headers.filter { $0.key.caseInsensitiveCompare("WWW-Authenticate") == .orderedSame }
        guard challenges.count == 1, let challenge = challenges.first, let scheme = projectedChallenge(challenge.value) else { return nil }
        var publicHeaders = response.headers
        publicHeaders[challenge.key] = scheme
        return isGenericRefusal(response, headers: publicHeaders, permitsVerificationNotice: permitsVerificationNotice) ? publicHeaders : nil
    }

    private static func isVerificationTitle(_ title: String) -> Bool {
        title.range(of: #"\A(?:captcha|human verification|verification) (?:is )?required\z"#,
                    options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A text chapter can display a public status announcement. A challenge document, a
    /// verification identifier or an instruction for another request always stays in the host.
    private static func isPlainVerificationNotice(_ response: LoadedResponse) -> Bool {
        guard let challenge = response.headers.first(where: { $0.key.caseInsensitiveCompare("WWW-Authenticate") == .orderedSame })?.value,
              challenge.split(whereSeparator: { $0.isWhitespace }).count > 1,
              let json = (try? JSONSerialization.jsonObject(with: response.rawData)) as? [String: Any],
              Set(json.keys) == Set(["status", "title"]), json["status"] as? Int == 401,
              let title = json["title"] as? String else { return false }
        return isVerificationTitle(title)
    }

    /// RFC 9110 realms identify a protection space. Their names do not establish anonymity.
    /// Expose only a plain scheme/realm challenge and a generic denial with no account-specific detail.
    private static func isGenericRefusal(_ response: LoadedResponse, headers: [String: String], permitsVerificationNotice: Bool) -> Bool {
        guard response.statusCode == 401, (1...2048).contains(response.rawData.count) else { return false }
        var fields: [String: String] = [:]
        for (name, value) in headers {
            let key = name.lowercased()
            guard fields.updateValue(value, forKey: key) == nil else { return false }
            switch key {
            case "content-type": break
            case "www-authenticate":
                guard hasPublicRefusalChallenge(value) else { return false }
            case "content-length": if value != String(response.rawData.count) { return false }
            case "content-language":
                if value.range(of: #"\A[A-Za-z]{2,3}(?:-[A-Za-z]{2,4}){0,2}\z"#, options: .regularExpression) == nil { return false }
            case "cache-control":
                let controls = value.lowercased().components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if !controls.allSatisfy({ ["no-store", "no-cache", "public", "max-age=0"].contains($0) }) { return false }
            case "connection": if !["close", "keep-alive"].contains(value.lowercased()) { return false }
            case "date":
                let format = #"\A(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), [0-9]{2} (?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) [0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2} GMT\z"#
                if value.range(of: format, options: .regularExpression) == nil { return false }
            default: return false
            }
        }
        guard fields["www-authenticate"] != nil, let media = fields["content-type"]?.lowercased() else { return false }
        let parts = media.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 1 || (parts.count == 2 && ["charset=utf-8", "charset=\"utf-8\""].contains(parts[1])) else { return false }
        let titles = ["unauthorized", "未授权", "未授權", HTTPURLResponse.localizedString(forStatusCode: 401).lowercased()]
        func isPublicTitle(_ title: String) -> Bool {
            if titles.contains(title.lowercased()) { return true }
            // A status-only verification prompt can be displayed while the reader remains denied.
            // It contains no verification identifier, URL or instructions for a further request.
            return permitsVerificationNotice && isVerificationTitle(title)
        }
        if parts[0] == "text/plain", let text = String(data: response.rawData, encoding: .utf8) {
            return isPublicTitle(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard parts[0] == "application/problem+json" else { return false }
        return validatesProblemMembers(response.rawData, publicTitle: isPublicTitle)
    }

    /// Validate every scalar in the flat RFC 9457 object. A dictionary decoder alone would
    /// discard duplicate members before the original response bytes reached JavaScript.
    private static func validatesProblemMembers(_ data: Data, publicTitle: (String) -> Bool) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        let object = text.trimmingCharacters(in: CharacterSet(charactersIn: " \r\n\t"))
        guard object.first == "{", object.last == "}" else { return false }
        let bytes = Array(object.utf8.dropFirst().dropLast())
        var hasStatusOrTitle = false
        func validMember(_ field: ArraySlice<UInt8>) -> Bool {
            var wrapped = Data([123])
            wrapped.append(contentsOf: field)
            wrapped.append(125)
            guard let pair = (try? JSONSerialization.jsonObject(with: wrapped)) as? [String: Any],
                  pair.count == 1, let (key, value) = pair.first else { return false }
            switch key {
            case "type": return value as? String == "about:blank"
            case "status":
                guard value as? Int == 401 else { return false }
                hasStatusOrTitle = true
            case "title":
                guard let value = value as? String, publicTitle(value) else { return false }
                hasStatusOrTitle = true
            default: return false
            }
            return true
        }
        var quoted = false, escaped = false, start = 0
        for (index, byte) in bytes.enumerated() {
            if escaped { escaped = false }
            else if quoted && byte == 92 { escaped = true }
            else if byte == 34 { quoted.toggle() }
            else if !quoted && byte == 44 {
                guard validMember(bytes[start..<index]) else { return false }
                start = index + 1
            } else if !quoted && [91, 93, 123, 125].contains(byte) { return false }
        }
        return !quoted && !escaped && validMember(bytes[start...]) && hasStatusOrTitle
    }

    private func scriptResponseHeaders(_ headers: [String: String], ownerKey: String?, validatedRefusal: Bool = false) -> [String: String] {
        guard !headers.isEmpty else { return [:] }
        let savedHeaders = ownerKey.map { cookieManager.getLoginHeaderMap(for: $0) } ?? [:]
        let privateNames = SourceCredentialPolicy.sensitiveHeaderNames(sourceKey: ownerKey, cookieManager: cookieManager)
            .union(savedHeaders.keys.map { $0.lowercased() })
        var privateValues = Set<String>()
        for (key, value) in savedHeaders where !value.isEmpty && !Self.publicResponseMetadata.contains(key.lowercased()) {
            privateValues.insert(value)
            if ["authorization", "proxy-authorization"].contains(key.lowercased()), let space = value.firstIndex(of: " ") {
                let payload = value[value.index(after: space)...].trimmingCharacters(in: .whitespaces)
                if !payload.isEmpty { privateValues.insert(payload) }
            }
        }
        return headers.filter { key, value in
            let name = key.lowercased()
            guard !Self.isCredentialHeader(name), !privateValues.contains(value) else { return false }
            if ["etag", "www-authenticate"].contains(name), privateValues.contains(where: { value.contains("\"\($0)\"") }) {
                return false
            }
            if name == "www-authenticate", !validatedRefusal, value.range(of: Self.publicChallenge, options: [.regularExpression, .caseInsensitive]) == nil {
                return false
            }
            guard privateNames.contains(name) || name == "www-authenticate" else { return true }
            return Self.publicResponseMetadata.contains(name) && !privateValues.contains(where: { value.contains($0) })
        }
    }

    private func responsePreference(_ response: LoadedResponse, request: XBSRequest, owner: String?,
                                    sourceOrigin: String?, allowsAnonymousScope: Bool, visibleResource: URL?) -> XBSResponseDisplayPreference? {
        guard let status = response.statusCode, (200...299).contains(status),
              response.headers.keys.contains(where: { $0.caseInsensitiveCompare("Set-Cookie") == .orderedSame }),
              let url = displayPreferenceURL(for: request, finalURL: response.finalURL, owner: owner, sourceOrigin: sourceOrigin) else { return nil }
        let privateNames = SourceCredentialPolicy.sensitiveHeaderNames(sourceKey: owner, cookieManager: cookieManager)
        let hasOtherCredential = response.headers.keys.contains { key in
            let name = key.lowercased()
            return name != "set-cookie" && (Self.isCredentialHeader(name) || (privateNames.contains(name) && !Self.publicResponseMetadata.contains(name)))
        }
        let declared = sourceOrigin.flatMap(URL.init(string:))
        let verified = allowsAnonymousScope && response.verifiedAnonymousHTTP && response.finalURL == request.url
        let allowsDisplayDirectory = allowsAnonymousScope && XBSResponseDisplayPreference.allowsPublicDirectory(for: request, finalURL: response.finalURL)
        guard !hasOtherCredential, let requested = URL(string: request.url),
              let preference = XBSResponseDisplayPreference(headers: response.headers, url: url, declaredSource: declared,
                                                             verifiedAnonymous: verified, visibleResource: visibleResource,
                                                             allowsDisplayDirectory: allowsDisplayDirectory),
              preference.pathIsKnown(to: requested, declaredSource: declared, visibleResource: visibleResource) else { return nil }
        return preference
    }

    private func displayPreferenceURL(for request: XBSRequest, finalURL: String, owner: String?, sourceOrigin: String?) -> URL? {
        guard !request.forbidCookie, let owner, !owner.isEmpty, let sourceOrigin,
              let origin = URL(string: sourceOrigin), origin.user == nil, origin.password == nil,
              let requested = URL(string: request.url), requested.user == nil, requested.password == nil,
              let url = URL(string: finalURL), url.user == nil, url.password == nil,
              SourceOriginPolicy.allowsCredentialAccess(to: requested, sourceKey: sourceOrigin),
              SourceOriginPolicy.allowsCredentialAccess(to: url, sourceKey: sourceOrigin) else { return nil }
        let privateNames = SourceCredentialPolicy.sensitiveHeaderNames(sourceKey: owner, cookieManager: cookieManager)
        guard !request.headers.contains(where: { !$0.value.isEmpty && (privateNames.contains($0.key.lowercased()) || Self.isCredentialHeader($0.key.lowercased())) }),
              !cookieManager.getLoginHeaderMap(for: owner).contains(where: { !$0.value.isEmpty && !Self.publicResponseMetadata.contains($0.key.lowercased()) }),
              cookieManager.getLoginInfoMap(for: owner).isEmpty
        else { return nil }
        return url
    }

    private static func addingPreference(_ preference: XBSResponseDisplayPreference?, to headers: [String: String]?,
                                         finalURL: String, sourceOrigin: String?, visibleResource: URL?) -> [String: String]? {
        guard let preference, let url = URL(string: finalURL),
              let field = preference.fieldValue(for: url, declaredSource: sourceOrigin.flatMap(URL.init(string:)),
                                                visibleResource: visibleResource) else { return headers }
        var fields = headers ?? [:]
        fields["Set-Cookie"] = field
        return fields
    }

    private func cachedResponse(for request: XBSRequest, key: String, ownerKey: String?, includeResponseHeaders: Bool,
                                sourceOrigin: String?, allowsAnonymousScope: Bool) -> XBSFetchedResponse? {
        if XBSRequestCacheContext.bypassRead, request.cachePolicy != .cacheOnly {
            return nil
        }
        let usable: Bool
        switch request.cachePolicy {
        case .reload: return nil
        case .normal: usable = request.cacheTime > 0
        case .staleIfPresent, .cacheOnly: usable = true
        }
        guard usable, let entry = cache.entry(for: key, ownerKey: ownerKey),
              entry.statusCode.map({ (200...299).contains($0) }) ?? true else { return nil }
        if request.cachePolicy == .normal, now().timeIntervalSince(entry.storedAt) >= request.cacheTime { return nil }
        var headers = includeResponseHeaders ? entry.responseHeaders.map { scriptResponseHeaders($0, ownerKey: ownerKey) } : nil
        let allowsDisplayDirectory = entry.displayPreference != nil && allowsAnonymousScope
            && XBSResponseDisplayPreference.allowsPublicDirectory(for: request, finalURL: entry.finalURL)
        let visibleResource = !allowsDisplayDirectory ? nil
            : XBSResponseDisplayPreference.visibleContentLocation(for: request, finalURL: entry.finalURL, visibleHeaders: headers)
        if includeResponseHeaders, let preference = entry.displayPreference,
           let requested = URL(string: request.url), preference.pathIsKnown(to: requested, declaredSource: sourceOrigin.flatMap(URL.init(string:)),
                                                                          visibleResource: visibleResource),
           preference.anonymousScope == nil || (allowsDisplayDirectory
                && (preference.anonymousScope == .displayDirectory
                    || (canObserveAnonymousRequest(request, owner: ownerKey, sourceOrigin: sourceOrigin, declaredLogin: nil)
                        && cookieManager.httpCookies(for: requested, owner: CookieOwner(sourceKey: ownerKey)).isEmpty))),
           displayPreferenceURL(for: request, finalURL: entry.finalURL, owner: ownerKey, sourceOrigin: sourceOrigin) != nil {
            headers = Self.addingPreference(preference, to: headers, finalURL: entry.finalURL,
                                             sourceOrigin: sourceOrigin, visibleResource: visibleResource)
        }
        return XBSFetchedResponse(data: entry.data, finalURL: entry.finalURL, isFromCache: true,
                                  isWebViewText: entry.isWebViewText ?? false, statusCode: entry.statusCode,
                                  responseHeaders: headers)
    }

    /// GET 的 `httpParams` 照普通请求拼进地址；POST 把参数拆成表单字段交给 `wkwebview_post`，
    /// 没有参数（或拆不出字段）的 POST 原版也是直接打开地址。
    static func webViewRequest(for request: XBSRequest, options: XBSWebViewOptions, cookieOwnerKey: String?) -> XBSWebViewRequest {
        let fields = request.isPOST ? request.httpParams.flatMap(formFields) : nil
        return XBSWebViewRequest(
            url: request.isPOST ? request.url : descriptor(for: request, cookieOwnerKey: cookieOwnerKey).url,
            postFields: fields,
            postCharset: request.requestParamsEncode == 0 || request.requestParamsEncode == 4 ? "UTF-8" : "GBK",
            headers: request.headers,
            options: options,
            forbidCookie: request.forbidCookie,
            cookieOwnerKey: cookieOwnerKey
        )
    }

    /// 原版把参数序列化成 JSON 对象交给脚本；字符串参数它原样拼进脚本，不是 JSON 就是语法错误、等满 60 秒。
    /// 这里放宽：JSON 对象按字典拆，其余按 `a=1&b=2` 拆（见计划 §9）。
    private static func formFields(_ params: XBSHTTPParams) -> [XBSFormField]? {
        switch params {
        case .fields(let fields):
            return fields
        case .text(let text):
            if let data = text.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return XBSFormEncoding.flatten(dict)
            }
            let fields = text.split(separator: "&").compactMap { pair -> XBSFormField? in
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let name = parts.first.map(String.init), !name.isEmpty else { return nil }
                let value = parts.count > 1 ? String(parts[1]) : ""
                return XBSFormField(name: name.removingPercentEncoding ?? name, value: value.removingPercentEncoding ?? value)
            }
            return fields.isEmpty ? nil : fields
        }
    }

    /// GET 把 `httpParams` 拼进查询串（已有 `?` 就接 `&`），POST 放进请求体。
    static func descriptor(for request: XBSRequest, cookieOwnerKey: String?) -> RequestDescriptor {
        var url = request.url
        var headers = request.headers
        var body: Data?
        let encoding = XBSTextDecoder.stringEncoding(request.requestParamsEncode)

        if let params = request.httpParams {
            if request.isPOST {
                if request.sendsRawBody {
                    let text = params.unescapedString
                    body = text.data(using: encoding) ?? Data(text.utf8)
                } else {
                    let text: String
                    switch params {
                    case .fields(let fields): text = XBSFormEncoding.query(fields, encoding: request.requestParamsEncode)
                    case .text(let raw): text = raw
                    }
                    body = text.data(using: encoding) ?? Data(text.utf8)
                    if !headers.keys.contains(where: { $0.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
                        headers["Content-Type"] = "application/x-www-form-urlencoded"
                    }
                }
            } else {
                let query: String
                switch params {
                case .fields(let fields): query = XBSFormEncoding.query(fields, encoding: request.requestParamsEncode)
                case .text(let raw): query = raw
                }
                if !query.isEmpty { url += (url.contains("?") ? "&" : "?") + query }
            }
        }

        return RequestDescriptor(
            url: url,
            method: request.isPOST ? .post : .get,
            headers: headers,
            queryItems: [:],
            bodyParams: [:],
            bodyData: body,
            forbidCookie: request.forbidCookie,
            // 缓存由 `XBSResponseCache` 按 cachePolicy 管，共享层不再缓存一份。
            forbidCache: true,
            cacheTime: nil,
            sourceRegex: nil,
            useWebView: false,
            webViewJs: nil,
            webViewJsDelay: 0,
            webViewSkipUrls: [],
            webViewSkipUrlsUnless: [],
            webViewFinishOnCommit: false,
            cookieOwnerKey: cookieOwnerKey,
            debugStage: "xbs"
        )
    }

}

/// 响应缓存：每条一个文件，存原始字节（格式转换每次重做，产物里有不能落盘的 DOM）。
/// 放在 Caches 下，系统空间紧张时可以清掉；与 `nativeTool` 的文件目录分开，脚本读不到别的书源的响应。
final class XBSResponseCache: @unchecked Sendable {
    struct Entry: Codable, Equatable {
        let data: Data
        let finalURL: String
        let storedAt: Date
        /// 可选：之前写下的缓存没有这个字段。
        var isWebViewText: Bool?
        var statusCode: Int?
        var responseHeaders: [String: String]?
        var displayPreference: XBSResponseDisplayPreference?
        var anonymousExpiry: Date?
        var copyCacheWriter: XBSAnonymousCacheGrant.Writer?
        var anonymousRuleWriter: String?
    }

    /// 写入代际令牌：捕获请求发起前的全局与分区失效代际，防止在途旧响应在清理或重导后重新落盘污染缓存。
    struct WriteToken: Sendable, Equatable {
        let globalGeneration: UInt64
        let ownerGeneration: UInt64
    }

    static let shared = XBSResponseCache(
        directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("xbs-httpcache", isDirectory: true)
    )

    private let directory: URL
    private let lock = NSLock()
    private var globalGeneration: UInt64 = 0
    private var ownerGenerations: [String: UInt64] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    func writeToken(forOwnerKey ownerKey: String?) -> WriteToken {
        let bucket = Self.partitionBucket(forOwnerKey: ownerKey)
        lock.lock()
        defer { lock.unlock() }
        return WriteToken(
            globalGeneration: globalGeneration,
            ownerGeneration: ownerGenerations[bucket] ?? 0
        )
    }

    func entry(for key: String, ownerKey: String?) -> Entry? {
        readEntry(at: partitionedFileURL(key, ownerKey: ownerKey))
    }

    func store(
        _ entry: Entry,
        key: String,
        ownerKey: String?,
        replacingOwner: String? = nil,
        writeToken: WriteToken? = nil
    ) {
        let bucket = Self.partitionBucket(forOwnerKey: ownerKey)
        let parentDirectory = partitionDirectory(forBucket: bucket)
        writeEntry(
            entry,
            to: parentDirectory.appendingPathComponent(key),
            parentDirectory: parentDirectory,
            replacing: replacingOwner.map { partitionedFileURL(key, ownerKey: $0) },
            bucket: bucket,
            writeToken: writeToken
        )
    }

    func remove(key: String, ownerKey: String?) {
        remove(key: key, ownerKeys: [ownerKey])
    }

    func remove(key: String, ownerKeys: [String?]) {
        lock.lock()
        defer { lock.unlock() }
        for owner in ownerKeys { try? FileManager.default.removeItem(at: partitionedFileURL(key, ownerKey: owner)) }
        try? FileManager.default.removeItem(at: fileURL(key))
    }

    func removeAll(forOwnerKey ownerKey: String?) {
        let bucket = Self.partitionBucket(forOwnerKey: ownerKey)
        let dir = partitionDirectory(forBucket: bucket)
        lock.lock()
        defer { lock.unlock() }
        ownerGenerations[bucket, default: 0] &+= 1
        try? FileManager.default.removeItem(at: dir)
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        globalGeneration &+= 1
        ownerGenerations.removeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    private func fileURL(_ key: String) -> URL {
        directory.appendingPathComponent(key)
    }

    private static func partitionBucket(forOwnerKey ownerKey: String?) -> String {
        ownerKey.map(XBSDigest.md5) ?? "_shared"
    }

    private func partitionDirectory(forBucket bucket: String) -> URL {
        directory
            .appendingPathComponent("owners", isDirectory: true)
            .appendingPathComponent(bucket, isDirectory: true)
    }

    private func partitionedFileURL(_ key: String, ownerKey: String?) -> URL {
        partitionDirectory(forBucket: Self.partitionBucket(forOwnerKey: ownerKey)).appendingPathComponent(key)
    }

    private func readEntry(at url: URL) -> Entry? {
        let data: Data?
        lock.lock()
        data = try? Data(contentsOf: url)
        lock.unlock()
        guard let data else { return nil }
        return try? PropertyListDecoder().decode(Entry.self, from: data)
    }

    private func writeEntry(
        _ entry: Entry,
        to url: URL,
        parentDirectory: URL,
        replacing oldURL: URL? = nil,
        bucket: String,
        writeToken: WriteToken? = nil
    ) {
        if let writeToken, !isWriteTokenCurrent(writeToken, bucket: bucket) {
            return
        }
        guard let data = try? PropertyListEncoder().encode(entry) else { return }
        lock.lock()
        defer { lock.unlock() }
        if let writeToken {
            guard writeToken.globalGeneration == globalGeneration,
                  writeToken.ownerGeneration == (ownerGenerations[bucket] ?? 0) else {
                return
            }
        }
        if let oldURL, oldURL != url { try? FileManager.default.removeItem(at: oldURL) }
        try? FileManager.default.createDirectory(at: parentDirectory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func isWriteTokenCurrent(_ token: WriteToken, bucket: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return token.globalGeneration == globalGeneration
            && token.ownerGeneration == (ownerGenerations[bucket] ?? 0)
    }
}

/// `nativeTool.cookieByKey` / `cookiesByUrl` 读书源自己的 Cookie 分区，不读系统共享的 Cookie。
/// `CookieManager`（冻结）不提供「列出整个分区」，`allCookies` 只能按域名逐个取：
/// 书源自己的域名，加上它写过 Cookie 的域名。
struct XBSSourceCookieReader: XBSCookieReading {
    let owner: CookieOwner
    let sourceURL: String
    var manager: CookieManager = .shared
    var readingPreferences: XBSSitePreferenceAccess?

    func allCookies() -> [HTTPCookie] {
        guard case .source(let key) = owner else { return [] }
        var hosts = manager.cookieHosts(writtenBy: key)
        if let host = URL(string: XBSURLResolver.fullURL(host: sourceURL, url: "/"))?.host { hosts.insert(host, at: 0) }
        var seen = Set<String>()
        let own = hosts.flatMap { host -> [HTTPCookie] in
            guard let url = URL(string: "https://\(host)/") else { return [] }
            return manager.httpCookies(for: url, owner: owner)
        }.filter { seen.insert("\($0.name)\u{0}\($0.domain)\u{0}\($0.path)").inserted }
        return mergingReadingPreferences(own, for: nil)
    }

    func cookies(for url: URL) -> [HTTPCookie] {
        mergingReadingPreferences(manager.httpCookies(for: url, owner: owner), for: url)
    }

    private func mergingReadingPreferences(_ own: [HTTPCookie], for url: URL?) -> [HTTPCookie] {
        if let copy = readingPreferences?.anonymousCopy {
            guard let url, copy.isGuest(at: url, manager: manager) else { return own }
        }
        guard let shared = readingPreferences?.cookies(for: url), !shared.isEmpty else { return own }
        let approved = shared.filter { p in !own.contains { $0.name == p.name && !XBSSitePreferenceStore.isDisplayPreference($0) } }
        return own.filter { local in !approved.contains { $0.name == local.name && $0.domain == local.domain && $0.path == local.path } } + approved
    }
}
