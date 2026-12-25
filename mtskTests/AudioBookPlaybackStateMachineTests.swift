import Foundation
import XCTest
@testable import mtsk

/// 有声书播放状态机回归测试：验证播放意图、抢占让路、中断结算、切章、手动重试与异步登录恢复的状态跃迁。
final class AudioBookPlaybackStateMachineTests: XCTestCase {

    // MARK: - 缺陷回归用例（修复前失败、修复后通过）

    /// 回归 1：用户当下点击「重试」必须恢复播放意图并重置旧章刷新记账，
    /// 否则重取音频流后会被 startPlayerPlaybackAutomatically 拦下导致加载完不起播。
    func testExplicitRetryAfterPlaybackFailureRestoresAutoPlayIntent() {
        var sm = AudioBookPlaybackStateMachine()
        XCTAssertEqual(
            sm.handlePlaybackFailure(chapterKey: "src|ch1", playerID: 1, itemID: 11, generation: 1),
            .refresh
        )
        sm.markPlaybackFailed()
        XCTAssertFalse(sm.wantsPlayback)
        XCTAssertFalse(sm.canAutoPlay)
        XCTAssertTrue(sm.requiresFreshStream)

        XCTAssertTrue(sm.beginExplicitRetry())
        XCTAssertTrue(sm.wantsPlayback)
        XCTAssertTrue(sm.canAutoPlay)
        // 旧章自动刷新记账也已清零，重试成功后的新流若再次过期仍享有 1 次自动刷新。
        XCTAssertEqual(
            sm.handlePlaybackFailure(chapterKey: "src|ch1", playerID: 2, itemID: 22, generation: 2),
            .refresh
        )
    }

    /// 回归 2（上游 P2 对照 A）：正常等待登录期间未发生暂停、切章、离开、中断或抢占，
    /// 登录完成后凭证校验通过并允许恢复播放（涵盖加载鉴权失败与流失败后去登录两种起点）。
    func testAuthRecoveryResumesWhenChapterAndIntentUnchanged() {
        var loadingFailed = AudioBookPlaybackStateMachine()
        let loadTicket = loadingFailed.makeAuthRecoveryTicket(chapterID: "ch-1")
        XCTAssertTrue(loadingFailed.beginAuthRecovery(ticket: loadTicket, currentChapterID: "ch-1"))
        XCTAssertTrue(loadingFailed.wantsPlayback)
        XCTAssertTrue(loadingFailed.canAutoPlay)
        // 同一凭证不可重复生效（已推进 intentGeneration）。
        XCTAssertFalse(loadingFailed.beginAuthRecovery(ticket: loadTicket, currentChapterID: "ch-1"))

        var streamFailed = AudioBookPlaybackStateMachine()
        streamFailed.markPlaybackFailed()
        let failedTicket = streamFailed.makeAuthRecoveryTicket(chapterID: "ch-1")
        XCTAssertTrue(streamFailed.beginAuthRecovery(ticket: failedTicket, currentChapterID: "ch-1"))
        XCTAssertTrue(streamFailed.wantsPlayback)
        XCTAssertTrue(streamFailed.canAutoPlay)
    }

    /// 回归 3（上游 P2 对照 B）：等待登录期间另一个播放器接管所有权或用户主动暂停/切章/拔耳机/离开，
    /// 迟到的登录完成回调必须被拒绝（走 `.skipped`），不得清掉让路标志或覆盖较新暂停意图。
    func testLateAuthRecoveryDoesNotOverrideNewerYieldPauseChapterSwitchOrLeave() {
        // B1：等待登录期间其他播放器抢占出声权
        var yielded = AudioBookPlaybackStateMachine()
        let yieldTicket = yielded.makeAuthRecoveryTicket(chapterID: "ch-1")
        yielded.yieldToOtherPlayback()
        XCTAssertFalse(yielded.beginAuthRecovery(ticket: yieldTicket, currentChapterID: "ch-1"))
        XCTAssertTrue(yielded.yieldedToOtherPlayback)
        XCTAssertFalse(yielded.wantsPlayback)
        XCTAssertFalse(yielded.canAutoPlay)

        // B2：等待登录期间用户主动暂停
        var paused = AudioBookPlaybackStateMachine()
        let pauseTicket = paused.makeAuthRecoveryTicket(chapterID: "ch-1")
        paused.pause(preservingIntent: false)
        XCTAssertFalse(paused.beginAuthRecovery(ticket: pauseTicket, currentChapterID: "ch-1"))
        XCTAssertFalse(paused.wantsPlayback)
        XCTAssertFalse(paused.canAutoPlay)

        // B3：等待登录期间用户切到别的章节
        var switched = AudioBookPlaybackStateMachine()
        let switchTicket = switched.makeAuthRecoveryTicket(chapterID: "ch-1")
        XCTAssertTrue(switched.beginChapterSwitch())
        XCTAssertFalse(switched.beginAuthRecovery(ticket: switchTicket, currentChapterID: "ch-2"))

        // B4：等待登录期间耳机断连或来电中断或离开播放页
        var unplugged = AudioBookPlaybackStateMachine()
        let unplugTicket = unplugged.makeAuthRecoveryTicket(chapterID: "ch-1")
        unplugged.routeUnavailable()
        XCTAssertFalse(unplugged.beginAuthRecovery(ticket: unplugTicket, currentChapterID: "ch-1"))
        XCTAssertFalse(unplugged.wantsPlayback)

        var interrupted = AudioBookPlaybackStateMachine()
        let callTicket = interrupted.makeAuthRecoveryTicket(chapterID: "ch-1")
        interrupted.interruptionBegan(isEffectivelyPlaying: true)
        XCTAssertFalse(interrupted.beginAuthRecovery(ticket: callTicket, currentChapterID: "ch-1"))

        var left = AudioBookPlaybackStateMachine()
        let leaveTicket = left.makeAuthRecoveryTicket(chapterID: "ch-1")
        left.leave()
        XCTAssertFalse(left.beginAuthRecovery(ticket: leaveTicket, currentChapterID: "ch-1"))
    }

