import Combine
import Foundation
import Testing
@testable import mtsk

/// PR-23（C01–C03 观测基线）：只加观测测试，不改生产代码。
/// 分开统计设置保存 / 本书角色通知 / 配置提交 / `switchProfile` 调用 / 实际播放各几次，
/// 并实测「设置页保存 + 导演策略刷新」与「用系统语音继续」两条路径是否重复切换、重复出声。
/// 口径：暂停态每次 `switchProfile` 恰好取一次 provider；重置 = `.resetPlayback`；实际播放 = `.play`（被取消的在途合成不计）。
@Suite("PR-23 配置提交与角色切换观测", .serialized)
struct TTSConfigCommitObservationTests {

    private struct FixtureFailure: Error {}

    private final class FactoryLog: @unchecked Sendable {
        private let lock = NSLock()
        private var countValue = 0
        func record() { lock.withLock { countValue += 1 } }
        var count: Int { lock.withLock { countValue } }
        func reset() { lock.withLock { countValue = 0 } }
    }

    private final class RoleNoticeLog: @unchecked Sendable {
        private let lock = NSLock()
        private var bookIDs: [String] = []
        func record(_ bookID: String) { lock.withLock { bookIDs.append(bookID) } }
        var all: [String] { lock.withLock { bookIDs } }
    }

    @MainActor
    private final class StoreBox { weak var store: TTSProfileStore? }

    @MainActor
    private final class Harness {
        let temp: TTSRefactorFixtures.TemporaryUserDefaults
        let cache: TTSRefactorFixtures.TemporaryAudioCache
        let controller: RecordingPlaybackController
        let roleStore: SpeechRoleStore
        let credentials: TTSRefactorFixtures.InMemoryCredentialStore
        let providerLog: FactoryLog
        let audioProvider: ControlledTTSProvider
        let systemProvider: ControlledTTSProvider
        let source: ControlledChapterSource
        let session: ReadAloudSessionStore
        let store: TTSProfileStore
        let audioA: TTSProviderProfile
        let audioB: TTSProviderProfile
        let roleNotices: RoleNoticeLog
        private var roleSubscription: AnyCancellable?
        private let previousPrefetch: Bool
        init() throws {
            guard let temp = TTSRefactorFixtures.TemporaryUserDefaults(prefix: "tts-pr23-config") else {
                throw FixtureFailure()
            }
            let cache = TTSRefactorFixtures.makeTemporaryAudioCache()
            let credentials = TTSRefactorFixtures.InMemoryCredentialStore()
            let roleStore = SpeechRoleStore(defaults: temp.defaults)
            let consentStore = CloudTTSConsentStore(defaults: temp.defaults)
            let quota = TTSRefactorFixtures.makeQuotaStore(defaults: temp.defaults, secureStore: credentials)
            let gate = TTSRefactorFixtures.makePremiumGate(unlocked: true, defaults: temp.defaults)

            var audioA = TTSProviderProfile.defaultOpenAI
            audioA.name = "PR-23 音频 A"
            var audioB = TTSProviderProfile.defaultMiniMax
            audioB.name = "PR-23 音频 B"
            TTSRefactorFixtures.fillRequiredCredentials(for: audioA, value: "fixture-key-a", in: credentials)
            TTSRefactorFixtures.fillRequiredCredentials(for: audioB, value: "fixture-key-b", in: credentials)
            consentStore.grant(for: audioA)
            consentStore.grant(for: audioB)
            let seeded: [TTSProviderProfile] = [.defaultSystem, audioA, audioB]
            temp.defaults.set(try JSONEncoder().encode(seeded), forKey: "com.mtsk.tts.profiles.v2")
            temp.defaults.set(audioA.id.uuidString, forKey: "com.mtsk.tts.active_profile_id.v2")
            temp.defaults.set(true, forKey: "com.mtsk.tts.system_voice_migrated.v1")
            temp.defaults.set(true, forKey: "com.mtsk.tts.legacy_speech_migrated.v1")

            let audio = TTSAudioArtifact(audioData: TTSRefactorFixtures.silentWAVData(durationSeconds: 0.2), format: .mp3, duration: 0.2)
            let audioProvider = ControlledTTSProvider(kind: .openAICompatible, responder: { _ in .audio(audio) })
            let systemProvider = ControlledTTSProvider(kind: .system, responder: { request in
                .system(text: request.text, voiceIdentifier: request.voice ?? "zh-CN", speed: 1.0, pitch: 1.0)
            })
            let providerLog = FactoryLog()
            let roleNotices = RoleNoticeLog()
            let storeBox = StoreBox()
            let controller = RecordingPlaybackController()
            let source = ControlledChapterSource(chapters: TTSRefactorFixtures.BookA.chapters)
            let session = ReadAloudSessionStore(
                playbackController: controller,
                playbackOwnership: PlaybackOwnership(notificationCenter: NotificationCenter()),
                roleStore: roleStore,
                officialGateway: OfficialReaderSpeechGateway(
                    loadConfig: { throw OfficialReaderSpeechError.configurationUnavailable },
                    loadAccess: { throw OfficialReaderSpeechError.accessUnavailable },
                    send: { _ in throw URLError(.badURL) }),
                audioCache: cache.cache,
                quotaStore: quota,
                premiumGateProvider: { gate },
                directorFeatureFlagProvider: { .disabled },
                providerFactory: { profile in providerLog.record(); return profile.kind == .system ? systemProvider : audioProvider },
                officialServiceConfiguredProvider: { false },
                profilesProvider: { storeBox.store?.profiles ?? seeded },
                secureStore: credentials,
                consentStore: consentStore
            )
            let store = TTSProfileStore(
                defaults: temp.defaults,
                premiumGateProvider: { gate },
                secureStore: credentials,
                consentStore: consentStore,
                officialServiceConfiguredProvider: { false }
            )
            storeBox.store = store
            store.bindSessionSync { [weak session] snapshot in session?.applyProfileSnapshot(snapshot) }
            let previousPrefetch = TTSProfileStore.shared.enablePrefetch
            TTSProfileStore.shared.enablePrefetch = false

            self.temp = temp
            self.cache = cache
            self.controller = controller
            self.roleStore = roleStore
            self.credentials = credentials
            self.providerLog = providerLog
            self.audioProvider = audioProvider
            self.systemProvider = systemProvider
            self.source = source
            self.session = session
            self.store = store
            self.audioA = audioA
            self.audioB = audioB
            self.roleNotices = roleNotices
            self.previousPrefetch = previousPrefetch
            self.roleSubscription = roleStore.changes.sink { [roleNotices] bookID in roleNotices.record(bookID) }
        }

