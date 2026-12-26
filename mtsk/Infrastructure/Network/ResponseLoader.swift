//
//  ResponseLoader.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import CryptoKit
import Foundation
#if canImport(UIKit)
import UIKit
#endif

enum HTTPUserAgent {
    static func defaultUserAgent(forHost host: String?) -> String {
        _ = host
        return legado
    }

    static let legado = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36"

    static var mobileSafari: String {
        #if canImport(UIKit)
        let version = UIDevice.current.systemVersion
            .split(separator: ".")
            .prefix(3)
            .joined(separator: "_")
        let osVersion = version.isEmpty ? "18_0" : version
        return "Mozilla/5.0 (iPhone; CPU iPhone OS \(osVersion) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        #else
        return "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        #endif
    }

    static let desktopSafari = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
}

enum ResponseLoadMode: Sendable {
    case foreground
    case prefetch
}

enum ResponseLoadContext {
    @TaskLocal static var mode: ResponseLoadMode = .foreground
    /// 显式重试（`forceRefresh`）时置为 true，跳过响应缓存与在飞 GET 合并，避免搭上网络刚恢复时可能已挂死的预取请求。
    @TaskLocal static var bypassesInFlightCoalescing = false

    private static let legacyLock = NSLock()
    private static var legacyBypassCounts: [String: Int] = [:]
    private static var legacyPrefetchCounts: [String: Int] = [:]

    private static func scopeKey(sourceID: String, url: String) -> String {
        "\(sourceID)::\(normalizedChapterURLMatchText(url))"
    }

    static func withForceRefreshBypass<T>(
        sourceID: String,
        url: String,
        operation: () async throws -> T
    ) async rethrows -> T {
        if #available(iOS 17.0, *) {
            return try await $bypassesInFlightCoalescing.withValue(true, operation: operation)
        }
        let key = scopeKey(sourceID: sourceID, url: url)
        legacyLock.lock()
        legacyBypassCounts[key, default: 0] += 1
        legacyLock.unlock()
        defer {
            legacyLock.lock()
            let next = (legacyBypassCounts[key] ?? 1) - 1
            legacyBypassCounts[key] = next > 0 ? next : nil
            legacyLock.unlock()
        }
        return try await operation()
    }

    static func withLoadMode<T>(
        _ loadMode: ResponseLoadMode,
        sourceID: String,
        url: String,
        operation: () async throws -> T
    ) async rethrows -> T {
        if #available(iOS 17.0, *) {
            return try await $mode.withValue(loadMode, operation: operation)
        }
        guard loadMode == .prefetch else {
            return try await operation()
        }
        let key = scopeKey(sourceID: sourceID, url: url)
        legacyLock.lock()
        legacyPrefetchCounts[key, default: 0] += 1
        legacyLock.unlock()
        defer {
            legacyLock.lock()
            let next = (legacyPrefetchCounts[key] ?? 1) - 1
            legacyPrefetchCounts[key] = next > 0 ? next : nil
            legacyLock.unlock()
        }
        return try await operation()
    }

    static func effectiveBypassesInFlightCoalescing(for request: RequestDescriptor) -> Bool {
        if let explicit = request.bypassesInFlightCoalescing {
            return explicit
        }
        if bypassesInFlightCoalescing {
            return true
        }
        let sourceKey = request.sourceConcurrencyKey ?? request.resolvedCookieOwnerKey ?? ""
        guard !sourceKey.isEmpty else { return false }
        let key = scopeKey(sourceID: sourceKey, url: request.url)
        legacyLock.lock()
        defer { legacyLock.unlock() }
        return (legacyBypassCounts[key] ?? 0) > 0
    }

    static func effectiveMode(for request: RequestDescriptor) -> ResponseLoadMode {
        if let isPrefetch = request.isPrefetchLoad {
            return isPrefetch ? .prefetch : .foreground
        }
        if mode == .prefetch {
            return .prefetch
        }
        let sourceKey = request.sourceConcurrencyKey ?? request.resolvedCookieOwnerKey ?? ""
        guard !sourceKey.isEmpty else { return mode }
        let key = scopeKey(sourceID: sourceKey, url: request.url)
        legacyLock.lock()
        defer { legacyLock.unlock() }
        return (legacyPrefetchCounts[key] ?? 0) > 0 ? .prefetch : .foreground
    }
}

struct ResponseCacheVersion: Comparable, Sendable {
    let networkGeneration: UInt64
    let sequence: UInt64

    static func < (lhs: ResponseCacheVersion, rhs: ResponseCacheVersion) -> Bool {
        if lhs.networkGeneration != rhs.networkGeneration {
            return lhs.networkGeneration < rhs.networkGeneration
        }
        return lhs.sequence < rhs.sequence
    }
}

struct ResponseLoader {
    private static let sharedHostConcurrencyLimiter = HTTPHostConcurrencyLimiter()
    private static let sharedInFlightLoads = ResponseInFlightLoadStore(hostLimiter: sharedHostConcurrencyLimiter)
    private static let maximumConnectionsPerHost = 2
    private static func makeSharedHTTPSession(timeout: TimeInterval) -> URLSession {
        URLSession(configuration: sharedHTTPSessionConfiguration(timeout: timeout))
    }

