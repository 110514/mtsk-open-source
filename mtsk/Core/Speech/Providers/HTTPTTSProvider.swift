//
//  HTTPTTSProvider.swift
//  mtsk
//
//  Executes Legado-compatible HttpTTS rules: URL/method/body/header templates, JS bindings
//  (speakText, speakSpeed), loginUrl & loginCheckJs token refresh, concurrentRate throttling,
//  and strict audio payload verification.
//

import Foundation

final class HTTPTTSProvider: TTSProvider, @unchecked Sendable {
    let id: String
    let displayName: String
    let kind: TTSProviderKind = .httpTTS

    var capabilities: TTSProviderCapabilities {
        TTSProviderCapabilities(
            supportsStreaming: false,
            supportsVoiceList: profile.voicePackConfig?.supportsVoiceSelection == true || !loginUIVoiceOptions.isEmpty,
            supportsVoiceClone: false,
            supportsSSML: false,
            supportsEmotion: false,
            supportsPitch: false,
            supportsTimestamps: false,
            maxInputLength: 1000
        )
    }

    private let profile: TTSProviderProfile
    private let secureStore: any SecureCredentialStoring
    private let urlSession: URLSession
    private let cookieManager: CookieManager
    private let rateLimiter: HTTPSourceConcurrentRateLimiter
    /// 由注入的 `AppEnvironment.buildFlavor` 派生，供请求构建处读取明文许可，不再直接读环境。
    private let allowsInsecureHTTP: Bool
    /// JSRuntime 仍需要完整环境（请求超时、脚本超时、明文 Cookie 许可等）；
    /// 由注入环境在首次使用时按需创建，Provider 不再持有 `AppEnvironment` 字段。
    private let makeJSRuntime: () -> JSRuntime
    private let urlNormalizer = URLNormalizer()
    private let htmlXPathParser = HTMLXPathParser()
    private let jsonPathParser = JSONPathParser()
    private let jsRuntimeLock = NSLock()
    private var cachedJSRuntime: JSRuntime?
    /// 串行化「切换预设 + 构建请求」：多角色并发合成时不同 voice 不会互相覆盖源级变量。
    private let requestBuildLock = NSLock()
    private let syncWorkQueue = DispatchQueue(
        label: "com.mantou.mtsk.http-tts.sync-js",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private final class RetryCapture: @unchecked Sendable {
        var response: HTTPURLResponse?
        var data: Data?
        /// Audio supplied by `java.setResponseBase64` in `loginCheckJs`
        /// (Android HttpTTS compatibility, e.g. MiMo JSON + base64 audio).
        /// When set it is the final payload: it replaces both the initial
        /// response body and any `java.getResponse()` retry body.
        var overrideData: Data?
        var overrideContentType: String?
        /// Set when a `setResponseBase64` call failed, even if the script
        /// caught the JS exception: synthesis must still fail closed
        /// unless a later call supplies valid audio.
        var overrideError: String?
    }

    /// Upper bound for a base64 override payload (decoded bytes). One spoken
    /// segment is far below this; the cap only stops a broken rule from
    /// handing the player an unbounded blob.
    static let maxBase64OverrideBytes = 32 * 1024 * 1024

    /// Decodes a `java.setResponseBase64` argument. Fail-closed: empty,
    /// malformed or oversized input throws instead of falling back to the
    /// (usually JSON) response body, which would only fail later as
    /// non-audio and could be cached as a bad segment.
    static func decodeBase64Override(_ raw: String) throws -> Data {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("data:"),
           let comma = text.firstIndex(of: ",") {
            text = String(text[text.index(after: comma)...])
        }
        let compact = text.filter { !$0.isWhitespace }
        guard !compact.isEmpty else {
            throw TTSServiceError.synthesisFailed("java.setResponseBase64 收到空的 base64 音频数据")
        }
        // Reject before allocating: base64 expands by 4/3.
        guard compact.count <= (maxBase64OverrideBytes / 3 + 1) * 4 else {
            throw TTSServiceError.synthesisFailed("java.setResponseBase64 音频数据超过大小上限")
        }
        // 安卓语音包可能用 URL-safe 字母表（-_）或省略尾部 = 填充：
        // 统一成标准 base64（+/）并补齐到 4 的倍数再解码，标准 base64 原样通过。
        var normalized = compact
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if let firstPadding = normalized.firstIndex(of: "=") {
            let padding = normalized[firstPadding...]
            guard remainder == 0, padding.count <= 2, padding.allSatisfy({ $0 == "=" }) else {
                throw TTSServiceError.synthesisFailed("java.setResponseBase64 收到无效的 base64 填充")
            }
        }
        if remainder == 1 {
            throw TTSServiceError.synthesisFailed("java.setResponseBase64 收到无效的 base64 音频数据")
        }
        if remainder > 0 {
            normalized += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: normalized), !data.isEmpty else {
            throw TTSServiceError.synthesisFailed("java.setResponseBase64 收到无效的 base64 音频数据")
        }
        guard data.count <= maxBase64OverrideBytes else {
            throw TTSServiceError.synthesisFailed("java.setResponseBase64 音频数据超过大小上限")
        }
        return data
    }

    /// loginUi / login() 通过 `source.put(...)` 写入的源级变量（如 MiMo 的
    /// apikey / preset / style / roledesc / tag）持久化到语音包凭据的账号名。
    /// 源级变量默认只在单个 JSRuntime 内存里，登录页的 Provider 用完即弃，
    /// 合成时的新 Provider 看不到，选中的音色就会丢。
    static let sourceVariablesCredentialID = "sourceVariables"

    init(
        profile: TTSProviderProfile,
        secureStore: any SecureCredentialStoring = KeychainCredentialStore.shared,
        urlSession: URLSession? = nil,
        cookieManager: CookieManager = .shared,
        rateLimiter: HTTPSourceConcurrentRateLimiter = HTTPSourceConcurrentRateLimiterStore.shared,
        environment: AppEnvironment
    ) {
        self.profile = profile
        self.id = profile.id.uuidString
        self.displayName = profile.name
        self.secureStore = secureStore
        self.cookieManager = cookieManager
        self.rateLimiter = rateLimiter
        self.allowsInsecureHTTP = environment.buildFlavor == .capability

        let resolvedSession: URLSession
        if let urlSession {
            resolvedSession = urlSession
        } else {
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 60
            resolvedSession = URLSession(configuration: configuration)
        }
        self.urlSession = resolvedSession

        let runtimeCookieManager = cookieManager
        self.makeJSRuntime = {
            JSRuntime(
                environment: environment,
                cryptoBridge: CryptoBridge(),
                cookieManager: runtimeCookieManager,
                httpBridgeHandler: { request, followRedirects, _ in
                    try Self.performSyncHTTP(
                        request: request,
                        followRedirects: followRedirects,
                        urlSession: resolvedSession
                    )
                }
            )
        }
    }

    /// loginUi 里的预设音色按钮（type=button、action 形如 p1()）。
    /// 无此类按钮的语音包返回空数组，音色列表保持原有逻辑。
    var loginUIVoiceOptions: [LegadoLoginUIVoiceOption] {
        profile.voicePackConfig?.httpRule?.loginUIVoiceOptions ?? []
    }

    func voices() async throws -> [TTSVoice] {
        let loginOptions = loginUIVoiceOptions
        if !loginOptions.isEmpty {
            return loginOptions.map {
                TTSVoice(id: $0.id, name: $0.name, language: "zh-CN")
            }
        }
        if let config = profile.voicePackConfig, config.supportsVoiceSelection {
            return config.availableVoices.map {
                TTSVoice(
                    id: $0.id,
                    name: $0.name,
                    language: $0.language,
                    gender: $0.gender,
                    description: nil
                )
            }
        }
        let defaultID = profile.voice.isEmpty ? "default" : profile.voice
        return [TTSVoice(id: defaultID, name: profile.name, language: "zh-CN")]
    }

    func testConnection() async throws {
        let testVoice = profile.voice.isEmpty ? nil : profile.voice
        _ = try await synthesize(
            TTSSynthesisRequest(
                text: "你好，语音测试。",
                voice: testVoice,
                speed: profile.synthesisOptions.speed,
                format: profile.synthesisOptions.format,
                sampleRate: profile.synthesisOptions.sampleRate,
                profileID: profile.id
            )
        )
    }

    func synthesize(_ request: TTSSynthesisRequest) async throws -> TTSSynthesisOutput {
        guard let rule = profile.voicePackConfig?.httpRule else {
            throw TTSServiceError.unconfigured("该语音包缺少 HTTP TTS 规则配置")
        }
        guard !rule.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TTSServiceError.invalidURL("")
        }

        let source = makeLegadoSource(from: rule)
        seedCookieManagerCredentialsIfNeeded(sourceKey: source.bookSourceUrl)

        let params = makeRuntimeParams(
            source: source,
            rule: rule,
            speakText: request.text,
            speed: request.speed,
            voice: request.voice ?? profile.voice
        )

        let (descriptor, urlRequest) = try await runOffCooperativePool {
            self.requestBuildLock.lock()
            defer { self.requestBuildLock.unlock() }
            // 朗读时若 profile/role 指定的音色是 loginUi 预设按钮，但源级变量里的 preset
            // 还没切过去（比如从角色设置或旧数据进入），先补执行一次对应 action 并落盘。
            try self.applyLoginUISelectionIfNeeded(for: request.voice ?? self.profile.voice)
            let descriptor = try self.buildRequestDescriptor(rule: rule, source: source, params: params)
            let urlRequest = try self.makeURLRequest(from: descriptor, overrideHeaders: [:])
            return (descriptor, urlRequest)
        }
        try Task.checkCancellation()

        let initialResult: (response: HTTPURLResponse, data: Data)
        do {
            let rateLease = try await rateLimiter.acquire(
                key: descriptor.sourceConcurrencyKey,
                rate: descriptor.concurrentRate
            )
            defer {
                if let rateLease {
                    rateLimiter.release(rateLease)
                }
            }
            initialResult = try await performAsyncHTTP(urlRequest)
        }
        persistCookiesIfNeeded(
            from: initialResult.response,
            descriptor: descriptor,
            rule: rule
        )

        var finalResponse = initialResult.response
        var finalData = initialResult.data

        if let checkScript = rule.loginCheckJs?.trimmingCharacters(in: .whitespacesAndNewlines),
           !checkScript.isEmpty {
            let retryCapture = RetryCapture()
            try await runOffCooperativePool {
                try self.evaluateLoginCheckScript(
                    checkScript,
                    initialResponse: initialResult.response,
                    initialData: initialResult.data,
                    descriptor: descriptor,
                    rule: rule,
                    source: source,
                    params: params,
                    retryCapture: retryCapture
                )
                self.syncCookieManagerCredentialsBackToProfileStore(sourceKey: source.bookSourceUrl)
            }
            try Task.checkCancellation()

            if let retryResponse = retryCapture.response, let retryData = retryCapture.data {
                finalResponse = retryResponse
                finalData = retryData
            }
            if let overrideError = retryCapture.overrideError {
                throw TTSServiceError.synthesisFailed(overrideError)
            }
            if let overrideData = retryCapture.overrideData {
                // The script explicitly supplied the audio bytes, so the
                // HTTP status/body of the JSON response no longer decides
                // success; the bytes still go through AudioFormatInspector
                // below with the script-declared content type.
                let artifact = try AudioFormatInspector.validateAndNormalize(
                    data: overrideData,
                    // Omitted content type falls back to the rule's
                    // declared type so the inspector's regex still applies
                    // instead of being skipped for an empty MIME.
                    responseContentType: retryCapture.overrideContentType ?? rule.contentType,
                    expectedContentTypeRegex: rule.contentType,
                    declaredFormat: request.format,
                    sampleRate: request.sampleRate ?? profile.synthesisOptions.sampleRate
                )
                return .audio(artifact)
            }
        }

        let statusCode = finalResponse.statusCode
        if statusCode == 401 || statusCode == 403 {
            let bodySnippet = String(data: finalData.prefix(256), encoding: .utf8) ?? ""
            throw TTSServiceError.unauthorized(bodySnippet.isEmpty ? "HTTP \(statusCode)" : bodySnippet)
        }
        if statusCode == 429 {
            let bodySnippet = String(data: finalData.prefix(256), encoding: .utf8) ?? ""
            throw TTSServiceError.rateLimited(bodySnippet.isEmpty ? "HTTP 429" : bodySnippet)
        }
        guard (200..<300).contains(statusCode) else {
            let bodySnippet = String(data: finalData.prefix(256), encoding: .utf8) ?? "HTTP \(statusCode)"
            throw TTSServiceError.serverError(statusCode: statusCode, message: bodySnippet)
        }

        let responseContentType = headerValue("Content-Type", in: finalResponse)
        let artifact = try AudioFormatInspector.validateAndNormalize(
            data: finalData,
            responseContentType: responseContentType,
            expectedContentTypeRegex: rule.contentType,
            declaredFormat: request.format,
            sampleRate: request.sampleRate ?? profile.synthesisOptions.sampleRate
        )
        return .audio(artifact)
    }

