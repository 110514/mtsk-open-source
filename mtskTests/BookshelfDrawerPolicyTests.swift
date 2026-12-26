import CoreGraphics
import XCTest
@testable import mtsk

final class BookshelfDrawerPolicyTests: XCTestCase {
    func testProgressFollowsOffsetRatioWithinMenuWidth() {
        XCTAssertEqual(BookshelfDrawerPolicy.progress(offset: 0, menuWidth: 200), 0)
        XCTAssertEqual(BookshelfDrawerPolicy.progress(offset: 100, menuWidth: 200), 0.5, accuracy: 0.0001)
        XCTAssertEqual(BookshelfDrawerPolicy.progress(offset: 200, menuWidth: 200), 1)
    }

    func testProgressClampsOutOfRangeOffsets() {
        XCTAssertEqual(BookshelfDrawerPolicy.progress(offset: -30, menuWidth: 200), 0)
        XCTAssertEqual(BookshelfDrawerPolicy.progress(offset: 260, menuWidth: 200), 1)
    }

    func testProgressIsZeroBeforeMenuWidthIsReady() {
        XCTAssertEqual(BookshelfDrawerPolicy.progress(offset: 120, menuWidth: 0), 0)
    }

    func testAllowsHorizontalDragStartRestrictsClosedStateToLeftEdge() {
        XCTAssertTrue(BookshelfDrawerPolicy.allowsHorizontalDragStart(drawerOffset: 0, startX: -1))
        XCTAssertTrue(BookshelfDrawerPolicy.allowsHorizontalDragStart(drawerOffset: 0, startX: 0))
        XCTAssertTrue(BookshelfDrawerPolicy.allowsHorizontalDragStart(drawerOffset: 0, startX: 40))
        XCTAssertFalse(BookshelfDrawerPolicy.allowsHorizontalDragStart(drawerOffset: 0, startX: 40.5))
        XCTAssertFalse(BookshelfDrawerPolicy.allowsHorizontalDragStart(drawerOffset: 0, startX: 160))
        XCTAssertTrue(BookshelfDrawerPolicy.allowsHorizontalDragStart(drawerOffset: 120, startX: 280))
    }

    func testClassifyDrawerDragEnforcesLeftEdgeAndSwipeDirection() {
        XCTAssertEqual(
            BookshelfDrawerPolicy.classifyDrawerDrag(
                drawerOffset: 0,
                translation: CGSize(width: 40, height: 0),
                isBlockingDrawer: false,
                startX: 120
            ),
            .vertical
        )
        XCTAssertEqual(
            BookshelfDrawerPolicy.classifyDrawerDrag(
                drawerOffset: 0,
                translation: CGSize(width: 40, height: 0),
                isBlockingDrawer: false,
                startX: 20
            ),
            .horizontal
        )
        XCTAssertEqual(
            BookshelfDrawerPolicy.classifyDrawerDrag(
                drawerOffset: 0,
                translation: CGSize(width: -40, height: 0),
                isBlockingDrawer: false,
                startX: 20
            ),
            .vertical
        )
        XCTAssertEqual(
            BookshelfDrawerPolicy.classifyDrawerDrag(
                drawerOffset: 0,
                translation: CGSize(width: 40, height: 0),
                isBlockingDrawer: true,
                startX: 20
            ),
            .vertical
        )
        XCTAssertEqual(
            BookshelfDrawerPolicy.classifyDrawerDrag(
                drawerOffset: 200,
                translation: CGSize(width: -40, height: 0),
                isBlockingDrawer: false,
                startX: 260
            ),
            .horizontal
        )
    }

