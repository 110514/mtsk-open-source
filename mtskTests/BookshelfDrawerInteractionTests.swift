import UIKit
import XCTest
@testable import mtsk

final class BookshelfDrawerInteractionTests: XCTestCase {
    private let width: CGFloat = 320

    private func drag(
        _ x: CGFloat,
        y: CGFloat = 0,
        predictedX: CGFloat? = nil,
        startX: CGFloat = 8,
        isCancelled: Bool = false
    ) -> BookshelfDragValue {
        BookshelfDragValue(
            startLocation: CGPoint(x: startX, y: 100),
            translation: CGSize(width: x, height: y),
            predictedEndTranslation: CGSize(width: predictedX ?? x, height: y),
            isCancelled: isCancelled
        )
    }

    func testOpenDragFollowsFingerOneToOneFromAnchor() {
        var drawer = BookshelfDrawerInteraction()
        drawer.sync(menuWidth: width)

        XCTAssertTrue(drawer.canBegin(startX: 8, velocity: CGSize(width: 300, height: 20), isEditing: false, isBlockedByRow: false))
        XCTAssertTrue(drawer.dragChanged(drag(12, y: 2)))
        XCTAssertTrue(drawer.isDragging)
        XCTAssertTrue(drawer.isDraggingDrawer)
        // 锚点之前的位移只用于确认方向，不产生跳变。
        XCTAssertEqual(drawer.offset, 0, accuracy: 0.001)

        // 之后手指每移动 1pt，抽屉偏移同步 1pt。
        XCTAssertTrue(drawer.dragChanged(drag(40, y: 3)))
        XCTAssertEqual(drawer.offset, 28, accuracy: 0.001)
        XCTAssertTrue(drawer.dragChanged(drag(140, y: 6)))
        XCTAssertEqual(drawer.offset, 128, accuracy: 0.001)
        // 超过菜单宽度后夹在 menuWidth。
        XCTAssertTrue(drawer.dragChanged(drag(500, y: 8)))
        XCTAssertEqual(drawer.offset, width, accuracy: 0.001)
    }

    func testReleaseSettlesOpenOrBackByPolicy() {
        var drawer = BookshelfDrawerInteraction()
        drawer.sync(menuWidth: width)
        XCTAssertTrue(drawer.dragChanged(drag(12)))
        XCTAssertTrue(drawer.dragChanged(drag(140)))
        // 128pt >= 30% 提交阈值（96pt）：松手打开。
        XCTAssertEqual(drawer.dragEnded(drag(140)), .settle(target: width))
        XCTAssertFalse(drawer.isDragging)
        // 落点在动画事务里写入（测试里直接调用）。
        drawer.settle(at: width)
        XCTAssertEqual(drawer.offset, width, accuracy: 0.001)

        // 打开态少量回拖未过阈值：弹回打开态。
        XCTAssertTrue(drawer.dragChanged(drag(-12)))
        XCTAssertTrue(drawer.dragChanged(drag(-50)))
        XCTAssertEqual(drawer.offset, width - 38, accuracy: 0.001)
        XCTAssertEqual(drawer.dragEnded(drag(-50)), .settle(target: width))
        drawer.settle(at: width)
        XCTAssertEqual(drawer.offset, width, accuracy: 0.001)

        // 关闭状态拖得不够：收回。
        var closed = BookshelfDrawerInteraction()
        closed.sync(menuWidth: width)
        XCTAssertTrue(closed.dragChanged(drag(12)))
        XCTAssertTrue(closed.dragChanged(drag(80)))
        XCTAssertEqual(closed.offset, 68, accuracy: 0.001)
        XCTAssertEqual(closed.dragEnded(drag(80)), .settle(target: 0))
        closed.settle(at: 0)
        XCTAssertEqual(closed.offset, 0, accuracy: 0.001)
    }

