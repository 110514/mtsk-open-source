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

    // MARK: - 旧备份 / 配置恢复到已迁移设备

    @MainActor
    func testBackupRestoreLegacyPageTurnMaterializesDirectionOnMigratedDevice() throws {
        let (defaults, cleanup) = makeIsolatedDefaults()
        defer { cleanup() }
        let pageKey = ComicReaderSettings.Key.pageTurn
        let reverseKey = ComicReaderSettings.Key.reversePageTurnDirection
        let legacyCases: [(raw: String, expectedReversed: Bool)] = [
            ("ltrNoGap", false), ("ltrGap", false), ("rtlNoGap", true), ("rtlGap", true)
        ]
        for item in legacyCases {
            // 目标设备已经迁移为平移 + 多余方向：旧包只带 cr_pageType，必须按旧值纠正方向。
            defaults.set(ComicPageTurnMode.paged.rawValue, forKey: pageKey)
            defaults.set(!item.expectedReversed, forKey: reverseKey)
            try BackupSettingsTransfer.apply(
                [BackupSettingRecord(key: pageKey, kind: .string, value: item.raw)],
                userDefaults: defaults,
                migrationSafeArea: .zero,
                emitNotifications: false
            )
            XCTAssertEqual(defaults.string(forKey: pageKey), ComicPageTurnMode.paged.rawValue, item.raw)
            XCTAssertEqual(defaults.object(forKey: reverseKey) as? Bool, item.expectedReversed, item.raw)
            let reloaded = ComicReaderSettings(defaults: defaults)
            XCTAssertEqual(reloaded.pageTurn, .paged, item.raw)
            XCTAssertEqual(reloaded.reversePageTurnDirection, item.expectedReversed, item.raw)
        }
    }

    @MainActor
    func testBackupRestoreOtherComicSettingKeepsPageTurnAndDirection() throws {
        let (defaults, cleanup) = makeIsolatedDefaults()
        defer { cleanup() }
        defaults.set(ComicPageTurnMode.card.rawValue, forKey: ComicReaderSettings.Key.pageTurn)
        defaults.set(true, forKey: ComicReaderSettings.Key.reversePageTurnDirection)
        try BackupSettingsTransfer.apply(
            [BackupSettingRecord(key: ComicReaderSettings.Key.fastScroll, kind: .bool, value: "true")],
            userDefaults: defaults,
            migrationSafeArea: .zero,
            emitNotifications: false
        )
        XCTAssertEqual(defaults.string(forKey: ComicReaderSettings.Key.pageTurn), ComicPageTurnMode.card.rawValue)
        XCTAssertEqual(defaults.object(forKey: ComicReaderSettings.Key.reversePageTurnDirection) as? Bool, true)
    }

    @MainActor
    func testBackupRestoreNewFormatHonorsExplicitAndPartialDirection() throws {
        let (defaults, cleanup) = makeIsolatedDefaults()
        defer { cleanup() }
        let pageKey = ComicReaderSettings.Key.pageTurn
        let reverseKey = ComicReaderSettings.Key.reversePageTurnDirection
        defaults.set(ComicPageTurnMode.card.rawValue, forKey: pageKey)
        defaults.set(true, forKey: reverseKey)
        try BackupSettingsTransfer.apply(
            [
                BackupSettingRecord(key: pageKey, kind: .string, value: ComicPageTurnMode.paged.rawValue),
                BackupSettingRecord(key: reverseKey, kind: .bool, value: "false")
            ],
            userDefaults: defaults,
            migrationSafeArea: .zero,
            emitNotifications: false
        )
        XCTAssertEqual(defaults.string(forKey: pageKey), ComicPageTurnMode.paged.rawValue)
        XCTAssertEqual(defaults.object(forKey: reverseKey) as? Bool, false)

        try BackupSettingsTransfer.apply(
            [BackupSettingRecord(key: reverseKey, kind: .bool, value: "true")],
            userDefaults: defaults,
            migrationSafeArea: .zero,
            emitNotifications: false
        )
        XCTAssertEqual(defaults.string(forKey: pageKey), ComicPageTurnMode.paged.rawValue)
        XCTAssertEqual(defaults.object(forKey: reverseKey) as? Bool, true)
    }

    @MainActor
    func testConfigTransferLegacyPageTurnMaterializesDirectionInPreviewApplyAndUndo() throws {
        let (defaults, cleanup) = makeIsolatedDefaults()
        defer { cleanup() }
        let pageKey = ComicReaderSettings.Key.pageTurn
        let reverseKey = ComicReaderSettings.Key.reversePageTurnDirection
        let legacyCases: [(raw: String, expectedReversed: Bool)] = [
            ("ltrNoGap", false), ("ltrGap", false), ("rtlNoGap", true), ("rtlGap", true)
        ]
        for item in legacyCases {
            defaults.set(ComicPageTurnMode.paged.rawValue, forKey: pageKey)
            defaults.set(!item.expectedReversed, forKey: reverseKey)
            let package = ConfigTransferPackage(
                entries: [ConfigTransferEntry(switchKey: pageKey, value: .string(item.raw))],
                version: ConfigTransferPackage.legacyComicPageTurnSemanticsVersion
            )
            let preview = try ConfigTransferService.preview(package, against: defaults, fileName: "legacy.mtskconfig")
            XCTAssertEqual(
                Set(preview.changes.map(\.key)),
                [reverseKey],
                "旧包 \(item.raw) 预览应体现推导出的方向写入"
            )
            // 即使只勾选翻页方式，旧包也需同时物化由该模式决定的方向。
            let result = try ConfigTransferService.apply(package, to: defaults, selectedKeys: [pageKey])
            XCTAssertEqual(defaults.string(forKey: pageKey), ComicPageTurnMode.paged.rawValue, item.raw)
            XCTAssertEqual(defaults.object(forKey: reverseKey) as? Bool, item.expectedReversed, item.raw)
            XCTAssertEqual(result.writtenCount, 1, item.raw)
            XCTAssertEqual(result.undoSnapshot[reverseKey] ?? nil, ConfigTransferValue.bool(!item.expectedReversed), item.raw)
            ConfigTransferService.revert(undoSnapshot: result.undoSnapshot, in: defaults)
            XCTAssertEqual(defaults.object(forKey: reverseKey) as? Bool, !item.expectedReversed, item.raw)
        }
    }

    @MainActor
    func testConfigTransferNewPartialExportsDoNotRewriteDirection() throws {
        let (source, sourceCleanup) = makeIsolatedDefaults()
        defer { sourceCleanup() }
        let (target, targetCleanup) = makeIsolatedDefaults()
        defer { targetCleanup() }
        let pageKey = ComicReaderSettings.Key.pageTurn
        let reverseKey = ComicReaderSettings.Key.reversePageTurnDirection
        let cases: [(mode: ComicPageTurnMode, targetMode: ComicPageTurnMode)] = [
            (.card, .paged), (.paged, .card)
        ]
        for item in cases {
            // 新版设备：仅导出翻页方式，不勾选方向键（即使本机存在方向偏好也不进包）。
            source.set(item.mode.rawValue, forKey: pageKey)
            source.set(true, forKey: reverseKey)
            let package = try ConfigTransferService.makePackage(from: source, limitedTo: [pageKey])
            XCTAssertEqual(package.version, ConfigTransferPackage.currentVersion)
            XCTAssertGreaterThan(package.version, ConfigTransferPackage.legacyComicPageTurnSemanticsVersion)
            XCTAssertEqual(package.entries.map(\.key), [pageKey])

            target.set(item.targetMode.rawValue, forKey: pageKey)
            target.set(true, forKey: reverseKey)
            let preview = try ConfigTransferService.preview(package, against: target, fileName: "partial.mtskconfig")
            XCTAssertEqual(Set(preview.changes.map(\.key)), [pageKey], item.mode.rawValue)
            XCTAssertFalse(preview.differences.contains { $0.key == reverseKey }, item.mode.rawValue)

            let result = try ConfigTransferService.apply(package, to: target, selectedKeys: [pageKey])
            XCTAssertEqual(target.string(forKey: pageKey), item.mode.rawValue)
            XCTAssertEqual(target.object(forKey: reverseKey) as? Bool, true, item.mode.rawValue)
            XCTAssertEqual(result.writtenCount, 1, item.mode.rawValue)
            XCTAssertEqual(Set(result.undoSnapshot.keys), [pageKey], item.mode.rawValue)

            ConfigTransferService.revert(undoSnapshot: result.undoSnapshot, in: target)
            XCTAssertEqual(target.string(forKey: pageKey), item.targetMode.rawValue, item.mode.rawValue)
            XCTAssertEqual(target.object(forKey: reverseKey) as? Bool, true, item.mode.rawValue)
        }
    }

    @MainActor
    func testConfigTransferVersionOneCardDoesNotUseLegacyDirectionDerivation() throws {
        let (defaults, cleanup) = makeIsolatedDefaults()
        defer { cleanup() }
        let pageKey = ComicReaderSettings.Key.pageTurn
        let reverseKey = ComicReaderSettings.Key.reversePageTurnDirection
        defaults.set(ComicPageTurnMode.paged.rawValue, forKey: pageKey)
        defaults.set(true, forKey: reverseKey)
        let package = ConfigTransferPackage(
            entries: [ConfigTransferEntry(switchKey: pageKey, value: .string(ComicPageTurnMode.card.rawValue))],
            version: ConfigTransferPackage.legacyComicPageTurnSemanticsVersion
        )
        let preview = try ConfigTransferService.preview(package, against: defaults, fileName: "legacy-card.mtskconfig")
        XCTAssertEqual(Set(preview.changes.map(\.key)), [pageKey])
        XCTAssertFalse(preview.differences.contains { $0.key == reverseKey })
        let result = try ConfigTransferService.apply(package, to: defaults)
        XCTAssertEqual(defaults.string(forKey: pageKey), ComicPageTurnMode.card.rawValue)
        XCTAssertEqual(defaults.object(forKey: reverseKey) as? Bool, true)
        XCTAssertEqual(Set(result.undoSnapshot.keys), [pageKey])
    }

    @MainActor
    func testConfigTransferOtherSettingKeepsDirectionAndNewFormatPartialWorks() throws {
        let (defaults, cleanup) = makeIsolatedDefaults()
        defer { cleanup() }
        let pageKey = ComicReaderSettings.Key.pageTurn
        let reverseKey = ComicReaderSettings.Key.reversePageTurnDirection
        defaults.set(ComicPageTurnMode.card.rawValue, forKey: pageKey)
        defaults.set(true, forKey: reverseKey)

        let otherPackage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: ComicReaderSettings.Key.fastScroll, value: .bool(true))
        ])
        let otherPreview = try ConfigTransferService.preview(otherPackage, against: defaults, fileName: "other.mtskconfig")
        XCTAssertFalse(otherPreview.differences.contains { $0.key == reverseKey || $0.key == pageKey })
        _ = try ConfigTransferService.apply(otherPackage, to: defaults)
        XCTAssertEqual(defaults.string(forKey: pageKey), ComicPageTurnMode.card.rawValue)
        XCTAssertEqual(defaults.object(forKey: reverseKey) as? Bool, true)

        let directionOnlyPackage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: reverseKey, value: .bool(false))
        ])
        _ = try ConfigTransferService.apply(directionOnlyPackage, to: defaults)
        XCTAssertEqual(defaults.string(forKey: pageKey), ComicPageTurnMode.card.rawValue)
        XCTAssertEqual(defaults.object(forKey: reverseKey) as? Bool, false)

        let newFormatPackage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: pageKey, value: .string(ComicPageTurnMode.paged.rawValue)),
            ConfigTransferEntry(switchKey: reverseKey, value: .bool(true))
        ])
        _ = try ConfigTransferService.apply(newFormatPackage, to: defaults)
        XCTAssertEqual(defaults.string(forKey: pageKey), ComicPageTurnMode.paged.rawValue)
        XCTAssertEqual(defaults.object(forKey: reverseKey) as? Bool, true)
    }

    private func makeIsolatedDefaults() -> (UserDefaults, () -> Void) {
        let suiteName = "ComicCardPageTurnTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            preconditionFailure("Unable to create isolated UserDefaults suite")
        }
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
    }
}