    /// Saves `loginUi` form credentials into Keychain (`profile` slot + `cookieManager`) and
    /// optionally executes the rule's `loginUrl` JS `login()` function.
    func executeLogin(formValues: [String: String]) throws {
        guard let rule = profile.voicePackConfig?.httpRule else {
            throw TTSServiceError.unconfigured("该语音包缺少 HTTP TTS 规则配置")
        }
        let source = makeLegadoSource(from: rule)
        let infoData = try JSONSerialization.data(withJSONObject: formValues, options: [.sortedKeys])
        let infoJSON = String(data: infoData, encoding: .utf8) ?? "{}"

        guard profile.saveCredential(infoJSON, for: "loginInfo", to: secureStore) else {
            throw TTSServiceError.synthesisFailed("保存登录表单信息到钥匙串失败")
        }
        _ = cookieManager.putLoginInfo(for: source.bookSourceUrl, info: infoJSON)

        if let loginUrl = rule.loginUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
           !loginUrl.isEmpty,
           Self.looksLikeJavaScriptLogin(loginUrl) {
            let params = LegadoRuntimeParams(
                key: nil,
                page: 1,
                baseURL: source.bookSourceUrl,
                book: ["name": rule.name],
                chapter: [:],
                filters: [:],
                source: source,
                extras: ["loginData": formValues]
            )
            let analyzer = makeAnalyzer()
            try analyzer.evaluateSourceLogin(from: params, formResult: formValues)
            // login() 里 source.put 的 apikey / preset / style 等变量落盘，供后续合成使用。
            persistSourceVariables(from: getJSRuntime())
            syncCookieManagerCredentialsBackToProfileStore(sourceKey: source.bookSourceUrl)
        }
    }