    func testFastFlickOpensWithoutCrossingCommitDistance() {
        var drawer = BookshelfDrawerInteraction()
        drawer.sync(menuWidth: width)
        XCTAssertTrue(drawer.dragChanged(drag(12)))
        XCTAssertTrue(drawer.dragChanged(drag(60, predictedX: 260)))
        // 当前 48pt（>= 15%），预测 248pt（>= 60%）：甩动打开。
        XCTAssertEqual(drawer.dragEnded(drag(60, predictedX: 260)), .settle(target: width))
    }

    func testReverseDragClosesFollowingFinger() {
        var drawer = BookshelfDrawerInteraction(offset: width, menuWidth: width)
        XCTAssertTrue(drawer.canBegin(startX: 280, velocity: CGSize(width: -300, height: 10), isEditing: false, isBlockedByRow: false))
        // 打开状态下右滑不再响应。
        XCTAssertFalse(drawer.canBegin(startX: 280, velocity: CGSize(width: 300, height: 10), isEditing: false, isBlockedByRow: false))

        XCTAssertTrue(drawer.dragChanged(drag(-12, y: -1)))
        XCTAssertEqual(drawer.offset, width, accuracy: 0.001)
        XCTAssertTrue(drawer.isDragging)
        // 反向拖动同样 1:1 跟手：128pt 位移 → 偏移 320 - 128 = 192pt。
        XCTAssertTrue(drawer.dragChanged(drag(-140, y: -2)))
        XCTAssertEqual(drawer.offset, 192, accuracy: 0.001)
        // 偏移 192pt（<= 224pt，即往回拖过 30%）松手：关闭。
        XCTAssertEqual(drawer.dragEnded(drag(-140, y: -2)), .settle(target: 0))
        XCTAssertFalse(drawer.isDragging)
        drawer.settle(at: 0)
        XCTAssertEqual(drawer.offset, 0, accuracy: 0.001)
    }

    func testVerticalTouchNeverMovesDrawer() {
        var drawer = BookshelfDrawerInteraction()
        drawer.sync(menuWidth: width)
        XCTAssertFalse(drawer.canBegin(startX: 8, velocity: CGSize(width: 40, height: 300), isEditing: false, isBlockedByRow: false))
        // 第一次更新判定为纵向后，同一次触摸内即使方向翻转也不再拉起抽屉。
        XCTAssertFalse(drawer.dragChanged(drag(2, y: 30)))
        XCTAssertFalse(drawer.isDragging)
        XCTAssertFalse(drawer.dragChanged(drag(120, y: 4)))
        XCTAssertEqual(drawer.offset, 0, accuracy: 0.001)
        XCTAssertEqual(drawer.dragEnded(drag(120, y: 4)), .none)
        XCTAssertEqual(drawer.offset, 0, accuracy: 0.001)
    }

    func testEditingAndBlockingRowDisableDrawer() {
        var drawer = BookshelfDrawerInteraction()
        drawer.sync(menuWidth: width)
        XCTAssertFalse(drawer.canBegin(startX: 8, velocity: CGSize(width: 300, height: 10), isEditing: true, isBlockedByRow: false))
        XCTAssertFalse(drawer.canBegin(startX: 8, velocity: CGSize(width: 300, height: 10), isEditing: false, isBlockedByRow: true))
        // 书籍行已展开或正在左滑：同一次触摸的更新也不移动抽屉。
        XCTAssertFalse(drawer.dragChanged(drag(12), isBlockedByRow: true))
        XCTAssertFalse(drawer.dragChanged(drag(60), isBlockedByRow: true))
        XCTAssertFalse(drawer.isDragging)
        XCTAssertEqual(drawer.offset, 0, accuracy: 0.001)
        XCTAssertEqual(drawer.dragEnded(drag(60)), .none)
    }

