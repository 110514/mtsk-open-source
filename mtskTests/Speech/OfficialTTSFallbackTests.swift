import Foundation
import Testing
@testable import mtsk

@Suite("Official TTS unavailable fallback")
struct OfficialTTSFallbackTests {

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

    // MARK: - 1. TTSProfileStore Fallback Order & Preservation

    @MainActor
    @Test func unconfiguredOfficialFallsBackToUsableCustomBeforeSystemAndPreservesSavedOfficial() throws {
        let suite = "tts-fallback-custom-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let credentials = InMemoryCredentialStore()
        let consentStore = CloudTTSConsentStore(defaults: defaults)
        var customProfile = TTSProviderProfile.defaultMiMo
        customProfile.name = "自定义 MiMo"
        customProfile.isEnabled = true
        #expect(customProfile.saveCredential("custom-mimo-key", for: "apiKey", to: credentials))

        var savedOfficial = OfficialTTSConfig.profile
        savedOfficial.voice = "白桦"
        savedOfficial.synthesisOptions.speed = 1.25

        let seededProfiles: [TTSProviderProfile] = [
            .defaultSystem,
            savedOfficial,
            customProfile
        ]
        defaults.set(try JSONEncoder().encode(seededProfiles), forKey: "com.mtsk.tts.profiles.v2")
        defaults.set(OfficialTTSConfig.profileID.uuidString, forKey: "com.mtsk.tts.active_profile_id.v2")
        defaults.set(true, forKey: "com.mtsk.tts.system_voice_migrated.v1")
        defaults.set(true, forKey: "com.mtsk.tts.legacy_speech_migrated.v1")

        let session = ReadAloudSessionStore(
            providerFactory: { profile in TTSProviderFactory.makeProvider(for: profile, environment: .current) },
            officialServiceConfiguredProvider: { false },
            profilesProvider: { seededProfiles },
            secureStore: credentials,
            consentStore: consentStore
        )
        let store = TTSProfileStore(
            defaults: defaults,
            premiumGateProvider: { nil },
            secureStore: credentials,
            consentStore: consentStore,
            officialServiceConfiguredProvider: { false }
        )
        store.bindSessionSync { [weak session] snapshot in session?.applyProfileSnapshot(snapshot) }

        #expect(store.activeProfile.kind == .system)
        session.switchProfile(savedOfficial, availableProfiles: seededProfiles)
        #expect(session.activeProfile.kind == .system)

        consentStore.grant(for: customProfile)
        store.syncActiveProfileToSession()

        // 运行时自动回退到可用的已启用自定义模型，不调用官方模型
        #expect(store.activeProfile.id == customProfile.id)
        #expect(!store.activeProfile.isOfficial)
        #expect(session.activeProfile.id == customProfile.id)

        // 保留用户原有官方模型配置和持久化 activeProfileID 不被删除或覆盖
        #expect(store.activeProfileID == OfficialTTSConfig.profileID)
        #expect(defaults.string(forKey: "com.mtsk.tts.active_profile_id.v2") == OfficialTTSConfig.profileID.uuidString)
        let retainedOfficial = try #require(store.profiles.first(where: { $0.isOfficial }))
        #expect(retainedOfficial.voice == "白桦")
        #expect(abs(retainedOfficial.synthesisOptions.speed - 1.25) < 0.001)

        // 快捷朗读触发运行时切换后依然保留磁盘上的官方 activeProfileID
        store.selectQuickStartProfile(customProfile)
        #expect(store.activeProfile.id == customProfile.id)
        #expect(defaults.string(forKey: "com.mtsk.tts.active_profile_id.v2") == OfficialTTSConfig.profileID.uuidString)
    }

