import CoreGraphics
import Foundation
import XCTest
@testable import mtsk

/// 卡片翻页：模式定义、持久化与图层几何规则。
final class ComicCardPageTurnTests: XCTestCase {
    private let width: CGFloat = 390

    func testPageTurnModeTitlesAndOrder() {
        XCTAssertEqual(ComicPageTurnMode.allCases, [.scroll, .paged, .card])
        XCTAssertEqual(ComicPageTurnMode.allCases.map(\.title), ["滚动", "平移", "卡片"])
        XCTAssertFalse(ComicPageTurnMode.allCases.contains { $0.title.contains("模式") })
        XCTAssertEqual(ComicPageTurnMode.paged.rawValue, "ltrNoGap")
        XCTAssertEqual(ComicPageTurnMode.card.rawValue, "card")
        XCTAssertTrue(ComicPageTurnMode.card.isCard)
        XCTAssertFalse(ComicPageTurnMode.paged.isCard)
        XCTAssertFalse(ComicPageTurnMode.scroll.supportsDirectionReversal)
        XCTAssertTrue(ComicPageTurnMode.paged.supportsDirectionReversal)
        XCTAssertTrue(ComicPageTurnMode.card.supportsDirectionReversal)
    }

    func testLegacyPageTurnValuesResolveToMergedModesAndDirection() {
        let cases: [(raw: String?, mode: ComicPageTurnMode, reversed: Bool)] = [
            (nil, .scroll, false),
            ("unknown", .scroll, false),
            ("scroll", .scroll, false),
            ("ltrNoGap", .paged, false),
            ("ltrGap", .paged, false),
            ("rtlNoGap", .paged, true),
            ("rtlGap", .paged, true),
            ("card", .card, false)
        ]
        for item in cases {
            let preference = ComicPageTurnPreference(storedMode: item.raw, storedReversed: nil)
            XCTAssertEqual(preference.mode, item.mode, "raw \(item.raw ?? "nil")")
            XCTAssertEqual(preference.reversesDirection, item.reversed, "raw \(item.raw ?? "nil")")
        }
        XCTAssertTrue(ComicPageTurnPreference(storedMode: "ltrNoGap", storedReversed: true).reversesDirection)
        XCTAssertTrue(ComicPageTurnPreference(storedMode: "card", storedReversed: true).reversesDirection)
        XCTAssertFalse(ComicPageTurnPreference(storedMode: "card", storedReversed: false).reversesDirection)
        XCTAssertTrue(ComicPageTurnPreference(storedMode: "rtlNoGap", storedReversed: false).reversesDirection)
    }

    @MainActor
    func testPageTurnAndReversedDirectionPersistInComicSettings() {
        let suiteName = "ComicCardPageTurnTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Unable to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = ComicReaderSettings(defaults: defaults)
        XCTAssertFalse(settings.reversePageTurnDirection)
        settings.pageTurn = .card
        settings.reversePageTurnDirection = true
        XCTAssertEqual(defaults.string(forKey: ComicReaderSettings.Key.pageTurn), "card")
        XCTAssertEqual(defaults.bool(forKey: ComicReaderSettings.Key.reversePageTurnDirection), true)

        let restored = ComicReaderSettings(defaults: defaults)
        XCTAssertEqual(restored.pageTurn, .card)
        XCTAssertTrue(restored.reversePageTurnDirection)
        XCTAssertEqual(restored.pageTurn.readingMode.rawValue, "page")

        // 旧版方向与有间隔偏好读入后统一为平移并规范化落盘。
        let legacyCases: [(raw: String, reversed: Bool)] = [
            ("ltrNoGap", false), ("ltrGap", false), ("rtlNoGap", true), ("rtlGap", true)
        ]
        for item in legacyCases {
            defaults.set(item.raw, forKey: ComicReaderSettings.Key.pageTurn)
            defaults.removeObject(forKey: ComicReaderSettings.Key.reversePageTurnDirection)
            let migrated = ComicReaderSettings(defaults: defaults)
            XCTAssertEqual(migrated.pageTurn, .paged, item.raw)
            XCTAssertEqual(migrated.reversePageTurnDirection, item.reversed, item.raw)
            XCTAssertEqual(defaults.string(forKey: ComicReaderSettings.Key.pageTurn), "ltrNoGap", item.raw)
            XCTAssertEqual(defaults.bool(forKey: ComicReaderSettings.Key.reversePageTurnDirection), item.reversed, item.raw)
        }
    }

    func testForwardRevealedPageParallaxesAndBrightensFromShade() {
        let mostlyCovered = ComicCardPageGeometry.layerState(forPosition: 0.94, width: width, isBottomPage: true)
        XCTAssertEqual(mostlyCovered.translationX, -(1 - 0.30) * 0.94 * width, accuracy: 0.001)
        XCTAssertEqual(mostlyCovered.shadeOpacity, 0.70 * 0.94, accuracy: 0.001)
        XCTAssertEqual(mostlyCovered.cornerRadius, 0.17 * width, accuracy: 0.001)
        XCTAssertEqual(mostlyCovered.zPosition, 1)

        let mostlyRevealed = ComicCardPageGeometry.layerState(forPosition: 0.30, width: width, isBottomPage: true)
        XCTAssertEqual(mostlyRevealed.translationX, -(1 - 0.30) * 0.30 * width, accuracy: 0.001)
        XCTAssertEqual(mostlyRevealed.shadeOpacity, 0.70 * 0.30, accuracy: 0.001)
        XCTAssertLessThan(mostlyRevealed.shadeOpacity, mostlyCovered.shadeOpacity)
        XCTAssertGreaterThan(mostlyRevealed.translationX, mostlyCovered.translationX)
    }