    func performFormAction(_ row: LegadoLoginUIRow, values: [String: String],
                           using service: LegadoAccessActionService) async throws -> URL? {
        guard let rule = profile.voicePackConfig?.httpRule else {
            throw TTSServiceError.unconfigured("缺少语音包规则")
        }
        return try await runOffCooperativePool {
            let source = self.makeLegadoSource(from: rule)
            self.seedCookieManagerCredentialsIfNeeded(sourceKey: source.bookSourceUrl)
            // loginUi 按钮/下拉动作跑在 service 的共享 runtime 里：先把已持久化的源级变量灌进去，
            // 动作里读到的 preset/style 才是用户上次选的值；动作后再把变量快照收回并落盘。
            let persisted = self.loadPersistedSourceVariables()
            if !persisted.isEmpty {
                service.replaceLegadoSourceVariables(persisted, for: source.bookSourceUrl)
            }
            defer {
                let snapshot = service.legadoSourceVariables(for: source.bookSourceUrl)
                self.persistSourceVariablesSnapshot(snapshot)
            }
            let url = try service.performLoginButtonAction(source: source, row: row, values: values)
            self.syncCookieManagerCredentialsBackToProfileStore(sourceKey: source.bookSourceUrl)
            return url
        }
    }

    /// 当前已持久化的源级变量（`source.put` 写入的那些，如 preset / style）。
    func currentSourceVariables() -> [String: String] {
        loadPersistedSourceVariables()
    }

