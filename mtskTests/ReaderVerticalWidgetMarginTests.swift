//
//  ReaderVerticalWidgetMarginTests.swift
//  mtskTests
//
//  Regression tests for safe-baseline-relative header top / footer bottom offsets,
//  dynamic editor bounds, cross-device preservation, and versioned legacy migration
//  across all six persistence/import/backup surfaces.
//

import SwiftUI
import XCTest
import UIKit
@testable import mtsk

@MainActor
final class ReaderVerticalWidgetMarginTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ReaderVerticalWidgetMarginTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - 1. Safe-Baseline Layout, Zero Dead Zones & Dynamic Editor Bounds

    func testSafeBaselineOffsetsAndDynamicEditorRangesAcrossDeviceGeometries() {
        struct GeometryCase {
            let name: String
            let bounds: CGRect
            let safeArea: UIEdgeInsets
            let expectedTitleBaseline: CGFloat
            let expectedFooterBaseline: CGFloat
            let expectedTitleLower: Double
            let expectedFooterLower: Double
        }

        let cases: [GeometryCase] = [
            GeometryCase(
                name: "Zero Safe Area",
                bounds: CGRect(x: 0, y: 0, width: 375, height: 667),
                safeArea: .zero,
                expectedTitleBaseline: 0,
                expectedFooterBaseline: 0,
                expectedTitleLower: 0,
                expectedFooterLower: 0
            ),
            GeometryCase(
                name: "Standard Notch",
                bounds: CGRect(x: 0, y: 0, width: 390, height: 844),
                safeArea: UIEdgeInsets(top: 44, left: 0, bottom: 34, right: 0),
                expectedTitleBaseline: 52,
                expectedFooterBaseline: 38,
                expectedTitleLower: -52,
                expectedFooterLower: -38
            ),
            GeometryCase(
                name: "Dynamic Island",
                bounds: CGRect(x: 0, y: 0, width: 393, height: 852),
                safeArea: UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0),
                expectedTitleBaseline: 67,
                expectedFooterBaseline: 38,
                expectedTitleLower: -67,
                expectedFooterLower: -38
            ),
            GeometryCase(
                name: "Landscape Dynamic Island",
                bounds: CGRect(x: 0, y: 0, width: 852, height: 393),
                safeArea: UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59),
                expectedTitleBaseline: 0,
                expectedFooterBaseline: 25,
                expectedTitleLower: 0,
                expectedFooterLower: -25
            )
        ]

        let visibility = ReaderPageInfoVisibility(
            showChapterTitle: true,
            showChapterProgress: true,
            showBookProgress: false,
            showTime: true,
            showBattery: false,
            showBatteryLevel: false
        )

        for item in cases {
            XCTAssertEqual(
                ReaderViewportLayout.titleTopBaseline(safeAreaTop: item.safeArea.top),
                item.expectedTitleBaseline,
                accuracy: 0.01,
                item.name
            )
            XCTAssertEqual(
                ReaderViewportLayout.footerBottomBaseline(safeAreaBottom: item.safeArea.bottom),
                item.expectedFooterBaseline,
                accuracy: 0.01,
                item.name
            )

            let titleRange = ReaderViewportLayout.effectiveTitleTopRange(safeAreaTop: item.safeArea.top)
            let footerRange = ReaderViewportLayout.effectiveFooterBottomRange(safeAreaBottom: item.safeArea.bottom)
            XCTAssertEqual(titleRange, item.expectedTitleLower...200, item.name)
            XCTAssertEqual(footerRange, item.expectedFooterLower...120, item.name)

            // Offset 0 lands on exact baseline; positive offsets strictly move inward with zero dead zone.
            let baseLayout = ReaderViewportLayout(
                bounds: item.bounds,
                safeAreaInsets: item.safeArea,
                horizontalPadding: 20,
                topMargin: 0,
                bottomMargin: 0,
                widgetInsets: ReaderPageWidgetInsets(left: 20, right: 20, bottom: 0, titleLeft: 20, titleTop: 0),
                visibility: visibility,
                allowsDoubleColumn: false,
                fontSize: 20,
                isScroll: false
            )
            XCTAssertEqual(baseLayout.title.minY, item.expectedTitleBaseline, accuracy: 0.01, item.name)
            XCTAssertEqual(item.bounds.maxY - baseLayout.footer.maxY, item.expectedFooterBaseline, accuracy: 0.01, item.name)

            let offset10Layout = ReaderViewportLayout(
                bounds: item.bounds,
                safeAreaInsets: item.safeArea,
                horizontalPadding: 20,
                topMargin: 0,
                bottomMargin: 0,
                widgetInsets: ReaderPageWidgetInsets(left: 20, right: 20, bottom: 10, titleLeft: 20, titleTop: 10),
                visibility: visibility,
                allowsDoubleColumn: false,
                fontSize: 20,
                isScroll: false
            )
            XCTAssertEqual(offset10Layout.title.minY, item.expectedTitleBaseline + 10, accuracy: 0.01, item.name)
            XCTAssertEqual(item.bounds.maxY - offset10Layout.footer.maxY, item.expectedFooterBaseline + 10, accuracy: 0.01, item.name)
            // Body protection moves in lockstep with header/footer offsets (never overlaps).
            XCTAssertEqual(offset10Layout.body.minY - baseLayout.body.minY, 10, accuracy: 0.01, item.name)
            XCTAssertEqual(baseLayout.body.maxY - offset10Layout.body.maxY, 10, accuracy: 0.01, item.name)
            XCTAssertGreaterThanOrEqual(offset10Layout.body.minY, offset10Layout.title.maxY)
            XCTAssertLessThanOrEqual(offset10Layout.body.maxY, offset10Layout.footer.minY)

            // At effective lower bound, widget touches physical edge 0 without dead negative interval.
            let minLayout = ReaderViewportLayout(
                bounds: item.bounds,
                safeAreaInsets: item.safeArea,
                horizontalPadding: 20,
                topMargin: 0,
                bottomMargin: 0,
                widgetInsets: ReaderPageWidgetInsets(
                    left: 20,
                    right: 20,
                    bottom: CGFloat(footerRange.lowerBound),
                    titleLeft: 20,
                    titleTop: CGFloat(titleRange.lowerBound)
                ),
                visibility: visibility,
                allowsDoubleColumn: false,
                fontSize: 20,
                isScroll: false
            )
            XCTAssertEqual(minLayout.title.minY, 0, accuracy: 0.01, item.name)
            XCTAssertEqual(item.bounds.maxY - minLayout.footer.maxY, 0, accuracy: 0.01, item.name)

            // Scroll mode and paging mode produce identical protected vertical layout.
            let scrollLayout = ReaderViewportLayout(
                bounds: item.bounds,
                safeAreaInsets: item.safeArea,
                horizontalPadding: 20,
                topMargin: 0,
                bottomMargin: 0,
                widgetInsets: ReaderPageWidgetInsets(left: 20, right: 20, bottom: 10, titleLeft: 20, titleTop: 10),
                visibility: visibility,
                allowsDoubleColumn: false,
                fontSize: 20,
                isScroll: true
            )
            XCTAssertEqual(scrollLayout.title, offset10Layout.title, item.name)
            XCTAssertEqual(scrollLayout.footer, offset10Layout.footer, item.name)
            XCTAssertEqual(scrollLayout.body, offset10Layout.body, item.name)
            XCTAssertEqual(
                ReaderViewportLayout.footerSafeAreaPadding(10, safeAreaBottom: item.safeArea.bottom),
                (item.expectedFooterBaseline + 10) - item.safeArea.bottom,
                accuracy: 0.01,
                item.name
            )

            // Stepper and manual input enforce identical dynamic bounds.
            let belowLower = String(Int(titleRange.lowerBound) - 1)
            if case .failure(.outOfRange) = ReaderNumericInputValidator.parseAndValidate(
                belowLower,
                inputRange: titleRange,
                allowsDecimal: false
            ) {
                // Expected
            } else {
                XCTFail("Manual input \(belowLower) must be rejected for \(item.name)")
            }
            XCTAssertEqual(
                ReaderNumericInputValidator.parseAndValidate(
                    String(Int(titleRange.lowerBound)),
                    inputRange: titleRange,
                    allowsDecimal: false
                ),
                .success(titleRange.lowerBound),
                item.name
            )
            XCTAssertEqual(
                ReaderNumericInputValidator.stepValue(
                    titleRange.lowerBound,
                    delta: -1,
                    stepRange: titleRange,
                    inputRange: titleRange,
                    step: 1,
                    allowsDecimal: false
                ),
                titleRange.lowerBound,
                item.name
            )
        }
    }

    func testLivePreviewReslicesImmediatelyWhenHeaderTopMovesFromZeroToTwentyOnDynamicIsland() {
        let theme = ReaderAppearanceLibrary.shared.theme(for: 0)
        let referenceSize = CGSize(width: 393, height: 852)
        let dynamicIslandSafeArea = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let context = ReaderLivePreviewContext(
            chapterTitle: "第一章 拂晓",
            contentTitle: "第一章 拂晓",
            bodyText: Array(repeating: "晨雾漫过青石板路，远山轮廓渐明，窗前茶香微浮。", count: 25).joined(separator: "\n\n"),
            mediaHTML: nil,
            textOffset: 0,
            isSampleContent: false,
            referenceViewportSize: referenceSize,
            referenceSafeAreaInsets: dynamicIslandSafeArea,
            theme: theme,
            dialogueHighlight: .init(),
            allowsDoubleColumn: false,
            turnPageType: 0,
            currentPageNumber: 1,
            totalPageCount: 10,
            bookProgress: 0.1
        )
        var draft = ReaderLayoutPreferences(
            snapshot: ReaderLayoutSnapshot(),
            fontName: "",
            layoutPresetID: "default1"
        )
        let initial = ReaderLivePreviewInvalidationPlanner.plan(
            previous: nil,
            draft: draft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .chapterStart
        )
        XCTAssertEqual(initial.nextState.viewportLayout.title.minY, 67, accuracy: 0.01)

        draft.widgetTitleTop = 20
        let updated = ReaderLivePreviewInvalidationPlanner.plan(
            previous: initial.nextState,
            draft: draft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .chapterStart
        )
        XCTAssertEqual(updated.nextState.viewportLayout.title.minY, 87, accuracy: 0.01)
        XCTAssertEqual(
            updated.nextState.viewportLayout.body.minY - initial.nextState.viewportLayout.body.minY,
            20,
            accuracy: 0.01
        )
        if case .resliceOnly = updated.action {
            // Body height shrank by 20pt, so live preview must reslice pagination cleanly.
        } else {
            XCTFail("Expected .resliceOnly when widgetTitleTop shifts body height, got \(updated.action)")
        }
    }

    // MARK: - 2. Legacy Conversion Formula

    func testLegacyVerticalOffsetConversionFormulaPreservesDisplayPosition() {
        let dynamicIsland = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let notch = UIEdgeInsets(top: 44, left: 0, bottom: 34, right: 0)
        let landscape = UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59)

        // Negatives preserved verbatim across all geometries.
        XCTAssertEqual(ReaderViewportLayout.migratedLegacyWidgetTitleTop(-15, safeAreaTop: dynamicIsland.top), -15)
        XCTAssertEqual(ReaderViewportLayout.migratedLegacyWidgetBottom(-12, safeAreaBottom: dynamicIsland.bottom), -12)
        XCTAssertEqual(ReaderViewportLayout.migratedLegacyWidgetTitleTop(-10, safeAreaTop: 0), -10)

        // Non-negatives <= baseline collapse to 0 (matching old clamped display at baseline).
        XCTAssertEqual(ReaderViewportLayout.migratedLegacyWidgetTitleTop(43, safeAreaTop: dynamicIsland.top), 0)
        XCTAssertEqual(ReaderViewportLayout.migratedLegacyWidgetTitleTop(67, safeAreaTop: dynamicIsland.top), 0)
        XCTAssertEqual(ReaderViewportLayout.migratedLegacyWidgetBottom(27, safeAreaBottom: dynamicIsland.bottom), 0)
        XCTAssertEqual(ReaderViewportLayout.migratedLegacyWidgetTitleTop(43, safeAreaTop: notch.top), 0)

        // Non-negatives > baseline preserve exact rendered distance (baseline + migrated == oldValue).
        XCTAssertEqual(ReaderViewportLayout.migratedLegacyWidgetTitleTop(90, safeAreaTop: dynamicIsland.top), 23)
        XCTAssertEqual(ReaderViewportLayout.resolvedTitleTop(23, safeAreaTop: dynamicIsland.top), 90, accuracy: 0.01)

        XCTAssertEqual(ReaderViewportLayout.migratedLegacyWidgetBottom(60, safeAreaBottom: dynamicIsland.bottom), 22)
        XCTAssertEqual(ReaderViewportLayout.resolvedFooterBottom(22, safeAreaBottom: dynamicIsland.bottom), 60, accuracy: 0.01)

        XCTAssertEqual(ReaderViewportLayout.migratedLegacyWidgetTitleTop(60, safeAreaTop: notch.top), 8)
        XCTAssertEqual(ReaderViewportLayout.resolvedTitleTop(8, safeAreaTop: notch.top), 60, accuracy: 0.01)

        XCTAssertEqual(ReaderViewportLayout.migratedLegacyWidgetTitleTop(20, safeAreaTop: 0), 20)
        XCTAssertEqual(ReaderViewportLayout.migratedLegacyWidgetBottom(40, safeAreaBottom: landscape.bottom), 15)
        XCTAssertEqual(ReaderViewportLayout.resolvedFooterBottom(15, safeAreaBottom: landscape.bottom), 40, accuracy: 0.01)
    }

    // MARK: - 3. Full Versioned Migration Across All 6 Data Surfaces (Non-Duplicate & Cross-Device)

    func testStandardDefaultsMigrationIsIdempotentAndPreservesDisplayPosition() {
        let dynamicIsland = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        defaults.set(true, forKey: "reader.layout.marginsAreExtraSpace.v1")
        defaults.set(95.0, forKey: "reader.layout.widgetTitleTop")
        defaults.set(-12.0, forKey: "reader.layout.widgetBottom")

        let firstStore = ReaderPreferencesStore(
            defaults: defaults,
            premiumGate: nil,
            migrationSafeArea: dynamicIsland
        )
        // 95 - 67 = 28; -12 preserved.
        XCTAssertEqual(firstStore.widgetTitleTop, 28)
        XCTAssertEqual(firstStore.widgetBottom, -12)
        XCTAssertTrue(defaults.bool(forKey: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey))

        // Reloading on a different safe area must NOT migrate a second time.
        let secondStore = ReaderPreferencesStore(
            defaults: defaults,
            premiumGate: nil,
            migrationSafeArea: UIEdgeInsets(top: 44, left: 0, bottom: 34, right: 0)
        )
        XCTAssertEqual(secondStore.widgetTitleTop, 28)
        XCTAssertEqual(secondStore.widgetBottom, -12)
    }

    func testCustomPresetLibraryV1MigrationPersistsV2AndDoesNotRepeat() throws {
        let dynamicIsland = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        var legacySnap = ReaderLayoutSnapshot()
        legacySnap.widgetTitleTop = 87 // 87 - 67 = 20
        legacySnap.widgetBottom = -8   // preserved
        let legacyPreset = ReaderCustomLayoutPreset(
            id: "custom.legacy-v1",
            name: "旧版自定义方案",
            snapshot: legacySnap,
            font: .unspecified,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let v1State = ReaderLayoutPresetLibraryState(
            version: 1,
            customPresets: [legacyPreset],
            orderedIDs: [legacyPreset.id, "default1", "default2", "default3"]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let v1JSON = try XCTUnwrap(String(data: try encoder.encode(v1State), encoding: .utf8))
        defaults.set(v1JSON, forKey: ReaderLayoutPresetStore.storageKey)

        let store = ReaderLayoutPresetStore(defaults: defaults, migrationSafeArea: dynamicIsland)
        let migrated = try XCTUnwrap(store.customPreset(id: legacyPreset.id))
        XCTAssertEqual(migrated.snapshot.widgetTitleTop, 20)
        XCTAssertEqual(migrated.snapshot.widgetBottom, -8)

        // Persisted JSON is now v2.
        let persistedJSON = try XCTUnwrap(defaults.string(forKey: ReaderLayoutPresetStore.storageKey))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let persistedState = try decoder.decode(ReaderLayoutPresetLibraryState.self, from: Data(persistedJSON.utf8))
        XCTAssertEqual(persistedState.version, ReaderLayoutPresetLibraryState.currentVersion)

        // Reloading with another safe area must NOT re-migrate.
        let reloaded = ReaderLayoutPresetStore(
            defaults: defaults,
            migrationSafeArea: UIEdgeInsets(top: 44, left: 0, bottom: 34, right: 0)
        )
        let reloadedPreset = try XCTUnwrap(reloaded.customPreset(id: legacyPreset.id))
        XCTAssertEqual(reloadedPreset.snapshot.widgetTitleTop, 20)
        XCTAssertEqual(reloadedPreset.snapshot.widgetBottom, -8)
    }

    func testGlobalAndPerBookAppearanceV1MigrationPersistsV2AndDoesNotRepeat() throws {
        let dynamicIsland = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let legacyLayoutJSON = """
        {
          "fontName": "",
          "fontSize": 20,
          "layoutPresetID": "default1",
          "alignmentRaw": 3,
          "lineSpacing": 10,
          "horizontalPadding": 20,
          "verticalPadding": 0,
          "topMargin": 0,
          "bottomMargin": 0,
          "widgetLeft": 20,
          "widgetRight": 20,
          "widgetBottom": 50,
          "widgetTitleLeft": 20,
          "widgetTitleTop": 80,
          "headIndentCharacters": 2,
          "fontWeight": 0,
          "wordSpacing": 0,
          "paragraphSpacing": 14,
          "titleWordSpacing": 0,
          "titleLineSpacing": 10,
          "titleParagraphSpacing": 14,
          "titleFontWeight": 3,
          "titleFontSizeOffset": 1,
          "titleAlignmentRaw": 0,
          "typesetStyleRaw": 0,
          "showChapterTitle": true,
          "showChapterProgress": true,
          "showBookProgress": false,
          "showTime": false,
          "showBatteryView": false,
          "showBatteryLabel": false,
          "headerFontSize": 12,
          "headerFontWeight": 0,
          "footerFontSize": 11,
          "footerFontWeight": 0,
          "headerHorizontalFollowsBody": true,
          "footerHorizontalFollowsBody": true
        }
        """
        let legacyProfileJSON = """
        {
          "enabled": true,
          "mode": "day",
          "day": { "themeIndex": 0, "layout": \(legacyLayoutJSON) },
          "night": { "themeIndex": 11, "layout": \(legacyLayoutJSON) }
        }
        """

        defaults.set(legacyProfileJSON, forKey: ReaderPreferencesStore.globalAppearanceStorageKey)
        defaults.set(
            Data(legacyProfileJSON.utf8),
            forKey: ReaderPreferencesStore.bookAppearanceStoragePrefix + "book-v1"
        )

        let globalMigrated = try XCTUnwrap(
            ReaderPreferencesStore.loadAndMigrateGlobalAppearance(
                from: defaults,
                migrationSafeArea: dynamicIsland
            )
        )
        // 80 - 67 = 13, 50 - 38 = 12
        XCTAssertEqual(globalMigrated.day.layout.widgetTitleTop, 13)
        XCTAssertEqual(globalMigrated.day.layout.widgetBottom, 12)
        XCTAssertEqual(globalMigrated.day.layout.titleTopSpacing, 0)
        XCTAssertEqual(globalMigrated.day.layout.titleBottomSpacing, 14)

        let bookMigrated = try XCTUnwrap(
            ReaderPreferencesStore.loadAndMigrateBookAppearance(
                for: "book-v1",
                from: defaults,
                migrationSafeArea: dynamicIsland
            )
        )
        XCTAssertEqual(bookMigrated.day.layout.widgetTitleTop, 13)
        XCTAssertEqual(bookMigrated.day.layout.widgetBottom, 12)

        // Second load with different safe area must NOT migrate again (v2 stamped).
        let globalSecond = try XCTUnwrap(
            ReaderPreferencesStore.decodeAppearanceProfileWithMigrationInfo(
                defaults: defaults,
                key: ReaderPreferencesStore.globalAppearanceStorageKey,
                migrationSafeArea: UIEdgeInsets(top: 44, left: 0, bottom: 34, right: 0)
            )
        )
        XCTAssertFalse(globalSecond.didBackfillLegacyFields)
        XCTAssertEqual(globalSecond.profile.day.layout.widgetTitleTop, 13)
        XCTAssertEqual(globalSecond.profile.day.layout.widgetBottom, 12)

        let bookSecond = try XCTUnwrap(
            ReaderPreferencesStore.decodeAppearanceProfileWithMigrationInfo(
                defaults: defaults,
                key: ReaderPreferencesStore.bookAppearanceStoragePrefix + "book-v1",
                migrationSafeArea: UIEdgeInsets(top: 44, left: 0, bottom: 34, right: 0)
            )
        )
        XCTAssertFalse(bookSecond.didBackfillLegacyFields)
        XCTAssertEqual(bookSecond.profile.day.layout.widgetTitleTop, 13)
        XCTAssertEqual(bookSecond.profile.day.layout.widgetBottom, 12)
    }

    func testTransferFileV1MigrationAndV2CrossDevicePreservation() throws {
        let dynamicIsland = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        var baseSnap = ReaderLayoutSnapshot()
        baseSnap.widgetTitleTop = 85 // legacy v1 -> 85 - 67 = 18
        baseSnap.widgetBottom = -15  // legacy v1 -> -15 preserved
        let v2Template = ReaderLayoutPresetTransferFile(name: "旧导出方案", parameters: baseSnap)
        let v2JSON = try XCTUnwrap(String(data: try v2Template.encodeData(), encoding: .utf8))
        let v1JSON = v2JSON.replacingOccurrences(
            of: "\"version\" : \(ReaderLayoutPresetTransferFile.currentVersion)",
            with: "\"version\" : 1"
        )

        let decodedV1 = try ReaderLayoutPresetTransferFile.decode(
            from: Data(v1JSON.utf8),
            migrationSafeArea: dynamicIsland
        )
        XCTAssertEqual(decodedV1.version, ReaderLayoutPresetTransferFile.currentVersion)
        XCTAssertEqual(decodedV1.parameters.widgetTitleTop, 18)
        XCTAssertEqual(decodedV1.parameters.widgetBottom, -15)

        // Cross-device preservation: v2 file exported from Dynamic Island with -60 / -30
        // imported on safeArea == .zero preserves raw -60 / -30 in storage while clamping display/editor.
        var crossSnap = ReaderLayoutSnapshot()
        crossSnap.widgetTitleTop = -60
        crossSnap.widgetBottom = -30
        let crossFile = ReaderLayoutPresetTransferFile(name: "灵动岛方案", parameters: crossSnap)
        let crossData = try crossFile.encodeData()

        let importedOnZeroSafe = try ReaderLayoutPresetTransferFile.decode(
            from: crossData,
            migrationSafeArea: .zero
        )
        XCTAssertEqual(importedOnZeroSafe.parameters.widgetTitleTop, -60)
        XCTAssertEqual(importedOnZeroSafe.parameters.widgetBottom, -30)
        XCTAssertEqual(ReaderViewportLayout.resolvedTitleTop(-60, safeAreaTop: 0), 0, accuracy: 0.01)
        XCTAssertEqual(ReaderViewportLayout.resolvedFooterBottom(-30, safeAreaBottom: 0), 0, accuracy: 0.01)

        // Stepping "+" from a cross-device out-of-range value (-60 on safeArea=0) immediately enters effective lower bound (0).
        let zeroTitleRange = ReaderViewportLayout.effectiveTitleTopRange(safeAreaTop: 0)
        XCTAssertEqual(
            ReaderNumericInputValidator.stepValue(
                -60,
                delta: 1,
                stepRange: zeroTitleRange,
                inputRange: zeroTitleRange,
                step: 1,
                allowsDecimal: false
            ),
            0
        )
    }

    func testFullBackupRestoreMigratesLegacyBackupOnceAndPreservesV2CrossDeviceBackup() throws {
        let dynamicIsland = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)

        // 1. Target device already has relative flag = true locally, then restores a LEGACY backup
        // (lacking widgetVerticalMarginsAreRelativeKey + v1 preset library + v1 global appearance).
        defaults.set(true, forKey: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey)

        var legacySnap = ReaderLayoutSnapshot()
        legacySnap.widgetTitleTop = 90 // 90 - 67 = 23
        legacySnap.widgetBottom = 48   // 48 - 38 = 10
        let legacyPreset = ReaderCustomLayoutPreset(
            id: "custom.backup-v1",
            name: "备份旧方案",
            snapshot: legacySnap,
            font: .unspecified,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let legacyLibrary = ReaderLayoutPresetLibraryState(
            version: 1,
            customPresets: [legacyPreset],
            orderedIDs: [legacyPreset.id, "default1", "default2", "default3"]
        )
        let libEncoder = JSONEncoder()
        libEncoder.dateEncodingStrategy = .iso8601
        let legacyLibraryJSON = try XCTUnwrap(String(data: try libEncoder.encode(legacyLibrary), encoding: .utf8))

        let legacyBackupRecords: [BackupSettingRecord] = [
            BackupSettingRecord(key: "reader.layout.marginsAreExtraSpace.v1", kind: .bool, value: "true"),
            BackupSettingRecord(key: "reader.layout.widgetTitleTop", kind: .double, value: "90"),
            BackupSettingRecord(key: "reader.layout.widgetBottom", kind: .double, value: "-10"),
            BackupSettingRecord(key: ReaderLayoutPresetStore.storageKey, kind: .string, value: legacyLibraryJSON)
        ]

        let validatedLegacy = try BackupPackage.validatedSettings(legacyBackupRecords)
        try MeViewModel.applyBackupSettings(
            validatedLegacy,
            userDefaults: defaults,
            migrationSafeArea: dynamicIsland
        )

        let restoredAfterLegacy = ReaderPreferencesStore(
            defaults: defaults,
            premiumGate: nil,
            migrationSafeArea: dynamicIsland
        )
        XCTAssertEqual(restoredAfterLegacy.widgetTitleTop, 23)
        XCTAssertEqual(restoredAfterLegacy.widgetBottom, -10)
        let restoredLibAfterLegacy = ReaderLayoutPresetStore(defaults: defaults, migrationSafeArea: dynamicIsland)
        let restoredCustom = try XCTUnwrap(restoredLibAfterLegacy.customPreset(id: legacyPreset.id))
        XCTAssertEqual(restoredCustom.snapshot.widgetTitleTop, 23)
        XCTAssertEqual(restoredCustom.snapshot.widgetBottom, 10)

        // 2. Export a V2 backup from Dynamic Island (with cross-device negative offset -60) and
        // restore onto a zero-safe-area device: values must be preserved verbatim, never re-migrated.
        restoredAfterLegacy.widgetTitleTop = -60
        restoredAfterLegacy.widgetBottom = -30
        let exportedV2Records = try MeViewModel.collectBackupSettings(
            userDefaults: defaults,
            migrationSafeArea: dynamicIsland
        )
        XCTAssertTrue(
            exportedV2Records.contains(where: {
                $0.key == ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey && $0.value == "true"
            })
        )

        let targetSuite = "ReaderVerticalWidgetMarginTests.crossDevice.\(UUID().uuidString)"
        let targetDefaults = UserDefaults(suiteName: targetSuite)!
        defer { targetDefaults.removePersistentDomain(forName: targetSuite) }

        let validatedV2 = try BackupPackage.validatedSettings(exportedV2Records)
        try MeViewModel.applyBackupSettings(
            validatedV2,
            userDefaults: targetDefaults,
            migrationSafeArea: .zero
        )

        let targetPrefs = ReaderPreferencesStore(
            defaults: targetDefaults,
            premiumGate: nil,
            migrationSafeArea: .zero
        )
        XCTAssertEqual(targetPrefs.widgetTitleTop, -60)
        XCTAssertEqual(targetPrefs.widgetBottom, -30)
        let targetLib = ReaderLayoutPresetStore(defaults: targetDefaults, migrationSafeArea: .zero)
        let targetCustom = try XCTUnwrap(targetLib.customPreset(id: legacyPreset.id))
        XCTAssertEqual(targetCustom.snapshot.widgetTitleTop, 23)
        XCTAssertEqual(targetCustom.snapshot.widgetBottom, 10)
    }

    func testPartialLegacyBackupWithOnlyWidgetTitleTopPreservesLocalMigratedWidgetBottom() throws {
        let dynamicIsland = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)

        // Local device is already migrated with relative footer offset = +12 (footer baseline = 38).
        defaults.set(true, forKey: "reader.layout.marginsAreExtraSpace.v1")
        defaults.set(true, forKey: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey)
        defaults.set(4.0, forKey: ReaderPreferencesStore.widgetTitleTopKey)
        defaults.set(12.0, forKey: ReaderPreferencesStore.widgetBottomKey)

        // Legacy partial backup contains ONLY widgetTitleTop = 90 (lacks widgetBottom and relative flag).
        let legacyHeaderOnly = try BackupPackage.validatedSettings([
            BackupSettingRecord(key: ReaderPreferencesStore.widgetTitleTopKey, kind: .double, value: "90")
        ])
        try MeViewModel.applyBackupSettings(
            legacyHeaderOnly,
            userDefaults: defaults,
            migrationSafeArea: dynamicIsland
        )

        let prefs = ReaderPreferencesStore(
            defaults: defaults,
            premiumGate: nil,
            migrationSafeArea: dynamicIsland
        )
        // 90 - 67 = 23; untouched local widgetBottom must remain +12 (never re-migrated to 0).
        XCTAssertEqual(prefs.widgetTitleTop, 23)
        XCTAssertEqual(prefs.widgetBottom, 12)
        XCTAssertTrue(defaults.bool(forKey: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey))

        // Even if a legacy backup explicitly carries widgetVerticalMarginsAreRelative = false
        // with only widgetTitleTop, local widgetBottom (+12) must still remain untouched.
        let legacyWithExplicitFalse = try BackupPackage.validatedSettings([
            BackupSettingRecord(key: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey, kind: .bool, value: "false"),
            BackupSettingRecord(key: ReaderPreferencesStore.widgetTitleTopKey, kind: .double, value: "80")
        ])
        try MeViewModel.applyBackupSettings(
            legacyWithExplicitFalse,
            userDefaults: defaults,
            migrationSafeArea: dynamicIsland
        )
        let reloaded = ReaderPreferencesStore(
            defaults: defaults,
            premiumGate: nil,
            migrationSafeArea: dynamicIsland
        )
        XCTAssertEqual(reloaded.widgetTitleTop, 13) // 80 - 67
        XCTAssertEqual(reloaded.widgetBottom, 12)
        XCTAssertTrue(defaults.bool(forKey: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey))
    }

    func testPartialLegacyBackupWithOnlyWidgetBottomPreservesLocalMigratedWidgetTitleTop() throws {
        let dynamicIsland = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)

        // Local device is already migrated with relative header offset = +18 (title baseline = 67).
        defaults.set(true, forKey: "reader.layout.marginsAreExtraSpace.v1")
        defaults.set(true, forKey: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey)
        defaults.set(18.0, forKey: ReaderPreferencesStore.widgetTitleTopKey)
        defaults.set(0.0, forKey: ReaderPreferencesStore.widgetBottomKey)

        // Legacy partial backup contains ONLY widgetBottom = 50 (lacks widgetTitleTop and relative flag).
        let legacyFooterOnly = try BackupPackage.validatedSettings([
            BackupSettingRecord(key: ReaderPreferencesStore.widgetBottomKey, kind: .double, value: "50")
        ])
        try MeViewModel.applyBackupSettings(
            legacyFooterOnly,
            userDefaults: defaults,
            migrationSafeArea: dynamicIsland
        )

        let prefs = ReaderPreferencesStore(
            defaults: defaults,
            premiumGate: nil,
            migrationSafeArea: dynamicIsland
        )
        // Untouched local widgetTitleTop must remain +18 (never re-migrated to 0); 50 - 38 = 12.
        XCTAssertEqual(prefs.widgetTitleTop, 18)
        XCTAssertEqual(prefs.widgetBottom, 12)
        XCTAssertTrue(defaults.bool(forKey: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey))

        // Unmigrated local device importing a partial legacy footer-only backup must migrate
        // the untouched local legacy header once rather than skipping it.
        let unmigratedSuite = "ReaderVerticalWidgetMarginTests.unmigratedLocal.\(UUID().uuidString)"
        let unmigratedDefaults = UserDefaults(suiteName: unmigratedSuite)!
        defer { unmigratedDefaults.removePersistentDomain(forName: unmigratedSuite) }
        unmigratedDefaults.set(true, forKey: "reader.layout.marginsAreExtraSpace.v1")
        unmigratedDefaults.set(85.0, forKey: ReaderPreferencesStore.widgetTitleTopKey) // legacy -> 85 - 67 = 18

        try MeViewModel.applyBackupSettings(
            legacyFooterOnly,
            userDefaults: unmigratedDefaults,
            migrationSafeArea: dynamicIsland
        )
        let unmigratedPrefs = ReaderPreferencesStore(
            defaults: unmigratedDefaults,
            premiumGate: nil,
            migrationSafeArea: dynamicIsland
        )
        XCTAssertEqual(unmigratedPrefs.widgetTitleTop, 18)
        XCTAssertEqual(unmigratedPrefs.widgetBottom, 12)
        XCTAssertTrue(unmigratedDefaults.bool(forKey: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey))
    }

    func testPartialLegacyBackupRepeatedImportIsIdempotent() throws {
        let dynamicIsland = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)

        defaults.set(true, forKey: "reader.layout.marginsAreExtraSpace.v1")
        defaults.set(true, forKey: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey)
        defaults.set(5.0, forKey: ReaderPreferencesStore.widgetTitleTopKey)
        defaults.set(12.0, forKey: ReaderPreferencesStore.widgetBottomKey)

        let legacyHeaderOnly = try BackupPackage.validatedSettings([
            BackupSettingRecord(key: ReaderPreferencesStore.widgetTitleTopKey, kind: .double, value: "90")
        ])
        for _ in 0..<3 {
            try MeViewModel.applyBackupSettings(
                legacyHeaderOnly,
                userDefaults: defaults,
                migrationSafeArea: dynamicIsland
            )
            let prefs = ReaderPreferencesStore(
                defaults: defaults,
                premiumGate: nil,
                migrationSafeArea: dynamicIsland
            )
            XCTAssertEqual(prefs.widgetTitleTop, 23)
            XCTAssertEqual(prefs.widgetBottom, 12)
        }

        let legacyFooterOnly = try BackupPackage.validatedSettings([
            BackupSettingRecord(key: ReaderPreferencesStore.widgetBottomKey, kind: .double, value: "50")
        ])
        for _ in 0..<3 {
            try MeViewModel.applyBackupSettings(
                legacyFooterOnly,
                userDefaults: defaults,
                migrationSafeArea: dynamicIsland
            )
            let prefs = ReaderPreferencesStore(
                defaults: defaults,
                premiumGate: nil,
                migrationSafeArea: dynamicIsland
            )
            XCTAssertEqual(prefs.widgetTitleTop, 23)
            XCTAssertEqual(prefs.widgetBottom, 12)
        }

        // Exporting and repeatedly re-importing as V2 on another safe area stays completely stable.
        let exportedV2 = try BackupPackage.validatedSettings(
            MeViewModel.collectBackupSettings(userDefaults: defaults, migrationSafeArea: dynamicIsland)
        )
        for _ in 0..<2 {
            try MeViewModel.applyBackupSettings(
                exportedV2,
                userDefaults: defaults,
                migrationSafeArea: .zero
            )
            let prefs = ReaderPreferencesStore(
                defaults: defaults,
                premiumGate: nil,
                migrationSafeArea: .zero
            )
            XCTAssertEqual(prefs.widgetTitleTop, 23)
            XCTAssertEqual(prefs.widgetBottom, 12)
        }
    }

    // MARK: - 4. Negative Body Top / Bottom Margins

    func testNegativeBodyTopAndBottomMarginsExpandCanvasAndRespectDynamicBounds() throws {
        let dynamicIsland = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let bounds = CGRect(x: 0, y: 0, width: 393, height: 852)

        var layout = ReaderLayoutPreferences(
            snapshot: ReaderLayoutSnapshot(),
            fontName: "",
            layoutPresetID: "default1"
        )
        let baseViewport = ReaderViewportLayout.make(
            for: layout,
            bounds: bounds,
            safeAreaInsets: dynamicIsland,
            isScroll: false
        )
        let ranges = ReaderViewportLayout.effectiveBodyMarginRanges(
            for: layout,
            viewportSize: bounds.size,
            safeAreaInsets: dynamicIsland,
            isScroll: false
        )
        XCTAssertLessThan(ranges.top.lowerBound, 0)
        XCTAssertLessThan(ranges.bottom.lowerBound, 0)
        XCTAssertEqual(ranges.top.upperBound, 200)
        XCTAssertEqual(ranges.bottom.upperBound, 120)

        // Negative top/bottom margins immediately pull body upward/downward with zero dead zone.
        layout.topMargin = -12
        layout.bottomMargin = -10
        let expandedPaging = ReaderViewportLayout.make(
            for: layout,
            bounds: bounds,
            safeAreaInsets: dynamicIsland,
            isScroll: false
        )
        let expandedScroll = ReaderViewportLayout.make(
            for: layout,
            bounds: bounds,
            safeAreaInsets: dynamicIsland,
            isScroll: true
        )
        XCTAssertEqual(baseViewport.body.minY - expandedPaging.body.minY, 12, accuracy: 0.01)
        XCTAssertEqual(expandedPaging.body.maxY - baseViewport.body.maxY, 10, accuracy: 0.01)
        XCTAssertEqual(expandedPaging.body.height - baseViewport.body.height, 22, accuracy: 0.01)
        XCTAssertEqual(expandedScroll.body, expandedPaging.body)

        // Reaching effective lower bound clamps cleanly at physical screen edge 0 (when protected <= 100).
        layout.topMargin = ranges.top.lowerBound
        layout.bottomMargin = ranges.bottom.lowerBound
        let edgeViewport = ReaderViewportLayout.make(
            for: layout,
            bounds: bounds,
            safeAreaInsets: dynamicIsland,
            isScroll: false
        )
        XCTAssertEqual(edgeViewport.body.minY, 0, accuracy: 0.5)
        XCTAssertEqual(bounds.maxY - edgeViewport.body.maxY, 0, accuracy: 0.5)

        // Strict validation, store persistence, and transfer file round-trip preserve negative body margins.
        var snap = ReaderLayoutSnapshot()
        snap.topMargin = -18
        snap.bottomMargin = -14
        let validSnap = try snap.validateStrict()
        XCTAssertEqual(validSnap.topMargin, -18)
        XCTAssertEqual(validSnap.bottomMargin, -14)

        var invalidSnap = snap
        invalidSnap.topMargin = -101
        XCTAssertThrowsError(try invalidSnap.validateStrict())

        let transferData = try ReaderLayoutPresetTransferFile(name: "负边距方案", parameters: validSnap).encodeData()
        let decodedTransfer = try ReaderLayoutPresetTransferFile.decode(from: transferData, migrationSafeArea: .zero)
        XCTAssertEqual(decodedTransfer.parameters.topMargin, -18)
        XCTAssertEqual(decodedTransfer.parameters.bottomMargin, -14)

        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil, migrationSafeArea: dynamicIsland)
        store.topMargin = -18
        store.bottomMargin = -14
        let reloaded = ReaderPreferencesStore(defaults: defaults, premiumGate: nil, migrationSafeArea: dynamicIsland)
        XCTAssertEqual(reloaded.topMargin, -18)
        XCTAssertEqual(reloaded.bottomMargin, -14)
    }

    // MARK: - Return-to-Speech Capsule Positioning

    func testReturnToSpeechCapsuleMatchesSingleRowFollowsBodyAndLargeFontFooter() {
        let visibility = ReaderPageInfoVisibility(
            showChapterTitle: true,
            showChapterProgress: true,
            showBookProgress: true,
            showTime: true,
            showBattery: true,
            showBatteryLevel: true
        )
        let defaultInsets = ReaderPageWidgetInsets(left: 20, right: 20, bottom: 0)

        // 1. Standard single-row footer on notched and non-notched devices.
        let notchedHeight = ReaderViewportLayout.resolvedFooterHeight(
            for: visibility,
            availableWidth: ReaderViewportLayout.resolvedFooterWidth(containerWidth: 393, widgetInsets: defaultInsets)
        )
        XCTAssertEqual(
            ReaderReturnToSpeechCapsule.bottomPadding(
                containerWidth: 393,
                safeAreaBottom: 34,
                widgetInsets: defaultInsets,
                visibility: visibility
            ),
            max(ReaderViewportLayout.resolvedFooterBottom(0, safeAreaBottom: 34) + notchedHeight / 2 - ReaderReturnToSpeechCapsule.capsuleHeight / 2, 2),
            accuracy: 0.01
        )
        let flatHeight = ReaderViewportLayout.resolvedFooterHeight(
            for: visibility,
            availableWidth: ReaderViewportLayout.resolvedFooterWidth(containerWidth: 375, widgetInsets: defaultInsets)
        )
        XCTAssertEqual(
            ReaderReturnToSpeechCapsule.bottomPadding(
                containerWidth: 375,
                safeAreaBottom: 0,
                widgetInsets: defaultInsets,
                visibility: visibility
            ),
            max(flatHeight / 2 - ReaderReturnToSpeechCapsule.capsuleHeight / 2, 2),
            accuracy: 0.01
        )

        // 2. Following body margins shifts bottom padding via layout.widgetInsets.
        var layout = ReaderLayoutPreferences(
            snapshot: ReaderLayoutSnapshot(),
            fontName: "",
            layoutPresetID: "default1"
        )
        layout.horizontalPadding = 24
        layout.bottomMargin = 18
        layout.widgetBottom = 0
        layout.widgetLeft = 4
        layout.widgetRight = 4
        layout.footerHorizontalFollowsBody = true
        layout.footerVerticalFollowsBody = true
        let followedInsets = layout.widgetInsets
        XCTAssertEqual(followedInsets.left, 24)
        XCTAssertEqual(followedInsets.right, 24)
        XCTAssertEqual(followedInsets.bottom, 18)
        let baselinePadding = ReaderReturnToSpeechCapsule.bottomPadding(
            containerWidth: 393,
            safeAreaBottom: 34,
            widgetInsets: defaultInsets,
            visibility: visibility
        )
        let followedPadding = ReaderReturnToSpeechCapsule.bottomPadding(
            containerWidth: 393,
            safeAreaBottom: 34,
            widgetInsets: followedInsets,
            visibility: visibility
        )
        XCTAssertEqual(followedPadding - baselinePadding, 18, accuracy: 0.01)

        // 3. Narrow width + large footer font: the real bar row height grows and raises capsule center.
        let largeFooterVisibility = ReaderPageInfoVisibility(
            showChapterTitle: true,
            showChapterProgress: true,
            showBookProgress: true,
            showTime: true,
            showBattery: true,
            showBatteryLevel: true,
            footerStyle: ReaderPageFooterStyle(fontSize: 18, fontWeight: 0)
        )
        let narrowInsets = ReaderPageWidgetInsets(left: 40, right: 40, bottom: 0)
        let largeFontWidth = ReaderViewportLayout.resolvedFooterWidth(containerWidth: 260, widgetInsets: narrowInsets)
        let largeFontHeight = ReaderViewportLayout.resolvedFooterHeight(for: largeFooterVisibility, availableWidth: largeFontWidth)
        XCTAssertGreaterThan(largeFontHeight, notchedHeight)
        let largeFontPadding = ReaderReturnToSpeechCapsule.bottomPadding(
            containerWidth: 260,
            safeAreaBottom: 34,
            widgetInsets: narrowInsets,
            visibility: largeFooterVisibility
        )
        XCTAssertGreaterThan(largeFontPadding, baselinePadding)

        // 4. Hidden footer falls back to standard footerHeight and stays >= 2.
        let hiddenFooter = ReaderPageInfoVisibility(
            showChapterTitle: false,
            showChapterProgress: false,
            showBookProgress: false,
            showTime: false,
            showBattery: false,
            showBatteryLevel: false
        )
        XCTAssertFalse(hiddenFooter.showsFooter)
        XCTAssertEqual(
            ReaderReturnToSpeechCapsule.bottomPadding(
                containerWidth: 393,
                safeAreaBottom: 34,
                widgetInsets: defaultInsets,
                visibility: hiddenFooter
            ),
            max(ReaderViewportLayout.resolvedFooterBottom(0, safeAreaBottom: 34) + ReaderViewportLayout.footerHeight / 2 - ReaderReturnToSpeechCapsule.capsuleHeight / 2, 2),
            accuracy: 0.01
        )

        // 5. Negative bottom offset clamps safely at >= 2.
        let negativeInsets = ReaderPageWidgetInsets(left: 20, right: 20, bottom: -38)
        XCTAssertEqual(
            ReaderReturnToSpeechCapsule.bottomPadding(
                containerWidth: 393,
                safeAreaBottom: 34,
                widgetInsets: negativeInsets,
                visibility: hiddenFooter
            ),
            2,
            accuracy: 0.01
        )

        // 6. Merged safe-area insets take elementwise max of viewport and window.
        let merged = ReaderViewportLayout.mergedSafeAreaInsets(
            EdgeInsets(top: 59, leading: 0, bottom: 20, trailing: 12),
            windowInsets: UIEdgeInsets(top: 44, left: 16, bottom: 34, right: 0)
        )
        XCTAssertEqual(merged, UIEdgeInsets(top: 59, left: 16, bottom: 34, right: 12))
    }
}