    func testClosedDrawerOnlyStartsFromLeftEdge() {
        var drawer = BookshelfDrawerInteraction()
        drawer.sync(menuWidth: width)

        // 抽屉关闭时不在屏幕左缘起手：识别器直接拒绝，拖拽更新也不会拉起抽屉。
        XCTAssertFalse(drawer.canBegin(startX: 120, velocity: CGSize(width: 300, height: 10), isEditing: false, isBlockedByRow: false))
        XCTAssertFalse(drawer.dragChanged(drag(24, startX: 120)))
        XCTAssertFalse(drawer.isDragging)
        XCTAssertEqual(drawer.offset, 0, accuracy: 0.001)
        XCTAssertEqual(drawer.dragEnded(drag(24, startX: 120)), .none)

        // 左缘起手（≤ 40pt）照常拉起抽屉。
        XCTAssertTrue(drawer.canBegin(startX: 40, velocity: CGSize(width: 300, height: 10), isEditing: false, isBlockedByRow: false))
        XCTAssertTrue(drawer.dragChanged(drag(24, startX: 40)))
        XCTAssertTrue(drawer.isDraggingDrawer)
    }

    func testDockStepBackCommitsOnlyPastThreshold() {
        let mode = BookshelfDrawerInteraction.SwipeMode.dockStepBack(.bookshelf)
        var drawer = BookshelfDrawerInteraction()
        drawer.sync(menuWidth: width)

        // 非最左页右滑：不移动抽屉偏移，但标记横向拖拽进行中且不是抽屉跟手拖拽。
        XCTAssertTrue(drawer.dragChanged(drag(12), resolvedMode: mode))
        XCTAssertTrue(drawer.dragChanged(drag(100), resolvedMode: mode))
        XCTAssertTrue(drawer.isDragging)
        XCTAssertFalse(drawer.isDraggingDrawer)
        XCTAssertEqual(drawer.offset, 0, accuracy: 0.001)
        // 100pt >= max(60, 400 * 0.22 = 88pt)：松手退回上一页。
        XCTAssertEqual(drawer.dragEnded(drag(100), screenWidth: 400, resolvedMode: mode), .stepBack(to: .bookshelf))
        XCTAssertFalse(drawer.isDragging)
        XCTAssertEqual(drawer.offset, 0, accuracy: 0.001)

        // 位移与预测位移都不够：不退回。
        XCTAssertTrue(drawer.dragChanged(drag(12), resolvedMode: mode))
        XCTAssertTrue(drawer.dragChanged(drag(45, predictedX: 70), resolvedMode: mode))
        XCTAssertEqual(drawer.dragEnded(drag(45, predictedX: 70), screenWidth: 400, resolvedMode: mode), .cancelStepBack)

        // 手势被识别器取消：即使位移已过阈值也不提交。
        XCTAssertTrue(drawer.dragChanged(drag(12), resolvedMode: mode))
        XCTAssertTrue(drawer.dragChanged(drag(140), resolvedMode: mode))
        XCTAssertEqual(
            drawer.dragEnded(drag(140, isCancelled: true), screenWidth: 400, resolvedMode: mode),
            .cancelStepBack
        )
        XCTAssertFalse(drawer.isDragging)
    }