    /// 从源级变量推导"当前选中的音色"标签（MiMo 语音包：preset + 非默认 style）。
    /// 没有 preset/style 的普通 HTTP TTS 包返回 nil。
    static func selectedVoiceLabel(fromSourceVariables variables: [String: String]) -> String? {
        let preset = (variables["preset"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let style = (variables["style"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if !preset.isEmpty { parts.append(preset) }
        if !style.isEmpty, style != "自然" { parts.append(style) }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }

    /// 当前选中的 loginUi 预设音色 id。优先取已落盘的 `preset`，其次从候选 voice
    /// （如 "说书人 · 温柔"）前缀解析；都没有时回落到第一个预设按钮，保证下拉有勾选项。
    func selectedLoginUIVoiceID(preferring voice: String? = nil) -> String? {
        let options = loginUIVoiceOptions
        guard !options.isEmpty else { return nil }
        let variables = loadPersistedSourceVariables()
        let preset = (variables["preset"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !preset.isEmpty,
           let match = options.first(where: { $0.id == preset || $0.preset == preset || $0.name == preset }) {
            return match.id
        }
        for candidate in [voice, profile.voice] {
            let trimmed = (candidate ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let match = options.first(where: {
                trimmed == $0.id || trimmed == $0.name
                    || trimmed.hasPrefix($0.id + " ·") || trimmed.hasPrefix($0.name + " ·")
            }) {
                return match.id
            }
        }
        return options.first?.id
    }

    /// 当前选中音色的展示标签（preset + 非默认 style）；非 loginUi 音色包返回 nil。
    func currentLoginUIVoiceLabel() -> String? {
        guard !loginUIVoiceOptions.isEmpty else { return nil }
        return Self.selectedVoiceLabel(fromSourceVariables: loadPersistedSourceVariables())
    }

    /// 选中 loginUi 预设音色：执行按钮对应的 action（如 `p2()`）并把 source.put 的
    /// 源级变量落盘，后续合成时新 Provider 实例能读到新的 preset。
    func selectLoginUIVoice(_ voiceID: String) async throws {
        let trimmed = voiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let option = loginUIVoiceOptions.first(where: {
            $0.id == trimmed || $0.name == trimmed || $0.preset == trimmed
        }) else {
            throw TTSServiceError.synthesisFailed("该语音包没有名为「\(trimmed)」的预设音色")
        }
        try await runOffCooperativePool {
            try self.applyLoginUIVoiceOption(option)
        }
    }

    /// 所有 UI 入口统一的音色切换：按语音包串行排队，返回切换后的 voice 标签；
    /// 失败抛错且不吞掉（调用方不得在失败后自动回退到旧音色开始播放）。
    func selectLoginUIVoiceSerialized(_ voiceID: String) async throws -> String? {
        let task = LoginUIVoiceSelectionCoordinator.shared.enqueue(profileID: profile.id) {
            try await self.selectLoginUIVoice(voiceID)
        }
        try await task.value
        return currentLoginUIVoiceLabel() ?? voiceID
    }

    /// 同步执行预设音色按钮的 loginUi action，并把源级变量快照持久化到 Keychain。
    private func applyLoginUIVoiceOption(_ option: LegadoLoginUIVoiceOption) throws {
        guard let rule = profile.voicePackConfig?.httpRule else {
            throw TTSServiceError.unconfigured("该语音包缺少 HTTP TTS 规则配置")
        }
        let source = makeLegadoSource(from: rule)
        guard let script = try LegadoAccessActionService.loginActionEvaluationScript(
            loginUrl: rule.loginUrl,
            action: option.action,
            isJsSource: false
        ) else {
            throw TTSServiceError.synthesisFailed("该语音包缺少可执行的 loginUrl 脚本，无法切换音色")
        }
        let runtime = getJSRuntime()
        seedPersistedSourceVariables(into: runtime)
        let params = LegadoRuntimeParams(
            key: nil,
            page: 1,
            baseURL: source.bookSourceUrl,
            book: ["name": rule.name],
            chapter: [:],
            filters: [:],
            source: source,
            extras: ["voice": option.id]
        )
        _ = try makeAnalyzer().evaluateLegadoJS(
            script: script,
            result: [String: String](),
            params: params,
            executionContext: .baseSource
        )
        persistSourceVariables(from: runtime)
    }

    /// 合成前兜底：profile.voice / request.voice 指向某个 loginUi 预设，但源级变量
    /// 里的 preset 还是旧值（例如从角色设置或旧配置进入），补执行对应 action。
    private func applyLoginUISelectionIfNeeded(for voice: String) throws {
        let options = loginUIVoiceOptions
        guard !options.isEmpty else { return }
        let trimmed = voice.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let option = options.first(where: {
                  trimmed == $0.id || trimmed == $0.name || trimmed == $0.preset
                      || trimmed.hasPrefix($0.id + " ·") || trimmed.hasPrefix($0.name + " ·")
              }) else { return }
        let variables = loadPersistedSourceVariables()
        let preset = (variables["preset"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard preset != option.preset else { return }
        try applyLoginUIVoiceOption(option)
    }

    func executeLoginAsync(formValues: [String: String]) async throws {
        try await runOffCooperativePool {
            try self.executeLogin(formValues: formValues)
        }
    }

    static func looksLikeJavaScriptLogin(_ loginUrl: String) -> Bool {
        let trimmed = loginUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("@js:") || lowered.hasPrefix("<js>") || lowered.contains("function login") {
            return true
        }
        return !(lowered.hasPrefix("http://") || lowered.hasPrefix("https://"))
    }

    /// Runs synchronous Legado JS evaluation and `performSyncHTTP` waits on a dedicated GCD queue
    /// so blocking semaphores never occupy Swift Concurrency's cooperative thread pool.
    private func runOffCooperativePool<T>(_ work: @escaping () throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            syncWorkQueue.async {
                do {
                    let result = try work()
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Legado Runtime Setup

    /// 语音包在 Legado 运行时里的源标识；loginUi/login() 与合成共用同一个 key，
    /// 源级变量（source.put）按它归属。
    private var legadoSourceKey: String {
        "httpTts:\(profile.id.uuidString)"
    }

    private func loadPersistedSourceVariables() -> [String: String] {
        let raw = profile.loadCredential(Self.sourceVariablesCredentialID, from: secureStore)
        guard let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return decoded
    }

    /// 把 JSRuntime 里该语音包的源级变量快照落盘（Keychain，与 loginInfo 同一保护级别）。
    private func persistSourceVariables(from runtime: JSRuntime) {
        let snapshot = runtime.legadoVariableSnapshot(sourceKey: legadoSourceKey)
        persistSourceVariablesSnapshot(snapshot)
    }

    private func persistSourceVariablesSnapshot(_ snapshot: [String: String]) {
        guard !snapshot.isEmpty else { return }
        if let data = try? JSONEncoder().encode(snapshot),
           let json = String(data: data, encoding: .utf8) {
            _ = profile.saveCredential(json, for: Self.sourceVariablesCredentialID, to: secureStore)
        }
        // 同一 Provider 实例若已建 runtime，也同步一份，避免读到旧值。
        jsRuntimeLock.lock()
        let runtime = cachedJSRuntime
        jsRuntimeLock.unlock()
        runtime?.replaceLegadoVariables(sourceKey: legadoSourceKey, values: snapshot)
    }

    private func seedPersistedSourceVariables(into runtime: JSRuntime) {
        let persisted = loadPersistedSourceVariables()
        guard !persisted.isEmpty else { return }
        runtime.replaceLegadoVariables(sourceKey: legadoSourceKey, values: persisted)
    }

    private func getJSRuntime() -> JSRuntime {
        jsRuntimeLock.lock()
        defer { jsRuntimeLock.unlock() }
        if let cachedJSRuntime {
            return cachedJSRuntime
        }
        let runtime = makeJSRuntime()
        // 合成时 url 模板里的 source.get('preset'/'style'/'apikey') 要读到登录页选中的值。
        seedPersistedSourceVariables(into: runtime)
        cachedJSRuntime = runtime
        return runtime
    }

#if DEBUG
    /// 测试用：当前实例已创建并持有的 JSRuntime（用于验证运行时随 Provider 释放，不参与生产逻辑）。
    var debugCachedJSRuntime: JSRuntime? {
        jsRuntimeLock.lock()
        defer { jsRuntimeLock.unlock() }
        return cachedJSRuntime
    }
#endif

    private func makeAnalyzer() -> LegadoRuleAnalyzer {
        LegadoRuleAnalyzer(
            htmlXPathParser: htmlXPathParser,
            jsonPathParser: jsonPathParser,
            javaScriptRuntime: getJSRuntime(),
            urlNormalizer: urlNormalizer
        )
    }

    private func makeLegadoSource(from rule: LegadoHTTPTTSRule) -> LegadoBookSource {
        LegadoBookSource(
            bookSourceUrl: legadoSourceKey,
            bookSourceName: rule.name,
            bookSourceGroup: "httpTTS",
            enabledCookieJar: .bool(rule.enabledCookieJar),
            concurrentRate: rule.concurrentRate,
            jsLib: rule.jsLib,
            header: rule.header,
            loginUrl: rule.loginUrl,
            loginUi: rule.loginUi,
            loginCheckJs: rule.loginCheckJs
        )
    }

    private func makeRuntimeParams(
        source: LegadoBookSource,
        rule: LegadoHTTPTTSRule,
        speakText: String,
        speed: Double,
        voice: String
    ) -> LegadoRuntimeParams {
        // Android HttpReadAloudService: defaultSpeechRate = 5, speechRate = speechRatePlay + 5 (normal = 10, ~5..50).
        let clampedSpeed = max(0.5, min(5.0, speed))
        let legadoSpeed = max(5, min(50, Int((clampedSpeed * 10.0).rounded())))
        return LegadoRuntimeParams(
            key: nil,
            page: 1,
            baseURL: source.bookSourceUrl,
            book: ["name": rule.name],
            chapter: [:],
            filters: [:],
            source: source,
            extras: [
                "speakText": speakText,
                "speakSpeed": legadoSpeed,
                "voice": voice
            ]
        )
    }

    private func buildRequestDescriptor(
        rule: LegadoHTTPTTSRule,
        source: LegadoBookSource,
        params: LegadoRuntimeParams
    ) throws -> RequestDescriptor {
        let analyzer = makeAnalyzer()
        let analyzeURLRuntime = LegadoAnalyzeURLRuntime(
            urlNormalizer: urlNormalizer,
            scriptEvaluator: LegadoScriptEvaluator(executionContext: .analyzeURL) { script, result, evalParams in
                try analyzer.evaluateLegadoJS(
                    script: script,
                    result: result,
                    params: evalParams,
                    executionContext: .analyzeURL
                )
            },
            headerScriptEvaluator: LegadoScriptEvaluator(executionContext: .analyzeURL) { script, result, evalParams in
                try analyzer.evaluateLegadoJS(
                    script: script,
                    result: result,
                    params: evalParams,
                    executionContext: .analyzeURL,
                    useSharedJSLibRealm: false
                )
            },
            cookieManager: cookieManager
        )
        do {
            return try analyzeURLRuntime.build(
                ruleURL: rule.url,
                source: source,
                baseURL: source.bookSourceUrl,
                params: params,
                resultURL: nil
            )
        } catch ReaderError.invalidRequestInfo {
            throw TTSServiceError.invalidURL(rule.url)
        } catch let error as TTSServiceError {
            throw error
        } catch {
            throw TTSServiceError.synthesisFailed("解析 HTTP TTS 请求规则失败: \(error.localizedDescription)")
        }
    }

    private func makeURLRequest(
        from descriptor: RequestDescriptor,
        overrideHeaders: [String: String]
    ) throws -> URLRequest {
        let url: URL
        do {
            url = try ResponseLoader.resolvedURL(for: descriptor)
        } catch {
            throw TTSServiceError.invalidURL(descriptor.url)
        }

        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw TTSServiceError.invalidURL(url.absoluteString)
        }

        var request = URLRequest(url: url)
        request.httpMethod = descriptor.method.rawValue
        request.timeoutInterval = descriptor.timeout ?? 30
        if descriptor.forbidCache {
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        }

        var headers = descriptor.headers.filter {
            $0.key.caseInsensitiveCompare(CookieManager.cookieJarHeader) != .orderedSame
        }
        if !overrideHeaders.isEmpty {
            // Merge updated login/custom headers on retry (case-insensitively replacing prior keys).
            for (newKey, newValue) in overrideHeaders {
                let existingKeys = headers.keys.filter { $0.caseInsensitiveCompare(newKey) == .orderedSame }
                for key in existingKeys where key != newKey {
                    headers.removeValue(forKey: key)
                }
                headers[newKey] = newValue
            }
        }
        let declaredOriginKey = profile.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? url.absoluteString
            : profile.endpoint
        let allowsCredentials = !descriptor.forbidCookie && (
            SourceCookiePolicy.allowsAccess(
                to: url,
                sourceKey: declaredOriginKey,
                allowsInsecureHTTP: allowsInsecureHTTP,
                cookieManager: cookieManager
            )
            || SourceCookiePolicy.allowsAccess(
                to: url,
                sourceKey: descriptor.sourceConcurrencyKey,
                allowsInsecureHTTP: allowsInsecureHTTP,
                cookieManager: cookieManager
            )
        )
        headers = SourceCredentialPolicy.sanitizedHeaders(
            headers,
            sourceKey: declaredOriginKey,
            targetURL: url,
            forbidCookie: descriptor.forbidCookie,
            allowsInsecureHTTP: allowsInsecureHTTP,
            cookieManager: cookieManager
        )
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        if allowsCredentials {
            cookieManager.jar(for: descriptor.cookieOwner).applyCookies(to: &request, for: url)
        }

        if let bodyData = descriptor.bodyData {
            request.httpBody = bodyData
        } else if descriptor.method == .post, !descriptor.bodyParams.isEmpty {
            let encoded = descriptor.bodyParams
                .sorted { $0.key < $1.key }
                .map { key, value in
                    "\(percentEncodeFormField(key))=\(percentEncodeFormField(value))"
                }
                .joined(separator: "&")
            request.httpBody = encoded.data(using: .utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            }
        }

        return request
    }

    private func percentEncodeFormField(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    // MARK: - loginCheckJs Compatibility

    private func evaluateLoginCheckScript(
        _ checkScript: String,
        initialResponse: HTTPURLResponse,
        initialData: Data,
        descriptor: RequestDescriptor,
        rule: LegadoHTTPTTSRule,
        source: LegadoBookSource,
        params: LegadoRuntimeParams,
        retryCapture: RetryCapture
    ) throws {
        let initialPayload = makeJSResponsePayload(httpResponse: initialResponse, data: initialData)
        let session = urlSession
        let activeRateLimiter = self.rateLimiter
        let analyzer = makeAnalyzer()

        let wrappedScript = """
        @js:
        var __ttsOverrideHeaders = {};
        function __ttsWrapOkHttpResponse(r) {
          if (!r || typeof r !== "object") return r;
          var bodyStr = (r.bodyText !== undefined && r.bodyText !== null)
            ? String(r.bodyText)
            : (typeof r.body === "function" ? String(r.body()) : String(r.body || ""));
          var headersObj = r.__headers || r.headersMap || {};
          function lookupHeader(name) {
            var target = String(name || "").toLowerCase();
            for (var prop in headersObj) {
              if (Object.prototype.hasOwnProperty.call(headersObj, prop) && String(prop).toLowerCase() === target) {
                return String(headersObj[prop]);
              }
            }
            return undefined;
          }
          var bodyFn = function() {
            var s = new String(bodyStr);
            s.string = function() { return bodyStr; };
            s.bytes = function() { return bodyStr; };
            return s;
          };
          bodyFn.toString = function() { return bodyStr; };
          bodyFn.valueOf = function() { return bodyStr; };
          r.body = bodyFn;
          r.header = function(name) { return lookupHeader(name) || ""; };
          r.headers = function(name) {
            if (arguments.length > 0) return lookupHeader(name) || "";
            return {
              get: function(k) { return lookupHeader(k); },
              toString: function() { return JSON.stringify(headersObj); }
            };
          };
          return r;
        }
        result = __ttsWrapOkHttpResponse(result);
        source.getHeaderMap = function(withLoginHeader) {
          var merged = {};
          try {
            var baseHeaderStr = String(source.header || "").trim();
            if (baseHeaderStr) {
              var parsedBase = JSON.parse(baseHeaderStr);
              if (parsedBase && typeof parsedBase === "object") {
                for (var k1 in parsedBase) {
                  if (Object.prototype.hasOwnProperty.call(parsedBase, k1)) merged[k1] = String(parsedBase[k1]);
                }
              }
            }
          } catch (_) {}
          if (withLoginHeader) {
            try {
              var loginHeaderStr = String(source.getLoginHeader() || "").trim();
              if (loginHeaderStr) {
                var parsedLogin = JSON.parse(loginHeaderStr);
                if (parsedLogin && typeof parsedLogin === "object") {
                  for (var k2 in parsedLogin) {
                    if (Object.prototype.hasOwnProperty.call(parsedLogin, k2)) merged[k2] = String(parsedLogin[k2]);
                  }
                }
              }
            } catch (_) {}
          }
          return __wrapJavaMap(merged, null);
        };
        if (typeof java === "object" && java !== null) {
          java.getHeaderMap = function() {
            return {
              put: function(k, v) { __ttsOverrideHeaders[String(k)] = String(v); },
              putAll: function(map) {
                if (!map || typeof map !== "object") return;
                for (var k in map) {
                  if (!Object.prototype.hasOwnProperty.call(map, k)) continue;
                  var val = map[k];
                  if (typeof val === "function") continue;
                  __ttsOverrideHeaders[k] = String(val);
                }
              },
              get: function(k) { return __ttsOverrideHeaders[String(k)]; }
            };
          };
          java.setResponseBase64 = function(base64, contentType) {
            var err = _nativeJavaSetResponseBase64(
              base64 === undefined || base64 === null ? "" : String(base64),
              contentType === undefined || contentType === null ? null : String(contentType)
            );
            if (err) {
              throw new Error(String(err));
            }
          };
          java.getResponse = function() {
            var rawRetry = _nativeJavaGetResponse(__ttsOverrideHeaders);
            if (rawRetry && rawRetry.__error) {
              throw new Error(String(rawRetry.__error));
            }
            return __ttsWrapOkHttpResponse(__wrapLegadoResponse(rawRetry));
          };
          java.webSocket = function(request) {
            var raw = (typeof request === "string") ? request : JSON.stringify(request);
            var text = _nativeJavaWebSocket(String(raw === undefined || raw === null ? "" : raw));
            var res = null;
            try { res = JSON.parse(String(text)); } catch (_) {}
            if (!res || typeof res !== "object") {
              throw new Error("java.webSocket 返回无效结果");
            }
            if (!res.ok) {
              var err = new Error(res.error ? String(res.error) : "java.webSocket 失败");
              if (res.status !== undefined && res.status !== null) err.status = Number(res.status);
              throw err;
            }
            return res;
          };
        }
        \(Self.stripLeadingJSAnnotation(checkScript))
        """

        do {
            _ = try analyzer.evaluateLegadoJS(
                script: wrappedScript,
                result: initialPayload,
                params: params,
                executionContext: .analyzeRule,
                javaGetResponse: { [self] overrideHeaders in
                    let latestLoginHeaders = self.cookieManager.getLoginHeaderMap(for: source.bookSourceUrl)
                    var combinedHeaders = latestLoginHeaders
                    for (k, v) in overrideHeaders {
                        combinedHeaders[k] = v
                    }
                    let retryRequest = try self.makeURLRequest(from: descriptor, overrideHeaders: combinedHeaders)
                    let retryLease = try activeRateLimiter.acquireSync(
                        key: descriptor.sourceConcurrencyKey,
                        rate: descriptor.concurrentRate
                    )
                    defer {
                        if let retryLease {
                            activeRateLimiter.release(retryLease)
                        }
                    }
                    let (httpResp, data) = try Self.performSyncHTTP(
                        request: retryRequest,
                        followRedirects: descriptor.followRedirects ?? true,
                        urlSession: session
                    )
                    self.persistCookiesIfNeeded(from: httpResp, descriptor: descriptor, rule: rule)
                    retryCapture.response = httpResp
                    retryCapture.data = data
                    return self.makeJSResponsePayload(httpResponse: httpResp, data: data)
                },
                javaWebSocket: { requestJSON in
                    TTSWebSocketBridge.performSync(requestJSON: requestJSON, urlSession: session)
                },
                javaSetResponseBase64: { base64, contentType in
                    // Last call wins, matching Android where the setter
                    // replaces the pending response payload. A failed call
                    // clears any earlier override and poisons the segment
                    // (even if the script catches the exception) until a
                    // later call supplies valid audio.
                    do {
                        retryCapture.overrideData = try Self.decodeBase64Override(base64)
                    } catch {
                        retryCapture.overrideData = nil
                        retryCapture.overrideContentType = nil
                        retryCapture.overrideError = error.localizedDescription
                        throw error
                    }
                    retryCapture.overrideError = nil
                    let trimmedType = contentType?.trimmingCharacters(in: .whitespacesAndNewlines)
                    retryCapture.overrideContentType = (trimmedType?.isEmpty == false) ? trimmedType : nil
                }
            )
        } catch let error as TTSServiceError {
            throw error
        } catch {
            throw TTSServiceError.synthesisFailed("TTS 校验脚本执行失败: \(error.localizedDescription)")
        }
    }

    private static func stripLeadingJSAnnotation(_ script: String) -> String {
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("@js:") {
            return String(trimmed.dropFirst(4))
        }
        if trimmed.hasPrefix("<js>"), trimmed.hasSuffix("</js>"), trimmed.count >= 9 {
            return String(trimmed.dropFirst(4).dropLast(5))
        }
        return trimmed
    }

    private func makeJSResponsePayload(httpResponse: HTTPURLResponse, data: Data) -> [String: Any] {
        var headers: [String: String] = [:]
        for (rawKey, rawValue) in httpResponse.allHeaderFields {
            headers[String(describing: rawKey)] = String(describing: rawValue)
        }
        let bodyText = String(data: data, encoding: .utf8) ?? ""
        return [
            "__legadoResponse": true,
            "statusCode": httpResponse.statusCode,
            "code": httpResponse.statusCode,
            "urlText": httpResponse.url?.absoluteString ?? "",
            "__headers": headers,
            "bodyText": bodyText
        ]
    }

    // MARK: - Keychain / CookieManager Sync

    private func seedCookieManagerCredentialsIfNeeded(sourceKey: String) {
        let storedInfo = profile.loadCredential("loginInfo", from: secureStore)
        if !storedInfo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = cookieManager.putLoginInfo(for: sourceKey, info: storedInfo)
        }
        let storedHeader = profile.loadCredential("loginHeader", from: secureStore)
        if !storedHeader.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           cookieManager.getLoginHeader(for: sourceKey).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = cookieManager.putLoginHeader(for: sourceKey, header: storedHeader)
        }
    }

    private func syncCookieManagerCredentialsBackToProfileStore(sourceKey: String) {
        let info = cookieManager.getLoginInfo(for: sourceKey)
        if !info.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = profile.saveCredential(info, for: "loginInfo", to: secureStore)
        }
        let header = cookieManager.getLoginHeader(for: sourceKey)
        if !header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = profile.saveCredential(header, for: "loginHeader", to: secureStore)
        }
    }

    private func persistCookiesIfNeeded(
        from response: HTTPURLResponse,
        descriptor: RequestDescriptor,
        rule: LegadoHTTPTTSRule
    ) {
        guard rule.enabledCookieJar,
              !descriptor.forbidCookie,
              let responseURL = response.url else {
            return
        }
        var headerFields: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            headerFields[String(describing: key)] = String(describing: value)
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: responseURL)
        if !cookies.isEmpty {
            cookieManager.jar(for: descriptor.cookieOwner).storeCookies(cookies, for: responseURL)
        }
    }

    // MARK: - HTTP Transport

    private func performAsyncHTTP(_ request: URLRequest) async throws -> (response: HTTPURLResponse, data: Data) {
        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw TTSServiceError.networkFailure("未收到有效的 HTTP 响应")
            }
            return (httpResponse, data)
        } catch let error as TTSServiceError {
            throw error
        } catch {
            throw TTSServiceError.networkFailure(error.localizedDescription)
        }
    }

    private static func performSyncHTTP(
        request: URLRequest,
        followRedirects: Bool,
        urlSession: URLSession
    ) throws -> (HTTPURLResponse, Data) {
        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var response: URLResponse?
            var data: Data?
            var error: Error?
        }
        let box = Box()

        let effectiveSession: URLSession
        var delegateRetainer: NoRedirectDelegate?
        if followRedirects {
            effectiveSession = urlSession
        } else {
            let delegate = NoRedirectDelegate()
            delegateRetainer = delegate
            let config = urlSession.configuration.copy() as? URLSessionConfiguration ?? .ephemeral
            effectiveSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        }

        let task = effectiveSession.dataTask(with: request) { data, response, error in
            box.data = data
            box.response = response
            box.error = error
            semaphore.signal()
        }
        task.resume()
        // 性能审查 A1：semaphore.wait() 原先无超时。若 URLSession 完成回调因异常情况
        // 缺失（系统栈异常、代理挂起等），调用线程会被永久阻塞，听书卡死在当前段落。
        // 正常路径下 URLSession 自身的 timeoutIntervalForRequest(30s)/ForResource(60s)
        // 会先触发错误回调，所以这里的显式超时只是兜底：取请求自身 timeoutInterval
        // （下限 5s，上限 120s），超时后主动取消任务并回收结果。
        let waitTimeout = min(max(request.timeoutInterval, 5), 120)
        let waitResult = semaphore.wait(timeout: .now() + waitTimeout)
        if waitResult == .timedOut {
            task.cancel()
            // 取消会触发 dataTask 完成回调（携带 error），再收一个短暂窗口，
            // 保证 session 状态清理的时序正确。
            _ = semaphore.wait(timeout: .now() + 2)
        }
        if !followRedirects {
            effectiveSession.finishTasksAndInvalidate()
        }
        _ = delegateRetainer

        if waitResult == .timedOut, box.error == nil, box.response == nil {
            throw TTSServiceError.networkFailure("TTS 请求超时（\(Int(waitTimeout))s 无响应，已取消）")
        }
        if let error = box.error {
            throw TTSServiceError.networkFailure(error.localizedDescription)
        }
        guard let httpResponse = box.response as? HTTPURLResponse else {
            throw TTSServiceError.networkFailure("未收到有效的 HTTP 响应")
        }
        return (httpResponse, box.data ?? Data())
    }

    private func headerValue(_ name: String, in response: HTTPURLResponse) -> String? {
        for (rawKey, rawValue) in response.allHeaderFields {
            if String(describing: rawKey).caseInsensitiveCompare(name) == .orderedSame {
                return String(describing: rawValue)
            }
        }
        return nil
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