    static func sharedHTTPSessionConfiguration(timeout: TimeInterval) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpMaximumConnectionsPerHost = maximumConnectionsPerHost
        // 连不上就立刻失败，别等满超时（见 LegadoHTTPTransport 同处说明）。
        configuration.waitsForConnectivity = false
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return configuration
    }

    private let environment: AppEnvironment
    private let logger: AppLogger
    private let webViewRunner: WebViewRunner
    private let cookieManager: CookieManager
    private let sharedHTTPSession: URLSession
    private let sessionFactory: @Sendable (URLSessionConfiguration) -> URLSession
    private let httpTransport: LegadoHTTPTransport
    private let cache: ResponseRuntimeCache
    private let hostConcurrencyLimiter: HTTPHostConcurrencyLimiter
    private let inFlightLoads: ResponseInFlightLoadStore
    private let pathMonitor: NetworkPathGenerationMonitor

    init(
        environment: AppEnvironment,
        logger: AppLogger,
        webViewRunner: WebViewRunner,
        cookieManager: CookieManager = .shared,
        sharedHTTPSession: URLSession? = nil,
        sessionFactory: @escaping @Sendable (URLSessionConfiguration) -> URLSession = { URLSession(configuration: $0) },
        httpTransport: LegadoHTTPTransport? = nil,
        cache: ResponseRuntimeCache = .shared,
        hostConcurrencyLimiter: HTTPHostConcurrencyLimiter? = nil,
        inFlightLoads: ResponseInFlightLoadStore? = nil,
        pathMonitor: NetworkPathGenerationMonitor = .shared
    ) {
        self.environment = environment
        self.logger = logger
        self.webViewRunner = webViewRunner
        self.cookieManager = cookieManager
        self.sharedHTTPSession = sharedHTTPSession ?? Self.makeSharedHTTPSession(timeout: environment.requestTimeout)
        self.sessionFactory = sessionFactory
        self.httpTransport = httpTransport ?? LegadoHTTPTransport(
            timeout: environment.requestTimeout,
            cookieManager: cookieManager,
            sharedSession: self.sharedHTTPSession,
            sessionFactory: sessionFactory
        )
        self.cache = cache
        let resolvedLimiter = hostConcurrencyLimiter ?? Self.sharedHostConcurrencyLimiter
        self.hostConcurrencyLimiter = resolvedLimiter
        self.inFlightLoads = inFlightLoads ?? (hostConcurrencyLimiter == nil ? Self.sharedInFlightLoads : ResponseInFlightLoadStore(hostLimiter: resolvedLimiter))
        self.pathMonitor = pathMonitor
    }

    func load(_ request: RequestDescriptor) async throws -> LoadedResponse {
        // 等网络（含按源限流的排队）不占准入名额：这段时间不占线程，见 `SourcePipelineAdmission`。
        try await SourcePipelineAdmission.yieldingPermit {
            try await loadYieldingAdmission(request)
        }
    }

    private func loadYieldingAdmission(_ request: RequestDescriptor) async throws -> LoadedResponse {
        let sourceLease = try await HTTPSourceConcurrentRateLimiterStore.shared.acquire(
            key: request.sourceConcurrencyKey,
            rate: request.concurrentRate
        )
        do {
            let response = try await loadAfterSourcePermit(request)
            if let sourceLease {
                HTTPSourceConcurrentRateLimiterStore.shared.release(sourceLease)
            }
            return response
        } catch {
            if let sourceLease {
                HTTPSourceConcurrentRateLimiterStore.shared.release(sourceLease)
            }
            throw error
        }
    }

    private func loadAfterSourcePermit(_ request: RequestDescriptor) async throws -> LoadedResponse {
        if request.useWebView {
            if request.method == .post {
                return try await loadPostResponseForWebView(request)
            }
            return try await webViewRunner.load(request)
        }

        if let response = try Self.loadedDataURLResponse(for: request) {
            return response
        }

        let url = try Self.resolvedURL(for: request)

        let prepared = try preparedURLRequest(for: request, url: url)
        let cacheTime = max(request.cacheTime ?? 0, 0)
        let bypassesCoalescing = ResponseLoadContext.effectiveBypassesInFlightCoalescing(for: request)
        let cacheEnabled = !request.forbidCache && cacheTime > 0
        let cacheKey = runtimeCacheKey(for: request, url: url, headers: prepared.headers)
        if cacheEnabled, !bypassesCoalescing, let cached = await cache.fetch(key: cacheKey) {
            logger.logRuntime("http cache hit \(request.method.rawValue) \(url.absoluteString)", category: "network")
            return cached
        }

        let shouldCoalesce = request.method == .get
            && !request.useWebView
            && !request.forbidCache
            && !bypassesCoalescing
        let loadMode = ResponseLoadContext.effectiveMode(for: request)
        let requestGeneration = pathMonitor.currentGeneration
        let proposedVersion = await cache.nextVersion(networkGeneration: requestGeneration)
        let loaded: LoadedResponse
        let effectiveVersion: ResponseCacheVersion
        if shouldCoalesce {
            let loadID = UUID()
            let (task, ownsTask, activeID, activeVersion) = await inFlightLoads.task(
                for: cacheKey,
                mode: loadMode,
                networkGeneration: requestGeneration,
                cacheVersion: proposedVersion,
                proposedID: loadID
            ) {
                Task {
                    try await fetchFreshResponse(
                        request: request,
                        urlRequest: prepared.urlRequest,
                        url: url,
                        mode: loadMode,
                        coalesceKey: cacheKey,
                        coalesceLoadID: loadID
                    )
                }
            }
            if !ownsTask {
                logger.logRuntime("http in-flight hit \(request.method.rawValue) \(url.absoluteString)", category: "network")
            }

            effectiveVersion = activeVersion
            loaded = try await inFlightLoads.value(for: cacheKey, loadID: activeID, task: task)
        } else {
            effectiveVersion = proposedVersion
            loaded = try await fetchFreshResponse(
                request: request,
                urlRequest: prepared.urlRequest,
                url: url,
                mode: loadMode,
                coalesceKey: nil,
                coalesceLoadID: nil
            )
        }

        if cacheEnabled, effectiveVersion.networkGeneration == pathMonitor.currentGeneration {
            await cache.store(loaded, key: cacheKey, ttl: cacheTime, version: effectiveVersion)
        }
        return loaded
    }

    private func loadPostResponseForWebView(_ request: RequestDescriptor) async throws -> LoadedResponse {
        var httpRequest = RequestDescriptor(
            url: request.url,
            method: request.method,
            headers: request.headers,
            queryItems: request.queryItems,
            bodyParams: request.bodyParams,
            bodyData: request.bodyData,
            uploadType: request.uploadType,
            uploadServerID: request.uploadServerID,
            uploadOrigin: request.uploadOrigin,
            binaryResponseMode: request.binaryResponseMode,
            fileUploadContext: request.fileUploadContext,
            multipartBodyParams: request.multipartBodyParams,
            multipartFileFields: request.multipartFileFields,
            multipartFileRequestFields: request.multipartFileRequestFields,
            charset: request.charset,
            retryCount: request.retryCount,
            forbidCookie: request.forbidCookie,
            forbidCache: request.forbidCache,
            allowsInsecureSSL: request.allowsInsecureSSL,
            cacheTime: request.cacheTime,
            sourceRegex: request.sourceRegex,
            useWebView: false,
            webViewHTML: nil,
            webViewJs: request.webViewJs,
            webViewJsDelay: request.webViewJsDelay,
            webViewSkipUrls: request.webViewSkipUrls,
            webViewSkipUrlsUnless: request.webViewSkipUrlsUnless,
            webViewFinishOnCommit: request.webViewFinishOnCommit,
            overrideURLRegex: request.overrideURLRegex,
            sourceConcurrencyKey: request.sourceConcurrencyKey,
            cookieOwnerKey: request.cookieOwnerKey,
            concurrentRate: request.concurrentRate,
            debugStage: request.debugStage,
            proxy: request.proxy,
            timeout: request.timeout,
            followRedirects: request.followRedirects,
            bodyJs: request.bodyJs,
            dnsIp: request.dnsIp
        )
        let response = try await loadAfterSourcePermit(httpRequest)
        let html = response.text?.isEmpty == false ? response.text : nil

        httpRequest = RequestDescriptor(
            url: response.finalURL,
            method: .get,
            headers: request.headers,
            queryItems: [:],
            bodyParams: [:],
            bodyData: nil,
            forbidCookie: request.forbidCookie,
            forbidCache: request.forbidCache,
            cacheTime: nil,
            sourceRegex: request.sourceRegex,
            useWebView: true,
            webViewHTML: html,
            webViewJs: request.webViewJs,
            webViewJsDelay: request.webViewJsDelay,
            webViewSkipUrls: request.webViewSkipUrls,
            webViewSkipUrlsUnless: request.webViewSkipUrlsUnless,
            webViewFinishOnCommit: request.webViewFinishOnCommit,
            overrideURLRegex: request.overrideURLRegex,
            sourceConcurrencyKey: request.sourceConcurrencyKey,
            cookieOwnerKey: request.cookieOwnerKey,
            concurrentRate: request.concurrentRate,
            debugStage: request.debugStage,
            proxy: request.proxy,
            timeout: request.timeout,
            followRedirects: request.followRedirects,
            bodyJs: request.bodyJs,
            dnsIp: request.dnsIp
        )
        return try await webViewRunner.load(httpRequest)
    }

    private static func loadedDataURLResponse(for request: RequestDescriptor) throws -> LoadedResponse? {
        var rawURL = request.url.trimmingCharacters(in: .whitespacesAndNewlines)
        #if DEBUG
        if let fixtureURL = uiFixtureDataURL(rawURL, arguments: ProcessInfo.processInfo.arguments) {
            rawURL = fixtureURL
        }
        #endif
        guard rawURL.lowercased().hasPrefix("data:") else {
            return nil
        }
        guard let comma = rawURL.firstIndex(of: ",") else {
            throw ReaderError.networkFailure("data URL 无效：\(rawURL.prefix(80))")
        }
        let metadataText = String(rawURL[rawURL.index(rawURL.startIndex, offsetBy: 5)..<comma])
        let payloadText = String(rawURL[rawURL.index(after: comma)...])
        let metadata = metadataText.lowercased()
        let decodedPayload = payloadText.removingPercentEncoding ?? payloadText
        let data: Data?
        if metadata.split(separator: ";").contains("base64") {
            data = Data(base64Encoded: decodedPayload, options: .ignoreUnknownCharacters)
        } else {
            data = decodedPayload.data(using: .utf8)
        }
        guard let data, !data.isEmpty else {
            throw ReaderError.networkFailure("data URL 返回为空")
        }
        var headers: [String: String] = [:]
        let mediaType = metadataText
            .split(separator: ";")
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !mediaType.isEmpty {
            headers["Content-Type"] = mediaType
        }
        return LegadoResponseMaterializer.materialize(
            response: LegadoHTTPResponse(
                data: data,
                statusCode: 200,
                headers: headers,
                finalURL: rawURL
            ),
            binaryResponse: request.binaryResponseMode,
            omitBinaryText: request.omitsBinaryResponseText
        )
    }

    #if DEBUG
    /// XBS resolves non-HTTP URLs against the source host. Only the deterministic
    /// UI fixtures may unwrap those resolved data URLs; ordinary sources retain
    /// the same request and URL resolution behavior in every build.
    static func uiFixtureDataURL(_ url: String, arguments: [String]) -> String? {
        guard arguments.contains("-ui-testing") else { return nil }
        let hosts: [(String, String)] = [
            ("-ui-test-reading-fixture", "https://c15-reading-flow.example/"),
            ("-ui-test-comic-fixture", "https://c15-comic-flow.example/"),
            ("-ui-test-comic-fixture", "https://c15-comic-flow-b.example/"),
            ("-ui-test-comic-fixture", "https://c15-text-decoy.example/")
        ]
        for (argument, prefix) in hosts where arguments.contains(argument) && url.hasPrefix(prefix) {
            let dataURL = String(url.dropFirst(prefix.count))
            return dataURL.hasPrefix("data:") ? dataURL : nil
        }
        return nil
    }
    #endif

    static func resolvedURL(for request: RequestDescriptor) throws -> URL {
        let repairedURL = URLNormalizer().repairOverEscapedPercentEncoding(request.url)
        if request.queryItems.isEmpty {
            guard let url = URL(sourceString: repairedURL) else {
                throw ReaderError.networkFailure("URL 无效：\(request.url)")
            }
            return url
        }

        guard var components = URLComponents(sourceString: repairedURL) else {
            throw ReaderError.networkFailure("URL 无效：\(request.url)")
        }
        var existing = components.queryItems ?? []
        existing.append(contentsOf: request.queryItems.map { URLQueryItem(name: $0.key, value: $0.value) })
        components.queryItems = existing

        guard let url = components.url else {
            throw ReaderError.networkFailure("无法构造 URL：\(request.url)")
        }
        return url
    }

    private func fetchFreshResponse(
        request: RequestDescriptor,
        urlRequest: URLRequest,
        url: URL,
        mode: ResponseLoadMode,
        coalesceKey: String?,
        coalesceLoadID: UUID?
    ) async throws -> LoadedResponse {
        let host = HTTPHostConcurrencyLimiter.canonicalHost(url.host ?? "")
        let permitID = UUID()
        let acquireStartedAt = Date()
        var effectiveMode = mode
        if !host.isEmpty {
            if let coalesceKey, let coalesceLoadID {
                effectiveMode = await inFlightLoads.registerHostWaiter(
                    key: coalesceKey,
                    loadID: coalesceLoadID,
                    host: host,
                    waiterID: permitID,
                    fallbackMode: mode
                )
            }
            try await hostConcurrencyLimiter.acquirePermit(
                host: host,
                limit: Self.maximumConnectionsPerHost,
                mode: effectiveMode,
                permitID: permitID
            )
        }
        let waitMs = Int(Date().timeIntervalSince(acquireStartedAt) * 1000)
        let requestStartedAt = Date()
        do {
            try Task.checkCancellation()
            let response = try await fetchFreshResponseAfterHostPermit(
                request: request,
                urlRequest: urlRequest,
                url: url
            )
            if !host.isEmpty {
                await hostConcurrencyLimiter.releasePermit(id: permitID)
            }
            let elapsedMs = Int(Date().timeIntervalSince(requestStartedAt) * 1000)
            if waitMs >= 1000 || elapsedMs >= 5000 {
                logger.logRuntime("http done host=\(host) mode=\(effectiveMode == .prefetch ? "prefetch" : "fg") waitMs=\(waitMs) elapsedMs=\(elapsedMs) status=\(response.statusCode)", category: "network")
            }
            return response
        } catch {
            if !host.isEmpty {
                await hostConcurrencyLimiter.releasePermit(id: permitID)
            }
            let elapsedMs = Int(Date().timeIntervalSince(requestStartedAt) * 1000)
            let isCancelled = error is CancellationError || (error as NSError).code == NSURLErrorCancelled
            logger.logRuntime("http \(isCancelled ? "cancelled" : "failed") host=\(host) mode=\(effectiveMode == .prefetch ? "prefetch" : "fg") waitMs=\(waitMs) elapsedMs=\(elapsedMs) code=\((error as NSError).code)", category: "network")
            throw error
        }
    }

    private func fetchFreshResponseAfterHostPermit(
        request: RequestDescriptor,
        urlRequest: URLRequest,
        url: URL
    ) async throws -> LoadedResponse {
        logger.logRuntime("http \(request.method.rawValue) \(url.absoluteString)", category: "network")
        let sourceKey = request.sourceConcurrencyKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isAnalyzeURLResponse = request.sourceConcurrencyKey?.isEmpty == false
        let isXBSResponse = request.debugStage == "xbs"
        let hasCookieJarMarker = request.headers.contains { key, _ in
            key.caseInsensitiveCompare(CookieManager.cookieJarHeader) == .orderedSame
        }
        // Legacy descriptors did not carry the marker and persisted cookies by
        // default. AnalyzeURL descriptors make that decision explicit so a
        // source with enabledCookieJar == nil does not leak response cookies.
        let persistResponseCookies = !isAnalyzeURLResponse || hasCookieJarMarker
        // This flag is a request-wide opt-out; the transport evaluates the
        // source's cookie authority separately for each destination/hop.
        let cookieAccessAllowed = !request.forbidCookie
        let permittedHeaders = request.forbidCookie ? ["accept", "accept-language", "user-agent"] : ["cookie"]
        let verifiesAnonymous = isXBSResponse && request.verifiesAnonymousHTTP == true
            && request.proxy == nil && request.headers.keys.allSatisfy { permittedHeaders.contains($0.lowercased()) }
        var transportRequest = try LegadoHTTPRequest(
            urlRequest: urlRequest,
            policy: LegadoHTTPPolicy(
                timeout: request.timeout ?? environment.requestTimeout,
                followRedirects: request.followRedirects ?? true,
                forbidCookie: request.forbidCookie,
                forbidCache: request.forbidCache,
                forbidStoredHTTPAuthentication: isXBSResponse && request.forbidCookie,
                allowsInsecureSSL: environment.allowsInsecureCertificates && request.allowsInsecureSSL,
                retryCount: request.retryCount ?? 0,
                retryOnHTTPStatus: request.retryCount != nil,
                sourceKey: sourceKey,
                cookieOwnerKey: request.cookieOwnerKey,
                cookieAccessAllowed: cookieAccessAllowed,
                allowsInsecureHTTPCookies: environment.buildFlavor == .capability,
                applyCookies: true,
                // AnalyzeUrl reads stored cookies independently of whether
                // this request is allowed to persist the response cookie jar.
                sendStoredCookies: true,
                persistResponseCookies: persistResponseCookies,
                proxyURL: request.proxy?.url
            )
        )
        transportRequest.verifiesAnonymousHTTP = verifiesAnonymous
        let response: LegadoHTTPResponse
        do {
            response = try await httpTransport.load(transportRequest)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ReaderError {
            throw error
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            if isXBSResponse, ChapterContentManifestOptions.preservesXBSConnectionErrors, let connection = error as? URLError {
                throw connection
            }
            throw ReaderError.networkFailure("书源请求失败（\(error.localizedDescription)）")
        }
        let data = response.data
        // XBS 根据本次请求的通道处理 HTTP 状态，并用响应体识别登录失败。
        if let statusCode = response.statusCode,
           !(200 ... 299).contains(statusCode),
           !isAnalyzeURLResponse,
           !isXBSResponse {
            throw ReaderError.networkFailure("书源请求失败（HTTP \(statusCode)）")
        }
        if data.isEmpty, !isAnalyzeURLResponse, !isXBSResponse {
            throw ReaderError.networkFailure("书源返回为空")
        }
        // ★ 对标 Android: type != null → HexUtil.encodeHexStr(getByteArrayAwait())
        // 当 binaryResponseMode 为 true 时，响应体取原始 bytes → 转 hex 字符串返回
        if request.binaryResponseMode {
            // ★ 请求完成后清理 fileUploadRegistry 中本次使用的字段（t5 生命周期管理）
            if !request.multipartFileRequestFields.isEmpty {
                for field in request.multipartFileRequestFields {
                    FileUploadRegistry.shared.unregister(field)
                }
            }
            return LegadoResponseMaterializer.materialize(
                response: response,
                charset: request.charset,
                binaryResponse: true,
                omitBinaryText: request.omitsBinaryResponseText
            )
        }
        // ★ 对标 Android `ResponseBody.text()`：文本路径的解码是全函数，不会因为字节不合法而失败。
        // 以前这里会抛「书源响应无法解码为文本」，把 Legado 能跑通的书源判死（见 LoadedResponse.decodeTextLossy）。
        let materialized = LegadoResponseMaterializer.materialize(
            response: response,
            charset: request.charset,
            binaryResponse: false
        )

        // ★ 请求完成后清理 fileUploadRegistry 中本次使用的字段（t5 生命周期管理）
        if !request.multipartFileRequestFields.isEmpty {
            for field in request.multipartFileRequestFields {
                FileUploadRegistry.shared.unregister(field)
            }
        }

        return materialized
    }

    private func defaultHeaders(for request: RequestDescriptor, url: URL) -> [String: String] {
        let isLegadoSourceRequest = request.sourceConcurrencyKey?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false
        guard !isLegadoSourceRequest else {
            // The shared LegadoHTTPTransport adds the source defaults for
            // both normal requests and java.ajax. Avoid pre-populating these
            // here so explicit source headers cannot be shadowed by defaults.
            return [:]
        }

        var headers: [String: String] = [
            "User-Agent": defaultUserAgent(for: url),
            "Accept": "*/*",
            "Accept-Language": "zh-CN,zh-Hans;q=0.9,en;q=0.8",
            "Connection": "keep-alive"
        ]
        if let scheme = url.scheme, let host = url.host {
            headers["Referer"] = "\(scheme)://\(host)/"
        }
        return headers
    }

    private func defaultUserAgent(for url: URL) -> String {
        HTTPUserAgent.defaultUserAgent(forHost: url.host)
    }

    private func preparedURLRequest(for request: RequestDescriptor, url: URL) throws -> (urlRequest: URLRequest, headers: [String: String]) {
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.timeoutInterval = environment.requestTimeout
        if request.forbidCache {
            urlRequest.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        }
        var mergedHeaders = defaultHeaders(for: request, url: url)
        request.headers.forEach { mergedHeaders[$0] = $1 }
        removeInternalCookieJarHeader(from: &mergedHeaders)
        mergedHeaders = SourceCredentialPolicy.sanitizedHeaders(
            mergedHeaders,
            for: request,
            targetURL: url,
            environment: environment,
            cookieManager: cookieManager
        )
        mergedHeaders.forEach { urlRequest.setValue($1, forHTTPHeaderField: $0) }
        if isMultipartRequest(request) {
            let boundary = "mtsk-\(UUID().uuidString)"
            urlRequest.httpBody = try multipartBody(for: request, boundary: boundary)
            urlRequest.setValue(multipartContentType(for: request, boundary: boundary), forHTTPHeaderField: "Content-Type")
        } else {
            urlRequest.httpBody = request.bodyData
        }
        return (urlRequest, urlRequest.allHTTPHeaderFields ?? mergedHeaders)
    }

    private func runtimeCacheKey(for request: RequestDescriptor, url: URL, headers: [String: String]) -> String {
        let headers = headers
            .sorted { $0.key < $1.key }
            .map { "\($0.key.lowercased()):\($0.value)" }
            .joined(separator: "|")
        let body = request.bodyData.map(cacheDigest) ?? ""
        let multipartFields = request.multipartBodyParams
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "&")
        let multipartFiles = request.multipartFileFields
            .sorted { $0.fieldName < $1.fieldName }
            .map { "\($0.fieldName):\($0.fileName):\($0.contentType ?? ""):\($0.data.count):\(cacheDigest($0.data))" }
            .joined(separator: "|")
        let fileRequests = request.multipartFileRequestFields.sorted().joined(separator: ",")
        let uploadContextFields = request.fileUploadContext
            .sorted { $0.key < $1.key }
            .map { "\($0.value.fieldName):\($0.value.fileName):\($0.value.contentType ?? "")" }
            .joined(separator: "|")
        let uploadMeta = [
            request.uploadType ?? "",
            request.uploadServerID.map(String.init) ?? "",
            request.uploadOrigin ?? ""
        ].joined(separator: "|")
        // Stored cookies are applied later by the transport. Neither an
        // authenticated response nor an in-flight GET may cross this boundary.
        let isolated = cookieManager.isolatesByOwner
        let hasOwnerCredentials = isolated && !request.forbidCookie
        let anonymousMode = request.debugStage == "xbs" ? "anonymous-no-http-auth" : "anonymous"
        let credentialContext = [
            request.forbidCookie ? anonymousMode : (isolated ? "owner" : "legacy"),
            hasOwnerCredentials ? request.cookieOwner.partitionKey : "",
            hasOwnerCredentials ? CookieOwner(sourceKey: request.sourceConcurrencyKey).partitionKey : "",
            request.forbidCookie ? "forbidden" : "allowed",
            request.debugStage == "xbs" && request.verifiesAnonymousHTTP == true ? "verify-direct" : "ordinary"
        ].map { value in
            // Match Swift String / CookieOwner equality while keeping arbitrary
            // source keys unambiguous, even when they contain delimiters.
            let normalized = value.precomposedStringWithCanonicalMapping
            return "\(normalized.utf8.count):\(normalized)"
        }.joined()
        let credentialKey = cacheDigest(Data(credentialContext.utf8))
        return "\(credentialKey)|\(request.method.rawValue)|\(url.absoluteString)|\(headers)|\(body)|\(uploadMeta)|\(multipartFields)|\(multipartFiles)|\(fileRequests)|\(uploadContextFields)|\(request.bodyJs ?? "")|\(request.dnsIp ?? "")"
    }

    private func cacheDigest(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// 判断是否需要构建 multipart 请求体
    ///
    /// ★ Android 对齐修正（t3）：
    /// 原实现：uploadType 非空 → 直接返回 true（错误！普通 POST + type 会被误判为 multipart）
    /// 正确逻辑：仅当存在实际 multipart 字段（bodyParams/fileFields/fileRequestFields/uploadContext）时才是 multipart
    /// uploadType 仅在 multipart 确认后作为 Content-Type 的 subtype 使用
    private func isMultipartRequest(_ request: RequestDescriptor) -> Bool {
        !request.multipartBodyParams.isEmpty
            || !request.multipartFileFields.isEmpty
            || !request.multipartFileRequestFields.isEmpty
            || !request.fileUploadContext.isEmpty
    }

    private func multipartBody(for request: RequestDescriptor, boundary: String) throws -> Data {
        var data = Data()

        // ★ 对标 Android AnalyzeUrl.upload()：fileRequest 占位符 → 注入真实文件数据
        // 优先从 fileUploadContext 查找已注册的文件（通过 FileUploadRegistry 预先注入）
        let unresolvedFileRequests = request.multipartFileRequestFields.filter { fieldName in
            !request.fileUploadContext.keys.contains(fieldName)
        }
        if !unresolvedFileRequests.isEmpty {
            // 部分 fileRequest 字段没有对应的已注册文件
            // 如果 registry 完全为空，说明调用方未提供上传上下文 → 抛异常
            if request.fileUploadContext.isEmpty {
                let fields = unresolvedFileRequests.sorted().joined(separator: ", ")
                throw ReaderError.networkFailure("multipart fileRequest 需要文件上传上下文：\(fields)\n请使用 FileUploadRegistry.shared.register() 注册文件")
            }
            // 部分有、部分没有 → 记录警告但继续（未注册的字段会被跳过）
        }

        // 处理普通表单字段
        for key in request.multipartBodyParams.keys.sorted() {
            data.appendMultipartString("--\(boundary)\r\n")
            data.appendMultipartString("Content-Disposition: form-data; name=\"\(escapeMultipartQuoted(key))\"\r\n\r\n")
            data.appendMultipartString("\(request.multipartBodyParams[key] ?? "")\r\n")
        }
        for file in request.multipartFileFields.sorted(by: { $0.fieldName < $1.fieldName }) {
            data.appendMultipartString("--\(boundary)\r\n")
            data.appendMultipartString(
                "Content-Disposition: form-data; name=\"\(escapeMultipartQuoted(file.fieldName))\"; filename=\"\(escapeMultipartQuoted(file.fileName))\"\r\n"
            )
            if let contentType = file.contentType?.trimmingCharacters(in: .whitespacesAndNewlines), !contentType.isEmpty {
                data.appendMultipartString("Content-Type: \(contentType)\r\n")
            }
            data.appendMultipartString("\r\n")
            data.append(file.data)
            data.appendMultipartString("\r\n")
        }
        // ★ 处理 fileRequest 占位符字段（对标 Android upload() 中的 RequestBody.create 注入）
        for (_, file) in request.fileUploadContext.sorted(by: { $0.key < $1.key }) {
            data.appendMultipartString("--\(boundary)\r\n")
            data.appendMultipartString(
                "Content-Disposition: form-data; name=\"\(escapeMultipartQuoted(file.fieldName))\"; filename=\"\(escapeMultipartQuoted(file.fileName))\"\r\n"
            )
            if let contentType = file.contentType?.trimmingCharacters(in: .whitespacesAndNewlines), !contentType.isEmpty {
                data.appendMultipartString("Content-Type: \(contentType)\r\n")
            }
            data.appendMultipartString("\r\n")
            data.append(file.data)
            data.appendMultipartString("\r\n")
        }
        data.appendMultipartString("--\(boundary)--\r\n")
        return data
    }

    private func multipartContentType(for request: RequestDescriptor, boundary: String) -> String {
        let rawType = request.uploadType?.trimmingCharacters(in: .whitespacesAndNewlines)
        let type = rawType?.isEmpty == false ? rawType! : "multipart/form-data"
        let baseType = type
            .components(separatedBy: ";")
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedType = baseType?.isEmpty == false ? baseType! : "multipart/form-data"
        return "\(normalizedType); boundary=\(boundary)"
    }

    private func escapeMultipartQuoted(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
    }

    private func removeInternalCookieJarHeader(from headers: inout [String: String]) {
        let internalKeys = headers.keys.filter {
            $0.caseInsensitiveCompare(CookieManager.cookieJarHeader) == .orderedSame
        }
        for key in internalKeys {
            headers.removeValue(forKey: key)
        }
    }
}

