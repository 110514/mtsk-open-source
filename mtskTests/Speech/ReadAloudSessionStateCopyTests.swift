import Foundation
import Testing
import UIKit
@testable import mtsk

/// PR-22（R3e）：会话状态副本消除后的派生状态口径。
/// `currentSegment` 只读投影 `segments[currentSegmentIndex]`；`isChapterTransitioning`
/// 只由唯一在途章节请求派生（首章异步加载不算切章）。只锁定行为等价与边界，不改既有断言。
@Suite("PR-22 ReadAloudSessionStore derived state (no stored copies)", .serialized)
struct ReadAloudSessionStateCopyTests {

    private struct FixtureFailure: Error {}

    @MainActor
    private final class Harness {
        let temp: TTSRefactorFixtures.TemporaryUserDefaults
        let cache: TTSRefactorFixtures.TemporaryAudioCache
        let controller = RecordingPlaybackController()
        let source: ControlledChapterSource
        let chapters: [ReadAloudChapter]
        let session: ReadAloudSessionStore
        private let previousPrefetch: Bool

        init(profile: TTSProviderProfile, provider: ControlledTTSProvider, chapters: [ReadAloudChapter]) throws {
            guard let temp = TTSRefactorFixtures.TemporaryUserDefaults(prefix: "tts-pr22-state-copy") else {
                throw FixtureFailure()
            }
            let cache = TTSRefactorFixtures.makeTemporaryAudioCache()
            let roleStore = SpeechRoleStore(defaults: temp.defaults)
            let consent = CloudTTSConsentStore(defaults: temp.defaults)
            let credentials = TTSRefactorFixtures.InMemoryCredentialStore()
            let quota = TTSRefactorFixtures.makeQuotaStore(defaults: temp.defaults, secureStore: credentials)
            let gate = TTSRefactorFixtures.makePremiumGate(unlocked: true, defaults: temp.defaults)
            consent.grant(for: profile)
            self.temp = temp
            self.cache = cache
            self.source = ControlledChapterSource(chapters: chapters)
            self.chapters = chapters
            previousPrefetch = TTSProfileStore.shared.enablePrefetch
            TTSProfileStore.shared.enablePrefetch = false
            session = ReadAloudSessionStore(
                playbackController: controller,
                playbackOwnership: PlaybackOwnership(notificationCenter: NotificationCenter()),
                backgroundKeepAlive: BackgroundPlaybackKeepAlive(
                    isBackground: { false },
                    beginTask: { _, _ in UIBackgroundTaskIdentifier(rawValue: 22) },
                    endTask: { _ in }
                ),
                roleStore: roleStore,
                officialGateway: OfficialReaderSpeechGateway(
                    loadConfig: { throw OfficialReaderSpeechError.configurationUnavailable },
                    loadAccess: { throw OfficialReaderSpeechError.accessUnavailable },
                    send: { _ in throw URLError(.badURL) }
                ),
                audioCache: cache.cache,
                quotaStore: quota,
                premiumGateProvider: { gate },
                timerScheduler: { _, _ in ReadAloudTimerHandle(cancel: {}) },
                directorFeatureFlagProvider: { .disabled },
                providerFactory: { _ in provider },
                officialServiceConfiguredProvider: { false },
                profilesProvider: { [profile, .defaultSystem] },
                secureStore: credentials,
                consentStore: consent
            )
        }

        func cleanup() {
            TTSProfileStore.shared.enablePrefetch = previousPrefetch
            cache.cleanup()
            temp.cleanup()
        }
    }

    private func makeProvider() -> ControlledTTSProvider {
        ControlledTTSProvider(kind: .mimo, responder: { request in
            .audio(TTSAudioArtifact(
                audioData: TTSRefactorFixtures.silentWAVData(durationSeconds: 0.2),
                format: request.format, duration: 0.2
            ))
        })
    }

