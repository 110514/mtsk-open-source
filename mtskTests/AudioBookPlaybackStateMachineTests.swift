import Foundation
import XCTest
@testable import mtsk

/// 有声书播放状态机回归测试：验证播放意图、抢占让路、中断结算、切章与重试统一收口后的状态跃迁。
final class AudioBookPlaybackStateMachineTests: XCTestCase {

    // MARK: - 缺陷回归用例（修复前失败、修复后通过）

    /// 回归 1：播放失败清掉意图后，用户点「重试」必须恢复播放意图并重置旧章刷新记账，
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
        XCTAssertTrue(
            sm.canStartPlaybackAutomatically(
                hasPendingResumeTime: false,
                isRestoringPosition: false,
                isPlaying: false
            )
        )
        // 旧章自动刷新记账也已清零，重试成功后的新流若再次过期仍享有 1 次自动刷新。
        XCTAssertEqual(
            sm.handlePlaybackFailure(chapterKey: "src|ch1", playerID: 2, itemID: 22, generation: 2),
            .refresh
        )
    }

    /// 回归 2：缓冲取流期间被朗读/视频抢占出声权后，必须同步收回播放意图：
    /// 首次点播放应走 resume 而非 pause，退后台不得误持保活，章末不得自动切章。
    func testYieldingDuringBufferingClearsIntentSoFirstToggleResumesAndDropsBackgroundKeepAlive() {
        var sm = AudioBookPlaybackStateMachine()
        XCTAssertTrue(sm.wantsPlayback)

        // 缓冲中（尚未 isPlaying）被朗读或视频抢占。
        sm.yieldToOtherPlayback()
        XCTAssertTrue(sm.yieldedToOtherPlayback)
        XCTAssertFalse(sm.wantsPlayback)
        XCTAssertFalse(sm.canAutoPlay)
        XCTAssertFalse(sm.shouldClaimOwnershipForRemoteCommands)
        XCTAssertFalse(sm.shouldHandleChapterEnd)
        XCTAssertFalse(
            sm.shouldSustainBackgroundGap(
                isLoadingURL: true,
                isWaitingToPlay: true,
                isPlaying: false,
                currentTime: 0,
                duration: 0
            )
        )

        // 用户切回有声书首次点播放：即便仍在加载或存在恢复位置，也必须走 resume。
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

        // 显式续播后收回控制权。
        let outcome = sm.requestResume(hasPlayer: true, playerOrItemFailed: false, isLoadingURL: false)
        XCTAssertEqual(outcome, .init(action: .startPlayback, clearedInterruption: false))
        XCTAssertFalse(sm.yieldedToOtherPlayback)
        XCTAssertTrue(sm.canAutoPlay)
        XCTAssertTrue(sm.shouldClaimOwnershipForRemoteCommands)
    }

    /// 回归 3：未补发 `.ended` 的音频中断残留期间，用户手动切章/下一章必须清除中断标志，
    /// 使新章节加载完成后正常自动起播，且迟到的 `.ended` 不得清掉新意图。
    func testChapterSwitchClearsStuckInterruptionSoNewChapterAutoPlays() {
        var sm = AudioBookPlaybackStateMachine()
        sm.interruptionBegan(isEffectivelyPlaying: true)
        XCTAssertTrue(sm.interruption.isInterrupted)
        XCTAssertFalse(sm.canAutoPlay)

        sm.beginChapterSwitch()
        XCTAssertFalse(sm.interruption.isInterrupted)
        XCTAssertTrue(sm.canAutoPlay)
        XCTAssertTrue(
            sm.canStartPlaybackAutomatically(
                hasPendingResumeTime: false,
                isRestoringPosition: false,
                isPlaying: false
            )
        )

        // 旧中断的迟到 ended 必须 ignore，不能把新章播停。
        XCTAssertEqual(sm.interruptionEnded(shouldResumeOption: false), .ignore)
        XCTAssertTrue(sm.wantsPlayback)
        XCTAssertTrue(sm.canAutoPlay)
    }

    // MARK: - 生命周期状态矩阵验证

    func testRequestResumeCoversAllPlaybackStates() {
        // 1. 「播完本章」暂停后续播 -> 切下一章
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

        // 2. 流失效且正在取流 -> 仅恢复意图等待当前加载完成
        var inFlight = AudioBookPlaybackStateMachine()
        inFlight.markPlaybackFailed()
        XCTAssertEqual(
            inFlight.requestResume(hasPlayer: false, playerOrItemFailed: false, isLoadingURL: true),
            .init(action: .waitForInFlightLoad, clearedInterruption: false)
        )
        XCTAssertTrue(inFlight.wantsPlayback)

        // 3. 流失效且未在加载 -> forceRefresh 重新取流
        var needsRefresh = AudioBookPlaybackStateMachine()
        needsRefresh.markPlaybackFailed()
        XCTAssertEqual(
            needsRefresh.requestResume(hasPlayer: true, playerOrItemFailed: false, isLoadingURL: false),
            .init(action: .loadChapter(forceRefresh: true), clearedInterruption: false)
        )

        // 4. 无播放器且未失效 -> 普通加载
        var coldStart = AudioBookPlaybackStateMachine()
        coldStart.pause(preservingIntent: false)
        XCTAssertEqual(
            coldStart.requestResume(hasPlayer: false, playerOrItemFailed: false, isLoadingURL: false),
            .init(action: .loadChapter(forceRefresh: false), clearedInterruption: false)
        )

        // 5. 残留中断后续播 -> 标记 clearedInterruption 并起播
        var stuck = AudioBookPlaybackStateMachine()
        stuck.interruptionBegan(isEffectivelyPlaying: true)
        XCTAssertEqual(
            stuck.requestResume(hasPlayer: true, playerOrItemFailed: false, isLoadingURL: false),
            .init(action: .startPlayback, clearedInterruption: true)
        )
        XCTAssertFalse(stuck.interruption.isInterrupted)
    }

    func testInterruptionEndedRespectsUserPauseYieldAndRouteUnavailable() {
        // 中断期间用户主动暂停 -> ended(shouldResume: true) 保持暂停不自动起播
        var pausedDuringCall = AudioBookPlaybackStateMachine()
        pausedDuringCall.interruptionBegan(isEffectivelyPlaying: true)
        pausedDuringCall.pause(preservingIntent: false)
        XCTAssertEqual(pausedDuringCall.interruptionEnded(shouldResumeOption: true), .stop)
        XCTAssertFalse(pausedDuringCall.wantsPlayback)

        // 中断期间被其他播放方抢占 -> ended(shouldResume: true) 不抢回出声权
        var yieldedDuringCall = AudioBookPlaybackStateMachine()
        yieldedDuringCall.interruptionBegan(isEffectivelyPlaying: true)
        yieldedDuringCall.yieldToOtherPlayback()
        XCTAssertEqual(yieldedDuringCall.interruptionEnded(shouldResumeOption: true), .stop)
        XCTAssertFalse(yieldedDuringCall.wantsPlayback)

        // 耳机拔出（routeUnavailable）-> 不外放，迟到 ended 不自动恢复
        var unplugged = AudioBookPlaybackStateMachine()
        unplugged.interruptionBegan(isEffectivelyPlaying: true)
        unplugged.routeUnavailable()
        XCTAssertFalse(unplugged.wantsPlayback)
        XCTAssertFalse(unplugged.interruption.isInterrupted)
        XCTAssertEqual(unplugged.interruptionEnded(shouldResumeOption: true), .ignore)
        XCTAssertFalse(unplugged.wantsPlayback)
    }

    func testLeaveBlocksAllSubsequentPlaybackAndRetries() {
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
        XCTAssertFalse(sm.beginExplicitRetry())
        XCTAssertEqual(
            sm.requestResume(hasPlayer: true, playerOrItemFailed: false, isLoadingURL: false),
            .init(action: .ignore, clearedInterruption: false)
        )
        XCTAssertFalse(sm.shouldRetryAsMP3(alreadyRetried: false))
    }

    func testStreamAutoRefreshValidationDelegatesToUnifiedState() throws {
        var sm = AudioBookPlaybackStateMachine()
        XCTAssertEqual(
            sm.handlePlaybackFailure(chapterKey: "src|ch1", playerID: 1, itemID: 10, generation: 1),
            .refresh
        )
        let pending = try XCTUnwrap(sm.pendingAutoRefresh)
        // 排队期间被抢占让路 -> 校验失败并释放记账
        sm.yieldToOtherPlayback()
        XCTAssertFalse(
            sm.validatePendingRefresh(pending, chapterKey: "src|ch1", playerID: 1, itemID: 10, generation: 1)
        )
        // 用户后续恢复播放 -> 记账已释放，可再次自动刷新
        _ = sm.requestResume(hasPlayer: true, playerOrItemFailed: false, isLoadingURL: false)
        XCTAssertEqual(
            sm.handlePlaybackFailure(chapterKey: "src|ch1", playerID: 2, itemID: 20, generation: 2),
            .refresh
        )
    }
}
