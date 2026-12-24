import XCTest
@testable import mtsk

/// 有声书播放失败自动重取流：缓存的签名地址过期时自动 forceRefresh 一次，
/// 同一章新条目第二次失败照常报错，用户已暂停/离开/让路/被中断时不自动刷新。
/// 刷新任务排队期间同一旧条目的重复失败通知合并忽略；任务执行前复验
/// 失败的播放器/条目、章节世代与当前意图，过期任务不执行。
final class AudioStreamAutoRefreshPolicyTests: XCTestCase {
    private func handle(
        _ policy: inout AudioStreamAutoRefreshPolicy,
        chapterKey: String = "source|chapter-317",
        playerID: Int = 1,
        itemID: Int = 11,
        generation: UInt64 = 7,
        wantsPlayback: Bool = true,
        hasLeftPlayer: Bool = false,
        yieldedToOtherPlayback: Bool = false,
        isInterrupted: Bool = false
    ) -> AudioStreamAutoRefreshPolicy.Decision {
        policy.handleFailure(
            chapterKey: chapterKey,
            playerID: playerID,
            itemID: itemID,
            generation: generation,
            wantsPlayback: wantsPlayback,
            hasLeftPlayer: hasLeftPlayer,
            yieldedToOtherPlayback: yieldedToOtherPlayback,
            isInterrupted: isInterrupted
        )
    }

    private func validate(
        _ policy: inout AudioStreamAutoRefreshPolicy,
        pending: AudioStreamAutoRefreshPolicy.PendingRefresh,
        chapterKey: String = "source|chapter-317",
        playerID: Int? = 1,
        itemID: Int? = 11,
        generation: UInt64 = 7,
        wantsPlayback: Bool = true,
        hasLeftPlayer: Bool = false,
        yieldedToOtherPlayback: Bool = false,
        isInterrupted: Bool = false
    ) -> Bool {
        policy.validatePendingRefresh(
            pending,
            chapterKey: chapterKey,
            playerID: playerID,
            itemID: itemID,
            generation: generation,
            wantsPlayback: wantsPlayback,
            hasLeftPlayer: hasLeftPlayer,
            yieldedToOtherPlayback: yieldedToOtherPlayback,
            isInterrupted: isInterrupted
        )
    }

    func testFirstFailureClaimsRefreshAndNewItemFailureDoesNotLoop() throws {
        var policy = AudioStreamAutoRefreshPolicy()
        // 自动下一章命中过期缓存地址：第一次失败自动重取
        XCTAssertEqual(handle(&policy), .refresh)
        let pending = try XCTUnwrap(policy.pendingRefresh)
        XCTAssertTrue(validate(&policy, pending: pending))
        // 重取的新播放器/新条目也失败：不再自动刷新，报错等手动重试
        XCTAssertEqual(handle(&policy, playerID: 2, itemID: 22, generation: 8), .fail)
        XCTAssertEqual(handle(&policy, playerID: 3, itemID: 33, generation: 9), .fail)
    }

    func testDuplicateFailureOfSameOldItemIsIgnoredWhileRefreshQueued() throws {
        var policy = AudioStreamAutoRefreshPolicy()
        // status.failed 先到，登记一次刷新，任务排队中旧条目还没移除
        XCTAssertEqual(handle(&policy), .refresh)
        // FailedToPlayToEndTime 随后报告同一旧播放器/旧条目：合并忽略，
        // 不当成新地址失败（调用方据此不清 wantsPlayback、不报错）
        XCTAssertEqual(handle(&policy), .ignoreDuplicate)
        XCTAssertEqual(handle(&policy), .ignoreDuplicate)
        // 已登记的那一次刷新仍可执行，取新地址一次起播
        let pending = try XCTUnwrap(policy.pendingRefresh)
        XCTAssertTrue(validate(&policy, pending: pending))
    }

