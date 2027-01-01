import Foundation
import Testing
@testable import mtsk

/// R0 行为基线（会话层）：锁定会话编排的外部可观察行为，不改变任何生产行为
/// （生产文件仅新增 `#if DEBUG` 的测试观测点，用于确定性等待在途任务完成，Release 不编译）。
/// 对应《实施方案》第 6 节的 T02（会话层 0/0/1）、T04（切音色保当前句 / 暂停不出声 / 迟到结果不入队）、
/// T05（暂停后停止不得再次同步旧听书位置）、T06（下一章正文就绪即切章、迟到预取不播出）、
/// T09（同标识强制重配、同值倍速不重建系统语音）。
/// 固定样例与测试替身复用 PR-00（`TTSRefactorFixtures` / `TTSRefactorTestDoubles`）。
@Suite("R0 ReadAloudSessionStore baseline", .serialized)
struct ReadAloudSessionBaselineTests {

    private struct FixtureFailure: Error {}

    // MARK: - 测试内时序与记录替身

    /// 让 `ControlledTTSProvider` 的 responder 挂起，用于稳定构造在途、取消与迟到时序。
    private actor SynthesisGate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var activeWaiters = 0

        /// 当前已进入闸门并挂起的 responder 数量。
        var waitingCount: Int { activeWaiters }