private extension Data {
    mutating func appendMultipartString(_ value: String) {
        append(value.data(using: .utf8) ?? Data())
    }
}

actor ResponseRuntimeCache {
    static let shared = ResponseRuntimeCache()

    private struct Entry {
        let response: LoadedResponse
        let expiresAt: Date
        var lastAccessedAt: Date
        let cost: Int
        let version: ResponseCacheVersion?
    }

    private var storage: [String: Entry] = [:]
    private var totalCost: Int = 0
    private var sequence: UInt64 = 0
    let countLimit: Int
    let totalCostLimit: Int
    private let now: @Sendable () -> Date
    private var nextSweepAt: Date = .distantPast

    func nextVersion(networkGeneration: UInt64) -> ResponseCacheVersion {
        sequence &+= 1
        return ResponseCacheVersion(networkGeneration: networkGeneration, sequence: sequence)
    }

    init(
        countLimit: Int = 256,
        totalCostLimit: Int = 32 * 1024 * 1024,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.countLimit = max(countLimit, 1)
        self.totalCostLimit = max(totalCostLimit, 1)
        self.now = now
    }

    private static func estimateCost(for response: LoadedResponse) -> Int {
        var cost = response.rawData.count
        if let text = response.text {
            cost += text.utf8.count
        }
        for (k, v) in response.headers {
            cost += k.utf8.count + v.utf8.count
        }
        return max(cost, 1)
    }

    private func sweepExpiredIfNeeded(at date: Date) {
        guard date >= nextSweepAt else { return }
        for (key, entry) in storage where entry.expiresAt < date {
            storage.removeValue(forKey: key)
            totalCost -= entry.cost
        }
        nextSweepAt = date.addingTimeInterval(30)
    }

    func fetch(key: String) -> LoadedResponse? {
        let date = now()
        sweepExpiredIfNeeded(at: date)
        guard var entry = storage[key] else {
            return nil
        }
        if entry.expiresAt < date {
            storage.removeValue(forKey: key)
            totalCost -= entry.cost
            return nil
        }
        entry.lastAccessedAt = date
        storage[key] = entry
        return entry.response
    }

    func store(_ response: LoadedResponse, key: String, ttl: TimeInterval, version: ResponseCacheVersion? = nil) {
        guard ttl > 0 else { return }
        let date = now()
        sweepExpiredIfNeeded(at: date)

        let cost = Self.estimateCost(for: response)
        guard cost <= totalCostLimit else { return }

        if let existing = storage[key],
           existing.expiresAt >= date,
           let version,
           let existingVersion = existing.version,
           version < existingVersion {
            return
        }

        if let existing = storage.removeValue(forKey: key) {
            totalCost -= existing.cost
        }

        let expiresAt = date.addingTimeInterval(ttl)
        storage[key] = Entry(
            response: response,
            expiresAt: expiresAt,
            lastAccessedAt: date,
            cost: cost,
            version: version
        )
        totalCost += cost

        pruneIfNeeded(at: date)
    }

    private func pruneIfNeeded(at date: Date) {
        if storage.count > countLimit || totalCost > totalCostLimit {
            for (key, entry) in storage where entry.expiresAt < date {
                storage.removeValue(forKey: key)
                totalCost -= entry.cost
            }
        }

        while (storage.count > countLimit || totalCost > totalCostLimit), !storage.isEmpty {
            guard let oldest = storage.min(by: { $0.value.lastAccessedAt < $1.value.lastAccessedAt }) else {
                break
            }
            storage.removeValue(forKey: oldest.key)
            totalCost -= oldest.value.cost
        }
    }

    func count() -> Int {
        storage.count
    }

    func currentTotalCost() -> Int {
        totalCost
    }

    func removeAll() {
        storage.removeAll()
        totalCost = 0
        nextSweepAt = .distantPast
    }
}

