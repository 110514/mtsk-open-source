import XCTest
@testable import mtsk

final class AppTopBarCenterInsetsTests: XCTestCase {
    func testBalancedHeaderKeepsTrueSymmetricCentering() {
        let insets = AppTopBarCenterInsets.resolve(
            barWidth: 365,
            leadingWidth: 58,
            trailingWidth: 52,
            gap: 12
        )
        XCTAssertEqual(insets.leading, 70)
        XCTAssertEqual(insets.trailing, 70)
        XCTAssertEqual(365 - insets.leading - insets.trailing, 225)
    }

    func testAsymmetricWideTrailingFallsBackToSafePerSideInsetsInsteadOfSqueezingCenter() {
        let insets = AppTopBarCenterInsets.resolve(
            barWidth: 365,
            leadingWidth: 58,
            trailingWidth: 140,
            gap: 12
        )
        XCTAssertEqual(insets.leading, 70)
        XCTAssertEqual(insets.trailing, 152)
        // Gives 143pt instead of crushing down to 61pt with symmetric padding
        XCTAssertEqual(365 - insets.leading - insets.trailing, 143)
    }

    func testWideBarWithAsymmetricSidesStillCentersSymmetricallyWhenRoomIsSufficient() {
        let insets = AppTopBarCenterInsets.resolve(
            barWidth: 700,
            leadingWidth: 58,
            trailingWidth: 140,
            gap: 12
        )
        XCTAssertEqual(insets.leading, 152)
        XCTAssertEqual(insets.trailing, 152)
    }

    func testReaderHeaderKeepsImageBookmarkAndMoreClearOfTheTitle() {
        let compact = AppTopBarCenterInsets.resolve(
            barWidth: 308, leadingWidth: 44, trailingWidth: 136,
            gap: 4, minimumSymmetricCenterWidth: 144
        )
        XCTAssertEqual(compact.leading, 48)
        XCTAssertEqual(compact.trailing, 140)
        XCTAssertEqual(308 - compact.leading - compact.trailing, 120)

        let wide = AppTopBarCenterInsets.resolve(
            barWidth: 720, leadingWidth: 44, trailingWidth: 136,
            gap: 4, minimumSymmetricCenterWidth: 144
        )
        XCTAssertEqual(wide.leading, 140)
        XCTAssertEqual(wide.trailing, 140)
    }
}
