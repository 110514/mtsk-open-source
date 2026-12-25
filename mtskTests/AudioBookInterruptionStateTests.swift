import XCTest
@testable import mtsk

/// 有声书中断结算：迟到的 `.ended` 只结算未处理中断，
/// 不得清掉其后显式续播建立的新播放意图（PR #126 评审 P2）。
final class AudioBookInterruptionStateTests: XCTestCase {

    /// began → 用户明确续播 → 迟到 ended（带 shouldResume）：
    /// 必须 ignore，新播放意图保留；之后 toggle 应走 pause 而非 resume。
    func testLateEndedAfterExplicitResumeDoesNotClearNewIntent() {
        var state = AudioBookInterruptionState()
        var wantsPlayback = true

        // 耳机暂停后路由消失伴随中断开始：当时未在播。
        state.began(wasPlaying: false)
        XCTAssertTrue(state.isInterrupted)

        // 耳机重连，用户明确续播。
        state.explicitResume()
        wantsPlayback = true
        XCTAssertFalse(state.isInterrupted)

        // 迟到的中断结束通知到达：只结算，不改意图。
        let action = state.ended(shouldResumeOption: true, wantsPlayback: wantsPlayback)
        XCTAssertEqual(action, .ignore)
        if action == .stop { wantsPlayback = false }
        XCTAssertTrue(wantsPlayback, "迟到 ended 不得清掉新播放意图")

        // 重复迟到通知同样 ignore。
        XCTAssertEqual(state.ended(shouldResumeOption: true, wantsPlayback: wantsPlayback), .ignore)
        XCTAssertTrue(wantsPlayback)
    }

    /// 正常 began → ended：无显式操作时仍按 shouldResume 与中断前状态判定。
    func testNormalInterruptionEndedResumesOnlyWhenShouldResume() {
        var playing = AudioBookInterruptionState()
        playing.began(wasPlaying: true)
        XCTAssertEqual(
            playing.ended(shouldResumeOption: true, wantsPlayback: true),
            .resume
        )
        XCTAssertFalse(playing.isInterrupted)

        var noOption = AudioBookInterruptionState()
        noOption.began(wasPlaying: true)
        XCTAssertEqual(
            noOption.ended(shouldResumeOption: false, wantsPlayback: true),
            .stop
        )

        var wasPaused = AudioBookInterruptionState()
        wasPaused.began(wasPlaying: false)
        XCTAssertEqual(
            wasPaused.ended(shouldResumeOption: true, wantsPlayback: true),
            .stop
        )

        // 无未结算中断的 ended 直接 ignore。
        var idle = AudioBookInterruptionState()
        XCTAssertEqual(idle.ended(shouldResumeOption: true, wantsPlayback: true), .ignore)
    }

    /// 路由消失不自动外放：标记已处理后，迟到 ended 不得把意图改回播放；
    /// 其后用户明确续播，迟到 ended 同样不得清掉新意图。
    func testRouteUnavailableDoesNotAutoResumeOnLateEnded() {
        var state = AudioBookInterruptionState()
        var wantsPlayback = true

        state.began(wasPlaying: true)
        state.routeUnavailable()
        wantsPlayback = false // 调用方 pausePlayback() 暂停、不外放
        XCTAssertFalse(state.isInterrupted)

        let action = state.ended(shouldResumeOption: true, wantsPlayback: wantsPlayback)
        XCTAssertEqual(action, .ignore)
        if action == .resume { wantsPlayback = true }
        XCTAssertFalse(wantsPlayback, "路由消失后迟到 ended 不得自动恢复播放")

        // 路由消失后、ended 到达前用户明确续播：新意图同样保留。
        var resumed = AudioBookInterruptionState()
        resumed.began(wasPlaying: true)
        resumed.routeUnavailable()
        resumed.explicitResume()
        XCTAssertEqual(
            resumed.ended(shouldResumeOption: true, wantsPlayback: true),
            .ignore
        )
    }

    /// 显式续播后又来新中断：新中断未被处理，ended 恢复正常判定。
    func testNewInterruptionAfterExplicitResumeSettlesNormally() {
        var state = AudioBookInterruptionState()
        state.began(wasPlaying: false)
        state.explicitResume()
        XCTAssertEqual(state.ended(shouldResumeOption: true, wantsPlayback: true), .ignore)

        state.began(wasPlaying: true)
        XCTAssertTrue(state.isInterrupted)
        XCTAssertEqual(state.ended(shouldResumeOption: true, wantsPlayback: true), .resume)
    }
}