actor ResponseInFlightLoadStore {
    private struct Entry {
        let id: UUID
        var mode: ResponseLoadMode
        let networkGeneration: UInt64
        let cacheVersion: ResponseCacheVersion
        let task: Task<LoadedResponse, Error>
        /// 已领取该任务、尚未离开 `value` 的调用者数；归零且被取消时，才能停掉没人等的请求。
        var subscribers = 0
        var hasCompleted = false
        var hostWaiter: (host: String, waiterID: UUID)? = nil
    }

    private var storage: [String: Entry] = [:]
    private let waiters = SharedAsyncRequestStore<LoadedResponse>()
    private let hostLimiter: HTTPHostConcurrencyLimiter?

    init(hostLimiter: HTTPHostConcurrencyLimiter? = nil) {
        self.hostLimiter = hostLimiter
    }

    func registerHostWaiter(
        key: String,
        loadID: UUID,
        host: String,
        waiterID: UUID,
        fallbackMode: ResponseLoadMode = .prefetch
    ) -> ResponseLoadMode {
        guard var entry = storage[key], entry.id == loadID else { return fallbackMode }
        entry.hostWaiter = (host: host, waiterID: waiterID)
        storage[key] = entry
        return entry.mode
    }

    func task(
        for key: String,
        mode: ResponseLoadMode,
        networkGeneration: UInt64 = 0,
        cacheVersion: ResponseCacheVersion = ResponseCacheVersion(networkGeneration: 0, sequence: 0),
        proposedID: UUID = UUID(),
        create: () -> Task<LoadedResponse, Error>
    ) async -> (Task<LoadedResponse, Error>, Bool, UUID, ResponseCacheVersion) {
        if var existing = storage[key],
           existing.networkGeneration == networkGeneration,
           !existing.task.isCancelled,
           !existing.hasCompleted {
            existing.subscribers += 1
            var waiterToPromote: (host: String, waiterID: UUID)?
            if mode == .foreground, existing.mode == .prefetch {
                existing.mode = .foreground
                waiterToPromote = existing.hostWaiter
                let task = existing.task
                Task(priority: .userInitiated) { _ = await task.result }
            }
            storage[key] = existing
            if let waiterToPromote, let hostLimiter {
                await hostLimiter.promoteWaiter(host: waiterToPromote.host, id: waiterToPromote.waiterID)
            }
            return (existing.task, false, existing.id, existing.cacheVersion)
        }
        let task = create()
        storage[key] = Entry(
            id: proposedID,
            mode: mode,
            networkGeneration: networkGeneration,
            cacheVersion: cacheVersion,
            task: task,
            subscribers: 1
        )
        return (task, true, proposedID, cacheVersion)
    }

    func value(for key: String, loadID: UUID, task: Task<LoadedResponse, Error>) async throws -> LoadedResponse {
        do {
            let response = try await waiters.value(for: loadID.uuidString) {
                try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
            }
            markCompleted(key: key, loadID: loadID)
            try Task.checkCancellation()
            await remove(key: key, loadID: loadID)
            return response
        } catch {
            if !(error is CancellationError) {
                markCompleted(key: key, loadID: loadID)
            }
            // Cancelling one reader/prefetch subscriber must leave the shared
            // socket and its coalescing entry available to remaining callers.
            // 但最后一个调用者在订阅前就被取消时，没人会再停这个请求，这里补停。
            if error is CancellationError, !task.isCancelled, releaseSubscriber(key: key, loadID: loadID) == 0 {
                task.cancel()
            }
            if !(error is CancellationError) || task.isCancelled {
                await remove(key: key, loadID: loadID)
            }
            throw error
        }
    }

    private func markCompleted(key: String, loadID: UUID) {
        guard var entry = storage[key], entry.id == loadID else { return }
        entry.hasCompleted = true
        storage[key] = entry
    }

    private func releaseSubscriber(key: String, loadID: UUID) -> Int {
        guard var entry = storage[key], entry.id == loadID else { return 1 }
        entry.subscribers = max(0, entry.subscribers - 1)
        storage[key] = entry
        return entry.subscribers
    }

    func remove(key: String, loadID: UUID) async {
        guard let removed = storage[key], removed.id == loadID else { return }
        storage.removeValue(forKey: key)
        if let hostWaiter = removed.hostWaiter, let hostLimiter {
            await hostLimiter.clearPendingPromotion(id: hostWaiter.waiterID)
        }
    }
}