    func testClassifyDrawerDragLocksDirectionAndRespectsGate() {
        // 关闭状态：左缘起手、右滑主导且纵向分量不大才拉起抽屉。
        XCTAssertEqual(
            BookshelfDrawerPolicy.classifyDrawerDrag(
                drawerOffset: 0, translation: CGSize(width: 24, height: 8), isBlockingDrawer: false, startX: 20
            ),
            .horizontal
        )
        // 不在左缘起手（抽屉关闭）：右滑不拉起抽屉，留给页面本身。
        XCTAssertEqual(
            BookshelfDrawerPolicy.classifyDrawerDrag(
                drawerOffset: 0, translation: CGSize(width: 24, height: 8), isBlockingDrawer: false, startX: 120
            ),
            .vertical
        )
        // 关闭状态左滑留给书籍行原生操作。
        XCTAssertEqual(
            BookshelfDrawerPolicy.classifyDrawerDrag(
                drawerOffset: 0, translation: CGSize(width: -24, height: 8), isBlockingDrawer: false, startX: 20
            ),
            .vertical
        )
        // 纵向主导：让给滚动视图。
        XCTAssertEqual(
            BookshelfDrawerPolicy.classifyDrawerDrag(
                drawerOffset: 0, translation: CGSize(width: 12, height: 12), isBlockingDrawer: false, startX: 20
            ),
            .vertical
        )
        // 位移不足最小判定距离：方向未定。
        XCTAssertEqual(
            BookshelfDrawerPolicy.classifyDrawerDrag(
                drawerOffset: 0, translation: CGSize(width: 6, height: 2), isBlockingDrawer: false, startX: 20
            ),
            .undecided
        )
        // 书籍行展开或正在左滑：整次触摸都不拉起抽屉。
        XCTAssertEqual(
            BookshelfDrawerPolicy.classifyDrawerDrag(
                drawerOffset: 0, translation: CGSize(width: 40, height: 2), isBlockingDrawer: true, startX: 20
            ),
            .vertical
        )
        // 已打开：只有左滑能收回，右滑不响应（起点不受左缘限制）。
        XCTAssertEqual(
            BookshelfDrawerPolicy.classifyDrawerDrag(
                drawerOffset: 200, translation: CGSize(width: -24, height: 4), isBlockingDrawer: false, startX: 260
            ),
            .horizontal
        )
        XCTAssertEqual(
            BookshelfDrawerPolicy.classifyDrawerDrag(
                drawerOffset: 200, translation: CGSize(width: 24, height: 4), isBlockingDrawer: false, startX: 260
            ),
            .vertical
        )
    }

    func testTargetSettlesToEndpointByDistanceOrFlick() {
        let width: CGFloat = 320
        // 关闭状态：拖过 30%（96pt）松手即打开；未过则收回。
        XCTAssertEqual(BookshelfDrawerPolicy.target(width: width, start: 0, translation: 100, predicted: 100), width)
        XCTAssertEqual(BookshelfDrawerPolicy.target(width: width, start: 0, translation: 90, predicted: 90), 0)
        // 快速甩动：至少拖出 15%（48pt）且预测位移过 60%（192pt）才打开。
        XCTAssertEqual(BookshelfDrawerPolicy.target(width: width, start: 0, translation: 50, predicted: 200), width)
        XCTAssertEqual(BookshelfDrawerPolicy.target(width: width, start: 0, translation: 40, predicted: 300), 0)
        // 已打开：往回拖过 30% 关闭；不够则弹回；反向甩动同理。
        XCTAssertEqual(BookshelfDrawerPolicy.target(width: width, start: width, translation: -100, predicted: -100), 0)
        XCTAssertEqual(BookshelfDrawerPolicy.target(width: width, start: width, translation: -50, predicted: -50), width)
        XCTAssertEqual(BookshelfDrawerPolicy.target(width: width, start: width, translation: -50, predicted: -200), 0)
        XCTAssertEqual(BookshelfDrawerPolicy.target(width: width, start: width, translation: -40, predicted: -300), width)
        // 宽度未就绪时始终收起。
        XCTAssertEqual(BookshelfDrawerPolicy.target(width: 0, start: 0, translation: 100, predicted: 100), 0)
    }

