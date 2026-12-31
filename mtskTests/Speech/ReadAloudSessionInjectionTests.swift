import Foundation
import Testing
@testable import mtsk

/// PR-17（S01）：会话层测试接缝——时钟 / Ticker / 睡眠定时器 / 播放器远程命令注入。
/// 只验证注入路径与默认行为等价，不改变任何会话业务语义。
@Suite("PR-17 ReadAloudSessionStore injection seams", .serialized)
struct ReadAloudSessionInjectionTests {

    private struct FixtureFailure: Error {}

    /// 手动触发的重复定时器替身：记录 interval / 回调 / 取消状态，测试按需逐次推进。
    private final class ManualTimerScheduler {
        struct Entry {
            let interval: TimeInterval
            let handler: @MainActor () -> Void
            var isCancelled = false
        }

        private(set) var entries: [Entry] = []

        func schedule(interval: TimeInterval, handler: @escaping @MainActor () -> Void) -> ReadAloudTimerHandle {
            let index = entries.count
            entries.append(Entry(interval: interval, handler: handler))
            return ReadAloudTimerHandle { [weak self] in
                self?.entries[index].isCancelled = true
            }
        }

        @MainActor
        func fire(_ index: Int) {
            entries[index].handler()
        }
    }

    @MainActor
    private final class Harness {
        let tempDefaults: TTSRefactorFixtures.TemporaryUserDefaults
        let cache: TTSRefactorFixtures.TemporaryAudioCache
        let controller: RecordingPlaybackController
        let ownership: PlaybackOwnership
        let source: ControlledChapterSource
        let session: ReadAloudSessionStore

        init(
            profile: TTSProviderProfile,
            provider: ControlledTTSProvider,
            scheduler: ManualTimerScheduler,
            controller: RecordingPlaybackController? = nil,
            ownership: PlaybackOwnership? = nil,
            wallClockProvider: @escaping () -> Date = { Date() },
            uptimeProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        ) throws {
            guard let temp = TTSRefactorFixtures.TemporaryUserDefaults(prefix: "tts-pr17-session") else {
                throw FixtureFailure()
            }
            let cache = TTSRefactorFixtures.makeTemporaryAudioCache()
            let roleStore = SpeechRoleStore(defaults: temp.defaults)
            let consentStore = CloudTTSConsentStore(defaults: temp.defaults)
            let credentials = TTSRefactorFixtures.InMemoryCredentialStore()
            let quota = TTSRefactorFixtures.makeQuotaStore(defaults: temp.defaults, secureStore: credentials)
            let gate = TTSRefactorFixtures.makePremiumGate(unlocked: true, defaults: temp.defaults)
            consentStore.grant(for: profile)
            let resolvedController = controller ?? RecordingPlaybackController()
            let resolvedOwnership = ownership ?? PlaybackOwnership(notificationCenter: NotificationCenter())

            self.tempDefaults = temp
            self.cache = cache
            self.controller = resolvedController
            self.ownership = resolvedOwnership
            self.source = ControlledChapterSource(chapters: TTSRefactorFixtures.BookA.chapters)
            self.session = ReadAloudSessionStore(
                playbackController: resolvedController,
                playbackOwnership: resolvedOwnership,
                roleStore: roleStore,
                officialGateway: OfficialReaderSpeechGateway(
                    loadConfig: { throw OfficialReaderSpeechError.configurationUnavailable },
                    loadAccess: { throw OfficialReaderSpeechError.accessUnavailable },
                    send: { _ in throw URLError(.badURL) }
                ),
                audioCache: cache.cache,
                quotaStore: quota,
                premiumGateProvider: { gate },
                uptimeProvider: uptimeProvider,
                wallClockProvider: wallClockProvider,
                timerScheduler: scheduler.schedule,
                directorFeatureFlagProvider: { .disabled },
                providerFactory: { _ in provider },
                officialServiceConfiguredProvider: { false },
                profilesProvider: { [profile, .defaultSystem] },
                secureStore: credentials,
                consentStore: consentStore
            )
        }

        func cleanup() {
            cache.cleanup()
            tempDefaults.cleanup()
        }
    }