    func testLegacyDiscoverDismissTracksTranslationAndCommits() {
        let mode = BookshelfDrawerInteraction.SwipeMode.legacyDiscoverDismiss
        var drawer = BookshelfDrawerInteraction()
        drawer.sync(menuWidth: width)

        XCTAssertTrue(drawer.dragChanged(drag(12), resolvedMode: mode))
        XCTAssertEqual(drawer.activeMode, BookshelfDrawerInteraction.SwipeMode.legacyDiscoverDismiss)
        XCTAssertTrue(drawer.isDragging)
        XCTAssertFalse(drawer.isDraggingDrawer)
        // 锚点之后的位移供发现页随手跟手，抽屉偏移不变。
        XCTAssertTrue(drawer.dragChanged(drag(80), resolvedMode: mode))
        XCTAssertEqual(drawer.horizontalTranslation, 68, accuracy: 0.001)
        XCTAssertEqual(drawer.offset, 0, accuracy: 0.001)
        // 拖过阈值松手：回到书架。
        XCTAssertEqual(
            drawer.dragEnded(drag(200), screenWidth: 400, resolvedMode: mode),
            .stepBack(to: .bookshelf)
        )
        XCTAssertFalse(drawer.isDragging)
        XCTAssertEqual(drawer.horizontalTranslation, 0, accuracy: 0.001)

        // 未过阈值：复位发现页位移。
        XCTAssertTrue(drawer.dragChanged(drag(12), resolvedMode: mode))
        XCTAssertTrue(drawer.dragChanged(drag(50), resolvedMode: mode))
        XCTAssertEqual(
            drawer.dragEnded(drag(50), screenWidth: 400, resolvedMode: mode),
            .cancelDiscoverDismiss
        )

        // iOS 18 以下兜底取消：不提交，只复位。
        XCTAssertTrue(drawer.dragChanged(drag(12), resolvedMode: mode))
        XCTAssertTrue(drawer.dragChanged(drag(200), resolvedMode: mode))
        XCTAssertEqual(drawer.dragCancelled(), .cancelDiscoverDismiss)
        XCTAssertFalse(drawer.isDragging)
    }

    func testGuardedSwipeModeLocksGestureWithoutDragging() {
        var drawer = BookshelfDrawerInteraction()
        drawer.sync(menuWidth: width)
        // 去向被拦下（返回 nil）：即使方向满足也不接管，后续即使去向可用也不再拉起。
        XCTAssertFalse(drawer.dragChanged(drag(24), resolvedMode: nil))
        XCTAssertFalse(drawer.isDragging)
        XCTAssertFalse(drawer.dragChanged(drag(120)))
        XCTAssertFalse(drawer.isDragging)
        XCTAssertEqual(drawer.offset, 0, accuracy: 0.001)
        XCTAssertEqual(drawer.dragEnded(drag(120)), .none)
    }

    func testQuickFlickResolvedAtTouchEndWithoutDragUpdate() {
        let stepBack = BookshelfDrawerInteraction.SwipeMode.dockStepBack(.discover)
        var drawer = BookshelfDrawerInteraction()
        drawer.sync(menuWidth: width)

        // 极快的甩动：onChanged 尚未判定方向就松手，onEnded 按最终位移补判并提交退回。
        XCTAssertEqual(
            drawer.dragEnded(drag(120), screenWidth: 400, resolvedMode: stepBack),
            .stepBack(to: .discover)
        )
        XCTAssertFalse(drawer.isDragging)

        // 取消的触摸不补判。
        XCTAssertEqual(
            drawer.dragEnded(drag(120, isCancelled: true), screenWidth: 400, resolvedMode: stepBack),
            .none
        )

        // 抽屉去向：补判后按完整位移结算（120pt >= 96pt 打开）。
        XCTAssertEqual(drawer.dragEnded(drag(120)), .settle(target: width))

        // 起点不在左缘：补判不通过，保持现状。
        XCTAssertEqual(drawer.dragEnded(drag(120, startX: 120)), .none)
        XCTAssertEqual(drawer.offset, 0, accuracy: 0.001)
    }

    func testCancelledDragSettlesFromCurrentOffset() {
        var drawer = BookshelfDrawerInteraction()
        drawer.sync(menuWidth: width)
        XCTAssertTrue(drawer.dragChanged(drag(12)))
        XCTAssertTrue(drawer.dragChanged(drag(140)))
        // iOS 18 以下 SwiftUI DragGesture 被滚动视图接管：按当前偏移直接松手。
        XCTAssertEqual(drawer.dragCancelled(), .settle(target: width))
        XCTAssertFalse(drawer.isDragging)
        drawer.settle(at: width)
        XCTAssertEqual(drawer.offset, width, accuracy: 0.001)
        // 没有在拖拽时取消不会产生动画。
        XCTAssertEqual(drawer.dragCancelled(), .none)
        XCTAssertEqual(drawer.offset, width, accuracy: 0.001)
    }

