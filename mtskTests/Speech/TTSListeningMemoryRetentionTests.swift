import Foundation
import JavaScriptCore
import Testing
@testable import mtsk

/// 听书内存持续上涨回归：HTTPTTSProvider 每个片段都会新建 JSRuntime/JSContext；
/// 注入到 JSContext 全局的原生桥闭包必须不形成 runtime → 池化上下文 → block → runtime 的强引用环，
/// 这样 Provider 释放后 JSRuntime、池化 JSContext 与 JSC 对象图才能真正释放。
@Suite("TTS listening memory retention", .serialized)
struct TTSListeningMemoryRetentionTests {

    private final class WeakRef<T: AnyObject>: @unchecked Sendable {
        weak var value: T?
        init(_ value: T) { self.value = value }
    }

    private final class InMemoryCredentialStore: SecureCredentialStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String: Data] = [:]

        func data(for account: String) -> Data? {
            lock.withLock { storage[account] }
        }

        func save(_ data: Data, for account: String, accessibility: SecureCredentialAccessibility) -> Bool {
            lock.withLock { storage[account] = data }
            return true
        }

        func remove(account: String) -> Bool {
            lock.withLock { storage.removeValue(forKey: account) }
            return true
        }
    }

    private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url,
                  let response = HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "audio/mpeg"]
                  ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            let mp3 = Data([0xFF, 0xFB, 0x90, 0x00]) + Data(count: 64)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: mp3)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func makeAndReleasePooledRuntime(
        config: [String: Any],
        script: String
    ) throws -> (
        result: Any,
        pooledContextCount: Int,
        weakRuntime: WeakRef<JSRuntime>,
        weakContexts: [WeakRef<JSContext>]
    ) {
        return try autoreleasepool {
            let runtime = JSRuntime(environment: .current, cryptoBridge: CryptoBridge())
            let result = try runtime.evaluateSync(
                script: script,
                config: config,
                params: [:],
                result: nil
            )
            let contexts = runtime.debugRetainedContexts()
            let weakContexts = contexts.map { WeakRef($0) }
            return (result, runtime.reusableContextPoolCount, WeakRef(runtime), weakContexts)
        }
    }

    private func makeAndReleaseHTTPBridgeRuntime(round: Int) throws -> (
        result: String,
        weakRuntime: WeakRef<JSRuntime>,
        weakContexts: [WeakRef<JSContext>]
    ) {
        let body = Data("{\"round\":\(round)}".utf8)
        return try autoreleasepool {
            let runtime = JSRuntime(
                environment: .current,
                cryptoBridge: CryptoBridge(),
                lowLevelHTTPBridgeHandler: { request in
                    let url = request.url ?? URL(string: "https://bridge.example/data")!
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    return (response, body)
                }
            )
            // 按 httpResponseObject 的实际公开契约调用：rawText / body / raw / request / url
            // 均为函数，text 与 statusCode 为值属性。
            let result = try runtime.evaluateSync(
                script: """
                var response = _nativeHTTPGet('https://bridge.example/data');
                return [
                  response.statusCode,
                  response.text,
                  response.rawText(),
                  response.body(),
                  response.raw().toString(),
                  response.raw().request().url()
                ].join('|');
                """,
                config: ["bookSourceUrl": "https://bridge.example"],
                params: [:],
                result: nil
            ) as? String
            let contexts = runtime.debugRetainedContexts()
            let weakContexts = contexts.map { WeakRef($0) }
            return (result ?? "", WeakRef(runtime), weakContexts)
        }
    }

    private func makeProfile() -> TTSProviderProfile {
        let rule = LegadoHTTPTTSRule(
            id: 977,
            name: "内存释放回归包",
            url: #"@js:"https://tts.example.test/synth?text=" + encodeURIComponent(speakText)"#,
            contentType: "audio/mpeg"
        )
        return TTSProviderProfile(
            name: "内存释放回归包",
            kind: .httpTTS,
            endpoint: "https://tts.example.test",
            voice: "",
            synthesisOptions: TTSSynthesisOptions(speed: 1.0, format: .mp3),
            voicePackConfig: TTSVoicePackConfig(
                origin: .legadoHTTPTTS,
                httpRule: rule,
                availableVoices: []
            )
        )
    }

    private func synthesizeOnceAndRelease() async throws -> (
        weakProvider: WeakRef<HTTPTTSProvider>,
        weakRuntime: WeakRef<JSRuntime>,
        weakContexts: [WeakRef<JSContext>]
    ) {
        let suite = "tts-memory-retention-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let credentials = InMemoryCredentialStore()
        let cookieManager = CookieManager(userDefaults: defaults, secureStore: credentials)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let provider = HTTPTTSProvider(
            profile: makeProfile(),
            secureStore: credentials,
            urlSession: URLSession(configuration: configuration),
            cookieManager: cookieManager,
            environment: .current
        )
        _ = try await provider.synthesize(
            TTSSynthesisRequest(text: "你好", voice: nil, speed: 1.0, format: .mp3)
        )
        let runtime = try #require(provider.debugCachedJSRuntime)
        let contexts = runtime.debugRetainedContexts()
        return (WeakRef(provider), WeakRef(runtime), contexts.map { WeakRef($0) })
    }

    private func makeEnvironment(javaScriptTimeout: TimeInterval) -> AppEnvironment {
        let current = AppEnvironment.current
        return AppEnvironment(
            buildFlavor: current.buildFlavor,
            maxSearchConcurrency: current.maxSearchConcurrency,
            maxChapterPageCount: current.maxChapterPageCount,
            requestTimeout: current.requestTimeout,
            javaScriptTimeout: javaScriptTimeout
        )
    }

    /// JSValue / JSContext 是 ObjC 对象，autorelease 池排空与运行循环轮转后才能确认最终释放；
    /// 在等待窗口内轮询弱引用，而不是在同步返回瞬间做一次快照判断。
    private func waitForRelease(
        runtime: WeakRef<JSRuntime>,
        contexts: [WeakRef<JSContext>],
        timeout: TimeInterval = 5
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, runtime.value != nil || contexts.contains(where: { $0.value != nil }) {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @Test func jsRuntimeWithPooledNativeBridgesDeallocatesContextAndRuntime() async throws {
        let expected = CryptoBridge().md5("abc")
        let outcome = try makeAndReleasePooledRuntime(
            config: ["bookSourceUrl": "https://runtime-release.example"],
            script: "return _nativeMD5('abc');"
        )
        #expect(outcome.result as? String == expected)
        #expect(outcome.pooledContextCount == 1, "原生桥求值应创建并回池一个 JSContext")
        #expect(!outcome.weakContexts.isEmpty, "应能观测到池化 JSContext")
        await waitForRelease(runtime: outcome.weakRuntime, contexts: outcome.weakContexts)
        #expect(outcome.weakContexts.allSatisfy { $0.value == nil }, "池化 JSContext 必须随 JSRuntime 释放")
        #expect(outcome.weakRuntime.value == nil, "池化 JSContext 的原生桥不得强引用 JSRuntime 导致永不释放")
    }

    @Test func jsRuntimeWithSharedJSLibRealmDeallocatesContextAndRuntime() async throws {
        let expected = CryptoBridge().md5("abc")
        let outcome = try makeAndReleasePooledRuntime(
            config: [
                "bookSourceUrl": "https://runtime-release-jslib.example",
                "jsLib": "var sharedHelper = function() { return _nativeMD5('abc'); };"
            ],
            // 真实规则在共享 realm 中先执行 config.jsLib 再调用其中的函数。
            script: "eval(config.jsLib); return sharedHelper();"
        )
        #expect(outcome.result as? String == expected)
        #expect(!outcome.weakContexts.isEmpty, "应能观测到 jsLib 共享 realm 的 JSContext")
        await waitForRelease(runtime: outcome.weakRuntime, contexts: outcome.weakContexts)
        #expect(outcome.weakContexts.allSatisfy { $0.value == nil }, "jsLib realm JSContext 必须随 JSRuntime 释放")
        #expect(outcome.weakRuntime.value == nil, "jsLib 共享 realm 的原生桥不得强引用 JSRuntime 导致永不释放")
    }

    @Test func jsHTTPResponseBridgeReleasesContextAndRuntimeAcrossRounds() async throws {
        for round in 0..<8 {
            let outcome = try makeAndReleaseHTTPBridgeRuntime(round: round)
            let payload = "{\"round\":\(round)}"
            #expect(outcome.result == "200|\(payload)|\(payload)|\(payload)|\(payload)|https://bridge.example/data")
            #expect(!outcome.weakContexts.isEmpty, "HTTP 响应桥求值应产生可观测 JSContext")
            await waitForRelease(runtime: outcome.weakRuntime, contexts: outcome.weakContexts)
            #expect(outcome.weakContexts.allSatisfy { $0.value == nil }, "HTTP 响应桥对象图不得独立保留 JSContext")
            #expect(outcome.weakRuntime.value == nil, "HTTP 响应桥求值结束后 JSRuntime 必须释放")
        }
    }

    @Test func httpTTSProviderReleasesJSRuntimeAndContextAfterSynthesis() async throws {
        let weak = try await synthesizeOnceAndRelease()
        await waitForRelease(runtime: weak.weakRuntime, contexts: weak.weakContexts)
        #expect(weak.weakProvider.value == nil)
        #expect(!weak.weakContexts.isEmpty, "HTTPTTS 合成应产生可观测 JSContext")
        #expect(weak.weakContexts.allSatisfy { $0.value == nil }, "HTTPTTSProvider 释放后 JSContext 必须释放")
        #expect(weak.weakRuntime.value == nil, "HTTPTTSProvider 释放后其 JSRuntime 必须随之释放")
    }

    @Test func timedOutEvaluationReleasesRuntimeAndContextAfterWorkerFinishes() async throws {
        var runtime: JSRuntime? = JSRuntime(
            environment: makeEnvironment(javaScriptTimeout: 0.05),
            cryptoBridge: CryptoBridge()
        )
        let weakRuntime = WeakRef(runtime!)
        _ = try runtime!.evaluateSync(
            script: "return 1;",
            config: ["bookSourceUrl": "https://timeout-release.example"],
            params: [:],
            result: nil
        )
        let weakContexts = runtime!.debugRetainedContexts().map { WeakRef($0) }
        #expect(!weakContexts.isEmpty)

        var didTimeOut = false
        do {
            _ = try await runTimedOutEvaluation(on: runtime!)
        } catch {
            didTimeOut = true
        }
        #expect(didTimeOut, "超时脚本应返回超时/取消错误")
        runtime = nil
        await waitForRelease(runtime: weakRuntime, contexts: weakContexts)
        #expect(weakRuntime.value == nil, "超时 worker 完成后 JSRuntime 必须释放")
        #expect(weakContexts.allSatisfy { $0.value == nil }, "超时 worker 完成后池化 JSContext 必须释放")
    }

    private func runTimedOutEvaluation(on runtime: JSRuntime) async throws -> Any {
        try await runtime.evaluate(
            script: "const end = Date.now() + 180; while (Date.now() < end) {} 'done';",
            config: ["bookSourceUrl": "https://timeout-release.example"],
            params: [:],
            result: nil
        )
    }

    @Test func cancelledEvaluationReleasesRuntimeAndContextAfterWorkerFinishes() async throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let body = Data("{}".utf8)
        // 短超时窗口确保 evaluate 的超时 work item 也会在取消后排空，不把定时器在途持有误判为保留环。
        var runtime: JSRuntime? = JSRuntime(
            environment: makeEnvironment(javaScriptTimeout: 0.3),
            cryptoBridge: CryptoBridge(),
            lowLevelHTTPBridgeHandler: { request in
                entered.signal()
                _ = release.wait(timeout: .now() + 2)
                let url = request.url ?? URL(string: "https://cancel.example/data")!
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, body)
            }
        )
        let weakRuntime = WeakRef(runtime!)
        _ = try autoreleasepool {
            try runtime!.evaluateSync(
                script: "return 1;",
                config: ["bookSourceUrl": "https://cancel.example"],
                params: [:],
                result: nil
            )
        }
        let weakContexts = runtime!.debugRetainedContexts().map { WeakRef($0) }
        #expect(!weakContexts.isEmpty)

        let script = "return _nativeHTTPGet('https://cancel.example/data');"
        let config: [String: Any] = ["bookSourceUrl": "https://cancel.example"]
        let task = Task { [runtime] in
            guard let runtime else { return }
            _ = try? await runtime.evaluate(script: script, config: config, params: [:], result: nil)
        }
        #expect(entered.wait(timeout: .now() + 2) == .success, "JS 工作线程应进入 HTTP 桥")
        task.cancel()
        release.signal()
        _ = await task.result

        runtime = nil
        await waitForRelease(runtime: weakRuntime, contexts: weakContexts)
        #expect(weakRuntime.value == nil, "取消的 worker 完成后 JSRuntime 必须释放")
        #expect(weakContexts.allSatisfy { $0.value == nil }, "取消的 worker 完成后池化 JSContext 必须释放")
    }
}
