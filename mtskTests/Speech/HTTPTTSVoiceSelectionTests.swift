import Foundation
import Testing
@testable import mtsk

@Suite("HTTP TTS voice selection and passthrough", .serialized)
struct HTTPTTSVoiceSelectionTests {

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
        private static let lock = NSLock()
        private static var recordedRequests: [URLRequest] = []
        private static var responseData = makeMinimalWAVData()

        static func reset() {
            lock.withLock {
                recordedRequests = []
            }
        }

        static func capturedRequests() -> [URLRequest] {
            lock.withLock { recordedRequests }
        }

        override class func canInit(with request: URLRequest) -> Bool {
            true
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            Self.lock.withLock {
                Self.recordedRequests.append(request)
            }
            guard let url = request.url,
                  let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "audio/wav"]
                  ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            let payload = Self.lock.withLock { Self.responseData }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        static func makeMinimalWAVData() -> Data {
            var data = Data()
            let sampleRate: UInt32 = 8000
            let channels: UInt16 = 1
            let bitsPerSample: UInt16 = 16
            let numSamples: UInt32 = 16
            let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
            let blockAlign = channels * (bitsPerSample / 8)
            let dataSize = numSamples * UInt32(blockAlign)

            func appendLE<T: FixedWidthInteger>(_ value: T) {
                var v = value.littleEndian
                withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
            }

            data.append(contentsOf: "RIFF".utf8)
            appendLE(UInt32(36) + dataSize)
            data.append(contentsOf: "WAVE".utf8)
            data.append(contentsOf: "fmt ".utf8)
            appendLE(UInt32(16))
            appendLE(UInt16(1))
            appendLE(channels)
            appendLE(sampleRate)
            appendLE(byteRate)
            appendLE(blockAlign)
            appendLE(bitsPerSample)
            data.append(contentsOf: "data".utf8)
            appendLE(dataSize)
            data.append(Data(count: Int(dataSize)))
            return data
        }
    }

    // MARK: - 1. Static Rule Detection

    @Test func ruleSupportsVoiceSelectionDetectsDynamicReferencesAndRejectsFixedRules() {
        let templateRule = LegadoHTTPTTSRule(
            id: 1,
            name: "Template",
            url: "https://tts.example.test/synth?voice={{voice}}&text={{speakText}}"
        )
        #expect(templateRule.supportsVoiceSelection)

        let typeofRule = LegadoHTTPTTSRule(
            id: 2,
            name: "Typeof",
            url: #"@js:var v = (typeof voice === "string" && voice) ? voice : "default"; "https://tts.example.test/synth?v=" + encodeURIComponent(v) + "&t=" + encodeURIComponent(speakText)"#
        )
        #expect(typeofRule.supportsVoiceSelection)

        let fallbackRule = LegadoHTTPTTSRule(
            id: 3,
            name: "Fallback",
            url: #"@js:var resolvedVoice = voice || "fallback"; "https://tts.example.test/synth?v=" + resolvedVoice"#
        )
        #expect(fallbackRule.supportsVoiceSelection)

        let ternaryRule = LegadoHTTPTTSRule(
            id: 4,
            name: "Ternary",
            url: #"@js:var v = true ? voice : "x"; "https://tts.example.test/synth?v=" + v"#
        )
        #expect(ternaryRule.supportsVoiceSelection)

        let shorthandObjectRule = LegadoHTTPTTSRule(
            id: 5,
            name: "Shorthand",
            url: #"@js:"https://tts.example.test/synth," + JSON.stringify({ method: "POST", body: JSON.stringify({ voice, text: speakText }) })"#
        )
        #expect(shorthandObjectRule.supportsVoiceSelection)

        let templateLiteralRule = LegadoHTTPTTSRule(
            id: 6,
            name: "TemplateLiteral",
            url: "@js:`https://tts.example.test/synth?v=${voice}&t=${encodeURIComponent(speakText)}`"
        )
        #expect(templateLiteralRule.supportsVoiceSelection)

        let jsBlockRule = LegadoHTTPTTSRule(
            id: 7,
            name: "JSBlock",
            url: "https://tts.example.test/synth?v=<js>voice</js>&t={{speakText}}"
        )
        #expect(jsBlockRule.supportsVoiceSelection)

        let headerRule = LegadoHTTPTTSRule(
            id: 8,
            name: "Header",
            url: "https://tts.example.test/synth?text={{speakText}}",
            header: #"{"X-Voice":"{{voice}}"}"#
        )
        #expect(headerRule.supportsVoiceSelection)

        let jsLibRule = LegadoHTTPTTSRule(
            id: 9,
            name: "JSLib",
            url: "https://tts.example.test/synth?text={{speakText}}",
            jsLib: "function currentVoice() { return voice; }"
        )
        #expect(jsLibRule.supportsVoiceSelection)

        let fixedURLRule = LegadoHTTPTTSRule(
            id: 10,
            name: "FixedURL",
            url: "https://tts.example.test/synth?voice=zh-CN-XiaoxiaoNeural&text={{speakText}}"
        )
        #expect(!fixedURLRule.supportsVoiceSelection)

        let objectKeyAndCommentRule = LegadoHTTPTTSRule(
            id: 11,
            name: "KeyAndComment",
            url: """
            @js:
            // voice should be ignored in comments
            /* voice in block comment */
            var label = "voice";
            var payload = { voice: "nami_01", text: speakText };
            "https://tts.example.test/synth," + JSON.stringify({ method: "POST", body: JSON.stringify(payload) })
            """
        )
        #expect(!objectKeyAndCommentRule.supportsVoiceSelection)

        let shadowedRule = LegadoHTTPTTSRule(
            id: 12,
            name: "Shadowed",
            url: #"@js:var voice = "zh-CN-XiaoxiaoNeural"; "https://tts.example.test/synth?voice=" + voice + "&text=" + encodeURIComponent(speakText)"#
        )
        #expect(!shadowedRule.supportsVoiceSelection)

        let propertyAccessRule = LegadoHTTPTTSRule(
            id: 13,
            name: "PropertyAccess",
            url: #"@js:var obj = { voice: "fixed" }; "https://tts.example.test/synth?voice=" + obj.voice"#
        )
        #expect(!propertyAccessRule.supportsVoiceSelection)
    }

    // MARK: - 2. Migrated Legacy HTTP TTS Template

    @Test @MainActor func migratedLegacyHTTPURLUsesDynamicVoiceInsteadOfShadowing() {
        let getScript = TTSProfileStore.buildMigratedLegadoHTTPURL(
            endpoint: "https://tts.example.test/legacy",
            isGet: true,
            contentType: "application/json",
            voice: "default-voice",
            bodyTemplate: "",
            pitch: 1.0
        )
        #expect(!getScript.contains("var voice ="))
        let getRule = LegadoHTTPTTSRule(id: 100, name: "Legacy GET", url: getScript)
        #expect(getRule.supportsVoiceSelection)

        let postScript = TTSProfileStore.buildMigratedLegadoHTTPURL(
            endpoint: "https://tts.example.test/legacy",
            isGet: false,
            contentType: "application/json",
            voice: "default-voice",
            bodyTemplate: #"{"text":"{{text}}","voice":"{{voice}}"}"#,
            pitch: 1.0
        )
        #expect(!postScript.contains("var voice ="))
        let postRule = LegadoHTTPTTSRule(id: 101, name: "Legacy POST", url: postScript)
        #expect(postRule.supportsVoiceSelection)
    }

    // MARK: - 3. Config & Provider Capabilities

    @Test func voicePackConfigAndProviderDisableFakeVoiceLists() async throws {
        let voices = [
            TTSVoiceOption(id: "voiceA", name: "晓晓"),
            TTSVoiceOption(id: "voiceB", name: "云健")
        ]
        let credentials = InMemoryCredentialStore()

        let dynamicRule = LegadoHTTPTTSRule(
            id: 201,
            name: "动态音色包",
            url: "https://tts.example.test/synth?voice={{voice}}&text={{speakText}}"
        )
        let dynamicConfig = TTSVoicePackConfig(
            origin: .legadoHTTPTTS,
            httpRule: dynamicRule,
            availableVoices: voices
        )
        let dynamicProfile = TTSProviderProfile(
            name: "动态音色包",
            kind: .httpTTS,
            endpoint: "https://tts.example.test",
            voice: "voiceA",
            voicePackConfig: dynamicConfig
        )
        #expect(dynamicConfig.supportsVoiceSelection)
        let dynamicProvider = HTTPTTSProvider(profile: dynamicProfile, secureStore: credentials)
        #expect(dynamicProvider.capabilities.supportsVoiceList)
        let dynamicVoices = try await dynamicProvider.voices()
        #expect(dynamicVoices.map(\.id) == ["voiceA", "voiceB"])

        let fixedRule = LegadoHTTPTTSRule(
            id: 202,
            name: "固定纳米包",
            url: "https://tts.example.test/synth?voice=nami_fixed&text={{speakText}}"
        )
        let fixedConfig = TTSVoicePackConfig(
            origin: .legadoHTTPTTS,
            httpRule: fixedRule,
            availableVoices: voices
        )
        let fixedProfile = TTSProviderProfile(
            name: "固定纳米包",
            kind: .httpTTS,
            endpoint: "https://tts.example.test",
            voice: "voiceA",
            voicePackConfig: fixedConfig
        )
        // A fixed rule that only declares availableVoices gets no picker:
        // selecting a voice would not change synthesis output.
        #expect(!fixedConfig.supportsVoiceSelection)
        let fixedProvider = HTTPTTSProvider(profile: fixedProfile, secureStore: credentials)
        #expect(!fixedProvider.capabilities.supportsVoiceList)
        let fixedVoices = try await fixedProvider.voices()
        #expect(fixedVoices.count == 1)
        #expect(fixedVoices.first?.name == "固定纳米包")

        let offlineConfig = TTSVoicePackConfig(
            origin: .localOfflineModel,
            httpRule: nil,
            availableVoices: voices
        )
        #expect(offlineConfig.supportsVoiceSelection)
    }

    // MARK: - 4. End-to-End Runtime Voice Passthrough

    @Test func httpTTSProviderForwardsSelectedVoiceToTemplateAndScriptRules() async throws {
        StubURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        let credentials = InMemoryCredentialStore()

        let templateRule = LegadoHTTPTTSRule(
            id: 301,
            name: "Template TTS",
            url: "https://tts.example.test/synth?voice={{voice}}&text={{speakText}}"
        )
        let templateProfile = TTSProviderProfile(
            name: "Template TTS",
            kind: .httpTTS,
            endpoint: "https://tts.example.test",
            voice: "voiceA",
            synthesisOptions: TTSSynthesisOptions(speed: 1.0, format: .wav, sampleRate: 8000),
            voicePackConfig: TTSVoicePackConfig(
                origin: .legadoHTTPTTS,
                httpRule: templateRule,
                availableVoices: [
                    TTSVoiceOption(id: "voiceA", name: "Voice A"),
                    TTSVoiceOption(id: "voiceB", name: "Voice B")
                ]
            )
        )
        let templateProvider = HTTPTTSProvider(
            profile: templateProfile,
            secureStore: credentials,
            urlSession: session
        )
        _ = try await templateProvider.synthesize(
            TTSSynthesisRequest(text: "你好", voice: "voiceA", speed: 1.0, format: .wav, sampleRate: 8000)
        )
        _ = try await templateProvider.synthesize(
            TTSSynthesisRequest(text: "你好", voice: "voiceB", speed: 1.0, format: .wav, sampleRate: 8000)
        )

        let scriptRule = LegadoHTTPTTSRule(
            id: 302,
            name: "Script TTS",
            url: #"@js:"https://tts.example.test/script?voice=" + encodeURIComponent(voice) + "&text=" + encodeURIComponent(speakText)"#
        )
        let scriptProfile = TTSProviderProfile(
            name: "Script TTS",
            kind: .httpTTS,
            endpoint: "https://tts.example.test",
            voice: "voiceA",
            synthesisOptions: TTSSynthesisOptions(speed: 1.0, format: .wav, sampleRate: 8000),
            voicePackConfig: TTSVoicePackConfig(
                origin: .legadoHTTPTTS,
                httpRule: scriptRule,
                availableVoices: [
                    TTSVoiceOption(id: "voiceA", name: "Voice A"),
                    TTSVoiceOption(id: "voiceB", name: "Voice B")
                ]
            )
        )
        let scriptProvider = HTTPTTSProvider(
            profile: scriptProfile,
            secureStore: credentials,
            urlSession: session
        )
        _ = try await scriptProvider.synthesize(
            TTSSynthesisRequest(text: "你好", voice: "voiceA", speed: 1.0, format: .wav, sampleRate: 8000)
        )
        _ = try await scriptProvider.synthesize(
            TTSSynthesisRequest(text: "你好", voice: "voiceB", speed: 1.0, format: .wav, sampleRate: 8000)
        )

        let requests = StubURLProtocol.capturedRequests()
        #expect(requests.count == 4)
        #expect(requests[0].url?.absoluteString.contains("voice=voiceA") == true)
        #expect(requests[1].url?.absoluteString.contains("voice=voiceB") == true)
        #expect(requests[2].url?.absoluteString.contains("voice=voiceA") == true)
        #expect(requests[3].url?.absoluteString.contains("voice=voiceB") == true)
    }

    @Test func innerLocalVoiceDoesNotShadowOuterDynamicVoiceAndTernaryIsRecognized() {
        let innerFirst = LegadoHTTPTTSRule(
            id: 401,
            name: "InnerFirst",
            url: """
            @js:
            function f() { var voice = "fixed"; return voice; }
            "https://tts.example.test/synth?voice=" + encodeURIComponent(voice) + "&f=" + f()
            """
        )
        #expect(innerFirst.supportsVoiceSelection)

        let outerFirst = LegadoHTTPTTSRule(
            id: 402,
            name: "OuterFirst",
            url: """
            @js:
            var url = "https://tts.example.test/synth?voice=" + encodeURIComponent(voice);
            function f() { let voice = "fixed"; return voice; }
            url
            """
        )
        #expect(outerFirst.supportsVoiceSelection)

        let ternaryRule = LegadoHTTPTTSRule(
            id: 403,
            name: "Ternary",
            url: #"@js:"https://tts.example.test/synth?voice=" + (true ? "p-" + voice : "fallback")"#
        )
        #expect(ternaryRule.supportsVoiceSelection)

        let arrowShadowed = LegadoHTTPTTSRule(
            id: 404,
            name: "ArrowShadowed",
            url: #"@js:var pick = (voice) => voice; "https://tts.example.test/synth?voice=" + pick("fixed")"#
        )
        #expect(!arrowShadowed.supportsVoiceSelection)
        for script in ["voice => voice", "(voice) => `${voice}`", "function f(voice) { return `${voice}` }"] {
            let rule = LegadoHTTPTTSRule(id: 405, name: "Local", url: "@js:" + script)
            #expect(!rule.supportsVoiceSelection)
        }
    }

    @Test func globalThisVoiceReadEnablesVoiceSelectionWhilePlainObjectPropertyDoesNot() async throws {
        let voices = [
            TTSVoiceOption(id: "voiceA", name: "晓晓"),
            TTSVoiceOption(id: "voiceB", name: "云健")
        ]
        let credentials = InMemoryCredentialStore()

        // Positive: explicit globalThis binding reads enable voice selection and expose voice list.
        let globalThisRule = LegadoHTTPTTSRule(
            id: 410,
            name: "GlobalThisVoice",
            url: #"@js:"https://tts.example.test/synth?voice=" + encodeURIComponent(globalThis.voice) + "&text=" + encodeURIComponent(speakText)"#
        )
        #expect(globalThisRule.supportsVoiceSelection)

        let globalThisConfig = TTSVoicePackConfig(
            origin: .legadoHTTPTTS,
            httpRule: globalThisRule,
            availableVoices: voices
        )
        #expect(globalThisConfig.supportsVoiceSelection)
        let globalThisProfile = TTSProviderProfile(
            name: "GlobalThisVoice",
            kind: .httpTTS,
            endpoint: "https://tts.example.test",
            voice: "voiceA",
            voicePackConfig: globalThisConfig
        )
        let globalThisProvider = HTTPTTSProvider(profile: globalThisProfile, secureStore: credentials)
        #expect(globalThisProvider.capabilities.supportsVoiceList)
        #expect(try await globalThisProvider.voices().map(\.id) == ["voiceA", "voiceB"])

        for script in [
            #""https://tts.example.test/synth?voice=" + encodeURIComponent(globalThis?.voice || "fallback")"#,
            #""https://tts.example.test/synth?voice=" + encodeURIComponent(globalThis["voice"])"#,
            #"var voice = globalThis.voice || "fallback"; "https://tts.example.test/synth?voice=" + voice"#,
            #"var pick = (voice) => globalThis.voice; "https://tts.example.test/synth?voice=" + pick("fixed")"#
        ] {
            let rule = LegadoHTTPTTSRule(id: 411, name: "GlobalVariant", url: "@js:" + script)
            #expect(rule.supportsVoiceSelection)
        }

        // Negative control: plain object property reads, nested globalThis property, shadowed globalThis, and pure writes remain fixed.
        let plainObjectRule = LegadoHTTPTTSRule(
            id: 412,
            name: "PlainObjectVoice",
            url: #"@js:var obj = { voice: "fixed" }; "https://tts.example.test/synth?voice=" + encodeURIComponent(obj.voice) + "&text=" + encodeURIComponent(speakText)"#
        )
        #expect(!plainObjectRule.supportsVoiceSelection)

        let plainObjectConfig = TTSVoicePackConfig(
            origin: .legadoHTTPTTS,
            httpRule: plainObjectRule,
            availableVoices: voices
        )
        #expect(!plainObjectConfig.supportsVoiceSelection)
        let plainObjectProfile = TTSProviderProfile(
            name: "PlainObjectVoice",
            kind: .httpTTS,
            endpoint: "https://tts.example.test",
            voice: "voiceA",
            voicePackConfig: plainObjectConfig
        )
        let plainObjectProvider = HTTPTTSProvider(profile: plainObjectProfile, secureStore: credentials)
        #expect(!plainObjectProvider.capabilities.supportsVoiceList)
        let fixedVoices = try await plainObjectProvider.voices()
        #expect(fixedVoices.count == 1)
        #expect(fixedVoices.first?.name == plainObjectProfile.name)

        for script in [
            #"var obj = { globalThis: { voice: "fixed" } }; "https://tts.example.test/synth?voice=" + encodeURIComponent(obj.globalThis.voice)"#,
            #"var globalThis = { voice: "fixed" }; "https://tts.example.test/synth?voice=" + encodeURIComponent(globalThis.voice)"#,
            #"var obj = { voice: "fixed" }; "https://tts.example.test/synth?voice=" + encodeURIComponent(obj["voice"])"#,
            #"globalThis.voice = "fixed"; "https://tts.example.test/synth?text=" + encodeURIComponent(speakText)"#
        ] {
            let rule = LegadoHTTPTTSRule(id: 413, name: "NonGlobalControl", url: "@js:" + script)
            #expect(!rule.supportsVoiceSelection)
        }
    }

    @Test func arrowExpressionBodyAppliesVoiceAndGlobalThisShadowingIndependently() {
        let positiveCases: [(Int64, String)] = [
            (420, #"const pick = (globalThis) => voice; "https://tts.example.test/synth?voice=" + pick({})"#),
            (421, #"const pick = (voice) => globalThis.voice; "https://tts.example.test/synth?voice=" + pick("fixed")"#),
            (422, #"const pick = (globalThis) => globalThis.voice; "https://tts.example.test/synth?voice=" + encodeURIComponent(globalThis.voice)"#)
        ]
        for (id, script) in positiveCases {
            let rule = LegadoHTTPTTSRule(id: id, name: "ArrowIndependentPositive", url: "@js:" + script)
            #expect(rule.supportsVoiceSelection)
        }

        let negativeCases: [(Int64, String)] = [
            (423, #"const pick = (globalThis) => globalThis.voice; "https://tts.example.test/synth?voice=" + pick({ voice: "x" })"#),
            (424, #"const pick = (globalThis, voice) => globalThis.voice || voice; "https://tts.example.test/synth?voice=" + pick({ voice: "x" }, "y")"#),
            (425, #"const pick = (globalThis) => ({ voice: "fixed" }); "https://tts.example.test/synth?voice=" + pick({}).voice"#)
        ]
        for (id, script) in negativeCases {
            let rule = LegadoHTTPTTSRule(id: id, name: "ArrowIndependentNegative", url: "@js:" + script)
            #expect(!rule.supportsVoiceSelection)
        }
    }

    // Indirect runtime-voice reads (jsLib helper) must change the actual
    // request per selection; a fixed rule must not, and gets no picker.
    @Test func stubRequestsDistinguishIndirectVoiceReadFromFixedRule() async throws {
        StubURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        let credentials = InMemoryCredentialStore()
        let voices = [TTSVoiceOption(id: "voiceA", name: "A"), TTSVoiceOption(id: "voiceB", name: "B")]

        let indirectRule = LegadoHTTPTTSRule(
            id: 501,
            name: "Indirect",
            url: #"@js:"https://tts.example.test/indirect?voice=" + encodeURIComponent(selectedVoice()) + "&text=" + encodeURIComponent(speakText)"#,
            jsLib: "function selectedVoice() { return (typeof voice === \"string\" && voice) ? voice : \"fallback\"; }"
        )
        #expect(indirectRule.supportsVoiceSelection)
        let indirectProfile = TTSProviderProfile(
            name: "Indirect", kind: .httpTTS, endpoint: "https://tts.example.test", voice: "voiceA",
            synthesisOptions: TTSSynthesisOptions(speed: 1.0, format: .wav, sampleRate: 8000),
            voicePackConfig: TTSVoicePackConfig(origin: .legadoHTTPTTS, httpRule: indirectRule, availableVoices: voices)
        )
        let indirectProvider = HTTPTTSProvider(profile: indirectProfile, secureStore: credentials, urlSession: session)
        #expect(indirectProvider.capabilities.supportsVoiceList)
        for voice in ["voiceA", "voiceB"] {
            _ = try await indirectProvider.synthesize(
                TTSSynthesisRequest(text: "你好", voice: voice, speed: 1.0, format: .wav, sampleRate: 8000))
        }

        let fixedRule = LegadoHTTPTTSRule(
            id: 502,
            name: "Fixed",
            url: "https://tts.example.test/fixed?voice=nami_fixed&text={{speakText}}"
        )
        #expect(!fixedRule.supportsVoiceSelection)
        let fixedProfile = TTSProviderProfile(
            name: "Fixed", kind: .httpTTS, endpoint: "https://tts.example.test", voice: "voiceA",
            synthesisOptions: TTSSynthesisOptions(speed: 1.0, format: .wav, sampleRate: 8000),
            voicePackConfig: TTSVoicePackConfig(origin: .legadoHTTPTTS, httpRule: fixedRule, availableVoices: voices)
        )
        let fixedProvider = HTTPTTSProvider(profile: fixedProfile, secureStore: credentials, urlSession: session)
        #expect(!fixedProvider.capabilities.supportsVoiceList)
        for voice in ["voiceA", "voiceB"] {
            _ = try await fixedProvider.synthesize(
                TTSSynthesisRequest(text: "你好", voice: voice, speed: 1.0, format: .wav, sampleRate: 8000))
        }

        let urls = StubURLProtocol.capturedRequests().compactMap { $0.url?.absoluteString }
        #expect(urls.count == 4)
        #expect(urls[0].contains("voice=voiceA"))
        #expect(urls[1].contains("voice=voiceB"))
        #expect(urls[2].contains("voice=nami_fixed"))
        #expect(urls[3].contains("voice=nami_fixed"))
    }

    // A loginUrl helper counts only when the synthesis script actually
    // pulls it in. Called helper: picker shown and the stub request
    // changes with the selection. Uncalled helper mentioning `voice`
    // in login-only code: fixed rule, no picker, request unchanged.
    @Test func stubRequestsDistinguishCalledLoginHelperFromUncalled() async throws {
        StubURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        let credentials = InMemoryCredentialStore()
        let voices = [TTSVoiceOption(id: "voiceA", name: "A"), TTSVoiceOption(id: "voiceB", name: "B")]
        let loginHelper = "globalThis.selectedVoice = function() { return (typeof voice === \"string\" && voice) ? voice : \"fallback\"; };"

        let calledRule = LegadoHTTPTTSRule(
            id: 601,
            name: "CalledLoginHelper",
            url: #"@js:eval(source.loginUrl); "https://tts.example.test/login-helper?voice=" + encodeURIComponent(selectedVoice()) + "&text=" + encodeURIComponent(speakText)"#,
            loginUrl: loginHelper
        )
        #expect(calledRule.supportsVoiceSelection)
        let calledProfile = TTSProviderProfile(
            name: "CalledLoginHelper", kind: .httpTTS, endpoint: "https://tts.example.test", voice: "voiceA",
            synthesisOptions: TTSSynthesisOptions(speed: 1.0, format: .wav, sampleRate: 8000),
            voicePackConfig: TTSVoicePackConfig(origin: .legadoHTTPTTS, httpRule: calledRule, availableVoices: voices)
        )
        let calledProvider = HTTPTTSProvider(profile: calledProfile, secureStore: credentials, urlSession: session)
        #expect(calledProvider.capabilities.supportsVoiceList)
        for voice in ["voiceA", "voiceB"] {
            _ = try await calledProvider.synthesize(
                TTSSynthesisRequest(text: "你好", voice: voice, speed: 1.0, format: .wav, sampleRate: 8000))
        }

        let uncalledRule = LegadoHTTPTTSRule(
            id: 602,
            name: "UncalledLoginHelper",
            url: "https://tts.example.test/fixed?voice=nami_fixed&text={{speakText}}",
            loginUrl: loginHelper
        )
        #expect(!uncalledRule.supportsVoiceSelection)
        let uncalledProfile = TTSProviderProfile(
            name: "UncalledLoginHelper", kind: .httpTTS, endpoint: "https://tts.example.test", voice: "voiceA",
            synthesisOptions: TTSSynthesisOptions(speed: 1.0, format: .wav, sampleRate: 8000),
            voicePackConfig: TTSVoicePackConfig(origin: .legadoHTTPTTS, httpRule: uncalledRule, availableVoices: voices)
        )
        let uncalledProvider = HTTPTTSProvider(profile: uncalledProfile, secureStore: credentials, urlSession: session)
        #expect(!uncalledProvider.capabilities.supportsVoiceList)
        for voice in ["voiceA", "voiceB"] {
            _ = try await uncalledProvider.synthesize(
                TTSSynthesisRequest(text: "你好", voice: voice, speed: 1.0, format: .wav, sampleRate: 8000))
        }

        let urls = StubURLProtocol.capturedRequests().compactMap { $0.url?.absoluteString }
        #expect(urls.count == 4)
        #expect(urls[0].contains("voice=voiceA"))
        #expect(urls[1].contains("voice=voiceB"))
        #expect(urls[2].contains("voice=nami_fixed"))
        #expect(urls[3].contains("voice=nami_fixed"))
    }
}