    // MARK: - 构造辅助

    private func makeProvider() -> ControlledTTSProvider {
        ControlledTTSProvider(kind: .openAICompatible, responder: { request in
            .audio(TTSAudioArtifact(
                audioData: TTSRefactorFixtures.silentWAVData(durationSeconds: 0.2),
                format: request.format,
                duration: 0.2
            ))
        })
    }

    private func makeAudioProfile() -> TTSProviderProfile {
        var profile = TTSProviderProfile.defaultOpenAI
        profile.name = "PR-17 音频语音"
        profile.voice = "pr17-voice"
        return profile
    }

    @MainActor
    private func startSession(_ harness: Harness, chapterIndex: Int, profile: TTSProviderProfile) {
        let chapter = TTSRefactorFixtures.BookA.chapters[chapterIndex]
        harness.session.startFromSource(
            context: TTSRefactorFixtures.BookA.context,
            source: harness.source,
            startChapterIndex: chapterIndex,
            initialTitle: chapter.title,
            initialText: chapter.text,
            startUTF16Offset: nil,
            voiceProfile: profile,
            singleVoiceOnly: true
        )
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 5.0,
        _ description: String,
        condition: @MainActor () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        Issue.record("等待超时：\(description)")
    }

    private func saveCount(_ repository: InMemoryReadAloudProgressRepository) async -> Int {
        let events = await repository.events
        return events.filter { event in
            if case .save = event { return true }
            return false
        }.count
    }

    // MARK: - 时钟注入（G1 / G2）

