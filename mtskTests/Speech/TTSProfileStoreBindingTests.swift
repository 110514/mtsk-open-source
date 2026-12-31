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

        // 绑定后每次变更仍只走这一条发布路径。
        let mimo = try #require(store.profiles.first { $0.kind == .mimo })
        store.selectProfile(mimo)
        #expect(snapshots.count == 2)
        #expect(snapshots[1].profile.id == mimo.id)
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
}