    private func makeChapter(index: Int, text: String) -> ReadAloudChapter {
        ReadAloudChapter(
            index: index, title: "PR-22 第 \(index + 1) 章", text: text,
            sourceID: "pr22-source", chapterID: "pr22-ch\(index)", chapterURL: "pr22://chapter/\(index)"
        )
    }

    @MainActor
    private func start(
        _ harness: Harness,
        profile: TTSProviderProfile,
        chapter: ReadAloudChapter? = nil,
        initialText: String?
    ) {
        let target = chapter ?? harness.chapters[0]
        harness.session.startFromSource(
            context: TTSRefactorFixtures.BookA.context,
            source: harness.source,
            startChapterIndex: target.index,
            initialTitle: target.title,
            initialText: initialText,
            voiceProfile: profile,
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

    // MARK: - 用例

    @MainActor
    @Test func currentSegmentProjectsSegmentsAtCurrentIndex() async throws {
        let chapters = [
            makeChapter(
                index: 0,
                text: "第一段第一句话用来测试当前段的只读投影是否会随分段推进而更新，所以这句话要写得足够长一些。第一段第二句话继续补充长度，保证两段合起来超过一百二十个字符，从而切成两个独立分段。\n\n第二段第一句话用来验证切到下一段之后当前段确实指向新的分段，不会停留在旧副本上。第二段第二句话继续补充长度，让第二段也长到不会被合并到前一段里面去。"
            ),
            makeChapter(index: 1, text: "第二章只有这一句话。")
        ]
        let harness = try Harness(profile: .defaultSystem, provider: makeProvider(), chapters: chapters)
        defer { harness.cleanup() }

        start(harness, profile: .defaultSystem, initialText: chapters[0].text)
        await waitUntil("系统语音起播") { harness.session.phase == .playing }
        let segments = harness.session.segments
        #expect(segments.count == 2)
        #expect(harness.session.currentSegmentIndex == 0)
        #expect(harness.session.currentSegment == segments[0])
        #expect(harness.session.currentSegment?.id == segments[0].id)

        // 第一段逐句读完 → 段下标推进，投影立即指向新段。
        let firstCueCount = try #require(harness.session.segments.first?.cues.count)
        #expect(firstCueCount >= 2)
        for step in 1..<firstCueCount {
            harness.controller.emitFinished()
            await waitUntil("第一段第 \(step + 1) 句起播") {
                harness.session.phase == .playing
                    && harness.session.currentSegmentIndex == 0
                    && harness.session.currentCue?.id == segments[0].cues[step].id
            }
            #expect(harness.session.currentSegment == harness.session.segments[0])
        }
        harness.controller.emitFinished()
        await waitUntil("推进到第二段") { harness.session.currentSegmentIndex == 1 && harness.session.phase == .playing }
        #expect(harness.session.currentSegment == harness.session.segments[1])

        // 回退一段：投影仍指向 segments 当前下标。
        harness.session.previousSegment()
        await waitUntil("回到第一段") { harness.session.currentSegmentIndex == 0 && harness.session.phase == .playing }
        #expect(harness.session.currentSegment == harness.session.segments[0])

        // 当前段失败：状态写回 segments 后，投影读到的是最新内容而不是旧副本。
        harness.controller.emitError(URLError(.timedOut))
        #expect(harness.session.phase.isFailed)
        let currentIndex = harness.session.currentSegmentIndex
        #expect(harness.session.currentSegment == harness.session.segments[currentIndex])
        #expect(harness.session.currentSegment?.state == harness.session.segments[currentIndex].state)
        if let state = harness.session.currentSegment?.state, case .failed = state {} else {
            Issue.record("当前段失败状态应写回 segments 并被 currentSegment 投影读到")
        }

        // 停止保留内容：segments 未清空，投影仍与当前下标一致；全量清空后没有当前段。
        harness.session.stop()
        #expect(harness.session.currentSegment == harness.session.segments[harness.session.currentSegmentIndex])
        harness.session.discardForAppReset()
        #expect(harness.session.segments.isEmpty)
        #expect(harness.session.currentSegment == nil)
    }

    @MainActor
    @Test func chapterTransitionFlagFollowsSingleInFlightRequest() async throws {
        let chapters = [
            makeChapter(index: 0, text: "第一章用于切章状态验证。"),
            makeChapter(index: 1, text: "第二章用于切章状态验证。")
        ]
        let harness = try Harness(profile: .defaultSystem, provider: makeProvider(), chapters: chapters)
        defer { harness.cleanup() }

        // 下一章正文预取不受音频预取开关控制：短章起播就会拉下一章正文，hold 必须在请求发出前设置。
        harness.source.hold(0)
        harness.source.hold(1)

        // 首章异步加载：phase=preparing，但不是切章请求。
        start(harness, profile: .defaultSystem, initialText: nil)
        await waitUntil("停在首章加载") {
            harness.session.phase == .preparing && harness.source.requests.contains(.chapter(index: 0))
        }
        #expect(!harness.session.isChapterTransitioning)
        harness.source.release(0)
        // 起播后第 2 章正文预取已发出并挂起在 hold(1) 上；等它真正发出后再进入切章。
        await waitUntil("首章起播且下一章预取已挂起") {
            harness.session.phase == .playing
                && harness.session.currentChapterIndex == 0
                && harness.source.requests.contains(.next(after: 0))
        }
        #expect(!harness.session.isChapterTransitioning)

        // 切章请求在途：标记为 true；挂起期间保持切章态，重复的切章/跳章请求被忽略。
        harness.session.nextChapter()
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(harness.session.phase == .transitioningChapter)
        #expect(harness.session.isChapterTransitioning)
        #expect(harness.session.currentChapterIndex == 0)
        let requestsDuringTransition = harness.source.requests
        harness.session.nextChapter()
        harness.session.previousChapter()
        harness.session.jumpToChapter(index: 0)
        #expect(harness.source.requests == requestsDuringTransition)
        #expect(harness.session.phase == .transitioningChapter)
        #expect(harness.session.isChapterTransitioning)

        // 切章完成：标记随请求结束清除。
        harness.source.release(1)
        await waitUntil("第二章起播") { harness.session.currentChapterIndex == 1 && harness.session.phase == .playing }
        #expect(!harness.session.isChapterTransitioning)

        // 跳章失败：请求结束，标记清除且可重新发起（不被残留标记卡住）。
        harness.source.fail(0, with: URLError(.cannotConnectToHost))
        harness.session.jumpToChapter(index: 0)
        await waitUntil("跳章失败") { harness.session.phase.isFailed }
        #expect(!harness.session.isChapterTransitioning)

        // 重新跳回第 1 章前先 hold(1)：跳章成功起播后会立刻预取第 2 章正文。
        harness.source.clearFailure(0)
        harness.source.hold(1)
        harness.session.jumpToChapter(index: 0)
        await waitUntil("重新跳章成功且下一章预取已挂起") {
            harness.session.currentChapterIndex == 0 && harness.session.phase == .playing
                && harness.source.requests.filter { $0 == .next(after: 0) }.count >= 2
        }
        #expect(!harness.session.isChapterTransitioning)

        // 切章在途时停止：标记清除，迟到的章节结果不得改变新状态。
        harness.session.nextChapter()
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(harness.session.phase == .transitioningChapter)
        #expect(harness.session.isChapterTransitioning)
        let requestsBeforeStop = harness.source.requests
        harness.session.nextChapter()
        harness.session.jumpToChapter(index: 1)
        #expect(harness.source.requests == requestsBeforeStop)
        harness.session.stop()
        #expect(!harness.session.isChapterTransitioning)
        #expect(harness.session.phase == .idle)
        harness.source.release(1)
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(harness.session.phase == .idle)
        #expect(harness.session.currentChapterIndex == 0)
        #expect(!harness.session.isChapterTransitioning)
    }
}
