import Foundation
import Testing
@testable import mtsk

/// PR-27：配置层不再持有会话、不回落 `.shared`；由装配层绑定提交回调并立即应用当前完整快照。
@MainActor
struct TTSProfileStoreBindingTests {

    private struct FixtureFailure: Error {}

    @Test func storeDoesNotPublishUntilBoundAndBindingAppliesCurrentSnapshot() throws {
        guard let temp = TTSRefactorFixtures.TemporaryUserDefaults(prefix: "tts-pr27-bind") else {
            throw FixtureFailure()
        }
        defer { temp.cleanup() }
        let credentials = TTSRefactorFixtures.InMemoryCredentialStore()
        let consentStore = CloudTTSConsentStore(defaults: temp.defaults)
        let gate = TTSRefactorFixtures.makePremiumGate(unlocked: true, defaults: temp.defaults)
        temp.defaults.set(true, forKey: "com.mtsk.tts.system_voice_migrated.v1")
        temp.defaults.set(true, forKey: "com.mtsk.tts.legacy_speech_migrated.v1")
        let store = TTSProfileStore(
            defaults: temp.defaults,
            premiumGateProvider: { gate },
            secureStore: credentials,
            consentStore: consentStore,
            officialServiceConfiguredProvider: { false }
        )

        var snapshots: [TTSProfileStore.SessionSyncSnapshot] = []
        let system = try #require(store.profiles.first { $0.kind == .system })
        // 未绑定时只改内部状态，不发布、不回落任何会话单例。
        store.selectProfile(system)
        #expect(snapshots.isEmpty)

        // 装配层绑定一次后立即应用当前完整快照（最终有效配置 + 可用列表 + 强制刷新标记）。
        store.bindSessionSync { snapshots.append($0) }
        #expect(snapshots.count == 1)
        #expect(snapshots[0].profile.id == system.id)
        #expect(snapshots[0].availableProfiles == store.profiles)
        #expect(snapshots[0].forceReconfigure == false)

        // 绑定后每次变更仍只走这一条发布路径（选非官方内置预设：官方模型未配置时会按守卫早退）。
        let openAI = try #require(store.profiles.first { $0.kind == .openAICompatible && !$0.isOfficial })
        store.selectProfile(openAI)
        #expect(snapshots.count == 2)
        #expect(snapshots[1].profile.id == openAI.id)
        #expect(snapshots[1].availableProfiles == store.profiles)
        #expect(snapshots[0].profile.id != snapshots[1].profile.id)
    }

    @Test func pendingMigratedPlaybackRateIsDeliveredOnceWithInitialSnapshot() throws {
        guard let temp = TTSRefactorFixtures.TemporaryUserDefaults(prefix: "tts-pr27-rate") else {
            throw FixtureFailure()
        }
        defer { temp.cleanup() }
        let credentials = TTSRefactorFixtures.InMemoryCredentialStore()
        let consentStore = CloudTTSConsentStore(defaults: temp.defaults)
        temp.defaults.set(true, forKey: "com.mtsk.tts.system_voice_migrated.v1")
        temp.defaults.set(0.60, forKey: "tr_speechRate")
        let store = TTSProfileStore(
            defaults: temp.defaults,
            premiumGateProvider: { nil },
            secureStore: credentials,
            consentStore: consentStore,
            officialServiceConfiguredProvider: { false }
        )
        let expected = Float(ListeningSpeed.nearestPreset(to: 0.60 / 0.45))
        #expect(temp.defaults.float(forKey: TTSRefactorFixtures.playbackRateDefaultsKey) == expected)

        var snapshots: [TTSProfileStore.SessionSyncSnapshot] = []
        store.bindSessionSync { snapshots.append($0) }
        let first = try #require(snapshots.first)
        #expect(first.migratedPlaybackRate == expected)
        #expect(first.migratedPlaybackRateOverridesExisting == false)

        // 迁移倍速随首次快照交付一次，后续提交不再重复携带。
        let system = try #require(store.profiles.first { $0.kind == .system })
        store.selectProfile(system)
        let second = try #require(snapshots.last)
        #expect(snapshots.count == 2)
        #expect(second.migratedPlaybackRate == nil)
        #expect(second.migratedPlaybackRateOverridesExisting == false)
    }

    private func makeSession(
        temp: TTSRefactorFixtures.TemporaryUserDefaults,
        credentials: any SecureCredentialStoring,
        consentStore: CloudTTSConsentStore
    ) throws -> (ReadAloudSessionStore, TTSRefactorFixtures.TemporaryAudioCache) {
        let cache = TTSRefactorFixtures.makeTemporaryAudioCache()
        let quota = TTSRefactorFixtures.makeQuotaStore(defaults: temp.defaults, secureStore: credentials)
        let session = ReadAloudSessionStore(
            playbackController: RecordingPlaybackController(),
            playbackOwnership: PlaybackOwnership(notificationCenter: NotificationCenter()),
            officialGateway: OfficialReaderSpeechGateway(
                loadConfig: { throw OfficialReaderSpeechError.configurationUnavailable },
                loadAccess: { throw OfficialReaderSpeechError.accessUnavailable },
                send: { _ in throw URLError(.badURL) }
            ),
            audioCache: cache.cache,
            quotaStore: quota,
            premiumGateProvider: { nil },
            directorFeatureFlagProvider: { .disabled },
            providerFactory: { _ in ControlledTTSProvider() },
            officialServiceConfiguredProvider: { false },
            profilesProvider: { [TTSProviderProfile.defaultSystem] },
            secureStore: credentials,
            consentStore: consentStore
        )
        return (session, cache)
    }