    /// 回归 4：缓冲取流期间被朗读/视频抢占出声权后，必须同步收回播放意图：
    /// 首次点播放应走 resume 而非 pause，退后台不得误持保活。
    func testYieldingDuringBufferingClearsIntentSoFirstToggleResumesAndDropsBackgroundKeepAlive() {
        var sm = AudioBookPlaybackStateMachine()
        XCTAssertTrue(sm.wantsPlayback)

        sm.yieldToOtherPlayback()
        XCTAssertTrue(sm.yieldedToOtherPlayback)
        XCTAssertFalse(sm.wantsPlayback)
        XCTAssertFalse(sm.canAutoPlay)
        XCTAssertFalse(sm.shouldClaimOwnershipForRemoteCommands)
        XCTAssertFalse(
            sm.shouldSustainBackgroundGap(
                isLoadingURL: true,
                isWaitingToPlay: true,
                isPlaying: false,
                currentTime: 0,
                duration: 0
            )
        )

        XCTAssertEqual(
            sm.resolveTogglePlayPause(
                hasError: false,
                isPlaying: false,
                isLoadingURL: true,
                hasPendingResumeTime: true,
                isRestoringPosition: false
            ),
            .resume
        )

        let outcome = sm.requestResume(hasPlayer: true, playerOrItemFailed: false, isLoadingURL: false)
        XCTAssertEqual(outcome, .init(action: .startPlayback, clearedInterruption: false))
        XCTAssertFalse(sm.yieldedToOtherPlayback)
        XCTAssertTrue(sm.canAutoPlay)
        XCTAssertTrue(sm.shouldClaimOwnershipForRemoteCommands)
    }

    /// 回归 5：未补发 `.ended` 的音频中断残留期间，用户手动切章/下一章必须清除中断标志，
    /// 使新章节加载完成后正常自动起播，且迟到的 `.ended` 不得清掉新意图。
    func testChapterSwitchClearsStuckInterruptionSoNewChapterAutoPlays() {
        var sm = AudioBookPlaybackStateMachine()
        sm.interruptionBegan(isEffectivelyPlaying: true)
        XCTAssertTrue(sm.interruption.isInterrupted)
        XCTAssertFalse(sm.canAutoPlay)

        XCTAssertTrue(sm.beginChapterSwitch())
        XCTAssertFalse(sm.interruption.isInterrupted)
        XCTAssertTrue(sm.canAutoPlay)

        XCTAssertEqual(sm.interruptionEnded(shouldResumeOption: false), .ignore)
        XCTAssertTrue(sm.wantsPlayback)
        XCTAssertTrue(sm.canAutoPlay)
    }

    // MARK: - 生命周期状态矩阵验证

