import AVFoundation
import Foundation
import Testing
@testable import mtsk

#if DEBUG
/// 可控系统语音合成器替身：不触发真实发声与自然 delegate 回调，只记录命令并维护 speaking/paused 状态。
@MainActor
private final class ControllableSystemSpeechSynthesizer: SystemSpeechSynthesizing {
    weak var delegate: (any AVSpeechSynthesizerDelegate)?
    var isSpeaking = false
    var isPaused = false
    private(set) var speakCount = 0
    private(set) var pauseCount = 0
    private(set) var continueCount = 0
    private(set) var stopCount = 0

    func speak(_ utterance: AVSpeechUtterance) {
        speakCount += 1
        isSpeaking = true
        isPaused = false
    }

    @discardableResult func continueSpeaking() -> Bool {
        continueCount += 1
        isPaused = false
        isSpeaking = true
        return true
    }

    @discardableResult func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        pauseCount += 1
        isPaused = true
        return true
    }

    @discardableResult func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        stopCount += 1
        isSpeaking = false
        isPaused = false
        return true
    }
}
#endif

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

    /// 当前环境是否可能整场收不到系统语音的 `willSpeakRange` 逐字回调。
    /// 只用于「首个信号未出现」这一种证据；已收到首信号之后的续报断言不受它影响。
    /// 模拟器不提供系统语音输出，真机已验证通过，属测试环境限制而非产品回归。
    /// 判据取编译期模拟器条件而不是 `CI` 环境变量：`xcodebuild test` 不把 `SIMCTL_CHILD_*`
    /// 透传给测试宿主进程，工作流的 `SIMCTL_CHILD_CI` 从未生效（run 53124246088 即落在非 CI 分支）。
    private var cannotObserveSystemSpeechCallbacks: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        let env = ProcessInfo.processInfo.environment
        return env["CI"] == "true" || env["GITHUB_ACTIONS"] == "true"
        #endif
    }

    @discardableResult
    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 6.0,
        recordTimeoutIssue: Bool = true,
        _ condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        if recordTimeoutIssue {
            Issue.record("等待超时：\(description)")
        }
        return false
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
        // 下面按证据分三类，豁免互不复用：
        // 1) 全程未观测到首个真实信号：模拟器无系统语音输出（基线 run 52989920070），属环境限制，
        //    记为已知问题；真机等不到信号仍按真实失败处理。
        // 2) 已观测到首信号，但起播阶段就回调完整段语音：模拟器无实时音频输出，可能在极短时间内
        //    一次性回调完（run 53003109446 起播即 7 个范围），暂停时已无残余语音，
        //    恢复后本就不该有新范围——本次运行不构成续报验收，记为覆盖缺口。
        // 3) 已观测到首信号且仍有未回调内容：恢复后必须继续回调，任何环境超时都是真实回归（硬门禁）。
        // 范围门线与时序本身另由下方可控合成器用例确定性覆盖。
        let firstRangeObserved = await waitUntil(
            "系统语音开始回调范围",
            timeout: 20.0,
            recordTimeoutIssue: false
        ) { !ranges.isEmpty }
        if firstRangeObserved {
            #expect(!ranges.isEmpty)
            #expect(ranges.allSatisfy { $0.location >= 42 })
        } else if cannotObserveSystemSpeechCallbacks {
            withKnownIssue("环境未能观测系统语音逐字回调（模拟器限制，真机已验证通过）", isIntermittent: true) {
                #expect(!ranges.isEmpty)
            }
        } else {
            Issue.record("等待超时：系统语音开始回调范围")
        }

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
        if firstRangeObserved {
            // 用「已回调范围是否覆盖全文」区分无残余语音与有内容却收不到续报：
            // 后者是真实回归，不再按环境降级，模拟器与真机同为硬断言。
            // NSRange 以 UTF-16 计长，全文长度按 NSString 取，避免与 Character 计数混用。
            let utteranceLength = (longText as NSString).length
            let deliveredTail = ranges.last.map { $0.location + $0.length - 42 } ?? 0
            if deliveredTail >= utteranceLength {
                // 模拟器无实时音频输出，起播阶段就可能回调完整段（基线 run 53003109446 起播即 7 个范围），
                // 暂停时已无残余语音，恢复后本不该有新范围。本次运行覆盖不到真实续报，记为覆盖缺口；
                // 不等于续报通过，发布前须用当前签名候选真机验证实际朗读与暂停后恢复。
                withKnownIssue(
                    "起播阶段已回调完整段语音，本次运行无法覆盖暂停后真实续报（覆盖缺口，需真机验证）",
                    isIntermittent: true
                ) {
                    #expect(ranges.count > rangesAtPause)
                }
            } else {
                let resumedWithRanges = await waitUntil(
                    "恢复后继续收到后续范围",
                    recordTimeoutIssue: false
                ) { ranges.count > rangesAtPause }
                if !resumedWithRanges {
                    Issue.record("等待超时：恢复后继续收到后续范围（仍有未回调内容，属真实回归）")
                }
                #expect(ranges.count > rangesAtPause)
            }
        } else if cannotObserveSystemSpeechCallbacks {
            withKnownIssue("环境全程无系统语音逐字回调（覆盖缺口，需真机验证）", isIntermittent: true) {
                #expect(ranges.count > rangesAtPause)
            }
        } else {
            Issue.record("等待超时：恢复后继续收到后续范围")
        }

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

    @Test func systemSpeechRangeGateMapsOffsetsAndFiltersPauseResumeStop() async throws {
        // 使用可控合成器事件源：真实 play 走完整控制器路径，但不会产生自然语音回调干扰断言。
        let synthesizer = ControllableSystemSpeechSynthesizer()
        let controller = AudioPlaybackController(speechSynthesizer: synthesizer)
        try await controller.prepareSystemVoice()
        var ranges: [NSRange] = []
        controller.onSystemSpeechRange = { ranges.append($0) }
        let longText = String(repeating: "这是用于验证系统语音范围回调与代际过滤的长句。", count: 8)

        try controller.play(
            source: .system(text: longText, voiceIdentifier: "zh-CN", speed: 1.0, pitch: 1.0),
            rate: 1.0,
            systemBaseOffset: 42
        )
        #expect(controller.isPlaying)
        #expect(controller.isSystemSpeech)
        #expect(synthesizer.speakCount == 1)
        #expect(synthesizer.isSpeaking)
        #expect(ranges.isEmpty)

        // 走真实 delegate 入口：字符范围应换算成带基址的绝对 UTF-16 坐标。
        controller.simulateSystemSpeechRangeForTesting(NSRange(location: 10, length: 2))
        await waitUntil("系统语音范围回调换算基址") {
            ranges == [NSRange(location: 52, length: 2)]
        }
        #expect(ranges == [NSRange(location: 52, length: 2)])

        // 暂停前排队、尚未被 MainActor 消费的旧代际回调必须被丢弃。
        controller.simulateSystemSpeechRangeForTesting(NSRange(location: 20, length: 2))
        controller.pause()
        #expect(!controller.isPlaying)
        #expect(synthesizer.pauseCount == 1)
        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(ranges.count == 1)

        // 恢复后新代际回调正常送达，并继续按基址换算。
        controller.resume()
        #expect(controller.isPlaying)
        #expect(synthesizer.continueCount == 1)
        controller.simulateSystemSpeechRangeForTesting(NSRange(location: 30, length: 2))
        await waitUntil("恢复后新代际范围回调") { ranges.count == 2 }
        #expect(ranges.last == NSRange(location: 72, length: 2))

        // 停止后旧 utterance 的迟到回调不得补发范围。
        controller.simulateSystemSpeechRangeForTesting(NSRange(location: 40, length: 2))
        controller.stop()
        #expect(synthesizer.stopCount == 1)
        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(!controller.isPlaying)
        #expect(!controller.isSystemSpeech)
        #expect(ranges.count == 2)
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