actor HTTPHostConcurrencyLimiter {
    private struct Waiter {
        let id: UUID
        var mode: ResponseLoadMode
        let limit: Int
        let continuation: CheckedContinuation<Void, Error>
    }
    private var activeCounts: [String: Int] = [:]
    private var activePrefetchCounts: [String: Int] = [:]
    private var activePermits: [UUID: (host: String, mode: ResponseLoadMode)] = [:]
    private var waiters: [String: [Waiter]] = [:]
    private var promotedWaiterIDs: Set<UUID> = []

    // Compatibility for callers that do not distinguish loading modes.
    func acquire(host: String, limit: Int) async {
        try? await acquire(host: host, limit: limit, mode: .foreground)
    }

    func acquire(host rawHost: String, limit rawLimit: Int, mode: ResponseLoadMode) async throws {
        try await acquirePermit(host: rawHost, limit: rawLimit, mode: mode, permitID: UUID())
    }

    func acquirePermit(host rawHost: String, limit rawLimit: Int, mode: ResponseLoadMode, permitID: UUID) async throws {
        let host = Self.canonicalHost(rawHost)
        guard !host.isEmpty else {
            promotedWaiterIDs.remove(permitID)
            return
        }
        let limit = max(rawLimit, 1)
        let effectiveMode: ResponseLoadMode = (promotedWaiterIDs.remove(permitID) != nil) ? .foreground : mode
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            if canStart(host: host, limit: limit, mode: effectiveMode),
               !(waiters[host]?.contains { $0.mode == .foreground } ?? false) {
                reserve(host: host, mode: effectiveMode, permitID: permitID)
                return
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                waiters[host, default: []].append(Waiter(id: permitID, mode: effectiveMode, limit: limit, continuation: continuation))
                drain(host: host)
            }
        } onCancel: { Task { await self.cancel(host: host, id: permitID) } }
        // A cancellation racing a grant returns its exact reserved permit before throwing.
        if Task.isCancelled {
            promotedWaiterIDs.remove(permitID)
            releasePermit(id: permitID)
            throw CancellationError()
        }
    }

    func promoteWaiter(host rawHost: String, id: UUID) {
        let host = Self.canonicalHost(rawHost)
        if var pending = waiters[host],
           let index = pending.firstIndex(where: { $0.id == id }) {
            guard pending[index].mode == .prefetch else { return }
            pending[index].mode = .foreground
            waiters[host] = pending
            drain(host: host)
            return
        }
        if activePermits[id] == nil {
            promotedWaiterIDs.insert(id)
        }
    }

    func clearPendingPromotion(id: UUID) {
        promotedWaiterIDs.remove(id)
    }

    private func canStart(host: String, limit: Int, mode: ResponseLoadMode) -> Bool {
        guard (activeCounts[host] ?? 0) < limit else { return false }
        // Leave a host connection available for the current chapter.
        return mode == .foreground || (activePrefetchCounts[host] ?? 0) < max(1, limit - 1)
    }

    private func reserve(host: String, mode: ResponseLoadMode, permitID: UUID) {
        activeCounts[host, default: 0] += 1
        if mode == .prefetch { activePrefetchCounts[host, default: 0] += 1 }
        activePermits[permitID] = (host: host, mode: mode)
    }

    func releasePermit(id: UUID) {
        promotedWaiterIDs.remove(id)
        guard let permit = activePermits.removeValue(forKey: id) else { return }
        release(host: permit.host, mode: permit.mode)
    }

    func release(host rawHost: String, mode: ResponseLoadMode = .foreground) {
        let host = Self.canonicalHost(rawHost)
        activeCounts[host] = max(0, (activeCounts[host] ?? 0) - 1)
        if mode == .prefetch { activePrefetchCounts[host] = max(0, (activePrefetchCounts[host] ?? 0) - 1) }
        drain(host: host)
        if activeCounts[host] == 0 { activeCounts[host] = nil }
        if activePrefetchCounts[host] == 0 { activePrefetchCounts[host] = nil }
    }

    private func drain(host: String) {
        var pending = waiters[host] ?? []
        while !pending.isEmpty {
            let index = pending.firstIndex { $0.mode == .foreground } ?? 0
            let waiter = pending[index]
            guard canStart(host: host, limit: waiter.limit, mode: waiter.mode) else { break }
            pending.remove(at: index)
            reserve(host: host, mode: waiter.mode, permitID: waiter.id)
            waiter.continuation.resume()
        }
        waiters[host] = pending.isEmpty ? nil : pending
    }

    private func cancel(host: String, id: UUID) {
        promotedWaiterIDs.remove(id)
        guard var pending = waiters[host], let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let waiter = pending.remove(at: index)
        waiters[host] = pending.isEmpty ? nil : pending
        waiter.continuation.resume(throwing: CancellationError())
        drain(host: host)
    }

    static func canonicalHost(_ host: String) -> String {
        var normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasPrefix("www.") {
            normalized.removeFirst(4)
        }
        if normalized.hasPrefix("m.") {
            normalized.removeFirst(2)
        }
        return normalized
    }
}