    func testRequestResumeCoversAllPlaybackStates() {
        var endOfChapter = AudioBookPlaybackStateMachine()
        endOfChapter.markStopAtChapterEnd()
        XCTAssertFalse(endOfChapter.wantsPlayback)
        XCTAssertTrue(endOfChapter.resumesAtNextChapter)
        XCTAssertEqual(
            endOfChapter.requestResume(hasPlayer: true, playerOrItemFailed: false, isLoadingURL: false),
            .init(action: .advanceToNextChapter, clearedInterruption: false)
        )
        XCTAssertFalse(endOfChapter.resumesAtNextChapter)
        XCTAssertTrue(endOfChapter.wantsPlayback)

        var inFlight = AudioBookPlaybackStateMachine()
        inFlight.markPlaybackFailed()
        XCTAssertEqual(
            inFlight.requestResume(hasPlayer: false, playerOrItemFailed: false, isLoadingURL: true),
            .init(action: .waitForInFlightLoad, clearedInterruption: false)
        )
        XCTAssertTrue(inFlight.wantsPlayback)

        var needsRefresh = AudioBookPlaybackStateMachine()
        needsRefresh.markPlaybackFailed()
        XCTAssertEqual(
            needsRefresh.requestResume(hasPlayer: true, playerOrItemFailed: false, isLoadingURL: false),
            .init(action: .loadChapter(forceRefresh: true), clearedInterruption: false)
        )

        var coldStart = AudioBookPlaybackStateMachine()
        coldStart.pause(preservingIntent: false)
        XCTAssertEqual(
            coldStart.requestResume(hasPlayer: false, playerOrItemFailed: false, isLoadingURL: false),
            .init(action: .loadChapter(forceRefresh: false), clearedInterruption: false)
        )

        var stuck = AudioBookPlaybackStateMachine()
        stuck.interruptionBegan(isEffectivelyPlaying: true)
        XCTAssertEqual(
            stuck.requestResume(hasPlayer: true, playerOrItemFailed: false, isLoadingURL: false),
            .init(action: .startPlayback, clearedInterruption: true)
        )
        XCTAssertFalse(stuck.interruption.isInterrupted)
    }

    func testInterruptionEndedRespectsUserPauseYieldAndRouteUnavailable() {
        var pausedDuringCall = AudioBookPlaybackStateMachine()
        pausedDuringCall.interruptionBegan(isEffectivelyPlaying: true)
        pausedDuringCall.pause(preservingIntent: false)
        XCTAssertEqual(pausedDuringCall.interruptionEnded(shouldResumeOption: true), .stop)
        XCTAssertFalse(pausedDuringCall.wantsPlayback)

        var yieldedDuringCall = AudioBookPlaybackStateMachine()
        yieldedDuringCall.interruptionBegan(isEffectivelyPlaying: true)
        yieldedDuringCall.yieldToOtherPlayback()
        XCTAssertEqual(yieldedDuringCall.interruptionEnded(shouldResumeOption: true), .stop)
        XCTAssertFalse(yieldedDuringCall.wantsPlayback)

        var unplugged = AudioBookPlaybackStateMachine()
        unplugged.interruptionBegan(isEffectivelyPlaying: true)
        unplugged.routeUnavailable()
        XCTAssertFalse(unplugged.wantsPlayback)
        XCTAssertFalse(unplugged.interruption.isInterrupted)
        XCTAssertEqual(unplugged.interruptionEnded(shouldResumeOption: true), .ignore)
        XCTAssertFalse(unplugged.wantsPlayback)
    }

    func testLeaveBlocksAllSubsequentPlaybackChapterSwitchesAndRetries() {
        var sm = AudioBookPlaybackStateMachine()
        sm.markStopAtChapterEnd()
        sm.interruptionBegan(isEffectivelyPlaying: true)
        sm.leave()

        XCTAssertTrue(sm.hasLeftPlayer)
        XCTAssertFalse(sm.wantsPlayback)
        XCTAssertFalse(sm.resumesAtNextChapter)
        XCTAssertFalse(sm.interruption.isInterrupted)
        XCTAssertFalse(sm.canAutoPlay)
        XCTAssertFalse(sm.shouldClaimOwnershipForRemoteCommands)
        XCTAssertFalse(sm.beginChapterSwitch())
        XCTAssertFalse(sm.beginExplicitRetry())
        XCTAssertEqual(
            sm.requestResume(hasPlayer: true, playerOrItemFailed: false, isLoadingURL: false),
            .init(action: .ignore, clearedInterruption: false)
        )
    }

    func testStreamAutoRefreshValidationDelegatesToUnifiedState() throws {
        var sm = AudioBookPlaybackStateMachine()
        XCTAssertEqual(
            sm.handlePlaybackFailure(chapterKey: "src|ch1", playerID: 1, itemID: 10, generation: 1),
            .refresh
        )
        let pending = try XCTUnwrap(sm.pendingAutoRefresh)
        sm.yieldToOtherPlayback()
        XCTAssertFalse(
            sm.validatePendingRefresh(pending, chapterKey: "src|ch1", playerID: 1, itemID: 10, generation: 1)
        )
        _ = sm.requestResume(hasPlayer: true, playerOrItemFailed: false, isLoadingURL: false)
        XCTAssertEqual(
            sm.handlePlaybackFailure(chapterKey: "src|ch1", playerID: 2, itemID: 20, generation: 2),
            .refresh
        )
    }
}
