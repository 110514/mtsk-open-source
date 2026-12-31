import AVFoundation
import Foundation
import Testing
@testable import mtsk

/// PR-28（R5 命令序列基线，仅测试）：用真实 `AudioPlaybackController` 跑通
/// 单段文件 / 连续队列 / 系统语音的起停、暂停恢复、切段与系统中断命令序列。
/// 断言只观察 `AudioPlaybackControlling` 的公开契约与既有回调，不改生产代码。
@Suite("R5 AudioPlaybackController command sequences", .serialized)
@MainActor
struct AudioPlaybackControllerCommandSequenceTests {

    private func makeWAVFile(seconds: Double, name: String) throws -> URL {
        let data = TTSRefactorFixtures.silentWAVData(durationSeconds: seconds)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("playback-seq-\(name)-\(UUID().uuidString).wav")
        try data.write(to: url)
        return url
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 6.0,
        _ condition: @escaping @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        Issue.record("等待超时：\(description)")
    }

    @Test func singleAudioFileStartPauseResumeSeekStopSequence() async throws {
        let controller = AudioPlaybackController()
        let url = try makeWAVFile(seconds: 3.0, name: "single")
        defer { try? FileManager.default.removeItem(at: url) }

        var states: [Bool] = []
        var finished = 0
        controller.onPlaybackStateChanged = { states.append($0) }
        controller.onPlaybackFinished = { finished += 1 }

        controller.playFile(at: url, rate: 1.0)
        #expect(controller.isPlaying)
        #expect(!controller.isSystemSpeech)
        #expect(controller.supportsTimeSeek)
        #expect(controller.hasSeekableAudio)
        #expect(abs(controller.duration - 3.0) < 0.05)
        #expect(states == [true])
        await waitUntil("单段文件开始推进") { controller.currentTime > 0.05 }

        controller.pause()
        #expect(!controller.isPlaying)
        controller.pause()
        #expect(!controller.isPlaying)
        #expect(states == [true, false])

        controller.seek(to: 1.0)
        await waitUntil("文件 seek 到 1.0s") { abs(controller.currentTime - 1.0) < 0.3 }

        controller.setRate(1.5)
        #expect(controller.currentRate == 1.5)
        controller.resume()
        #expect(controller.isPlaying)
        #expect(states == [true, false, true])

        controller.stop()
        #expect(!controller.isPlaying)
        #expect(!controller.hasSeekableAudio)
        #expect(controller.duration == 0)
        #expect(controller.currentTime == 0)
        #expect(states == [true, false, true, false])
        #expect(finished == 0)

        // 停止后没有有效音频：resume 不假成功、不重复状态回调。
        controller.resume()
        #expect(!controller.isPlaying)
        #expect(states == [true, false, true, false])
    }

    @Test func continuousQueueAdvancesInOrderThenFinishes() async throws {
        let controller = AudioPlaybackController()
        let first = try makeWAVFile(seconds: 0.8, name: "q1")
        let second = try makeWAVFile(seconds: 0.8, name: "q2")
        let third = try makeWAVFile(seconds: 0.8, name: "q3")
        defer {
            for url in [first, second, third] { try? FileManager.default.removeItem(at: url) }
        }

        var states: [Bool] = []
        var advanced: [String] = []
        var finished = 0
        controller.onPlaybackStateChanged = { states.append($0) }
        controller.onQueuedSegmentAdvanced = { segmentID, _ in advanced.append(segmentID) }
        controller.onPlaybackFinished = { finished += 1 }

        controller.playFile(at: first, rate: 1.0)
        #expect(controller.isPlaying)
        controller.syncQueuedAudioFiles([
            QueuedAudioSegment(segmentID: "seg-2", fileURL: second),
            QueuedAudioSegment(segmentID: "seg-3", fileURL: third)
        ])
        #expect(controller.isPlaying)
        #expect(controller.hasSeekableAudio)

        await waitUntil("连续队列依次推进到 seg-3") { advanced == ["seg-2", "seg-3"] }
        await waitUntil("队列最后一段播完") { finished == 1 && !controller.isPlaying }
        #expect(advanced == ["seg-2", "seg-3"])
        #expect(states == [true, false])
        #expect(!controller.hasSeekableAudio)

        controller.stop()
        #expect(states == [true, false])
    }

