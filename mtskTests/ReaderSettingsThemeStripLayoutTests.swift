import XCTest
@testable import mtsk

final class ReaderSettingsThemeStripLayoutTests: XCTestCase {
    // 390pt 手机：墨色快捷设置面板左右各留 22pt、右侧「更多」54pt，滑动区约 292pt。
    func testInkStripShowsFiveDotsOnRegularPhone() {
        XCTAssertEqual(ReaderSettingsThemeStripLayout.visibleItemCount(availableWidth: 292, isInk: true), 5)
        let width = ReaderSettingsThemeStripLayout.itemWidth(availableWidth: 292, itemCount: 8, isInk: true)
        XCTAssertEqual(width, 292 / 5, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(width, ReaderSettingsThemeStripLayout.minimumItemWidth(isInk: true))
    }

    func testVisibleCountClampsBetweenThreeAndFive() {
        // 320pt 窄屏：滑动区约 222pt，显示 4 枚。
        XCTAssertEqual(ReaderSettingsThemeStripLayout.visibleItemCount(availableWidth: 222, isInk: true), 4)
        // 平板 / 宽屏封顶 5 枚。
        XCTAssertEqual(ReaderSettingsThemeStripLayout.visibleItemCount(availableWidth: 462, isInk: true), 5)
        // 极窄或异常宽度仍至少保留 3 枚。
        XCTAssertEqual(ReaderSettingsThemeStripLayout.visibleItemCount(availableWidth: 120, isInk: true), 3)
        XCTAssertEqual(ReaderSettingsThemeStripLayout.visibleItemCount(availableWidth: 0, isInk: true), 3)
    }

    func testItemWidthFillsStripWhenFewerItemsThanVisibleSlots() {
        // 夜间默认只有 3 个主题：等分铺满滑动区，不留下空位。
        XCTAssertEqual(
            ReaderSettingsThemeStripLayout.itemWidth(availableWidth: 292, itemCount: 3, isInk: true),
            292 / 3,
            accuracy: 0.001
        )
        // 4 项少于一屏 5 枚时同样铺满。
        XCTAssertEqual(
            ReaderSettingsThemeStripLayout.itemWidth(availableWidth: 292, itemCount: 4, isInk: true),
            292 / 4,
            accuracy: 0.001
        )
        // 项数多于一屏时按每屏 5 项等分，总宽度超出滑动区，可横向滚动。
        let width = ReaderSettingsThemeStripLayout.itemWidth(availableWidth: 292, itemCount: 8, isInk: true)
        XCTAssertGreaterThan(width * 8, 292)
        // 空列表与零宽度有兜底，不产生 0 或负数宽度。
        XCTAssertGreaterThan(ReaderSettingsThemeStripLayout.itemWidth(availableWidth: 0, itemCount: 3, isInk: true), 0)
        XCTAssertGreaterThan(ReaderSettingsThemeStripLayout.itemWidth(availableWidth: 292, itemCount: 0, isInk: true), 0)
    }

    func testClassicStripAlsoShowsFiveTilesOnRegularPhone() {
        // 经典皮肤：390pt 屏幕去掉主题条左右各 12pt 与右侧「更多」58pt，滑动区约 308pt。
        XCTAssertEqual(ReaderSettingsThemeStripLayout.visibleItemCount(availableWidth: 308, isInk: false), 5)
        let width = ReaderSettingsThemeStripLayout.itemWidth(availableWidth: 308, itemCount: 8, isInk: false)
        XCTAssertEqual(width, 308 / 5, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(width, ReaderSettingsThemeStripLayout.minimumItemWidth(isInk: false))
    }

    func testInitialScrollOnlyWhenSelectedThemeIsBeyondFirstPage() {
        XCTAssertFalse(ReaderSettingsThemeStripLayout.needsScrollToSelected(selectedIndex: 0, visibleItemCount: 5))
        XCTAssertFalse(ReaderSettingsThemeStripLayout.needsScrollToSelected(selectedIndex: 4, visibleItemCount: 5))
        XCTAssertTrue(ReaderSettingsThemeStripLayout.needsScrollToSelected(selectedIndex: 5, visibleItemCount: 5))
    }
}