    func testQueuedRefreshExpiresAfterChapterSwitchOrPause() throws {
        var policy = AudioStreamAutoRefreshPolicy()
        XCTAssertEqual(handle(&policy), .refresh)
        let pending = try XCTUnwrap(policy.pendingRefresh)
        // 排队后用户切章：章节与世代都变了，过期任务不执行
        XCTAssertFalse(validate(
            &policy, pending: pending,
            chapterKey: "source|chapter-318", playerID: 2, itemID: 22, generation: 8
        ))
        // 过期任务释放记账，下一章失败仍可自动刷新一次
        XCTAssertEqual(
            handle(&policy, chapterKey: "source|chapter-318", playerID: 2, itemID: 22, generation: 8),
            .refresh
        )

        var paused = AudioStreamAutoRefreshPolicy()
        XCTAssertEqual(handle(&paused), .refresh)
        let pausedPending = try XCTUnwrap(paused.pendingRefresh)
        // 排队后用户暂停：不发出不再需要的刷新
        XCTAssertFalse(validate(&paused, pending: pausedPending, wantsPlayback: false))
        // 用户之后显式续播产生的新条目失败，仍可自动刷新一次
        XCTAssertEqual(handle(&paused, playerID: 2, itemID: 22, generation: 8), .refresh)

        var left = AudioStreamAutoRefreshPolicy()
        XCTAssertEqual(handle(&left), .refresh)
        let leftPending = try XCTUnwrap(left.pendingRefresh)
        // 排队后离开播放页：过期任务不执行
        XCTAssertFalse(validate(&left, pending: leftPending, hasLeftPlayer: true))
    }

    func testNextChapterCanAutoRefreshAgain() throws {
        var policy = AudioStreamAutoRefreshPolicy()
        XCTAssertEqual(handle(&policy, chapterKey: "source|chapter-317"), .refresh)
        let pending = try XCTUnwrap(policy.pendingRefresh)
        XCTAssertTrue(validate(&policy, pending: pending))
        // 自动进下一章是新一章，允许再自动刷新一次
        XCTAssertEqual(
            handle(&policy, chapterKey: "source|chapter-318", playerID: 2, itemID: 22, generation: 8),
            .refresh
        )
        let nextPending = try XCTUnwrap(policy.pendingRefresh)
        XCTAssertTrue(validate(
            &policy, pending: nextPending,
            chapterKey: "source|chapter-318", playerID: 2, itemID: 22, generation: 8
        ))
        XCTAssertEqual(
            handle(&policy, chapterKey: "source|chapter-318", playerID: 3, itemID: 33, generation: 9),
            .fail
        )
    }

    func testResetAllowsRefreshAfterReselectingChapter() throws {
        var policy = AudioStreamAutoRefreshPolicy()
        XCTAssertEqual(handle(&policy), .refresh)
        let pending = try XCTUnwrap(policy.pendingRefresh)
        XCTAssertTrue(validate(&policy, pending: pending))
        XCTAssertEqual(handle(&policy, playerID: 2, itemID: 22, generation: 8), .fail)
        // 用户重新选章后重置，同一章可再自动刷新一次
        policy.reset()
        XCTAssertEqual(handle(&policy, playerID: 3, itemID: 33, generation: 9), .refresh)
    }

    func testDoesNotAutoRefreshWhenUserOrSystemStoppedPlayback() {
        var policy = AudioStreamAutoRefreshPolicy()
        // 用户已暂停：不自动起播式刷新
        XCTAssertEqual(handle(&policy, wantsPlayback: false), .fail)
        // 已离开播放页
        XCTAssertEqual(handle(&policy, hasLeftPlayer: true), .fail)
        // 已给朗读/视频让路：不抢回出声权
        XCTAssertEqual(handle(&policy, yieldedToOtherPlayback: true), .fail)
        // 音频中断中（如来电）：等中断结算，不自动刷新
        XCTAssertEqual(handle(&policy, isInterrupted: true), .fail)
        // 上述被挡的失败不消耗本章唯一一次自动刷新机会
        XCTAssertEqual(handle(&policy), .refresh)
    }
}