    @Test func systemSpeechStartPauseResumeStopSequence() async throws {
        let controller = AudioPlaybackController()
        // 先确认系统语音环境可用；语音目录为空时在这里给出明确失败原因，而不是在后续时序断言里含糊超时。
        try await controller.prepareSystemVoice()
        var states: [Bool] = []
        var ranges: [NSRange] = []
        controller.onPlaybackStateChanged = { states.append($0) }
        controller.onSystemSpeechRange = { ranges.append($0) }
        let longText = String(repeating: "这是用于验证系统语音起停与暂停恢复的长句。", count: 8)

        try controller.play(
            source: .system(text: longText, voiceIdentifier: "zh-CN", speed: 1.0, pitch: 1.0),
            rate: 1.0,
            systemBaseOffset: 42
        )
        #expect(controller.isPlaying)
        #expect(controller.isSystemSpeech)
        #expect(!controller.supportsTimeSeek)
        #expect(!controller.hasSeekableAudio)
        #expect(controller.systemSpeechBaseOffset == 42)
        #expect(states == [true])

        // 等到真实 utterance 已开始回调逐字范围，而不是只凭同步标志位判断"在播"。
        // CI 模拟器首次启动语音合成冷启动可能超过 6s，这里给足 20s 上限并保留真实信号断言。
        await waitUntil("系统语音开始回调范围", timeout: 20.0) { !ranges.isEmpty }
        #expect(!ranges.isEmpty)

        controller.pause()
        #expect(!controller.isPlaying)
        #expect(states == [true, false])
        // 暂停后先让在途回调落定，再验证范围与时间轴都冻结。
        try await Task.sleep(nanoseconds: 80_000_000)
        let rangesAtPause = ranges.count
        let timeAtPause = controller.currentTime
        try await Task.sleep(nanoseconds: 320_000_000)
        #expect(ranges.count == rangesAtPause)
        #expect(abs(controller.currentTime - timeAtPause) < 0.05)

        controller.resume()
        #expect(controller.isPlaying)
        #expect(states == [true, false, true])
        await waitUntil("恢复后继续收到后续范围") { ranges.count > rangesAtPause }
        #expect(ranges.count > rangesAtPause)

        controller.seek(to: 5)
        controller.setRate(1.5)
        #expect(controller.currentRate == 1.5)

        controller.stop()
        #expect(!controller.isPlaying)
        #expect(!controller.isSystemSpeech)
        #expect(controller.systemSpeechBaseOffset == 0)
        #expect(states == [true, false, true, false])
        let statesAfterStop = states
        let rangesAfterStop = ranges.count
        // 停止后旧 utterance 的迟到回调不得改变播放状态或补发范围。
        try await Task.sleep(nanoseconds: 320_000_000)
        #expect(states == statesAfterStop)
        #expect(ranges.count == rangesAfterStop)
        #expect(!controller.isPlaying)
        #expect(!controller.isSystemSpeech)

        controller.resume()
        #expect(!controller.isPlaying)
        #expect(states == statesAfterStop)
    }

    @Test func audioInterruptionPausesExternallyAndResumesOnlyViaExplicitCommand() async throws {
        let controller = AudioPlaybackController()
        let url = try makeWAVFile(seconds: 3.0, name: "interrupt")
        defer { try? FileManager.default.removeItem(at: url) }

        var pausedExternally = 0
        var shouldResumeExternally = 0
        controller.onPlaybackPausedExternally = { pausedExternally += 1 }
        controller.onPlaybackShouldResumeExternally = { shouldResumeExternally += 1 }

        controller.playFile(at: url, rate: 1.0)
        #expect(controller.isPlaying)

        let session = AVAudioSession.sharedInstance()
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: session,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        #expect(!controller.isPlaying)
        #expect(pausedExternally == 1)

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: session,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            ]
        )
        // 中断结束只发"允许恢复"回调，控制器不自行起播；由会话按自身意图显式恢复。
        #expect(shouldResumeExternally == 1)
        #expect(!controller.isPlaying)

        controller.resume()
        #expect(controller.isPlaying)
        controller.stop()
        #expect(!controller.isPlaying)

        // 用户手动暂停期间收到中断结束：不得发允许恢复回调。
        controller.playFile(at: url, rate: 1.0)
        controller.pause()
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: session,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            ]
        )
        #expect(shouldResumeExternally == 1)
        #expect(!controller.isPlaying)
        controller.stop()
    }
}
