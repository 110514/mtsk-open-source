import Foundation
import Testing
@testable import mtsk

/// 听书内存持续上涨回归：HTTPTTSProvider 每个片段都会新建 JSRuntime/JSContext；
/// 注入到 JSContext 全局的原生桥闭包必须不形成 runtime → 池化上下文 → block → runtime 的强引用环，
/// 这样 Provider 释放后 JSRuntime 与其池化上下文才能真正释放。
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
    ) throws -> (result: Any, pooledContextCount: Int, weakRuntime: WeakRef<JSRuntime>) {
        let runtime = JSRuntime(environment: .current, cryptoBridge: CryptoBridge())
        let result = try runtime.evaluateSync(
            script: script,
            config: config,
            params: [:],
            result: nil
        )
        return (result, runtime.reusableContextPoolCount, WeakRef(runtime))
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
        weakRuntime: WeakRef<JSRuntime>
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
        return (WeakRef(provider), WeakRef(runtime))
    }

    @Test func jsRuntimeWithPooledNativeBridgesDeallocatesAfterRelease() throws {
        let expected = CryptoBridge().md5("abc")
        let outcome = try makeAndReleasePooledRuntime(
            config: ["bookSourceUrl": "https://runtime-release.example"],
            script: "return _nativeMD5('abc');"
        )
        #expect(outcome.result as? String == expected)
        #expect(outcome.pooledContextCount == 1, "原生桥求值应创建并回池一个 JSContext")
        #expect(outcome.weakRuntime.value == nil, "池化 JSContext 的原生桥不得强引用 JSRuntime 导致永不释放")
    }

    @Test func jsRuntimeWithSharedJSLibRealmDeallocatesAfterRelease() throws {
        let expected = CryptoBridge().md5("abc")
        let outcome = try makeAndReleasePooledRuntime(
            config: [
                "bookSourceUrl": "https://runtime-release-jslib.example",
                "jsLib": "var sharedHelper = function() { return _nativeMD5('abc'); };"
            ],
            script: "return sharedHelper();"
        )
        #expect(outcome.result as? String == expected)
        #expect(outcome.weakRuntime.value == nil, "jsLib 共享 realm 的原生桥不得强引用 JSRuntime 导致永不释放")
    }

    @Test func httpTTSProviderReleasesJSRuntimeAfterSynthesis() async throws {
        let weak = try await synthesizeOnceAndRelease()
        for _ in 0..<50 {
            if weak.weakRuntime.value == nil, weak.weakProvider.value == nil { break }
            await Task.yield()
        }
        #expect(weak.weakProvider.value == nil)
        #expect(weak.weakRuntime.value == nil, "HTTPTTSProvider 释放后其 JSRuntime 必须随之释放")
    }
}