    func testSyncAndCloseKeepOffsetWithinBounds() {
        var drawer = BookshelfDrawerInteraction(offset: width, menuWidth: width)
        // 转屏 / 分屏后面板变窄：偏移收敛到新宽度，抽屉保持全开。
        drawer.sync(menuWidth: 280)
        XCTAssertEqual(drawer.menuWidth, 280, accuracy: 0.001)
        XCTAssertEqual(drawer.offset, 280, accuracy: 0.001)

        // 开始反向拖拽再关闭：偏移与拖拽状态全部归零，下一次触摸按关闭态重新判定。
        XCTAssertTrue(drawer.dragChanged(drag(-12)))
        XCTAssertTrue(drawer.dragChanged(drag(-60)))
        drawer.close()
        XCTAssertEqual(drawer.offset, 0, accuracy: 0.001)
        XCTAssertFalse(drawer.isDragging)
        XCTAssertFalse(drawer.canBegin(startX: 280, velocity: CGSize(width: -300, height: 10), isEditing: false, isBlockedByRow: false))
        // 关闭后左缘右滑仍可正常拉起。
        XCTAssertTrue(drawer.canBegin(startX: 8, velocity: CGSize(width: 300, height: 10), isEditing: false, isBlockedByRow: false))
    }

    @MainActor
    func testTouchOriginInsideHorizontalStripYieldsToItsScrollView() {
        let page = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        page.contentSize = CGSize(width: 390, height: 2400)
        let strip = UIScrollView(frame: CGRect(x: 0, y: 120, width: 390, height: 44))
        strip.contentSize = CGSize(width: 920, height: 44)
        let chip = UIView(frame: CGRect(x: 8, y: 0, width: 80, height: 44))
        strip.addSubview(chip)
        page.addSubview(strip)

        // 触摸落在横向滚动区内的控件上：让给横向滚动区，不拉起抽屉。
        XCTAssertTrue(BookshelfHorizontalDrag.touchStartsInHorizontalScroller(chip))
        XCTAssertTrue(BookshelfHorizontalDrag.touchStartsInHorizontalScroller(strip))
        // 落在纵向主滚动页的普通内容上：抽屉照常接管。
        XCTAssertFalse(BookshelfHorizontalDrag.touchStartsInHorizontalScroller(page))
        // 抽屉自身的纵向菜单。
        let menu = UIScrollView(frame: CGRect(x: 0, y: 0, width: 300, height: 700))
        menu.contentSize = CGSize(width: 300, height: 900)
        let row = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 56))
        menu.addSubview(row)
        XCTAssertFalse(BookshelfHorizontalDrag.touchStartsInHorizontalScroller(row))
        // 横向未溢出的滚动容器按纵向主滚动页对待。
        let shortStrip = UIScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
        shortStrip.contentSize = CGSize(width: 200, height: 44)
        XCTAssertFalse(BookshelfHorizontalDrag.touchStartsInHorizontalScroller(shortStrip))
        // 书籍行表格即使内容宽度取整略宽，也按纵向操作容器对待，不吞掉抽屉手势。
        let table = UITableView(frame: CGRect(x: 0, y: 0, width: 390, height: 108))
        table.contentSize = CGSize(width: 391.5, height: 60)
        let cell = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 60))
        table.addSubview(cell)
        XCTAssertFalse(BookshelfHorizontalDrag.touchStartsInHorizontalScroller(cell))
        // 根容器上的触摸（遮罩、抽屉背景等）。
        XCTAssertFalse(BookshelfHorizontalDrag.touchStartsInHorizontalScroller(UIView()))
        XCTAssertFalse(BookshelfHorizontalDrag.touchStartsInHorizontalScroller(nil))
    }
}