    @MainActor
    @Test func snapshotUsesInjectedWallClockAndUptimeThrottlesSaves() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)
        var now: TimeInterval = 100
        let harness = try Harness(
            profile: .defaultSystem,
            provider: makeProvider(),
            scheduler: ManualTimerScheduler(),
            wallClockProvider: { fixedDate },
            uptimeProvider: { now }
        )
        defer { harness.cleanup() }
        let repository = InMemoryReadAloudProgressRepository()
        harness.session.configureResumePersistence(progressRepository: repository)
        harness.session.maxReadAloudSaveInterval = 10

        startSession(harness, chapterIndex: 2, profile: .defaultSystem)
        await waitUntil("系统语音进入播放") { harness.session.phase == .playing }

        await harness.session.flushReadAloudProgress()
        let afterFlush = await saveCount(repository)
        let snapshots = await repository.savedSnapshots
        #expect(afterFlush >= 1)
        #expect(snapshots.last?.updatedAt == fixedDate)

        // 距上次成功落盘 9.9s：未达阈值，只排 debounce，不立即落盘。
        now = 109.9
        harness.session.scheduleReadAloudProgressSave()
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(await saveCount(repository) == afterFlush)

        // 达到 10.0s 阈值：立即入队一次 flush。
        now = 110.0
        harness.session.scheduleReadAloudProgressSave()
        await waitUntil("达到阈值强制落盘") { await saveCount(repository) == afterFlush + 1 }
    }

    // MARK: - 进度 Ticker 注入（G3）

    @MainActor
    @Test func progressTickerUsesInjectedSchedulerAndCancelsOnStop() async throws {
        let scheduler = ManualTimerScheduler()
        let profile = makeAudioProfile()
        let harness = try Harness(
            profile: profile,
            provider: makeProvider(),
            scheduler: scheduler
        )
        defer { harness.cleanup() }

        // 末章只有一句，避免预取干扰。
        startSession(harness, chapterIndex: 2, profile: profile)
        await waitUntil("音频进入播放") { harness.session.phase == .playing }

        try #require(!scheduler.entries.isEmpty)
        let tickerIndex = scheduler.entries.count - 1
        let expectedInterval = ReadAloudSessionStore.progressTickerInterval(forPlaybackRate: harness.session.playbackRate)
        #expect(scheduler.entries[tickerIndex].interval == expectedInterval)

        // 手动触发 ticker：刷新会话 currentTime / totalDuration。
        harness.controller.seek(to: 0.1)
        scheduler.fire(tickerIndex)
        #expect(abs(harness.session.currentTime - 0.1) < 0.001)
        #expect(abs(harness.session.totalDuration - 0.2) < 0.001)

        // 停止后旧句柄必须被取消。
        harness.session.stop()
        #expect(scheduler.entries.allSatisfy { $0.isCancelled })
    }

    // MARK: - 睡眠定时器注入（G3）

    @MainActor
    @Test func sleepTimerUsesInjectedSchedulerAndStopsAtZero() async throws {
        let scheduler = ManualTimerScheduler()
        let harness = try Harness(
            profile: .defaultSystem,
            provider: makeProvider(),
            scheduler: scheduler
        )
        defer { harness.cleanup() }

        startSession(harness, chapterIndex: 2, profile: .defaultSystem)
        await waitUntil("系统语音进入播放") { harness.session.phase == .playing }

        harness.session.setSleepTimer(.minutes15)
        #expect(harness.session.sleepTimerRemainingSeconds == 900)
        try #require(!scheduler.entries.isEmpty)
        let firstIndex = scheduler.entries.count - 1
        #expect(scheduler.entries[firstIndex].interval == 1.0)
        #expect(!scheduler.entries[firstIndex].isCancelled)

        // 手动推进 899 秒：剩余 1 秒；再跳一次触发 stop()。
        for _ in 0..<899 {
            scheduler.fire(firstIndex)
        }
        #expect(harness.session.sleepTimerRemainingSeconds == 1)
        scheduler.fire(firstIndex)
        #expect(harness.session.phase == .idle)
        #expect(scheduler.entries[firstIndex].isCancelled)

        // 改选 / 关闭会取消旧句柄并重建 / 清空倒计时。
        harness.session.setSleepTimer(.minutes30)
        #expect(harness.session.sleepTimerRemainingSeconds == 1800)
        let secondIndex = scheduler.entries.count - 1
        #expect(secondIndex == firstIndex + 1)
        try #require(scheduler.entries.indices.contains(secondIndex))
        #expect(scheduler.entries[secondIndex].interval == 1.0)
        #expect(!scheduler.entries[secondIndex].isCancelled)

        harness.session.setSleepTimer(.off)
        #expect(harness.session.sleepTimerRemainingSeconds == nil)
        #expect(scheduler.entries[secondIndex].isCancelled)
    }

    // MARK: - 播放器远程命令注入链路

    @MainActor
    @Test func remoteCommandRoutesToInjectedPlaybackController() async throws {
        let controller = RecordingPlaybackController()
        let ownership = PlaybackOwnership(notificationCenter: NotificationCenter())
        let harness = try Harness(
            profile: .defaultSystem,
            provider: makeProvider(),
            scheduler: ManualTimerScheduler(),
            controller: controller,
            ownership: ownership
        )
        defer { harness.cleanup() }

        var received: [AudioPlaybackRemoteCommand] = []
        harness.controller.onRemoteCommand = { received.append($0) }

        #expect(harness.ownership.dispatchRemoteCommand(.pause))
        #expect(received.count == 1)
        var isPause = false
        if let first = received.first, case .pause = first { isPause = true }
        #expect(isPause)
    }

    // MARK: - 媒体接管 / 锁屏命令 / 系统展示归属（PR-30 / T10）

    @MainActor
    @Test func oldOwnerStopDoesNotResetNewOwnerAudioSessionOrOverwriteDisplay() async throws {
        let controller = RecordingPlaybackController()
        let ownership = PlaybackOwnership(notificationCenter: NotificationCenter())
        let profile = makeAudioProfile()
        let harness = try Harness(
            profile: profile,
            provider: makeProvider(),
            scheduler: ManualTimerScheduler(),
            controller: controller,
            ownership: ownership
        )
        defer { harness.cleanup() }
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

        startSession(harness, chapterIndex: 2, profile: profile)
        await waitUntil("朗读进入播放") { harness.session.phase == .playing }
        #expect(ownership.current?.kind == .readAloud)

        let newOwner = PlaybackOwnership.Claim(kind: .audioBook, id: UUID())
        ownership.claim(newOwner)
        await waitUntil("朗读让路暂停") { harness.session.phase == .paused }
        #expect(ownership.current == newOwner)

        // 接管后旧回调/旧倍速变化不得覆盖新播放方的锁屏展示。
        controller.resetRecording()
        controller.onPlaybackStateChanged?(false)
        harness.session.setPlaybackRate(1.5)
        #expect(!controller.events.contains { event in
            if case .updateNowPlaying = event { return true }
            return false
        })

        // 旧持有者停止：只重置自己的播放器，不关闭共享音频会话、不清空新持有者展示。
        controller.resetRecording()
        harness.session.stop()
        #expect(harness.session.phase == .idle)
        #expect(ownership.current == newOwner)
        #expect(controller.events.contains(.resetPlayback))
        #expect(!controller.events.contains(.stop))
        #expect(!controller.events.contains(.clearNowPlaying))
    }

    @MainActor
    @Test func currentOwnerStopStillStopsControllerAndClearsDisplay() async throws {
        let controller = RecordingPlaybackController()
        let ownership = PlaybackOwnership(notificationCenter: NotificationCenter())
        let profile = makeAudioProfile()
        let harness = try Harness(
            profile: profile,
            provider: makeProvider(),
            scheduler: ManualTimerScheduler(),
            controller: controller,
            ownership: ownership
        )
        defer { harness.cleanup() }

        startSession(harness, chapterIndex: 2, profile: profile)
        await waitUntil("朗读进入播放") { harness.session.phase == .playing }
        #expect(ownership.current?.kind == .readAloud)
        controller.resetRecording()

        harness.session.stop()
        #expect(harness.session.phase == .idle)
        #expect(ownership.current == nil)
        #expect(controller.events.contains(.stop))
        #expect(controller.events.contains(.clearNowPlaying))
    }

    @MainActor
    @Test func remoteCommandsRouteToCurrentOwnerAndFallBackToReadAloudWhenUnclaimed() {
        let ownership = PlaybackOwnership(notificationCenter: NotificationCenter())
        let readAloud = PlaybackOwnership.Claim(kind: .readAloud, id: UUID())
        let audioBook = PlaybackOwnership.Claim(kind: .audioBook, id: UUID())
        var readAloudCommands: [AudioPlaybackRemoteCommand] = []
        var audioBookCommands: [AudioPlaybackRemoteCommand] = []
        ownership.registerRemoteCommands(for: readAloud) { readAloudCommands.append($0) }
        ownership.registerRemoteCommands(for: audioBook) { audioBookCommands.append($0) }

        // 无人占用：保留朗读接收播放命令的能力。
        #expect(ownership.dispatchRemoteCommand(.play))
        #expect(readAloudCommands.count == 1)
        #expect(audioBookCommands.isEmpty)

        // 有声书接管：命令只给当前持有者，朗读不接受、不收到。
        ownership.claim(audioBook)
        #expect(!ownership.acceptsRemoteCommands(for: .readAloud))
        #expect(ownership.acceptsRemoteCommands(for: .audioBook))
        #expect(ownership.dispatchRemoteCommand(.togglePlayPause))
        #expect(readAloudCommands.count == 1)
        #expect(audioBookCommands.count == 1)

        // 旧持有者释放/移除不撤销新持有者。
        #expect(ownership.release(readAloud) == false)
        #expect(ownership.current == audioBook)
        ownership.removeRemoteCommands(for: readAloud)
        #expect(ownership.current == audioBook)
        #expect(ownership.dispatchRemoteCommand(.pause))
        #expect(audioBookCommands.count == 2)
        #expect(readAloudCommands.count == 1)

        // 新持有者释放后回到无人占用；朗读重新注册后可再次接收命令。
        #expect(ownership.release(audioBook) == true)
        #expect(ownership.current == nil)
        #expect(ownership.dispatchRemoteCommand(.pause) == false)
        ownership.registerRemoteCommands(for: readAloud) { readAloudCommands.append($0) }
        readAloudCommands.removeAll()
        #expect(ownership.dispatchRemoteCommand(.pause))
        #expect(readAloudCommands.count == 1)
    }
}