struct HTTPSourceConcurrentRateLease: Sendable {
    fileprivate let key: String
    fileprivate let releasesActiveRequest: Bool
}

enum HTTPSourceConcurrentRateLimiterStore {
    static let shared = HTTPSourceConcurrentRateLimiter()

    static func updateConcurrentRate(key: String?, rate: String?) {
        shared.updateConcurrentRate(key: key, rate: rate)
    }
}

/// Async transport and synchronous JS bridges must reserve from the same state.
/// A JS bridge cannot block on a Task scheduled onto its own cooperative pool.
final class HTTPSourceConcurrentRateLimiter: @unchecked Sendable {
    private let maximumAcquireWait: TimeInterval
    private let condition = NSCondition()

    init(maximumAcquireWait: TimeInterval = 30) {
        self.maximumAcquireWait = maximumAcquireWait
    }

    private struct RateRecord {
        var time: Date
        var frequency: Int
        var isConcurrent: Bool
    }

    private enum RateConfig {
        case interval(TimeInterval)
        case window(count: Int, duration: TimeInterval)

        var isConcurrent: Bool {
            switch self {
            case .interval:
                return false
            case .window:
                return true
            }
        }

        var releasesActiveRequest: Bool {
            !isConcurrent
        }
    }

    private var records: [String: RateRecord] = [:]