    func testRightSwipeActionFollowsVisibleNavigationOrder() {
        let defaultOrder: [HomeMode] = [.bookshelf, .discover, .stats, .settings]
        XCTAssertEqual(BookshelfDrawerPolicy.rightSwipeAction(currentPage: .settings, orderedPages: defaultOrder), .stepBack(to: .stats))
        XCTAssertEqual(BookshelfDrawerPolicy.rightSwipeAction(currentPage: .stats, orderedPages: defaultOrder), .stepBack(to: .discover))
        XCTAssertEqual(BookshelfDrawerPolicy.rightSwipeAction(currentPage: .discover, orderedPages: defaultOrder), .stepBack(to: .bookshelf))
        XCTAssertEqual(BookshelfDrawerPolicy.rightSwipeAction(currentPage: .bookshelf, orderedPages: defaultOrder), .openDrawer)

        let hiddenStatsOrder: [HomeMode] = [.bookshelf, .discover, .settings]
        XCTAssertEqual(BookshelfDrawerPolicy.rightSwipeAction(currentPage: .settings, orderedPages: hiddenStatsOrder), .stepBack(to: .discover))
        XCTAssertEqual(BookshelfDrawerPolicy.rightSwipeAction(currentPage: .discover, orderedPages: hiddenStatsOrder), .stepBack(to: .bookshelf))
        XCTAssertEqual(BookshelfDrawerPolicy.rightSwipeAction(currentPage: .bookshelf, orderedPages: hiddenStatsOrder), .openDrawer)

        let reordered: [HomeMode] = [.discover, .bookshelf, .stats]
        XCTAssertEqual(BookshelfDrawerPolicy.rightSwipeAction(currentPage: .stats, orderedPages: reordered), .stepBack(to: .bookshelf))
        XCTAssertEqual(BookshelfDrawerPolicy.rightSwipeAction(currentPage: .bookshelf, orderedPages: reordered), .stepBack(to: .discover))
        XCTAssertEqual(BookshelfDrawerPolicy.rightSwipeAction(currentPage: .discover, orderedPages: reordered), .openDrawer)

        let legacyOrder: [HomeMode] = [.bookshelf, .discover]
        XCTAssertEqual(BookshelfDrawerPolicy.rightSwipeAction(currentPage: .discover, orderedPages: legacyOrder), .stepBack(to: .bookshelf))
        XCTAssertEqual(BookshelfDrawerPolicy.rightSwipeAction(currentPage: .bookshelf, orderedPages: legacyOrder), .openDrawer)
    }

    func testShouldCommitStepBackMatchesDistanceAndFlickThresholds() {
        XCTAssertTrue(BookshelfDrawerPolicy.shouldCommitStepBack(pageWidth: 400, translation: 88, predicted: 88))
        XCTAssertTrue(BookshelfDrawerPolicy.shouldCommitStepBack(pageWidth: 400, translation: 32, predicted: 110))
        XCTAssertFalse(BookshelfDrawerPolicy.shouldCommitStepBack(pageWidth: 400, translation: 18, predicted: 150))
        XCTAssertFalse(BookshelfDrawerPolicy.shouldCommitStepBack(pageWidth: 400, translation: 45, predicted: 70))
        XCTAssertFalse(BookshelfDrawerPolicy.shouldCommitStepBack(pageWidth: 400, translation: -20, predicted: -100))
    }

    func testHorizontalScrollerClassificationExcludesVerticalScrollers() {
        // 发现页横向频道栏 / 横向书单：宽溢出、高贴合。
        XCTAssertTrue(
            BookshelfDrawerPolicy.isHorizontalScroller(
                contentSize: CGSize(width: 900, height: 44), boundsSize: CGSize(width: 390, height: 44)
            )
        )
        // 像素取整误差仍算横向滚动区。
        XCTAssertTrue(
            BookshelfDrawerPolicy.isHorizontalScroller(
                contentSize: CGSize(width: 900, height: 44.4), boundsSize: CGSize(width: 390, height: 44)
            )
        )
        // 内容未溢出：不构成横向滚动区，抽屉照常从上面起手。
        XCTAssertFalse(
            BookshelfDrawerPolicy.isHorizontalScroller(
                contentSize: CGSize(width: 300, height: 44), boundsSize: CGSize(width: 390, height: 44)
            )
        )
        // 纵向主滚动页：即使宽度略有溢出也不算横向滚动区。
        XCTAssertFalse(
            BookshelfDrawerPolicy.isHorizontalScroller(
                contentSize: CGSize(width: 420, height: 2000), boundsSize: CGSize(width: 390, height: 800)
            )
        )
        // 抽屉自身的纵向菜单。
        XCTAssertFalse(
            BookshelfDrawerPolicy.isHorizontalScroller(
                contentSize: CGSize(width: 300, height: 900), boundsSize: CGSize(width: 300, height: 700)
            )
        )
        // 尚未布局。
        XCTAssertFalse(BookshelfDrawerPolicy.isHorizontalScroller(contentSize: .zero, boundsSize: .zero))
    }
}