        func wait() async {
            if isOpen { return }
            activeWaiters += 1
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiters.append(continuation)
            }
            activeWaiters -= 1
        }

        func open() {
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    private actor SyncRecorder {
        private(set) var entries: [ReadAloudProgressEntry] = []

        func record(_ entry: ReadAloudProgressEntry) {
            entries.append(entry)
        }

        var count: Int { entries.count }
        var last: ReadAloudProgressEntry? { entries.last }
    }

    // MARK: - 会话装配

    @MainActor
    private final class Harness {
        let tempDefaults: TTSRefactorFixtures.TemporaryUserDefaults
        let cache: TTSRefactorFixtures.TemporaryAudioCache
        let controller: RecordingPlaybackController
        let roleStore: SpeechRoleStore
        let consentStore: CloudTTSConsentStore
        let credentials: TTSRefactorFixtures.InMemoryCredentialStore
        let quota: OfficialListeningQuotaStore
        let gate: PremiumGate
        let provider: ControlledTTSProvider
        let profile: TTSProviderProfile
        let source: ControlledChapterSource
        let session: ReadAloudSessionStore

        init(
            profile: TTSProviderProfile,
            provider: ControlledTTSProvider,
            chapters: [ReadAloudChapter] = TTSRefactorFixtures.BookA.chapters
        ) throws {
            guard let temp = TTSRefactorFixtures.TemporaryUserDefaults(prefix: "tts-r0-session") else {
                throw FixtureFailure()
            }
            let cache = TTSRefactorFixtures.makeTemporaryAudioCache()
            let controller = RecordingPlaybackController()
            let roleStore = SpeechRoleStore(defaults: temp.defaults)
            let consentStore = CloudTTSConsentStore(defaults: temp.defaults)
            let credentials = TTSRefactorFixtures.InMemoryCredentialStore()
            let quota = TTSRefactorFixtures.makeQuotaStore(defaults: temp.defaults, secureStore: credentials)
            let gate = TTSRefactorFixtures.makePremiumGate(unlocked: true, defaults: temp.defaults)
            consentStore.grant(for: profile)

            self.tempDefaults = temp
            self.cache = cache
            self.controller = controller
            self.roleStore = roleStore
            self.consentStore = consentStore
            self.credentials = credentials
            self.quota = quota
            self.gate = gate
            self.provider = provider
            self.profile = profile
            self.source = ControlledChapterSource(chapters: chapters)
            self.session = ReadAloudSessionStore(
                playbackController: controller,
                playbackOwnership: PlaybackOwnership(notificationCenter: NotificationCenter()),
                roleStore: roleStore,
                officialGateway: OfficialReaderSpeechGateway(
                    loadConfig: { throw OfficialReaderSpeechError.configurationUnavailable },
                    loadAccess: { throw OfficialReaderSpeechError.accessUnavailable },
                    send: { _ in throw URLError(.badURL) }
                ),
                audioCache: cache.cache,
                quotaStore: quota,
                premiumGateProvider: { gate },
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

    private func makeAudioProfile(voice: String = "fixture-voice-a", name: String = "R0 音频语音") -> TTSProviderProfile {
        var profile = TTSProviderProfile.defaultOpenAI
        profile.name = name
        profile.voice = voice
        return profile
    }

    /// 返回一段合法 WAV；`holdVoice` 非空时只挂起该音色的合成请求，其余立即返回。
    private func makeProvider(
        gate: SynthesisGate? = nil,
        holdVoice: String? = nil,
        holdTextContaining marker: String? = nil
    ) -> ControlledTTSProvider {
        ControlledTTSProvider(kind: .openAICompatible, responder: { request in
            if let gate {
                let voiceMatches = holdVoice.map { $0 == request.voice } ?? true
                let textMatches = marker.map { request.text.contains($0) } ?? true
                if voiceMatches && textMatches {
                    await gate.wait()
                }
            }
            return .audio(TTSAudioArtifact(
                audioData: TTSRefactorFixtures.silentWAVData(durationSeconds: 0.2),
                format: request.format,
                duration: 0.2
            ))
        })
    }

    @MainActor
    private func startSession(
        _ harness: Harness,
        chapterIndex: Int = 0,
        voiceProfile: TTSProviderProfile,
        startUTF16Offset: Int? = nil
    ) {
        let chapter = TTSRefactorFixtures.BookA.chapters[chapterIndex]
        harness.session.startFromSource(
            context: TTSRefactorFixtures.BookA.context,
            source: harness.source,
            startChapterIndex: chapterIndex,
            initialTitle: chapter.title,
            initialText: chapter.text,
            startUTF16Offset: startUTF16Offset,
            voiceProfile: voiceProfile,
            singleVoiceOnly: true
        )
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 5.0,
        _ description: String,
        condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        Issue.record("等待超时：\(description)")
    }

    @MainActor
    private func waitUntilAsync(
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

    @MainActor
    private func playedSources(_ controller: RecordingPlaybackController) -> [RecordingPlaybackController.PlayedSource] {
        controller.events.compactMap { event in
            if case .play(let source, _, _) = event { return source }
            return nil
        }
    }

    private func isAudioPlay(_ source: RecordingPlaybackController.PlayedSource) -> Bool {
        if case .audio = source { return true }
        return false
    }

    private func isSystemPlay(_ source: RecordingPlaybackController.PlayedSource) -> Bool {
        if case .system = source { return true }
        return false
    }

    private func saveCount(_ repository: InMemoryReadAloudProgressRepository) async -> Int {
        let events = await repository.events
        return events.filter { event in
            if case .save = event { return true }
            return false
        }.count
    }

    // MARK: - T02：会话层 0 / 0 / 1

    @MainActor
    @Test func systemProfileSessionNeedsNoRemoteSynthesis() async throws {
        let provider = makeProvider()
        let harness = try Harness(profile: .defaultSystem, provider: provider)
        defer { harness.cleanup() }

        startSession(harness, chapterIndex: 2, voiceProfile: .defaultSystem)
        await waitUntil("系统语音进入播放") { harness.session.phase == .playing }

        #expect(provider.synthesisCount == 0)
        #expect(playedSources(harness.controller).contains(where: { self.isSystemPlay($0) }))
        #expect(harness.session.currentSpeechProfile.kind == .system)
    }

    @MainActor
    @Test func audioProfileSessionSynthesizesOnceOnMissAndZeroOnCacheHit() async throws {
        let provider = makeProvider()
        let profile = makeAudioProfile()
        let harness = try Harness(profile: profile, provider: provider)
        defer { harness.cleanup() }

        // 末章只有一句，避免同章预取把未命中次数放大，专注验证会话起播的 1 次合成。
        startSession(harness, chapterIndex: 2, voiceProfile: profile)
        await waitUntil("首次起播完成") { harness.session.phase == .playing }
        #expect(harness.session.segments.count == 1)
        #expect(provider.synthesisCount == 1)
        #expect(playedSources(harness.controller).contains(where: { self.isAudioPlay($0) }))

        harness.session.stop()
        #expect(harness.session.phase == .idle)

        // 同一配置与缓存再次起播：命中缓存，不再发起远程合成。
        startSession(harness, chapterIndex: 2, voiceProfile: profile)
        await waitUntil("缓存命中起播完成") { harness.session.phase == .playing }
        #expect(provider.synthesisCount == 1)
    }

    // MARK: - T04：切音色保当前句 / 暂停不出声

    @MainActor
    @Test func switchingBetweenSystemAndAudioKeepsCurrentSentenceAndStaysSilentWhilePaused() async throws {
        // 本用例只验证切音色本身：关闭预取，避免后续段落的预合成干扰合成次数断言。
        let previousPrefetch = TTSProfileStore.shared.enablePrefetch
        TTSProfileStore.shared.enablePrefetch = false
        defer { TTSProfileStore.shared.enablePrefetch = previousPrefetch }

        let provider = makeProvider()
        let audioProfile = makeAudioProfile()
        let harness = try Harness(profile: audioProfile, provider: provider)
        defer { harness.cleanup() }

        // 先以系统语音起播（段落含多句），定位到段内最后一句。
        startSession(harness, chapterIndex: 0, voiceProfile: .defaultSystem)
        await waitUntil("系统语音起播完成") { harness.session.phase == .playing }
        let cues = try #require(harness.session.segments.first?.cues)
        #expect(cues.count >= 2)
        let targetCue = try #require(cues.last)
        let targetRange = targetCue.sourceUTF16Range
        let targetText = targetCue.text

        harness.session.seekToCue(targetCue)
        #expect(harness.session.currentCue?.sourceUTF16Range == targetRange)
        #expect(harness.session.phase == .playing)

        // 播放中切到分句音频：保留当前句位置，音频就绪后 seek 到该句。
        let beforeAudioSwitch = harness.controller.events.count
        harness.session.switchProfile(audioProfile, forceReconfigure: true)
        await waitUntil("分句音频切音色后起播") {
            harness.session.phase == .playing
                && self.playedSources(harness.controller).contains(where: { self.isAudioPlay($0) })
        }
        let switchEvents = Array(harness.controller.events.dropFirst(beforeAudioSwitch))
        #expect(harness.session.currentCue?.sourceUTF16Range == targetRange)
        // 分句音频按句成段：当前段必须是目标句所在段，而不是回到段首。
        #expect(harness.session.currentSegmentIndex > 0)
        #expect(provider.synthesisCount == 1)
        let playedAudio = playedSources(harness.controller).filter { self.isAudioPlay($0) }
        #expect(playedAudio.count == 1)
        let assignedCue = try #require(
            harness.session.segments.flatMap(\.cues).first(where: { $0.sourceUTF16Range == targetRange })
        )
        let expectedSeek = try #require(assignedCue.startTime)
        #expect(switchEvents.contains(.seek(expectedSeek)))

        // 暂停：不再发声，且不产生新的播放事件。
        harness.session.pause()
        #expect(harness.session.phase == .paused)
        #expect(!harness.controller.isPlaying)
        let eventsAfterPause = harness.controller.events.count
        try? await Task.sleep(nanoseconds: 120_000_000)
        #expect(harness.controller.events.count == eventsAfterPause)

        // 暂停中切回系统语音：保持暂停与当前句，不立刻 speak。
        let systemPlaysBeforePausedSwitch = playedSources(harness.controller).filter { self.isSystemPlay($0) }.count
        harness.session.switchProfile(.defaultSystem, forceReconfigure: true)
        #expect(harness.session.phase == .paused)
        #expect(harness.session.currentCue?.sourceUTF16Range == targetRange)
        #expect(playedSources(harness.controller).filter { self.isAudioPlay($0) }.count == 1)
        #expect(playedSources(harness.controller).filter { self.isSystemPlay($0) }.count == systemPlaysBeforePausedSwitch)

        // 恢复后才用系统语音从当前句继续。
        harness.session.resume()
        await waitUntil("暂停中切系统语音后恢复播放") { harness.session.phase == .playing }
        #expect(harness.session.currentCue?.sourceUTF16Range == targetRange)
        let lastSystem = try #require(playedSources(harness.controller).filter { self.isSystemPlay($0) }.last)
        guard case .system(let text, _, _, _) = lastSystem else {
            Issue.record("恢复后应使用系统语音播放")
            return
        }
        #expect(text == SpeechTextSegmenter.synthesisText(targetText))
    }

    @MainActor
    @Test func lateOldVoiceResultIsNotEnqueuedAfterSwitchingToSystem() async throws {
        let gate = SynthesisGate()
        let provider = makeProvider(gate: gate, holdVoice: "fixture-voice-b")
        let profileA = makeAudioProfile(voice: "fixture-voice-a", name: "R0 音色 A")
        let profileB = makeAudioProfile(voice: "fixture-voice-b", name: "R0 音色 B")
        let harness = try Harness(profile: profileA, provider: provider)
        defer { harness.cleanup() }

        startSession(harness, chapterIndex: 2, voiceProfile: profileA)
        await waitUntil("音色 A 起播完成") { harness.session.phase == .playing }
        #expect(provider.synthesisCount == 1)

        // 切到音色 B：合成被闸门挂起，会话处于准备中。
        harness.session.switchProfile(profileB, forceReconfigure: true, availableProfiles: [profileA, profileB, .defaultSystem])
        await waitUntil("音色 B 的合成请求进入 Provider") {
            provider.requests.contains(where: { $0.voice == "fixture-voice-b" })
        }
        await waitUntilAsync("音色 B 合成挂起在闸门") {
            let count = await gate.waitingCount
            return count == 1
        }
        #expect(harness.session.phase == .preparing)
        // 通过会话层 DEBUG 观测点取得当前在途合成任务的完成句柄（不反射私有存储）。
        let oldVoiceTask = try #require(harness.session.debugCurrentSynthesisTask())

        // 旧音色尚未返回时切回系统语音：系统语音立即接替播放。
        let eventsBeforeSystemSwitch = harness.controller.events.count
        harness.session.switchProfile(.defaultSystem, forceReconfigure: true, availableProfiles: [profileA, profileB, .defaultSystem])
        await waitUntil("切回系统语音后起播") { harness.session.phase == .playing }

        // 放行迟到的音色 B 结果，并等待旧合成任务真正处理完毕后再断言：
        // 合成任务在主线程隔离域内创建，任务完成即保证迟到结果的处理（含入队/播放）已全部执行完；
        // 从切换点起不得出现旧音色的音频播放，也不得把任何旧音频放入 .syncQueue。
        await gate.open()
        await oldVoiceTask.value
        let eventsAfterSwitch = Array(harness.controller.events.dropFirst(eventsBeforeSystemSwitch))
        let audioPlaysAfterSwitch = eventsAfterSwitch.filter { event in
            if case .play(let source, _, _) = event { return self.isAudioPlay(source) }
            return false
        }
        #expect(audioPlaysAfterSwitch.isEmpty)
        let queuedAfterSwitch = eventsAfterSwitch.flatMap { event -> [QueuedAudioSegment] in
            if case .syncQueue(let segments) = event { return segments }
            return []
        }
        #expect(queuedAfterSwitch.isEmpty)
        #expect(playedSources(harness.controller).contains(where: { self.isSystemPlay($0) }))
        #expect(harness.session.phase == .playing)
        #expect(harness.session.currentSpeechProfile.kind == .system)
        // 迟到结果只对应那一次在途请求，不触发补合成。
        #expect(provider.requests.filter { $0.voice == "fixture-voice-b" }.count == 1)
    }

    // MARK: - T05：暂停后停止不得再次同步旧听书位置

    @MainActor
    @Test func stopAfterPauseDoesNotSyncOlderListeningPosition() async throws {
        let provider = makeProvider()
        let profile = makeAudioProfile()
        let harness = try Harness(profile: profile, provider: provider)
        defer { harness.cleanup() }
        let repository = InMemoryReadAloudProgressRepository()
        let syncRecorder = SyncRecorder()
        harness.session.configureResumePersistence(
            progressRepository: repository,
            syncReadingProgress: { entry in
                await syncRecorder.record(entry)
            }
        )

        startSession(harness, chapterIndex: 0, voiceProfile: profile)
        await waitUntil("起播完成") { harness.session.phase == .playing }

        harness.session.pause()
        #expect(harness.session.phase == .paused)
        await harness.session.flushReadAloudProgress()
        #expect(await syncRecorder.count == 1)
        let savesAfterPause = await saveCount(repository)
        let lastSynced = await syncRecorder.last
        let pausedEntry = try #require(lastSynced)

        // 暂停后继续阅读由阅读器推进；此时停止听书不得用旧听书位置再同步一次。
        harness.session.stop()
        await harness.session.flushReadAloudProgress()
        #expect(await syncRecorder.count == 1)
        let lastSyncedOffset = await syncRecorder.last?.textOffset
        #expect(lastSyncedOffset == pausedEntry.textOffset)
        // stop 自身只多写一次听书进度快照，不触发阅读进度同步。
        #expect(await saveCount(repository) == savesAfterPause + 1)

        // 停止后进后台：位置已失效，不再新增任何写入。
        let savesAfterStop = await saveCount(repository)
        await harness.session.persistPositionForBackground()
        #expect(await saveCount(repository) == savesAfterStop)
        #expect(await syncRecorder.count == 1)

        // 全量重置同样不新增写入。
        harness.session.discardForAppReset()
        await harness.session.persistPositionForBackground()
        #expect(await saveCount(repository) == savesAfterStop)
        #expect(await syncRecorder.count == 1)
    }

    // MARK: - T06：顺序跨章不等待整章音频预取；迟到预取不播出

    @MainActor
    @Test func nextChapterStartsWhenTextIsReadyWithoutWaitingForAudioPrefetch() async throws {
        let previousPrefetch = TTSProfileStore.shared.enablePrefetch
        TTSProfileStore.shared.enablePrefetch = true
        defer { TTSProfileStore.shared.enablePrefetch = previousPrefetch }

        let nextChapterMarker = "最后一章只剩一句话"
        let gate = SynthesisGate()
        let provider = makeProvider(gate: gate, holdTextContaining: nextChapterMarker)
        let profile = makeAudioProfile()
        let harness = try Harness(profile: profile, provider: provider)
        defer { harness.cleanup() }

        let chapter1 = TTSRefactorFixtures.BookA.chapters[1]
        let lastSentence = "回答她的是一阵脚步声。"
        let offset = try #require(TTSRefactorFixtures.utf16Offset(of: lastSentence, in: chapter1.text))

        // 从章末句起播：触发下一章正文与音频预取。
        startSession(harness, chapterIndex: 1, voiceProfile: profile, startUTF16Offset: offset)
        await waitUntil("第一章起播完成") { harness.session.phase == .playing }
        #expect(harness.session.currentChapterIndex == 1)

        // 下一章正文已就绪，音频预取请求被闸门挂起。
        await waitUntil("下一章音频预取请求进入 Provider") {
            provider.requests.contains(where: { $0.text.contains(nextChapterMarker) })
        }
        #expect(harness.session.phase == .playing)

        // 顺序切章：不等音频预取完成，先进入第二章并展示其分段。
        harness.session.nextChapter()
        await waitUntil("第二章正文就绪") {
            harness.session.currentChapterIndex == 2 && !harness.session.segments.isEmpty
        }
        #expect(harness.session.phase == .preparing)
        #expect(harness.session.currentChapterTitle == "第三章 停住")
        #expect(provider.requests.filter { $0.text.contains(nextChapterMarker) }.count == 1)

        // 放行预取：在途任务升代保留并被起播复用，只合成一次后进入播放。
        await gate.open()
        await waitUntil("第二章进入播放") { harness.session.phase == .playing }
        #expect(provider.requests.filter { $0.text.contains(nextChapterMarker) }.count == 1)
    }

    @MainActor
    @Test func jumpingAwayCancelsHeldNextChapterPrefetchAndLateResultIsNotPlayed() async throws {
        let previousPrefetch = TTSProfileStore.shared.enablePrefetch
        TTSProfileStore.shared.enablePrefetch = true
        defer { TTSProfileStore.shared.enablePrefetch = previousPrefetch }

        let nextChapterMarker = "最后一章只剩一句话"
        let gate = SynthesisGate()
        let provider = makeProvider(gate: gate, holdTextContaining: nextChapterMarker)
        let profile = makeAudioProfile()
        let harness = try Harness(profile: profile, provider: provider)
        defer { harness.cleanup() }

        let chapter1 = TTSRefactorFixtures.BookA.chapters[1]
        let lastSentence = "回答她的是一阵脚步声。"
        let offset = try #require(TTSRefactorFixtures.utf16Offset(of: lastSentence, in: chapter1.text))

        startSession(harness, chapterIndex: 1, voiceProfile: profile, startUTF16Offset: offset)
        await waitUntil("第一章起播完成") { harness.session.phase == .playing }
        await waitUntil("下一章音频预取请求进入 Provider") {
            provider.requests.contains(where: { $0.text.contains(nextChapterMarker) })
        }
        await waitUntilAsync("下一章预取合成挂起在闸门") {
            let count = await gate.waitingCount
            return count == 1
        }
        // 通过会话层 DEBUG 观测点快照当前在途预取任务的完成句柄（经 actor 隔离访问，不反射私有存储）。
        let heldPrefetchHandles = await harness.session.debugPrefetchCompletionHandles()
        #expect(!heldPrefetchHandles.isEmpty)

        // 预取未完成时跳到第一章：丢弃下一章预取并取消在途合成。
        harness.session.jumpToChapter(index: 0)
        await waitUntil("跳回第一章起播") {
            harness.session.currentChapterIndex == 0 && harness.session.phase == .playing
        }
        let eventsBeforeLateResult = harness.controller.events.count
        let currentSegmentIDs = Set(harness.session.segments.map(\.id))

        // 放行迟到的下一章预取结果，并等待这些预取任务真正处理完毕（含主线程就绪回调）后再断言。
        await gate.open()
        for handle in heldPrefetchHandles {
            await handle.waitForCompletion()
        }
        #expect(harness.session.currentChapterIndex == 0)
        #expect(harness.session.phase == .playing)
        #expect(provider.requests.filter { $0.text.contains(nextChapterMarker) }.count == 1)
        // 从放行点起不得出现任何播放事件，也不得把旧章节/旧音频放入 .syncQueue。
        let eventsAfterLateResult = Array(harness.controller.events.dropFirst(eventsBeforeLateResult))
        let playsAfterLateResult = eventsAfterLateResult.filter { event in
            if case .play = event { return true }
            return false
        }
        #expect(playsAfterLateResult.isEmpty)
        let queuedAfterLateResult = eventsAfterLateResult.flatMap { event -> [QueuedAudioSegment] in
            if case .syncQueue(let segments) = event { return segments }
            return []
        }
        #expect(queuedAfterLateResult.allSatisfy { currentSegmentIDs.contains($0.segmentID) })
        // 当前会话的段落与当前句都只来自第一章，不包含迟到的旧章节内容。
        let currentText = try #require(harness.session.currentCue?.text)
        #expect(!currentText.contains(nextChapterMarker))
        #expect(harness.session.segments.flatMap(\.cues).allSatisfy { !$0.text.contains(nextChapterMarker) })
    }

    // MARK: - T09：强制重配与同值倍速

    @MainActor
    @Test func sameProfileDeduplicatesButForceReconfigureReplaysCurrentSentence() async throws {
        let provider = makeProvider()
        let profile = makeAudioProfile()
        let harness = try Harness(profile: profile, provider: provider)
        defer { harness.cleanup() }

        startSession(harness, chapterIndex: 2, voiceProfile: profile)
        await waitUntil("起播完成") { harness.session.phase == .playing }
        #expect(provider.synthesisCount == 1)
        let initialRange = try #require(harness.session.currentCue?.sourceUTF16Range)
        let initialAudioPlays = playedSources(harness.controller).filter { self.isAudioPlay($0) }.count

        // 同一 profile 未强制：只同步 provider，不重置播放、不重播、不重新合成。
        let eventsBeforeDedupe = harness.controller.events.count
        harness.session.switchProfile(profile)
        #expect(harness.session.phase == .playing)
        #expect(harness.controller.events.count == eventsBeforeDedupe)
        #expect(playedSources(harness.controller).filter { self.isAudioPlay($0) }.count == initialAudioPlays)
        #expect(provider.synthesisCount == 1)

        // 同标识同音色但强制重配（例如保存了新的凭据）：完整切换并重播当前句。
        let eventsBeforeForce = harness.controller.events.count
        harness.session.switchProfile(profile, forceReconfigure: true)
        await waitUntil("强制重配后重新起播") {
            harness.session.phase == .playing
                && self.playedSources(harness.controller).filter { self.isAudioPlay($0) }.count == initialAudioPlays + 1
        }
        let forceEvents = Array(harness.controller.events.dropFirst(eventsBeforeForce))
        #expect(forceEvents.contains(.resetPlayback))
        #expect(harness.session.currentCue?.sourceUTF16Range == initialRange)
        // 同配置同正文命中缓存：重播不需要再次远程合成。
        #expect(provider.synthesisCount == 1)
    }

    @MainActor
    @Test func sameValuePlaybackRateDoesNotRebuildSystemSpeech() async throws {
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

        let provider = makeProvider()
        let harness = try Harness(profile: .defaultSystem, provider: provider)
        defer { harness.cleanup() }

        startSession(harness, chapterIndex: 2, voiceProfile: .defaultSystem)
        await waitUntil("系统语音起播完成") { harness.session.phase == .playing }
        #expect(harness.session.playbackRate == 1.0)
        #expect(playedSources(harness.controller).filter { self.isSystemPlay($0) }.count == 1)

        // 同值设置：不写盘、不 setRate、不重建系统语音。
        harness.controller.resetRecording()
        harness.session.playbackRate = 1.0
        #expect(harness.controller.events.isEmpty)
        #expect(harness.session.phase == .playing)

        // 改变倍速：先同步播放器速率，再按新速率从当前句重建系统语音。
        let rangeBefore = try #require(harness.session.currentCue?.sourceUTF16Range)
        harness.session.playbackRate = 1.5
        #expect(harness.controller.events.contains(.setRate(1.5)))
        #expect(playedSources(harness.controller).filter { self.isSystemPlay($0) }.count == 1)
        #expect(harness.session.currentCue?.sourceUTF16Range == rangeBefore)
        #expect(harness.session.phase == .playing)
    }

    @MainActor
    @Test func unifiedSetPlaybackRateShortCircuitsSameValueAndRebuildsSystemSpeech() async throws {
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

        let provider = makeProvider()
        let harness = try Harness(profile: .defaultSystem, provider: provider)
        defer { harness.cleanup() }

        startSession(harness, chapterIndex: 2, voiceProfile: .defaultSystem)
        await waitUntil("系统语音起播完成") { harness.session.phase == .playing }
        #expect(playedSources(harness.controller).filter { self.isSystemPlay($0) }.count == 1)

        // 统一入口同值短路：不写盘、不 setRate、不重建系统语音。
        harness.controller.resetRecording()
        harness.session.setPlaybackRate(1.0)
        #expect(harness.controller.events.isEmpty)
        #expect(harness.session.phase == .playing)
        #expect(harness.session.playbackRate == 1.0)

        // 统一入口真实改值：仍走 playbackRate.didSet 的唯一保存/应用路径。
        let rangeBefore = try #require(harness.session.currentCue?.sourceUTF16Range)
        harness.session.setPlaybackRate(1.5)
        #expect(harness.controller.events.contains(.setRate(1.5)))
        #expect(harness.session.playbackRate == 1.5)
        #expect(defaults.float(forKey: rateKey) == 1.5)
        #expect(playedSources(harness.controller).filter { self.isSystemPlay($0) }.count == 1)
        #expect(harness.session.currentCue?.sourceUTF16Range == rangeBefore)
        #expect(harness.session.phase == .playing)
    }
}