    func acquire(key rawKey: String?, rate rawRate: String?) async throws -> HTTPSourceConcurrentRateLease? {
        guard let key = normalizedKey(rawKey),
              let config = parse(rawRate) else {
            return nil
        }

        let started = ProcessInfo.processInfo.systemUptime
        while true {
            try Task.checkCancellation()
            let wait = reservationWait(key: key, config: config)
            if wait <= 0 {
                return HTTPSourceConcurrentRateLease(
                    key: key,
                    releasesActiveRequest: config.releasesActiveRequest
                )
            }
            let remainingBudget = maximumAcquireWait - (ProcessInfo.processInfo.systemUptime - started)
            guard remainingBudget > 0, wait <= remainingBudget else {
                throw ReaderError.networkFailure("书源并发限速等待超时：\(key)")
            }
            try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            try Task.checkCancellation()
        }
    }

    /// Runs on the JS caller's thread; no Task/actor hop is needed, even when
    /// the source does not configure a rate. Waits release the state lock so
    /// another synchronous request can release its permit without scheduling.
    func acquireSync(key rawKey: String?, rate rawRate: String?) throws -> HTTPSourceConcurrentRateLease? {
        try Task.checkCancellation()
        guard let key = normalizedKey(rawKey), let config = parse(rawRate) else { return nil }
        let started = ProcessInfo.processInfo.systemUptime
        condition.lock()
        defer { condition.unlock() }
        while true {
            try Task.checkCancellation()
            let wait = reserve(key: key, config: config)
            if wait <= 0 {
                return HTTPSourceConcurrentRateLease(key: key, releasesActiveRequest: config.releasesActiveRequest)
            }
            let remainingBudget = maximumAcquireWait - (ProcessInfo.processInfo.systemUptime - started)
            guard remainingBudget > 0, wait <= remainingBudget else {
                throw ReaderError.networkFailure("书源并发限速等待超时：\(key)")
            }
            // Poll cancellation as well as the rate deadline. release() wakes
            // waiters immediately when an interval request has completed.
            condition.wait(until: Date().addingTimeInterval(min(wait, remainingBudget, 0.1)))
        }
    }

