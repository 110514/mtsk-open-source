import XCTest
@testable import mtsk

/// 发现详情 sheet 在场时点「开始收听」：播放页 cover 不能被 sheet 挡住。
/// 根视图先关详情 sheet，sheet 关闭后才呈现 cover（AudioPlayerPresentationPolicy）。
final class AudioPlayerPresentationPolicyTests: XCTestCase {
    func testDismissesDiscoverDetailWhenFullPlayerRequested() {
        // 详情 sheet 在场 + 播放页请求到达：必须先关 sheet
        XCTAssertTrue(
            AudioPlayerPresentationPolicy.shouldDismissDiscoverDetail(
                isFullPlayerPresented: true,
                hasDiscoverDetail: true
            )
        )
        // 没有详情 sheet（如从书架打开）：无可关
        XCTAssertFalse(
            AudioPlayerPresentationPolicy.shouldDismissDiscoverDetail(
                isFullPlayerPresented: true,
                hasDiscoverDetail: false
            )
        )
        // 播放页未请求（或已收起）：不能误关用户正在看的详情
        XCTAssertFalse(
            AudioPlayerPresentationPolicy.shouldDismissDiscoverDetail(
                isFullPlayerPresented: false,
                hasDiscoverDetail: true
            )
        )
        XCTAssertFalse(
            AudioPlayerPresentationPolicy.shouldDismissDiscoverDetail(
                isFullPlayerPresented: false,
                hasDiscoverDetail: false
            )
        )
    }

    func testFullPlayerWaitsForDiscoverDetailDismissal() {
        // sheet 还在场：cover 绑定保持 false，不与 sheet 抢呈现
        XCTAssertFalse(
            AudioPlayerPresentationPolicy.shouldPresentFullPlayer(
                isFullPlayerPresented: true,
                hasDiscoverDetail: true,
                isLocalReaderActive: false,
                hasHistoryLocalReader: false,
                isHistoryLocalOpening: false
            )
        )
        // sheet 关闭后：同一请求立即呈现 cover，用户无需再手动操作
        XCTAssertTrue(
            AudioPlayerPresentationPolicy.shouldPresentFullPlayer(
                isFullPlayerPresented: true,
                hasDiscoverDetail: false,
                isLocalReaderActive: false,
                hasHistoryLocalReader: false,
                isHistoryLocalOpening: false
            )
        )
        // 未请求播放页时永不呈现
        XCTAssertFalse(
            AudioPlayerPresentationPolicy.shouldPresentFullPlayer(
                isFullPlayerPresented: false,
                hasDiscoverDetail: false,
                isLocalReaderActive: false,
                hasHistoryLocalReader: false,
                isHistoryLocalOpening: false
            )
        )
    }

    func testExistingLocalReaderGatesStillYieldCover() {
        // 本地阅读器覆盖期间让出 cover 的既有门控保持不变
        XCTAssertFalse(
            AudioPlayerPresentationPolicy.shouldPresentFullPlayer(
                isFullPlayerPresented: true,
                hasDiscoverDetail: false,
                isLocalReaderActive: true,
                hasHistoryLocalReader: false,
                isHistoryLocalOpening: false
            )
        )
        XCTAssertFalse(
            AudioPlayerPresentationPolicy.shouldPresentFullPlayer(
                isFullPlayerPresented: true,
                hasDiscoverDetail: false,
                isLocalReaderActive: false,
                hasHistoryLocalReader: true,
                isHistoryLocalOpening: false
            )
        )
        XCTAssertFalse(
            AudioPlayerPresentationPolicy.shouldPresentFullPlayer(
                isFullPlayerPresented: true,
                hasDiscoverDetail: false,
                isLocalReaderActive: false,
                hasHistoryLocalReader: false,
                isHistoryLocalOpening: true
            )
        )
    }
}