    @MainActor
    @Test func unconfiguredOfficialFallsBackToSystemWhenCustomIsDisabledOrUnconfigured() throws {
        let suite = "tts-fallback-system-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let credentials = InMemoryCredentialStore()
        var disabledCustom = TTSProviderProfile.defaultMiMo
        disabledCustom.isEnabled = false
        #expect(disabledCustom.saveCredential("disabled-key", for: "apiKey", to: credentials))

        // 启用但缺少 API Key 的自定义模型不可用
        let unconfiguredCustom = TTSProviderProfile.defaultOpenAI

        let seededProfiles: [TTSProviderProfile] = [
            .defaultSystem,
            OfficialTTSConfig.profile,
            disabledCustom,
            unconfiguredCustom
        ]
        defaults.set(try JSONEncoder().encode(seededProfiles), forKey: "com.mtsk.tts.profiles.v2")
        defaults.set(OfficialTTSConfig.profileID.uuidString, forKey: "com.mtsk.tts.active_profile_id.v2")
        defaults.set(true, forKey: "com.mtsk.tts.system_voice_migrated.v1")
        defaults.set(true, forKey: "com.mtsk.tts.legacy_speech_migrated.v1")

        let session = ReadAloudSessionStore(
            providerFactory: { profile in TTSProviderFactory.makeProvider(for: profile, environment: .current) },
            officialServiceConfiguredProvider: { false },
            profilesProvider: { seededProfiles },
            secureStore: credentials
        )
        let store = TTSProfileStore(
            defaults: defaults,
            premiumGateProvider: { nil },
            secureStore: credentials,
            officialServiceConfiguredProvider: { false }
        )
        store.bindSessionSync { [weak session] snapshot in session?.applyProfileSnapshot(snapshot) }

        #expect(store.activeProfile.kind == .system)
        #expect(session.activeProfile.kind == .system)
        // 原持久化官方选择未被覆盖删除
        #expect(store.activeProfileID == OfficialTTSConfig.profileID)
        #expect(store.profiles.contains(where: { $0.isOfficial }))
    }

    @MainActor
    @Test func configuredOfficialPreservesOfficialSelectionBehavior() throws {
        let suite = "tts-official-configured-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let credentials = InMemoryCredentialStore()
        let customProfile = TTSProviderProfile.defaultMiMo
        #expect(customProfile.saveCredential("custom-key", for: "apiKey", to: credentials))

        let seededProfiles: [TTSProviderProfile] = [
            .defaultSystem,
            OfficialTTSConfig.profile,
            customProfile
        ]
        defaults.set(try JSONEncoder().encode(seededProfiles), forKey: "com.mtsk.tts.profiles.v2")
        defaults.set(OfficialTTSConfig.profileID.uuidString, forKey: "com.mtsk.tts.active_profile_id.v2")
        defaults.set(true, forKey: "com.mtsk.tts.system_voice_migrated.v1")
        defaults.set(true, forKey: "com.mtsk.tts.legacy_speech_migrated.v1")

        let session = ReadAloudSessionStore(
            providerFactory: { profile in TTSProviderFactory.makeProvider(for: profile, environment: .current) },
            officialServiceConfiguredProvider: { true },
            profilesProvider: { seededProfiles },
            secureStore: credentials
        )
        let store = TTSProfileStore(
            defaults: defaults,
            premiumGateProvider: { nil },
            secureStore: credentials,
            officialServiceConfiguredProvider: { true }
        )
        store.bindSessionSync { [weak session] snapshot in session?.applyProfileSnapshot(snapshot) }

        #expect(store.activeProfile.isOfficial)
        #expect(session.activeProfile.isOfficial)
    }

    // MARK: - 2. QuickStart & Book-Level singleProfileID / castProfileID Fallback