    @Test func boundRealSessionAppliesStartupMigratedRateOnlyWhenCurrentRateIsNormal() throws {
        let defaults = UserDefaults.standard
        let rateKey = TTSRefactorFixtures.playbackRateDefaultsKey
        let previousRateObject = defaults.object(forKey: rateKey)
        defer {
            if let previousRateObject {
                defaults.set(previousRateObject, forKey: rateKey)
            } else {
                defaults.removeObject(forKey: rateKey)
            }
        }
        let expected = Float(ListeningSpeed.nearestPreset(to: 0.60 / 0.45))

        // 默认倍速 1.0 启动：绑定后采用迁移倍速。
        defaults.set(Float(1.0), forKey: rateKey)
        let temp1 = try #require(TTSRefactorFixtures.TemporaryUserDefaults(prefix: "tts-pr27-startup-normal"))
        defer { temp1.cleanup() }
        let credentials1 = TTSRefactorFixtures.InMemoryCredentialStore()
        let consent1 = CloudTTSConsentStore(defaults: temp1.defaults)
        temp1.defaults.set(true, forKey: "com.mtsk.tts.system_voice_migrated.v1")
        temp1.defaults.set(0.60, forKey: "tr_speechRate")
        let store1 = TTSProfileStore(
            defaults: temp1.defaults,
            premiumGateProvider: { nil },
            secureStore: credentials1,
            consentStore: consent1,
            officialServiceConfiguredProvider: { false }
        )
        let (session1, cache1) = try makeSession(temp: temp1, credentials: credentials1, consentStore: consent1)
        defer { session1.stop(); cache1.cleanup() }
        #expect(session1.playbackRate == 1.0)
        store1.bindSessionSync { [weak session1] snapshot in session1?.applyProfileSnapshot(snapshot) }
        #expect(session1.playbackRate == expected)

        // 非默认倍速 1.75 启动：迁移倍速不覆盖已有选择。
        defaults.set(Float(1.75), forKey: rateKey)
        let temp2 = try #require(TTSRefactorFixtures.TemporaryUserDefaults(prefix: "tts-pr27-startup-nondefault"))
        defer { temp2.cleanup() }
        let credentials2 = TTSRefactorFixtures.InMemoryCredentialStore()
        let consent2 = CloudTTSConsentStore(defaults: temp2.defaults)
        temp2.defaults.set(true, forKey: "com.mtsk.tts.system_voice_migrated.v1")
        temp2.defaults.set(0.60, forKey: "tr_speechRate")
        let store2 = TTSProfileStore(
            defaults: temp2.defaults,
            premiumGateProvider: { nil },
            secureStore: credentials2,
            consentStore: consent2,
            officialServiceConfiguredProvider: { false }
        )
        let (session2, cache2) = try makeSession(temp: temp2, credentials: credentials2, consentStore: consent2)
        defer { session2.stop(); cache2.cleanup() }
        #expect(session2.playbackRate == 1.75)
        store2.bindSessionSync { [weak session2] snapshot in session2?.applyProfileSnapshot(snapshot) }
        #expect(session2.playbackRate == 1.75)
    }

    @Test func boundRealSessionRestoreOverridesRateOnceAndDoesNotReapply() throws {
        let defaults = UserDefaults.standard
        let rateKey = TTSRefactorFixtures.playbackRateDefaultsKey
        let previousRateObject = defaults.object(forKey: rateKey)
        defer {
            if let previousRateObject {
                defaults.set(previousRateObject, forKey: rateKey)
            } else {
                defaults.removeObject(forKey: rateKey)
            }
        }
        defaults.set(Float(1.5), forKey: rateKey)
        let temp = try #require(TTSRefactorFixtures.TemporaryUserDefaults(prefix: "tts-pr27-restore"))
        defer { temp.cleanup() }
        let credentials = TTSRefactorFixtures.InMemoryCredentialStore()
        let consent = CloudTTSConsentStore(defaults: temp.defaults)
        temp.defaults.set(true, forKey: "com.mtsk.tts.system_voice_migrated.v1")
        temp.defaults.set(true, forKey: "com.mtsk.tts.legacy_speech_migrated.v1")
        let store = TTSProfileStore(
            defaults: temp.defaults,
            premiumGateProvider: { nil },
            secureStore: credentials,
            consentStore: consent,
            officialServiceConfiguredProvider: { false }
        )
        let (session, cache) = try makeSession(temp: temp, credentials: credentials, consentStore: consent)
        defer { session.stop(); cache.cleanup() }
        store.bindSessionSync { [weak session] snapshot in session?.applyProfileSnapshot(snapshot) }
        #expect(session.playbackRate == 1.5)

        // 备份恢复：按原策略无条件覆盖已有倍速，且只交付一次。
        temp.defaults.set(0.60, forKey: "tr_speechRate")
        store.restoreLegacySpeechSettings(keys: ["tr_speechRate"])
        let expected = Float(ListeningSpeed.nearestPreset(to: 0.60 / 0.45))
        #expect(session.playbackRate == expected)

        session.setPlaybackRate(1.0)
        let system = try #require(store.profiles.first { $0.kind == .system })
        store.selectProfile(system)
        #expect(session.playbackRate == 1.0)
    }
}