    func testOutgoingPageFollowsFingerOnTopAndStaysBright() {
        let outgoing = ComicCardPageGeometry.layerState(forPosition: -0.35, width: width, isBottomPage: false)
        XCTAssertEqual(outgoing.translationX, 0, accuracy: 0.001)
        XCTAssertEqual(outgoing.shadeOpacity, 0, accuracy: 0.001)
        XCTAssertEqual(outgoing.cornerRadius, 0.17 * width, accuracy: 0.001)
        XCTAssertEqual(outgoing.zPosition, 2)
    }

    func testBackwardUnderlyingPageDarkensAsItBecomesMoreCovered() {
        let mostlyCovered = ComicCardPageGeometry.layerState(forPosition: 0.80, width: width, isBottomPage: true)
        let mostlyVisible = ComicCardPageGeometry.layerState(forPosition: 0.20, width: width, isBottomPage: true)
        XCTAssertEqual(mostlyCovered.shadeOpacity, 0.70 * 0.80, accuracy: 0.001)
        XCTAssertEqual(mostlyVisible.shadeOpacity, 0.70 * 0.20, accuracy: 0.001)
        XCTAssertGreaterThan(mostlyCovered.shadeOpacity, mostlyVisible.shadeOpacity)
        XCTAssertEqual(mostlyCovered.zPosition, 1)
        // 回翻时从左侧盖回的上一页与前进时滑出的当前页使用同一上层规则。
        let incomingPrevious = ComicCardPageGeometry.layerState(forPosition: -0.4, width: width, isBottomPage: false)
        XCTAssertEqual(incomingPrevious.translationX, 0, accuracy: 0.001)
        XCTAssertEqual(incomingPrevious.shadeOpacity, 0, accuracy: 0.001)
        XCTAssertEqual(incomingPrevious.zPosition, 2)
    }

    func testReversedDirectionMirrorsCardParallaxAndShade() {
        // 反转后上层页位于视口右侧：前进时向右滑出的当前页、回翻时从右侧进入的上一页。
        let topPage = ComicCardPageGeometry.layerState(
            forPosition: 0.60,
            width: width,
            isBottomPage: false
        )
        XCTAssertEqual(topPage.translationX, 0, accuracy: 0.001)
        XCTAssertEqual(topPage.shadeOpacity, 0, accuracy: 0.001)
        XCTAssertEqual(topPage.cornerRadius, 0.17 * width, accuracy: 0.001)
        XCTAssertEqual(topPage.zPosition, 2)

        // 底页位于视口左侧，向左侧只移动 30%，暗度随露出程度降低。
        let covered = ComicCardPageGeometry.layerState(
            forPosition: -0.80,
            width: width,
            isBottomPage: true
        )
        XCTAssertEqual(covered.translationX, (1 - 0.30) * 0.80 * width, accuracy: 0.001)
        XCTAssertEqual(covered.shadeOpacity, 0.70 * 0.80, accuracy: 0.001)
        XCTAssertEqual(covered.cornerRadius, 0.17 * width, accuracy: 0.001)
        XCTAssertEqual(covered.zPosition, 1)

        let revealed = ComicCardPageGeometry.layerState(
            forPosition: -0.20,
            width: width,
            isBottomPage: true
        )
        XCTAssertEqual(revealed.translationX, (1 - 0.30) * 0.20 * width, accuracy: 0.001)
        XCTAssertEqual(revealed.shadeOpacity, 0.70 * 0.20, accuracy: 0.001)
        XCTAssertLessThan(revealed.shadeOpacity, covered.shadeOpacity)
        XCTAssertLessThan(revealed.translationX, covered.translationX)

        // 反转时原先的右侧页不再是底页，应作为上层页处理。
        let rightTop = ComicCardPageGeometry.layerState(
            forPosition: 0.20,
            width: width,
            isBottomPage: false
        )
        XCTAssertEqual(rightTop.zPosition, 2)
        XCTAssertEqual(rightTop.shadeOpacity, 0, accuracy: 0.001)
    }

    func testSettledAndOffscreenPagesHaveNoCardAppearance() {
        for position in [CGFloat(-2), -1, -0.0002, 0, 0.0002, 1, 2, .nan, .infinity] {
            let state = ComicCardPageGeometry.layerState(forPosition: position, width: width, isBottomPage: false)
            XCTAssertEqual(state, ComicCardPageLayerState(), "position \(position)")
        }
    }

    func testCardUsesActualScreenCornerRadiusWhenAvailable() {
        let bottom = ComicCardPageGeometry.layerState(
            forPosition: 0.80,
            width: width,
            screenCornerRadius: 55,
            isBottomPage: true
        )
        let top = ComicCardPageGeometry.layerState(
            forPosition: -0.20,
            width: width,
            screenCornerRadius: 55,
            isBottomPage: false
        )
        XCTAssertEqual(bottom.cornerRadius, 55, accuracy: 0.001)
        XCTAssertEqual(top.cornerRadius, 55, accuracy: 0.001)
    }

    func testNormalizedPositionUsesVisualViewportCoordinates() {
        let position = ComicCardPageGeometry.normalizedPosition(
            centerX: width / 2 + 0.6 * width,
            pageWidth: width,
            viewportWidth: width
        )
        XCTAssertEqual(position ?? .nan, 0.6, accuracy: 0.0001)
        XCTAssertNil(ComicCardPageGeometry.normalizedPosition(centerX: 0, pageWidth: 0, viewportWidth: 0))
    }
}