    @MainActor
    @Test func quickStartAndBookRoleConfigurationFallbackWithoutMutatingSavedOfficialIDs() {
        let credentials = InMemoryCredentialStore()
        let custom = TTSProviderProfile.defaultMiMo
        #expect(custom.saveCredential("key-123", for: "apiKey", to: credentials))
        let profiles: [TTSProviderProfile] = [.defaultSystem, OfficialTTSConfig.profile, custom]

        var singleBook = SpeechRoleConfiguration()
        singleBook.listeningMode = .single
        singleBook.singleProfileID = OfficialTTSConfig.profileID
        singleBook.singleVoice = "茉莉"

        // 未配置官方服务 + 有已授权的自定义模型 -> 回退到自定义模型
        let resolvedSingleCustom = SpeechListeningQuickStart.readyProfile(
            for: singleBook,
            profiles: profiles,
            allowsMultiple: true,
            allowsCustomThirdParty: true,
            allowsOfficial: false,
            officialServiceConfigured: false,
            secureStore: credentials,
            isConsentGranted: { _ in true }
        )
        #expect(resolvedSingleCustom?.id == custom.id)
        #expect(singleBook.singleProfileID == OfficialTTSConfig.profileID)
        #expect(singleBook.singleVoice == "茉莉")

        // 未配置官方服务 + 自定义模型未授权云端发送 -> 自动回退到系统语音
        let resolvedSingleSystem = SpeechListeningQuickStart.readyProfile(
            for: singleBook,
            profiles: profiles,
            allowsMultiple: true,
            allowsCustomThirdParty: true,
            allowsOfficial: false,
            officialServiceConfigured: false,
            secureStore: credentials,
            isConsentGranted: { $0.kind == .system }
        )
        #expect(resolvedSingleSystem?.kind == .system)

        // 多人配音持久化了 castProfileID = 官方模型 -> 未配置官方服务时回退到自定义模型 > 系统语音
        var castBook = SpeechRoleConfiguration()
        castBook.listeningMode = .multiple
        castBook.castProfileID = OfficialTTSConfig.profileID
        let officialRole = SpeechRole(name: "主角", profileID: OfficialTTSConfig.profileID, voice: "白桦")
        castBook.roles = [officialRole]

        let resolvedCastQuickStart = SpeechListeningQuickStart.readyProfile(
            for: castBook,
            profiles: profiles,
            allowsMultiple: true,
            allowsCustomThirdParty: true,
            allowsOfficial: false,
            officialServiceConfigured: false,
            secureStore: credentials,
            isConsentGranted: { _ in true }
        )
        #expect(resolvedCastQuickStart?.id == custom.id)
        #expect(castBook.castProfileID == OfficialTTSConfig.profileID)

        // SpeechRoleConfiguration 角色解析：即使 role.profileID 指向官方模型，也回退到自定义/系统且不返回官方模型
        let resolvedRoleCustom = castBook.profile(
            for: officialRole.id,
            profiles: profiles,
            fallback: OfficialTTSConfig.profile,
            officialServiceConfigured: false,
            allowsCustomThirdParty: true,
            secureStore: credentials
        )
        #expect(resolvedRoleCustom?.id == custom.id)

        let resolvedRoleSystem = castBook.profile(
            for: officialRole.id,
            profiles: [.defaultSystem, OfficialTTSConfig.profile],
            fallback: OfficialTTSConfig.profile,
            officialServiceConfigured: false,
            allowsCustomThirdParty: true,
            secureStore: credentials
        )
        #expect(resolvedRoleSystem?.kind == .system)

        // 已配置官方服务时，原有官方模型选择行为保持不变
        let resolvedOfficialWhenConfigured = SpeechListeningQuickStart.readyProfile(
            for: singleBook,
            profiles: profiles,
            allowsMultiple: true,
            allowsCustomThirdParty: true,
            allowsOfficial: true,
            officialServiceConfigured: true,
            secureStore: credentials,
            isConsentGranted: { _ in true }
        )
        #expect(resolvedOfficialWhenConfigured?.isOfficial == true)
    }

    // MARK: - 3. Role AI Settings & Analyzer Fallback

