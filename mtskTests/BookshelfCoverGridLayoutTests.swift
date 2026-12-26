import SwiftUI
import XCTest
@testable import mtsk

final class BookshelfCoverGridLayoutTests: XCTestCase {
    func testClassicBookshelfCoverGridLayoutHasUniformSizesAndBalancedMargins() {
        for viewportWidth: CGFloat in [375, 393, 430] {
            let layout = BookshelfCoverGridLayout.resolve(
                viewportWidth: viewportWidth,
                appearance: .classic,
                isAccessibilitySize: false
            )
            XCTAssertEqual(layout.columnCount, 3)
            XCTAssertEqual(layout.preset.width, layout.itemWidth)
            XCTAssertEqual(layout.preset.height, layout.itemHeight)
            XCTAssertEqual(layout.cornerRadius, AppBookCoverPreset.shelfGrid.cornerRadius)

            // Total occupied width fills the available container cleanly (at most rounding remainder).
            let occupied = layout.horizontalInset * 2
                + CGFloat(layout.columnCount) * layout.itemWidth
                + CGFloat(layout.columnCount - 1) * layout.columnSpacing
            XCTAssertLessThanOrEqual(occupied, viewportWidth)
            XCTAssertLessThan(viewportWidth - occupied, CGFloat(layout.columnCount))

            // Preserves classic 96:134 cover aspect ratio uniformly across all columns.
            let ratio = layout.itemHeight / layout.itemWidth
            XCTAssertEqual(ratio, 134.0 / 96.0, accuracy: 0.03)
        }

        // Accessibility text sizes drop to 2 columns to prevent cramped covers.
        let accessibleLayout = BookshelfCoverGridLayout.resolve(
            viewportWidth: 393,
            appearance: .classic,
            isAccessibilitySize: true
        )
        XCTAssertEqual(accessibleLayout.columnCount, 2)

        // Wide screens expand columns automatically.
        let ipadLayout = BookshelfCoverGridLayout.resolve(
            viewportWidth: 820,
            appearance: .classic,
            isAccessibilitySize: false
        )
        XCTAssertGreaterThanOrEqual(ipadLayout.columnCount, 6)
    }

    func testCoverChoicesKeepUsableTargetsAndMarginsAcrossAllSkins() {
        let skins: [ShelfCoverAppearanceKind] = [.classic, .ink, .dengxia, .yelan]
        for appearance in skins {
            for width: CGFloat in [320, 375, 393, 430, 600, 820, 1_194] {
                for chosen in 1...5 {
                    let layout = BookshelfCoverGridLayout.resolve(
                        viewportWidth: width, appearance: appearance,
                        isAccessibilitySize: true, booksPerRow: chosen
                    )
                    XCTAssertEqual(layout.columnCount, chosen)
                    XCTAssertGreaterThanOrEqual(layout.itemWidth, AppControlMetrics.minimumTouchTarget)
                    let row = layout.itemWidth * CGFloat(chosen) + layout.columnSpacing * CGFloat(chosen - 1)
                    XCTAssertLessThanOrEqual(row + layout.horizontalInset * 2, width)
                    XCTAssertLessThan(width - 2 * layout.horizontalInset - row, CGFloat(chosen))
                }
            }
        }
    }

    func testAutomaticCoverDensityRespectsTypeSizeAndNarrowSplitView() {
        let skins: [ShelfCoverAppearanceKind] = [.classic, .ink, .dengxia, .yelan]
        for appearance in skins {
            func layout(_ width: CGFloat, chosen: Int = 0) -> BookshelfCoverGridLayout {
                BookshelfCoverGridLayout.resolve(
                    viewportWidth: width, appearance: appearance,
                    isAccessibilitySize: true, booksPerRow: chosen
                )
            }
            XCTAssertEqual(layout(393).columnCount, 2)
            XCTAssertEqual(layout(820).columnCount, 4)
            XCTAssertGreaterThanOrEqual(layout(240, chosen: 5).itemWidth, 44)
            XCTAssertEqual(layout(393, chosen: 5).columnCount, 5)
        }
    }

    func testShelfListColumnsAgreeWithTextMeasurementDuringResizeAndEditing() {
        let sizes: [DynamicTypeSize] = [.large, .xxLarge, .accessibility3]
        for size in sizes {
            for width: CGFloat in [320, 393, 720, 820, 1_194] {
                let count = ShelfCustomRowMetrics.columns(for: width, size: size).count
                let columnWidth = width / CGFloat(count)
                let info = ShelfCustomRowMetrics.infoWidth(viewportWidth: width, editing: false, size: size)
                let editing = ShelfCustomRowMetrics.infoWidth(viewportWidth: width, editing: true, size: size)
                XCTAssertEqual(ShelfCustomRowMetrics.rowContentWidth(infoWidth: info), columnWidth, accuracy: 0.01)
                XCTAssertEqual(info - editing, ShelfCustomRowMetrics.selectionMarkWidth + AppSpacing.standard)
            }
        }
        XCTAssertEqual(ShelfCustomRowMetrics.columns(for: 820, size: .large).count, 2)
        XCTAssertEqual(ShelfCustomRowMetrics.columns(for: 820, size: .accessibility3).count, 1)
        XCTAssertGreaterThan(AppWideLayout.feedColumnWidth(for: .xxLarge), AppWideLayout.feedColumnWidth(for: .large))
        XCTAssertGreaterThan(AppWideLayout.feedColumnWidth(for: .accessibility1) * 2, AppWideLayout.feedWidth)
    }
}