        /// 以音频配置 A 播放末章（单段单句，不触发正文/音频预取），进入 `.playing` 后清零记录。
        func startPlayingAudioA() async {
            let chapter = TTSRefactorFixtures.BookA.chapters[2]
            session.startFromSource(
                context: TTSRefactorFixtures.BookA.context, source: source, startChapterIndex: 2,
                initialTitle: chapter.title, initialText: chapter.text,
                voiceProfile: audioA, singleVoiceOnly: true)
            await waitUntil("音频 A 进入播放") { self.session.phase == .playing }
            clearRecordings()
        }

        func clearRecordings() {
            controller.resetRecording(); providerLog.reset()
            audioProvider.resetRecordings(); systemProvider.resetRecordings()
        }

        func waitUntil(_ description: String, timeout: TimeInterval = 5.0, _ condition: @escaping @MainActor () -> Bool) async {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            Issue.record("等待超时：\(description)")
        }

        var resetCount: Int { controller.events.filter { $0 == .resetPlayback }.count }

        var playedSources: [RecordingPlaybackController.PlayedSource] {
            controller.events.compactMap { event in
                if case .play(let source, _, _) = event { return source }
                return nil
            }
        }

        var playCount: Int { playedSources.count }

        var systemPlayCount: Int {
            playedSources.filter { source in
                if case .system = source { return true }
                return false
            }.count
        }

        func cleanup() { TTSProfileStore.shared.enablePrefetch = previousPrefetch; cache.cleanup(); temp.cleanup() }
    }

