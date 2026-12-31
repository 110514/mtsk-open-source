import Foundation
import Testing
@testable import mtsk
/// PR-18（R3a）：只新增断言。覆盖临时替读、写回全局配置、权益降级；官方不可用保留选择由既有 OfficialTTSFallbackTests 覆盖。
@Suite("PR-18 ReadAloudSessionStore recovery semantics", .serialized)
struct ReadAloudSessionRecoveryTests {
    private struct FixtureFailure: Error {}
    private final class ProviderScript: @unchecked Sendable {
        enum Mode: Sendable { case audio, synthesisFailure, premiumRequired }
        private let lock = NSLock(); private var stored: Mode
        init(_ mode: Mode) { stored = mode }
        var mode: Mode {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
    private actor SnapshotEntitlementClient: PremiumStoreClient {
        private var snapshots: [PremiumTransactionSnapshot] = []
        func set(_ next: [PremiumTransactionSnapshot]) { snapshots = next }
        func currentEntitlements() async -> [PremiumTransactionSnapshot] { snapshots }
        func loadProducts(ids: [String]) async throws -> [PremiumProductInfo] { [] }
        func sync() async throws {}
        func purchase(productID: String) async throws -> PremiumPurchaseOutcome { .cancelled }
        nonisolated func transactionUpdates() -> AsyncStream<PremiumTransactionDelivery> { AsyncStream { $0.finish() } }
    }
    @MainActor
    private final class Harness {
        let temp: TTSRefactorFixtures.TemporaryUserDefaults
        let cache: TTSRefactorFixtures.TemporaryAudioCache
        let controller = RecordingPlaybackController()
        let roleStore: SpeechRoleStore
        let provider: ControlledTTSProvider
        let source: ControlledChapterSource
        let session: ReadAloudSessionStore
        private let previousPrefetch: Bool
        init(profile: TTSProviderProfile, provider: ControlledTTSProvider,
             gate: PremiumGate? = nil, officialConfigured: Bool = false) throws {
            guard let temp = TTSRefactorFixtures.TemporaryUserDefaults(prefix: "tts-pr18-recovery") else {
                throw FixtureFailure()
            }
            let cache = TTSRefactorFixtures.makeTemporaryAudioCache()
            let roleStore = SpeechRoleStore(defaults: temp.defaults)
            let consent = CloudTTSConsentStore(defaults: temp.defaults)
            let credentials = TTSRefactorFixtures.InMemoryCredentialStore()
            let quota = TTSRefactorFixtures.makeQuotaStore(defaults: temp.defaults, secureStore: credentials)
            let resolvedGate = gate ?? TTSRefactorFixtures.makePremiumGate(unlocked: true, defaults: temp.defaults)
            consent.grant(for: profile)
            self.temp = temp
            self.cache = cache
            self.roleStore = roleStore
            self.provider = provider
            self.source = ControlledChapterSource(chapters: TTSRefactorFixtures.BookA.chapters)
            previousPrefetch = TTSProfileStore.shared.enablePrefetch
            TTSProfileStore.shared.enablePrefetch = false
            session = ReadAloudSessionStore(
                playbackController: controller,
                playbackOwnership: PlaybackOwnership(notificationCenter: NotificationCenter()),
                roleStore: roleStore,
                officialGateway: OfficialReaderSpeechGateway(
                    loadConfig: { throw OfficialReaderSpeechError.configurationUnavailable },
                    loadAccess: { throw OfficialReaderSpeechError.accessUnavailable },
                    send: { _ in throw URLError(.badURL) }
                ),
                audioCache: cache.cache, quotaStore: quota,
                premiumGateProvider: { resolvedGate },
                directorFeatureFlagProvider: { .disabled },
                providerFactory: { _ in provider },
                officialServiceConfiguredProvider: { officialConfigured },
                profilesProvider: { [profile, .defaultSystem] },
                secureStore: credentials, consentStore: consent
            )
        }
        func cleanup() {
            TTSProfileStore.shared.enablePrefetch = previousPrefetch
            cache.cleanup()
            temp.cleanup()
        }
    }
    private func makeAudioProfile() -> TTSProviderProfile {
        var profile = TTSProviderProfile.defaultOpenAI
        profile.name = "PR-18 音频语音"
        profile.voice = "pr18-voice"
        return profile
    }
    private func makeProvider(_ script: ProviderScript) -> ControlledTTSProvider {
        ControlledTTSProvider(kind: .openAICompatible, responder: { request in
            switch script.mode {
            case .audio:
                return .audio(TTSAudioArtifact(
                    audioData: TTSRefactorFixtures.silentWAVData(durationSeconds: 0.2),
                    format: request.format, duration: 0.2
                ))
            case .synthesisFailure:
                throw TTSServiceError.synthesisFailed("fixture synthesis failure")
            case .premiumRequired:
                throw PremiumRequiredError(feature: .customThirdPartyTTS)
            }
        })
    }
    @MainActor
    private func startSession(_ harness: Harness, chapterIndex: Int, profile: TTSProviderProfile) {
        let chapter = TTSRefactorFixtures.BookA.chapters[chapterIndex]
        harness.session.startFromSource(
            context: TTSRefactorFixtures.BookA.context, source: harness.source,
            startChapterIndex: chapterIndex, initialTitle: chapter.title, initialText: chapter.text,
            startUTF16Offset: nil, voiceProfile: profile, singleVoiceOnly: true
        )
    }
    @MainActor
    private func waitUntil(timeout: TimeInterval = 5.0, _ description: String,
                           condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        Issue.record("等待超时：\(description)")
    }
    @MainActor
    private func lastPlayedSource(_ controller: RecordingPlaybackController) -> RecordingPlaybackController.PlayedSource? {
        for event in controller.events.reversed() {
            if case .play(let source, _, _) = event { return source }
        }
        return nil
    }
    /// ① 临时替读：用户点“用系统语音”只作用于当前句；不写回全局配置，停止重开后不残留。
    @MainActor
    @Test func temporarySystemFallbackStaysInSessionAndClearsAfterStop() async throws {
        let script = ProviderScript(.synthesisFailure)
        let profile = makeAudioProfile()
        let harness = try Harness(profile: profile, provider: makeProvider(script))
        defer { harness.cleanup() }
        startSession(harness, chapterIndex: 2, profile: profile)
        await waitUntil("合成失败进入 failed") { harness.session.phase.isFailed }
        #expect(harness.session.failureCategory == .synthesis)
        let activeBefore = harness.session.activeProfile.id
        harness.controller.resetRecording()
        harness.session.retryFailedCueWithSystemVoice()
        #expect(harness.session.phase == .playing)
        #expect(harness.controller.isSystemSpeech)
        #expect(harness.session.currentSpeechProfile.kind == .system)
        #expect(harness.session.activeProfile.id == activeBefore)
        guard let lastSource = lastPlayedSource(harness.controller),
              case .system(let text, let voice, _, _) = lastSource else {
            Issue.record("临时替读应播放系统语音")
            return
        }
        #expect(!text.isEmpty)
        #expect(voice == "zh-CN")
        harness.session.stop()
        #expect(harness.session.phase == .idle)
        script.mode = .audio
        startSession(harness, chapterIndex: 2, profile: profile)
        await waitUntil("重开后走回合成音频") {
            harness.session.phase == .playing && !harness.controller.isSystemSpeech
        }
        #expect(harness.session.currentSpeechProfile.kind == .openAICompatible)
    }
    /// ① 临时替读范围：同段下一句继续替读；跨段后同一角色/音色组合再次非访问类失败自动再替读。
    @MainActor
    @Test func temporaryFallbackContinuesAndAutoFallsBackForSameRoleVoice() async throws {
        let script = ProviderScript(.synthesisFailure)
        let profile = makeAudioProfile()
        let harness = try Harness(profile: profile, provider: makeProvider(script))
        defer { harness.cleanup() }
        startSession(harness, chapterIndex: 1, profile: profile)
        await waitUntil("第一段合成失败") { harness.session.phase.isFailed }
        harness.session.retryFailedCueWithSystemVoice()
        #expect(harness.session.phase == .playing && harness.controller.isSystemSpeech)
        var finishes = 0
        while harness.session.currentSegmentIndex < 1 && finishes < 40 {
            harness.controller.emitFinished()
            finishes += 1
            await waitUntil("替读在段内继续出声") {
                harness.session.phase == .playing && harness.controller.isSystemSpeech
            }
        }
        #expect(harness.session.currentSegmentIndex == 1)
        #expect(harness.session.phase == .playing)
        #expect(harness.controller.isSystemSpeech)
        #expect(harness.session.currentSpeechProfile.kind == .system)
        #expect(harness.provider.synthesisCount == 2)
    }
    /// ① 边界：访问受限类失败（配额/权益）不得自动替读，只停在 failed 等用户选择。
    @MainActor
    @Test func accessRestrictedFailureDoesNotAutoFallback() async throws {
        let script = ProviderScript(.synthesisFailure)
        let profile = makeAudioProfile()
        let harness = try Harness(profile: profile, provider: makeProvider(script))
        defer { harness.cleanup() }
        startSession(harness, chapterIndex: 1, profile: profile)
        await waitUntil("第一段合成失败") { harness.session.phase.isFailed }
        harness.session.retryFailedCueWithSystemVoice()
        #expect(harness.controller.isSystemSpeech)
        script.mode = .premiumRequired
        var finishes = 0
        while harness.session.currentSegmentIndex < 1 && finishes < 40 && !harness.session.phase.isFailed {
            harness.controller.emitFinished()
            finishes += 1
            await waitUntil("推进到下一段的受限失败") {
                harness.session.phase.isFailed
                    || (harness.session.phase == .playing && harness.controller.isSystemSpeech)
            }
        }
        #expect(harness.session.currentSegmentIndex == 1)
        #expect(harness.session.phase.isFailed)
        #expect(harness.session.failureCategory == .premiumRequired)
        #expect(!harness.controller.isSystemSpeech)
        #expect(!harness.controller.isPlaying)
    }
    /// ② 写回全局配置：设置活动配置为系统语音、尝试写本书单音色，并从当前句继续播放。
    @MainActor
    @Test func systemVoiceContinueWritesBackGlobalProfileAndBookSingleVoice() async throws {
        let script = ProviderScript(.synthesisFailure)
        let profile = makeAudioProfile()
        let harness = try Harness(profile: profile, provider: makeProvider(script))
        defer { harness.cleanup() }
        startSession(harness, chapterIndex: 2, profile: profile)
        await waitUntil("合成失败进入 failed") { harness.session.phase.isFailed }
        let shared = TTSProfileStore.shared
        let originalID = shared.activeProfileID
        defer { shared.activeProfileID = originalID }
        let expectedFallback = SpeechAccessPolicy.systemFallbackProfile(in: shared.profiles)
        #expect(expectedFallback.kind == .system)
        shared.activeProfileID = shared.profiles.first(where: { $0.kind != .system })?.id ?? expectedFallback.id
        #expect(shared.activeProfileID != expectedFallback.id)
        harness.session.switchToSystemVoiceAndContinue()
        await waitUntil("写回后系统语音继续播放") {
            harness.session.phase == .playing && harness.controller.isSystemSpeech
        }
        #expect(shared.activeProfileID == expectedFallback.id)
        #expect(UserDefaults.standard.string(forKey: "com.mtsk.tts.active_profile_id.v2") == expectedFallback.id.uuidString)
        #expect(harness.session.activeProfile.id == expectedFallback.id)
        let book = harness.roleStore.configuration(for: TTSRefactorFixtures.BookA.bookID)
        #expect(book.listeningMode == .single)
        #expect(book.singleProfileID == expectedFallback.id)
    }
    /// ④ 权益降级（全局）：只回退活动配置到系统语音，不删除已保存的第三方配置与凭据。
    @MainActor
    @Test func downgradeRevertsLockedProfileWithoutDeletingSavedConfig() throws {
        let suite = "tts-pr18-downgrade-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = TTSRefactorFixtures.InMemoryCredentialStore()
        let consent = CloudTTSConsentStore(defaults: defaults)
        let custom = makeAudioProfile()
        #expect(custom.saveCredential("fixture-key", for: "apiKey", to: credentials))
        let seeded: [TTSProviderProfile] = [.defaultSystem, OfficialTTSConfig.profile, custom]
        defaults.set(try JSONEncoder().encode(seeded), forKey: "com.mtsk.tts.profiles.v2")
        defaults.set(custom.id.uuidString, forKey: "com.mtsk.tts.active_profile_id.v2")
        defaults.set(true, forKey: "com.mtsk.tts.system_voice_migrated.v1")
        defaults.set(true, forKey: "com.mtsk.tts.legacy_speech_migrated.v1")
        let gate = TTSRefactorFixtures.makePremiumGate(unlocked: false, defaults: defaults)
        let session = ReadAloudSessionStore(
            premiumGateProvider: { gate }, providerFactory: { _ in ControlledTTSProvider() },
            officialServiceConfiguredProvider: { false }, profilesProvider: { seeded },
            secureStore: credentials, consentStore: consent
        )
        let store = TTSProfileStore(
            defaults: defaults, premiumGateProvider: { gate },
            secureStore: credentials, consentStore: consent,
            officialServiceConfiguredProvider: { false }
        )
        store.bindSessionSync { [weak session] snapshot in session?.applyProfileSnapshot(snapshot) }
        #expect(store.activeProfileID == custom.id)
        #expect(store.revertLockedProfileAfterDowngrade())
        #expect(store.activeProfileID == TTSProviderProfile.defaultSystem.id)
        #expect(!store.revertLockedProfileAfterDowngrade())
        let retained = try #require(store.profiles.first(where: { $0.id == custom.id }))
        #expect(retained.loadCredential("apiKey", from: credentials) == "fixture-key")
        #expect(store.profiles.contains(where: { $0.isOfficial }))
    }
    /// ④ 权益降级（播放中）：第三方权限被收回时立即停止受限播放并归类为 premiumRequired，不自动替读。
    @MainActor
    @Test func downgradeDuringPlaybackStopsAndFlagsPremiumRequired() async throws {
        let suite = "tts-pr18-access-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: PremiumAvailability.entryVisibleKey)
        let client = SnapshotEntitlementClient()
        await client.set([PremiumTransactionSnapshot(productID: PremiumProduct.proLifetime.rawValue)])
        let entitlements = EntitlementStore(client: client, buildPolicy: .storeKit)
        await entitlements.refreshEntitlements()
        let gate = PremiumGate(entitlements: entitlements, defaults: defaults)
        #expect(gate.allows(.customThirdPartyTTS))
        let profile = makeAudioProfile()
        let harness = try Harness(profile: profile, provider: makeProvider(ProviderScript(.audio)), gate: gate)
        defer { harness.cleanup() }
        startSession(harness, chapterIndex: 2, profile: profile)
        await waitUntil("第三方配置起播") {
            harness.session.phase == .playing && !harness.controller.isSystemSpeech
        }
        await client.set([])
        await entitlements.refreshEntitlements()
        await waitUntil("权限收回后停止受限播放") { harness.session.phase.isFailed }
        #expect(harness.session.failureCategory == .premiumRequired)
        #expect(!harness.controller.isPlaying)
        #expect(harness.session.activeProfile.id == profile.id)
    }
}
