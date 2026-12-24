import XCTest
@testable import mtsk

/// 有声书播放失败自动重取流：缓存的签名地址过期时自动 forceRefresh 一次，
/// 同一章第二次失败照常报错，用户已暂停/离开/让路/被中断时不自动刷新。
final class AudioStreamAutoRefreshPolicyTests: XCTestCase {
    private func claim(
        _ policy: inout AudioStreamAutoRefreshPolicy,
        chapterKey: String = "source|chapter-317",
        wantsPlayback: Bool = true,
        hasLeftPlayer: Bool = false,
        yieldedToOtherPlayback: Bool = false,
        isInterrupted: Bool = false
    ) -> Bool {
        policy.claimRefresh(
            chapterKey: chapterKey,
            wantsPlayback: wantsPlayback,
            hasLeftPlayer: hasLeftPlayer,
            yieldedToOtherPlayback: yieldedToOtherPlayback,
            isInterrupted: isInterrupted
        )
    }

    func testFirstFailureClaimsRefreshAndSecondFailureDoesNotLoop() {
        var policy = AudioStreamAutoRefreshPolicy()
        // 自动下一章命中过期缓存地址：第一次失败自动重取
        XCTAssertTrue(claim(&policy))
        // 重取的新地址也失败：不再自动刷新，报错等手动重试
        XCTAssertFalse(claim(&policy))
        XCTAssertFalse(claim(&policy))
    }

    func testNextChapterCanAutoRefreshAgain() {
        var policy = AudioStreamAutoRefreshPolicy()
        XCTAssertTrue(claim(&policy, chapterKey: "source|chapter-317"))
        // 自动进下一章是新一章，允许再自动刷新一次
        XCTAssertTrue(claim(&policy, chapterKey: "source|chapter-318"))
        XCTAssertFalse(claim(&policy, chapterKey: "source|chapter-318"))
    }

    func testResetAllowsRefreshAfterReselectingChapter() {
        var policy = AudioStreamAutoRefreshPolicy()
        XCTAssertTrue(claim(&policy))
        XCTAssertFalse(claim(&policy))
        // 用户重新选章后重置，同一章可再自动刷新一次
        policy.reset()
        XCTAssertTrue(claim(&policy))
    }

    func testDoesNotAutoRefreshWhenUserOrSystemStoppedPlayback() {
        var policy = AudioStreamAutoRefreshPolicy()
        // 用户已暂停：不自动起播式刷新
        XCTAssertFalse(claim(&policy, wantsPlayback: false))
        // 已离开播放页
        XCTAssertFalse(claim(&policy, hasLeftPlayer: true))
        // 已给朗读/视频让路：不抢回出声权
        XCTAssertFalse(claim(&policy, yieldedToOtherPlayback: true))
        // 音频中断中（如来电）：等中断结算，不自动刷新
        XCTAssertFalse(claim(&policy, isInterrupted: true))
        // 上述被挡的失败不消耗本章唯一一次自动刷新机会
        XCTAssertTrue(claim(&policy))
    }
}