    @Test func roleAISettingsAndAnalyzerAvoidUnavailableOfficialGateway() async throws {
        // 仅保存了官方偏好、未配置自定义 AI
        var officialOnly = SpeechRoleAISettings(endpoint: "", model: "", useOfficialGateway: true)
        officialOnly.consentFingerprint = SpeechRoleAISettings.officialFingerprint

        #expect(officialOnly.prefersOfficialGateway)
        #expect(!officialOnly.effectiveUsesOfficialGateway(officialServiceConfigured: false))
        #expect(!officialOnly.effectiveIsConfigured(officialServiceConfigured: false))
        #expect(officialOnly.effectiveUsesOfficialGateway(officialServiceConfigured: true))
        #expect(officialOnly.effectiveIsConfigured(officialServiceConfigured: true))

        // 识别方式回落顺序：无自定义 AI 时回落 .local
        #expect(SpeechRoleAISettings.resolvedRecognition(
            requested: .official,
            settings: officialOnly,
            officialServiceConfigured: false
        ) == .local)
        #expect(SpeechRoleAISettings.resolvedRecognition(
            requested: nil,
            settings: officialOnly,
            officialServiceConfigured: false
        ) == .local)
        #expect(SpeechRoleAISettings.resolvedRecognition(
            requested: nil,
            settings: officialOnly,
            officialServiceConfigured: true
        ) == .official)

        // 若已配置自定义 AI，则优先回落 .custom，且保留原 useOfficialGateway 字段不被改写
        var withCustom = SpeechRoleAISettings(
            endpoint: "https://llm.example.com/v1/chat/completions",
            model: "gpt-4o-mini",
            useOfficialGateway: true
        )
        withCustom.consentFingerprint = withCustom.customFingerprint
        #expect(!withCustom.effectiveUsesOfficialGateway(officialServiceConfigured: false))
        #expect(withCustom.effectiveIsConfigured(officialServiceConfigured: false))
        #expect(withCustom.useOfficialGateway == true)
        #expect(SpeechRoleAISettings.resolvedRecognition(
            requested: .official,
            settings: withCustom,
            officialServiceConfigured: false
        ) == .custom)

        // 未配置官方服务时，Analyzer 绝不请求不可用的官方网关，也不会报错卡死
        let failingGateway = OfficialReaderSpeechGateway(
            loadConfig: {
                Issue.record("Unavailable official gateway must not be queried")
                throw OfficialReaderSpeechError.configurationUnavailable
            },
            loadAccess: {
                Issue.record("Unavailable official access must not be queried")
                throw OfficialReaderSpeechError.accessUnavailable
            },
            send: { _ in
                Issue.record("Unavailable official transport must not send requests")
                throw URLError(.badURL)
            }
        )
        let line = SpeechDialogue(id: 0, range: NSRange(location: 0, length: 4), text: "你好世界")
        let suggestions = try await SpeechRoleAIAnalyzer.suggest(
            text: "「你好世界」",
            dialogues: [line],
            settings: officialOnly,
            apiKey: "",
            gateway: failingGateway,
            officialServiceConfigured: false
        )
        #expect(suggestions.isEmpty)

        let characters = try await SpeechRoleAIAnalyzer.bookCharacters(
            text: "张三笑道：「你好世界。」",
            known: [],
            voices: [],
            settings: officialOnly,
            apiKey: "",
            gateway: failingGateway,
            officialServiceConfigured: false
        )
        #expect(characters.isEmpty)

        let voiceProposals = try await SpeechRoleAIAnalyzer.recommendVoices(
            text: "张三笑道：「你好世界。」",
            roles: [SpeechRole(name: "张三", automaticKey: "张三")],
            settings: officialOnly,
            gateway: failingGateway,
            officialServiceConfigured: false
        )
        #expect(voiceProposals.isEmpty)
    }

    @Test func coordinatorFallsBackToSystemWhenOfficialServiceUnavailable() async throws {
        let failingGateway = OfficialReaderSpeechGateway(
            loadConfig: {
                Issue.record("Coordinator must not query official gateway when service is unconfigured")
                throw OfficialReaderSpeechError.configurationUnavailable
            },
            loadAccess: { throw OfficialReaderSpeechError.accessUnavailable },
            send: { _ in throw URLError(.badURL) }
        )
        let coordinator = ReadAloudCoordinator(
            officialGateway: failingGateway,
            providerFactory: { profile in TTSProviderFactory.makeProvider(for: profile, environment: .current) },
            officialServiceConfiguredProvider: { false }
        )
        let segment = SpeechSegment(
            id: "seg-1",
            chapterID: "ch-1",
            sourceParagraphIndex: 0,
            sourceUTF16Range: NSRange(location: 0, length: 4),
            text: "测试朗读"
        )
        let output = try await coordinator.loadPlayableAudio(
            for: segment,
            profile: OfficialTTSConfig.profile,
            provider: OfficialCloudTTSProvider(profile: OfficialTTSConfig.profile, gateway: failingGateway),
            sessionGeneration: 1
        )
        if case .system(let text, let voiceID, _, _) = output {
            #expect(text == "测试朗读")
            #expect(voiceID == "zh-CN")
        } else {
            Issue.record("Expected system synthesis fallback when official service is unavailable")
        }
    }

    @MainActor
    @Test func ttsProfileStoreInitDoesNotReenterSessionProfilesProvider() throws {
        let suite = "tts-init-no-reentry-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let credentials = InMemoryCredentialStore()
        var profilesProviderInvoked = false
        let session = ReadAloudSessionStore(
            providerFactory: { profile in TTSProviderFactory.makeProvider(for: profile, environment: .current) },
            officialServiceConfiguredProvider: { false },
            profilesProvider: {
                profilesProviderInvoked = true
                return [.defaultSystem]
            },
            secureStore: credentials
        )
        let store = TTSProfileStore(
            defaults: defaults,
            premiumGateProvider: { nil },
            secureStore: credentials,
            officialServiceConfiguredProvider: { false }
        )
        store.bindSessionSync { [weak session] snapshot in session?.applyProfileSnapshot(snapshot) }

        #expect(!profilesProviderInvoked)
        #expect(store.activeProfile.kind == .system)
        #expect(session.activeProfile.kind == .system)
    }
}