    func release(_ lease: HTTPSourceConcurrentRateLease) {
        condition.lock()
        defer { condition.unlock() }
        guard lease.releasesActiveRequest,
              var record = records[lease.key] else {
            return
        }
        record.frequency = max(record.frequency - 1, 0)
        records[lease.key] = record
        condition.broadcast()
    }

    func updateConcurrentRate(key rawKey: String?, rate rawRate: String?) {
        guard let key = normalizedKey(rawKey) else { return }
        condition.lock()
        defer { condition.unlock() }
        guard let config = parse(rawRate) else { return }
        let now = Date()
        let prevFrequency = records[key]?.frequency ?? 0
        let prevTime = records[key]?.time ?? now
        records[key] = RateRecord(
            time: prevTime,
            frequency: prevFrequency,
            isConcurrent: config.isConcurrent
        )
        condition.broadcast()
    }

    private func reservationWait(key: String, config: RateConfig) -> TimeInterval {
        condition.lock()
        defer { condition.unlock() }
        return reserve(key: key, config: config)
    }

    private func reserve(key: String, config: RateConfig) -> TimeInterval {
        let now = Date()
        guard var record = records[key] else {
            records[key] = RateRecord(
                time: now,
                frequency: 1,
                isConcurrent: config.isConcurrent
            )
            return 0
        }

        if !record.isConcurrent {
            guard case .interval(let delay) = config else {
                // Android swallows malformed mode transitions in fetchStart().
                return 0
            }
            if record.frequency > 0 {
                records[key] = record
                return delay
            }
            let nextTime = record.time.addingTimeInterval(delay)
            guard now >= nextTime else {
                records[key] = record
                return nextTime.timeIntervalSince(now)
            }
            record.time = now
            record.frequency = 1
            records[key] = record
            return 0
        }

        guard case .window(let count, let duration) = config else {
            // Android swallows malformed mode transitions in fetchStart().
            return 0
        }
        let nextTime = record.time.addingTimeInterval(duration)
        if now >= nextTime {
            record.time = now
            record.frequency = 1
            records[key] = record
            return 0
        }
        // Android uses `frequency > count`, so an initial frequency of one
        // permits count + 1 starts in the first window.
        if record.frequency > count {
            records[key] = record
            return nextTime.timeIntervalSince(now)
        }
        record.frequency += 1
        records[key] = record
        return 0
    }

    private func parse(_ rawRate: String?) -> RateConfig? {
        guard let rawRate else { return nil }
        let trimmed = rawRate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "0" else { return nil }

        if let separator = trimmed.firstIndex(of: "/") {
            let countText = String(trimmed[..<separator])
            let durationText = String(trimmed[trimmed.index(after: separator)...])
            guard let count = Int(countText.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let milliseconds = Double(durationText.trimmingCharacters(in: .whitespacesAndNewlines)),
                  count > 0,
                  milliseconds.isFinite, milliseconds > 0 else {
                return nil
            }
            return .window(count: count, duration: milliseconds / 1000)
        }

        guard let milliseconds = Double(trimmed), milliseconds.isFinite, milliseconds > 0 else {
            return nil
        }
        return .interval(milliseconds / 1000)
    }

    private func normalizedKey(_ rawKey: String?) -> String? {
        guard let key = rawKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            return nil
        }
        return key
    }
}