    @MainActor
    @Test func selectingSameActiveProfileDedupsToSingleSwitchWithoutReplay() async throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        await harness.startPlayingAudioA()
        harness.session.pause(); harness.clearRecordings()
        harness.store.selectProfile(harness.audioA)
        #expect(harness.session.activeProfile.id == harness.audioA.id)
        #expect(harness.providerLog.count == 1) // 1 次 switchProfile（同值去重分支仍同步 provider）
        #expect(harness.resetCount == 0)
        #expect(harness.playCount == 0)
        #expect(harness.roleNotices.all.isEmpty)
        harness.session.stop()
    }

    @MainActor
    @Test func selectingDifferentProfilePausedSwitchesOnceAndPlaysOnceOnResume() async throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        await harness.startPlayingAudioA()
        harness.session.pause(); harness.clearRecordings()
        harness.store.selectProfile(harness.audioB)
        #expect(harness.session.activeProfile.id == harness.audioB.id)
        #expect(harness.providerLog.count == 1) // 1 次完整 switchProfile；暂停态不触发起播
        #expect(harness.resetCount == 1)
        #expect(harness.playCount == 0)
        #expect(harness.session.phase == .paused)
        harness.session.resume()
        await harness.waitUntil("暂停切配置后恢复起播") { harness.playCount == 1 && harness.session.phase == .playing }
        #expect(harness.resetCount == 1)
        #expect(harness.playCount == 1)
        #expect(harness.providerLog.count == 2) // 1 次 switchProfile + 1 次起播取 provider
        #expect(harness.roleNotices.all.isEmpty)
        harness.session.stop()
    }

    @MainActor
    @Test func settingsDraftCommitPausedForcesSingleSwitchAndSinglePlaybackOnResume() async throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        await harness.startPlayingAudioA()
        harness.session.pause(); harness.clearRecordings()
        try harness.store.commitSettingsDraft(TTSProfileStore.SettingsDraft(
            kind: .openAICompatible,
            endpoint: harness.audioA.endpoint,
            model: "tts-1-observed",
            voice: harness.audioA.voice,
            credentials: ["apiKey": "fixture-observed-key"]
        ), secureStore: harness.credentials)
        #expect(harness.store.activeProfile.model == "tts-1-observed")
        #expect(harness.providerLog.count == 1) // 1 次配置提交 → 1 次强制 switchProfile
        #expect(harness.resetCount == 1)
        #expect(harness.playCount == 0)
        #expect(harness.roleNotices.all.isEmpty)
        harness.session.resume()
        await harness.waitUntil("设置保存后恢复起播") { harness.playCount == 1 && harness.session.phase == .playing }
        #expect(harness.resetCount == 1)
        #expect(harness.playCount == 1)
        harness.session.stop()
    }

    @MainActor
    @Test func settingsSaveWithDirectorPolicyChangePublishesFinalSnapshotOnce() async throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        await harness.startPlayingAudioA()
        // PR-25 提交边界：配置提交先不发布，等播放偏好/导演策略一并提交结束后只发布最终快照一次。
        let snapshot = try harness.store.commitSettingsDraft(TTSProfileStore.SettingsDraft(
            kind: .openAICompatible,
            endpoint: harness.audioA.endpoint,
            model: "tts-1-observed-policy",
            voice: harness.audioA.voice,
            credentials: ["apiKey": "fixture-observed-key"]
        ), secureStore: harness.credentials, publishSessionSync: false)
        #expect(harness.resetCount == 0) // 提交完成前不发布中间切换
        #expect(harness.playCount == 0)
        // 模拟 commitPlaybackPreferences：导演策略变化只更新标记，不再自行强制切换。
        let policyChanged = true
        if policyChanged, !harness.session.segments.isEmpty, harness.session.phase != .idle {
            // 装配层在完整提交结束后用最终快照（含强制刷新标记）与最终倍速统一应用一次。
            harness.session.applySettingsCommit(snapshot, playbackRate: 1.0)
        }
        #expect(harness.resetCount == 1)
        #expect(harness.playCount == 0); #expect(harness.session.phase == .preparing)
        await harness.waitUntil("仅最终代际起播") { harness.playCount >= 1 && harness.session.phase == .playing }
        #expect(harness.playCount == 1)
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(harness.playCount == 1)
        #expect(harness.roleNotices.all.isEmpty)
        harness.session.stop()
    }

    @MainActor
    @Test func systemVoiceContinuePathCountsOneRoleNoticeOneSwitchTwoResetsOnePlayback() async throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        await harness.startPlayingAudioA()
        harness.clearRecordings()
        let system = try #require(harness.store.profiles.first { $0.kind == .system })
        // 生产 switchToSystemVoiceAndContinue() 硬编码 TTSProfileStore.shared，测试用注入实例按同顺序重放：
        // ① 角色改单音色系统语音（通知 1 次）→ ② selectProfile 静默写回全局配置（不发布同步）
        // → ③ 目标会话自己显式强制 switchProfile 一次 → ④ resume()。
        try harness.roleStore.selectSingleVoice(system, for: TTSRefactorFixtures.BookA.bookID)
        harness.store.selectProfile(system, publishSessionSync: false)
        harness.session.switchProfile(system, forceReconfigure: true)
        if harness.session.phase != .playing { harness.session.resume() }
        // 同步返回时：角色通知 1 次；2 次重置（角色刷新 1 + 单次强制切换 1）；尚无真实起播。
        #expect(harness.roleNotices.all == [TTSRefactorFixtures.BookA.bookID])
        #expect(harness.resetCount == 2)
        #expect(harness.playCount == 0)
        #expect(harness.session.phase == .preparing)
        await harness.waitUntil("最终由系统语音起播") { harness.playCount >= 1 && harness.session.phase == .playing }
        #expect(harness.playCount == 1)
        #expect(harness.systemPlayCount == 1)
        #expect(harness.session.activeProfile.kind == .system)
        #expect(harness.store.activeProfileID == system.id)
        let saved = harness.roleStore.configuration(for: TTSRefactorFixtures.BookA.bookID)
        #expect(saved.singleProfileID == system.id)
        #expect(saved.listeningMode == .single)
        harness.session.stop()
    }

    private final class FailingCredentialStore: SecureCredentialStoring, @unchecked Sendable {
        func data(for account: String) -> Data? { nil }
        func save(_ data: Data, for account: String, accessibility: SecureCredentialAccessibility) -> Bool { false }
        func remove(account: String) -> Bool { false }
    }

    @MainActor
    @Test func credentialWriteFailureDoesNotPublishProfileOrSwitch() async throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        await harness.startPlayingAudioA()
        harness.session.pause(); harness.clearRecordings()
        let beforeID = harness.store.activeProfileID
        let beforeModel = harness.store.activeProfile.model
        let beforeProfiles = harness.store.profiles

        #expect(throws: TTSProfileStore.SettingsCommitError.self) {
            try harness.store.commitSettingsDraft(TTSProfileStore.SettingsDraft(
                kind: .openAICompatible,
                endpoint: harness.audioA.endpoint,
                model: "tts-should-not-apply",
                voice: harness.audioA.voice,
                credentials: ["apiKey": "fixture-failing-key"]
            ), secureStore: FailingCredentialStore())
        }
        #expect(harness.store.activeProfileID == beforeID)
        #expect(harness.store.activeProfile.model == beforeModel)
        #expect(harness.store.profiles == beforeProfiles)
        #expect(harness.providerLog.count == 0)
        #expect(harness.resetCount == 0)
        #expect(harness.playCount == 0)
        #expect(harness.session.phase == .paused)
        harness.session.stop()
    }

    @MainActor
    @Test func settingsCommitBoundaryPublishesFinalSnapshotAndAvailableProfilesOnce() async throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        await harness.startPlayingAudioA()
        harness.clearRecordings()
        let beforeID = harness.store.activeProfileID
        let snapshot = try harness.store.commitSettingsDraft(TTSProfileStore.SettingsDraft(
            kind: .openAICompatible,
            endpoint: harness.audioA.endpoint,
            model: "tts-1-boundary",
            voice: harness.audioA.voice,
            credentials: ["apiKey": "fixture-boundary-key"]
        ), secureStore: harness.credentials, publishSessionSync: false)

        #expect(snapshot.forceReconfigure)
        #expect(snapshot.profile.id == beforeID)
        #expect(snapshot.profile.model == "tts-1-boundary")
        #expect(snapshot.availableProfiles == harness.store.profiles)
        #expect(snapshot.availableProfiles.contains { $0.id == snapshot.profile.id && $0.model == "tts-1-boundary" })
        // 完整提交结束前不发布任何中间切换。
        #expect(harness.providerLog.count == 0)
        #expect(harness.resetCount == 0)
        #expect(harness.playCount == 0)

        harness.store.applySessionSyncSnapshot(snapshot)
        #expect(harness.resetCount == 1)
        #expect(harness.playCount == 0)
        await harness.waitUntil("边界发布后最终起播") { harness.playCount == 1 && harness.session.phase == .playing }
        #expect(harness.playCount == 1)
        #expect(harness.providerLog.count >= 1)
        harness.session.stop()
    }

    @MainActor
    private func startSystemPlayback(_ harness: Harness) async throws {
        let chapter = TTSRefactorFixtures.BookA.chapters[2]
        harness.session.startFromSource(
            context: TTSRefactorFixtures.BookA.context,
            source: harness.source,
            startChapterIndex: 2,
            initialTitle: chapter.title,
            initialText: chapter.text,
            voiceProfile: .defaultSystem,
            singleVoiceOnly: true
        )
        await harness.waitUntil("系统语音起播") { harness.session.phase == .playing }
        #expect(harness.systemPlayCount == 1)
    }

    @MainActor
    @Test func savingConfigAndRateTogetherWhileSystemVoicePlayingDoesNotReplayOldSystemVoice() async throws {
        let defaults = UserDefaults.standard
        let rateKey = TTSRefactorFixtures.playbackRateDefaultsKey
        let previousRateObject = defaults.object(forKey: rateKey)
        defaults.set(Float(1.0), forKey: rateKey)
        defer {
            if let previousRateObject {
                defaults.set(previousRateObject, forKey: rateKey)
            } else {
                defaults.removeObject(forKey: rateKey)
            }
        }
        let harness = try Harness()
        defer { harness.cleanup() }
        try await startSystemPlayback(harness)
        let rangeBefore = try #require(harness.session.currentCue?.sourceUTF16Range)
        harness.clearRecordings()

        let snapshot = try harness.store.commitSettingsDraft(TTSProfileStore.SettingsDraft(
            kind: .openAICompatible,
            endpoint: harness.audioA.endpoint,
            model: "tts-1-voice-save",
            voice: harness.audioA.voice,
            credentials: ["apiKey": "fixture-voice-save-key"]
        ), secureStore: harness.credentials, publishSessionSync: false)
        // 一次保存同时改配置与倍速：倍速与最终快照协调应用，同步阶段不重建/起播旧系统语音。
        harness.session.applySettingsCommit(snapshot, playbackRate: 1.5)

        #expect(harness.session.playbackRate == 1.5)
        #expect(harness.resetCount == 1)
        #expect(harness.playCount == 0)
        #expect(harness.systemPlayCount == 0)
        #expect(harness.session.currentCue?.sourceUTF16Range == rangeBefore)
        await harness.waitUntil("最终配置起播") { harness.playCount >= 1 && harness.session.phase == .playing }
        #expect(harness.playCount == 1)
        #expect(harness.systemPlayCount == 0)
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(harness.playCount == 1)
        #expect(harness.session.currentCue?.sourceUTF16Range == rangeBefore)
        harness.session.stop()
    }

    @MainActor
    @Test func savingConfigAndRateTogetherWhileSystemVoicePausedStaysSilent() async throws {
        let defaults = UserDefaults.standard
        let rateKey = TTSRefactorFixtures.playbackRateDefaultsKey
        let previousRateObject = defaults.object(forKey: rateKey)
        defaults.set(Float(1.0), forKey: rateKey)
        defer {
            if let previousRateObject {
                defaults.set(previousRateObject, forKey: rateKey)
            } else {
                defaults.removeObject(forKey: rateKey)
            }
        }
        let harness = try Harness()
        defer { harness.cleanup() }
        try await startSystemPlayback(harness)
        harness.session.pause()
        let rangeBefore = try #require(harness.session.currentCue?.sourceUTF16Range)
        harness.clearRecordings()

        let snapshot = try harness.store.commitSettingsDraft(TTSProfileStore.SettingsDraft(
            kind: .openAICompatible,
            endpoint: harness.audioA.endpoint,
            model: "tts-1-voice-save-paused",
            voice: harness.audioA.voice,
            credentials: ["apiKey": "fixture-voice-save-paused-key"]
        ), secureStore: harness.credentials, publishSessionSync: false)
        harness.session.applySettingsCommit(snapshot, playbackRate: 1.75)

        #expect(harness.session.playbackRate == 1.75)
        #expect(harness.resetCount == 1)
        #expect(harness.playCount == 0)
        #expect(harness.systemPlayCount == 0)
        #expect(harness.session.phase == .paused)
        #expect(harness.session.currentCue?.sourceUTF16Range == rangeBefore)
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(harness.playCount == 0)
        #expect(harness.systemPlayCount == 0)
        #expect(harness.session.phase == .paused)
        harness.session.stop()
    }

    @MainActor
    @Test func silentProfileWriteBackLeavesSwitchToTargetSessionOnce() async throws {
        let harness = try Harness()
        defer { harness.cleanup() }
        await harness.startPlayingAudioA()
        harness.session.pause(); harness.clearRecordings()
        let system = try #require(harness.store.profiles.first { $0.kind == .system })

        // 静默写回全局活动配置：不触发观察器发布、不切换当前会话。
        harness.store.selectProfile(system, publishSessionSync: false)
        #expect(harness.store.activeProfileID == system.id)
        #expect(harness.providerLog.count == 0)
        #expect(harness.resetCount == 0)
        #expect(harness.session.activeProfile.id == harness.audioA.id)

        // 目标会话自己执行唯一一次强制切换（保留强制刷新语义）。
        harness.session.switchProfile(system, forceReconfigure: true)
        #expect(harness.session.activeProfile.id == system.id)
        #expect(harness.providerLog.count == 1)
        #expect(harness.resetCount == 1)
        #expect(harness.playCount == 0)
        #expect(harness.session.phase == .paused)
        harness.session.stop()
    }
}
