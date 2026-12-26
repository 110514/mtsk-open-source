import Foundation
import UIKit
import XCTest
@testable import mtsk

@MainActor
final class ReaderUnifiedTypographyTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var libraryDir: URL!
    private var library: ReaderAppearanceLibrary!
    private var presetStore: ReaderLayoutPresetStore!

    override func setUp() {
        super.setUp()
        suiteName = "ReaderUnifiedTypographyTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        libraryDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderUnifiedTypographyTests-\(UUID().uuidString)", isDirectory: true)
        library = ReaderAppearanceLibrary(directory: libraryDir, defaults: defaults)
        presetStore = ReaderLayoutPresetStore(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: libraryDir)
        presetStore = nil
        library = nil
        libraryDir = nil
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - 1. Legacy Codable & Migration

    func testLegacyReaderLayoutPreferencesAndAppearanceProfileCodableDecode() throws {
        // Legacy 23-field ReaderLayoutPreferences JSON with widget margins matching horizontalPadding.
        let matchingLegacyLayoutJSON = """
        {
          "fontName": "PingFangSC-Regular",
          "fontSize": 22,
          "layoutPresetID": "default2",
          "alignmentRaw": 3,
          "lineSpacing": 8,
          "horizontalPadding": 24,
          "verticalPadding": 4,
          "topMargin": 4,
          "bottomMargin": 6,
          "widgetLeft": 24,
          "widgetRight": 24,
          "widgetBottom": 15,
          "widgetTitleLeft": 24,
          "widgetTitleTop": 22,
          "headIndentCharacters": 2,
          "fontWeight": 1,
          "wordSpacing": 0.5,
          "paragraphSpacing": 12,
          "titleWordSpacing": 0,
          "titleLineSpacing": 8,
          "titleParagraphSpacing": 16,
          "titleFontWeight": 3,
          "titleFontSizeOffset": 2
        }
        """

        let decodedMatching = try JSONDecoder().decode(
            ReaderLayoutPreferences.self,
            from: Data(matchingLegacyLayoutJSON.utf8)
        )
        XCTAssertEqual(decodedMatching.fontName, "PingFangSC-Regular")
        XCTAssertEqual(decodedMatching.fontSize, 22)
        XCTAssertEqual(decodedMatching.layoutPresetID, "default2")
        XCTAssertEqual(decodedMatching.footerFontSize, 11)
        XCTAssertEqual(decodedMatching.footerFontWeight, 0)
        XCTAssertEqual(decodedMatching.headerFontSize, 12)
        XCTAssertEqual(decodedMatching.headerFontWeight, 0)
        XCTAssertEqual(decodedMatching.titleAlignmentRaw, 0)
        XCTAssertEqual(decodedMatching.titleTopSpacing, 0)
        XCTAssertEqual(decodedMatching.titleBottomSpacing, 16)
        XCTAssertEqual(decodedMatching.typesetStyleRaw, ReaderTypesetStyle.classic.rawValue)
        XCTAssertTrue(decodedMatching.showChapterTitle)
        XCTAssertTrue(decodedMatching.showChapterProgress)
        XCTAssertFalse(decodedMatching.showBookProgress)
        XCTAssertFalse(decodedMatching.showTime)
        XCTAssertFalse(decodedMatching.showBatteryView)
        XCTAssertFalse(decodedMatching.showBatteryLabel)
        XCTAssertTrue(decodedMatching.headerHorizontalFollowsBody)
        XCTAssertTrue(decodedMatching.footerHorizontalFollowsBody)

        // Legacy 23-field ReaderLayoutPreferences JSON with distinct widget margins.
        let distinctLegacyLayoutJSON = """
        {
          "fontName": "",
          "fontSize": 19,
          "layoutPresetID": "default1",
          "alignmentRaw": 0,
          "lineSpacing": 10,
          "horizontalPadding": 20,
          "verticalPadding": 0,
          "topMargin": 0,
          "bottomMargin": 0,
          "widgetLeft": 12,
          "widgetRight": 28,
          "widgetBottom": 13,
          "widgetTitleLeft": 36,
          "widgetTitleTop": 20,
          "headIndentCharacters": 2,
          "fontWeight": 0,
          "wordSpacing": 0,
          "paragraphSpacing": 14,
          "titleWordSpacing": 0,
          "titleLineSpacing": 10,
          "titleParagraphSpacing": 14,
          "titleFontWeight": 3,
          "titleFontSizeOffset": 1
        }
        """

        let decodedDistinct = try JSONDecoder().decode(
            ReaderLayoutPreferences.self,
            from: Data(distinctLegacyLayoutJSON.utf8)
        )
        XCTAssertEqual(decodedDistinct.footerFontSize, 11)
        XCTAssertEqual(decodedDistinct.footerFontWeight, 0)
        XCTAssertFalse(decodedDistinct.headerHorizontalFollowsBody)
        XCTAssertFalse(decodedDistinct.footerHorizontalFollowsBody)
        XCTAssertEqual(decodedDistinct.widgetTitleLeft, 36)
        XCTAssertEqual(decodedDistinct.widgetLeft, 12)
        XCTAssertEqual(decodedDistinct.widgetRight, 28)
        XCTAssertEqual(decodedDistinct.titleTopSpacing, 0)
        XCTAssertEqual(decodedDistinct.titleBottomSpacing, 14)

        // Legacy ReaderBookAppearanceProfile JSON (day + night variants with 23-field layouts only).
        let legacyProfileJSON = """
        {
          "enabled": true,
          "mode": "system",
          "day": {
            "themeIndex": 2,
            "layout": \(matchingLegacyLayoutJSON)
          },
          "night": {
            "themeIndex": 11,
            "layout": \(distinctLegacyLayoutJSON)
          }
        }
        """

        let decodedProfile = try JSONDecoder().decode(
            ReaderBookAppearanceProfile.self,
            from: Data(legacyProfileJSON.utf8)
        )
        XCTAssertTrue(decodedProfile.enabled)
        XCTAssertEqual(decodedProfile.mode, .system)
        XCTAssertEqual(decodedProfile.day.themeIndex, 2)
        XCTAssertEqual(decodedProfile.day.layout.footerFontSize, 11)
        XCTAssertEqual(decodedProfile.day.layout.footerFontWeight, 0)
        XCTAssertTrue(decodedProfile.day.layout.headerHorizontalFollowsBody)
        XCTAssertTrue(decodedProfile.day.layout.footerHorizontalFollowsBody)
        XCTAssertEqual(decodedProfile.night.themeIndex, 11)
        XCTAssertEqual(decodedProfile.night.layout.footerFontSize, 11)
        XCTAssertEqual(decodedProfile.night.layout.footerFontWeight, 0)
        XCTAssertFalse(decodedProfile.night.layout.headerHorizontalFollowsBody)
        XCTAssertFalse(decodedProfile.night.layout.footerHorizontalFollowsBody)
    }

    func testPreferencesStoreLoadsLegacyStandaloneKeysOnInit() {
        defaults.set(true, forKey: "reader.layout.marginsAreExtraSpace.v1")
        defaults.set(1, forKey: "reader.typography.titleAlignment")
        defaults.set(ReaderTypesetStyle.refined.rawValue, forKey: "reader.typeset.style")
        defaults.set(false, forKey: "tr_showCpTitle")
        defaults.set(false, forKey: "tr_showProgress")
        defaults.set(true, forKey: "tr_showFProgress")
        defaults.set(true, forKey: "tr_showTime")
        defaults.set(true, forKey: "tr_showBatView")
        defaults.set(true, forKey: "tr_showBatLabel")
        defaults.set(16.0, forKey: "reader.header.fontSize")
        defaults.set(2.0, forKey: "reader.header.fontWeight")
        defaults.set(24.0, forKey: "reader.padding.horizontal")
        defaults.set(40.0, forKey: "reader.layout.widgetTitleLeft")
        defaults.set(24.0, forKey: "reader.layout.widgetLeft")
        defaults.set(24.0, forKey: "reader.layout.widgetRight")

        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertEqual(store.titleAlignmentRaw, 1)
        XCTAssertEqual(store.typesetStyle, .refined)
        XCTAssertFalse(store.showChapterTitle)
        XCTAssertFalse(store.showChapterProgress)
        XCTAssertTrue(store.showBookProgress)
        XCTAssertTrue(store.showTime)
        XCTAssertTrue(store.showBatteryView)
        XCTAssertTrue(store.showBatteryLabel)
        XCTAssertEqual(store.headerFontSize, 16)
        XCTAssertEqual(store.headerFontWeight, 2)
        XCTAssertEqual(store.footerFontSize, 11)
        XCTAssertEqual(store.footerFontWeight, 0)
        XCTAssertFalse(store.headerHorizontalFollowsBody)
        XCTAssertTrue(store.footerHorizontalFollowsBody)
        XCTAssertEqual(store.effectiveWidgetTitleLeft, 40)
        XCTAssertEqual(store.effectiveWidgetLeft, 24)
        XCTAssertEqual(store.effectiveWidgetRight, 24)
    }

    func testLegacyGlobalKeysBackfillLegacyDayNightProfilesPreserveExplicitZerosAndSurviveBackupRestore() throws {
        // 1. Populate legacy standalone global keys in isolated UserDefaults.
        defaults.set(true, forKey: "reader.layout.marginsAreExtraSpace.v1")
        defaults.set(ReaderTypesetStyle.refined.rawValue, forKey: "reader.typeset.style")
        defaults.set(16.0, forKey: "reader.header.fontSize")
        defaults.set(2.0, forKey: "reader.header.fontWeight")
        defaults.set(true, forKey: "tr_showTime")
        defaults.set(1, forKey: "reader.typography.titleAlignment")
        defaults.set(false, forKey: "tr_showCpTitle")
        defaults.set(20.0, forKey: "reader.padding.horizontal")
        defaults.set(36.0, forKey: "reader.layout.widgetTitleLeft")
        defaults.set(14.0, forKey: "reader.layout.widgetLeft")
        defaults.set(28.0, forKey: "reader.layout.widgetRight")

        // Legacy 23-field layouts (missing all 14 new fields), each with distinct independent margins.
        func makeLegacy23FieldLayoutJSON(
            fontSize: Int,
            horizontalPadding: Int,
            widgetTitleLeft: Int,
            widgetLeft: Int,
            widgetRight: Int
        ) -> String {
            """
            {
              "fontName": "",
              "fontSize": \(fontSize),
              "layoutPresetID": "default1",
              "alignmentRaw": 3,
              "lineSpacing": 10,
              "horizontalPadding": \(horizontalPadding),
              "verticalPadding": 0,
              "topMargin": 4,
              "bottomMargin": 6,
              "widgetLeft": \(widgetLeft),
              "widgetRight": \(widgetRight),
              "widgetBottom": 15,
              "widgetTitleLeft": \(widgetTitleLeft),
              "widgetTitleTop": 22,
              "headIndentCharacters": 2,
              "fontWeight": 0,
              "wordSpacing": 0,
              "paragraphSpacing": 14,
              "titleWordSpacing": 0,
              "titleLineSpacing": 10,
              "titleParagraphSpacing": 14,
              "titleFontWeight": 3,
              "titleFontSizeOffset": 1
            }
            """
        }

        let globalProfileJSON = """
        {
          "enabled": true,
          "mode": "system",
          "day": {
            "themeIndex": 2,
            "layout": \(makeLegacy23FieldLayoutJSON(fontSize: 21, horizontalPadding: 20, widgetTitleLeft: 32, widgetLeft: 12, widgetRight: 16))
          },
          "night": {
            "themeIndex": 11,
            "layout": \(makeLegacy23FieldLayoutJSON(fontSize: 23, horizontalPadding: 24, widgetTitleLeft: 40, widgetLeft: 18, widgetRight: 30))
          }
        }
        """
        let bookProfileJSON = """
        {
          "enabled": true,
          "mode": "system",
          "day": {
            "themeIndex": 3,
            "layout": \(makeLegacy23FieldLayoutJSON(fontSize: 25, horizontalPadding: 22, widgetTitleLeft: 44, widgetLeft: 10, widgetRight: 14))
          },
          "night": {
            "themeIndex": 12,
            "layout": \(makeLegacy23FieldLayoutJSON(fontSize: 27, horizontalPadding: 26, widgetTitleLeft: 48, widgetLeft: 16, widgetRight: 20))
          }
        }
        """

        defaults.set(globalProfileJSON, forKey: ReaderPreferencesStore.globalAppearanceStorageKey)
        defaults.set(Data(bookProfileJSON.utf8), forKey: ReaderPreferencesStore.bookAppearanceStoragePrefix + "book-legacy")

        func assertInheritedLegacyGlobals(
            _ store: ReaderPreferencesStore,
            expectedTitleLeft: Double,
            expectedLeft: Double,
            expectedRight: Double,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            XCTAssertEqual(store.typesetStyle, .refined, file: file, line: line)
            XCTAssertEqual(store.headerFontSize, 16, file: file, line: line)
            XCTAssertEqual(store.headerFontWeight, 2, file: file, line: line)
            XCTAssertTrue(store.showTime, file: file, line: line)
            XCTAssertEqual(store.titleAlignmentRaw, 1, file: file, line: line)
            XCTAssertFalse(store.showChapterTitle, file: file, line: line)
            XCTAssertEqual(store.footerFontSize, 11, file: file, line: line)
            XCTAssertEqual(store.footerFontWeight, 0, file: file, line: line)
            XCTAssertFalse(store.headerHorizontalFollowsBody, file: file, line: line)
            XCTAssertFalse(store.footerHorizontalFollowsBody, file: file, line: line)
            XCTAssertEqual(store.effectiveWidgetTitleLeft, expectedTitleLeft, file: file, line: line)
            XCTAssertEqual(store.effectiveWidgetLeft, expectedLeft, file: file, line: line)
            XCTAssertEqual(store.effectiveWidgetRight, expectedRight, file: file, line: line)
        }

        // Default setting (unbound)
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        assertInheritedLegacyGlobals(store, expectedTitleLeft: 36, expectedLeft: 14, expectedRight: 28)

        // Global day & global night
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-global-only", systemIsDark: false))
        XCTAssertEqual(store.fontSize, 21)
        assertInheritedLegacyGlobals(store, expectedTitleLeft: 32, expectedLeft: 12, expectedRight: 16)

        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-global-only", systemIsDark: true))
        // Day/night share unified layout (day.layout); only background theme differs.
        XCTAssertEqual(store.fontSize, 21)
        assertInheritedLegacyGlobals(store, expectedTitleLeft: 32, expectedLeft: 12, expectedRight: 16)

        // Book day & book night
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-legacy", systemIsDark: false))
        XCTAssertEqual(store.fontSize, 25)
        assertInheritedLegacyGlobals(store, expectedTitleLeft: 44, expectedLeft: 10, expectedRight: 14)

        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-legacy", systemIsDark: true))
        XCTAssertEqual(store.fontSize, 25)
        assertInheritedLegacyGlobals(store, expectedTitleLeft: 44, expectedLeft: 10, expectedRight: 14)

        // 2. Explicit false / 0 saved in a newer variant JSON must NEVER be overwritten by legacy true / 16 / 1 globals.
        let explicitZeroNewVariantJSON = """
        {
          "enabled": true,
          "mode": "day",
          "day": {
            "themeIndex": 1,
            "layout": {
              "fontName": "",
              "fontSize": 20,
              "layoutPresetID": "default1",
              "alignmentRaw": 0,
              "lineSpacing": 10,
              "horizontalPadding": 20,
              "verticalPadding": 0,
              "topMargin": 0,
              "bottomMargin": 0,
              "widgetLeft": 20,
              "widgetRight": 20,
              "widgetBottom": 13,
              "widgetTitleLeft": 20,
              "widgetTitleTop": 20,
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
              "showChapterProgress": false,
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
          },
          "night": {
            "themeIndex": 11,
            "layout": \(makeLegacy23FieldLayoutJSON(fontSize: 22, horizontalPadding: 20, widgetTitleLeft: 20, widgetLeft: 20, widgetRight: 20))
          }
        }
        """
        defaults.set(Data(explicitZeroNewVariantJSON.utf8), forKey: ReaderPreferencesStore.bookAppearanceStoragePrefix + "book-explicit")
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-explicit", systemIsDark: false))
        XCTAssertEqual(store.typesetStyle, .classic)
        XCTAssertEqual(store.titleAlignmentRaw, 0)
        XCTAssertTrue(store.showChapterTitle)
        XCTAssertFalse(store.showChapterProgress)
        XCTAssertFalse(store.showTime)
        XCTAssertEqual(store.headerFontSize, 12)
        XCTAssertEqual(store.headerFontWeight, 0)
        XCTAssertEqual(store.footerFontSize, 11)
        XCTAssertEqual(store.footerFontWeight, 0)

        // 3. Re-save & reload in a fresh ReaderPreferencesStore(defaults:).
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-legacy", systemIsDark: true))
        var editSession = store.makeLayoutEditSession()
        editSession.draft.fontSize = 29
        try store.commitLayoutEditSession(editSession)

        let reloaded = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        reloaded.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-legacy", systemIsDark: true))
        XCTAssertEqual(reloaded.fontSize, 29)
        assertInheritedLegacyGlobals(reloaded, expectedTitleLeft: 44, expectedLeft: 10, expectedRight: 14)

        // 4. Backup restore ordering: reader.globalAppearance (sorted before tr_show*) + legacy globals applied together.
        let restoreSuite = "ReaderUnifiedTypographyTests.legacyBackupRestore.\(UUID().uuidString)"
        let restoreDefaults = try XCTUnwrap(UserDefaults(suiteName: restoreSuite))
        defer { restoreDefaults.removePersistentDomain(forName: restoreSuite) }

        let liveStore = ReaderPreferencesStore(defaults: restoreDefaults, premiumGate: nil)
        liveStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-after-restore", systemIsDark: true))

        // Deliberately pass reader.globalAppearance FIRST (alphabetically before tr_show*).
        let backupRecords: [BackupSettingRecord] = [
            BackupSettingRecord(key: ReaderPreferencesStore.globalAppearanceStorageKey, kind: .string, value: globalProfileJSON),
            BackupSettingRecord(key: "reader.header.fontSize", kind: .double, value: "16"),
            BackupSettingRecord(key: "reader.header.fontWeight", kind: .double, value: "2"),
            BackupSettingRecord(key: "reader.typeset.style", kind: .int, value: "1"),
            BackupSettingRecord(key: "reader.typography.titleAlignment", kind: .int, value: "1"),
            BackupSettingRecord(key: "tr_showCpTitle", kind: .bool, value: "false"),
            BackupSettingRecord(key: "tr_showTime", kind: .bool, value: "true")
        ]
        let validatedRecords = try BackupPackage.validatedSettings(backupRecords)
        try MeViewModel.applyBackupSettings(validatedRecords, userDefaults: restoreDefaults)

        // Live store observing reload notifications receives backfilled global unified layout immediately.
        XCTAssertEqual(liveStore.fontSize, 21)
        assertInheritedLegacyGlobals(liveStore, expectedTitleLeft: 32, expectedLeft: 12, expectedRight: 16)

        // Fresh store also reads backfilled global day & night cleanly.
        let freshAfterRestore = ReaderPreferencesStore(defaults: restoreDefaults, premiumGate: nil)
        freshAfterRestore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-fresh", systemIsDark: false))
        XCTAssertEqual(freshAfterRestore.fontSize, 21)
        assertInheritedLegacyGlobals(freshAfterRestore, expectedTitleLeft: 32, expectedLeft: 12, expectedRight: 16)
    }

    // MARK: - 2. 3-Tier Scope Isolation & Edit Session Semantics

    func testThreeTierScopeIsolationAndStandardEditPreservesPerBookOverride() async throws {
        let storeA = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        storeA.fontSize = 18
        storeA.footerFontSize = 11
        storeA.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: false))

        let rawDraft = try await storeA.editBookAppearance(using: library)
        var draft = try XCTUnwrap(rawDraft)
        draft.globalProfile.enabled = true
        draft.globalProfile.mode = .system
        draft.globalProfile.day.layout.fontSize = 22
        draft.globalProfile.night.layout.fontSize = 24
        draft.bookProfile.enabled = true
        draft.bookProfile.mode = .system
        draft.bookProfile.day.layout.fontSize = 26
        draft.bookProfile.night.layout.fontSize = 28
        try await storeA.saveBookAppearance(draft)

        // Switch book-a to night mode: typography uses unified day layout (26), scope token drops isDark.
        storeA.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: true))
        XCTAssertEqual(storeA.currentLayoutEditScopeToken, .book(bookID: "book-a"))
        XCTAssertEqual(storeA.fontSize, 26)

        var nightSession = storeA.makeLayoutEditSession()
        XCTAssertEqual(nightSession.scopeToken, .book(bookID: "book-a"))
        XCTAssertFalse(nightSession.hasUnsavedChanges)
        nightSession.draft.fontSize = 34
        nightSession.draft.footerFontSize = 16
        nightSession.draft.titleAlignmentRaw = 1
        XCTAssertTrue(nightSession.hasUnsavedChanges)
        try storeA.commitLayoutEditSession(nightSession)

        // Verify book-a night updated.
        XCTAssertEqual(storeA.fontSize, 34)
        XCTAssertEqual(storeA.footerFontSize, 16)
        XCTAssertEqual(storeA.titleAlignmentRaw, 1)

        // Verify book-a day shares the same unified layout.
        storeA.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: false))
        XCTAssertEqual(storeA.fontSize, 34)
        XCTAssertEqual(storeA.footerFontSize, 16)
        XCTAssertEqual(storeA.titleAlignmentRaw, 1)

        // Verify another book (book-b) still uses global unified layout (day 22), untouched by book-a.
        let storeB = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        storeB.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-b", systemIsDark: true))
        XCTAssertEqual(storeB.currentLayoutEditScopeToken, .global)
        XCTAssertEqual(storeB.fontSize, 22)
        XCTAssertEqual(storeB.footerFontSize, 11)

        // Verify standard defaults untouched.
        XCTAssertEqual(defaults.object(forKey: "tr_fontSize") as? Double, 18)

        // Editing standard default (forceStandard: true) must preserve existing per-book override.
        var standardSession = storeA.makeLayoutEditSession(forceStandard: true)
        XCTAssertEqual(standardSession.scopeToken, .standard)
        XCTAssertTrue(standardSession.forceStandard)
        standardSession.draft.fontSize = 21
        standardSession.draft.lineSpacing = 12
        try storeA.commitLayoutEditSession(standardSession)

        XCTAssertEqual(defaults.object(forKey: "tr_fontSize") as? Double, 21)
        XCTAssertEqual(defaults.object(forKey: "reader.line.spacing") as? Double, 12)
        // Book-a day and night overrides remain intact and unified.
        XCTAssertEqual(storeA.fontSize, 34)
        storeA.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: true))
        XCTAssertEqual(storeA.fontSize, 34)
    }

    func testEditSessionScopeMismatchGuardAndCancelSemantics() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: false))

        let rawDraft = try await store.editBookAppearance(using: library)
        var draft = try XCTUnwrap(rawDraft)
        draft.bookProfile.enabled = true
        draft.bookProfile.mode = .system
        draft.bookProfile.day.layout.fontSize = 26
        draft.bookProfile.night.layout.fontSize = 28
        try await store.saveBookAppearance(draft)

        // Open session on book-a day and mutate draft.
        var session = store.makeLayoutEditSession()
        XCTAssertEqual(session.scopeToken, .book(bookID: "book-a"))
        session.draft.fontSize = 40
        session.draft.lineSpacing = 18
        XCTAssertTrue(session.hasUnsavedChanges)

        // Cancel semantics: discarding without committing leaves persisted preferences unchanged.
        XCTAssertEqual(store.fontSize, 26)

        // Scope mismatch guard (book-a -> book-b while session is open): commit throws & mutates nothing.
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-b", systemIsDark: false))
        XCTAssertThrowsError(try store.commitLayoutEditSession(session))
        XCTAssertEqual(store.fontSize, 20)

        // Switching book-a from day to night keeps the same unified layout scope and applies to both.
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: true))
        XCTAssertNoThrow(try store.commitLayoutEditSession(session))
        XCTAssertEqual(store.fontSize, 40)
        XCTAssertEqual(store.lineSpacing, 18)

        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: false))
        XCTAssertEqual(store.fontSize, 40)
        XCTAssertEqual(store.lineSpacing, 18)
    }

    // MARK: - 3. Built-in & Custom Preset Library Lifecycle

    @discardableResult
    private func applyPresetViaCanonicalProductionPath(
        _ entry: ReaderLayoutPresetEntry,
        to store: ReaderPreferencesStore,
        deviceClass: ReaderLayoutPreset.DeviceClass = .phone,
        forceStandard: Bool = false
    ) throws -> String? {
        var session = store.makeLayoutEditSession(forceStandard: forceStandard)
        let applied = entry.applied(
            to: session.draft,
            deviceClass: deviceClass,
            appearanceLibrary: library
        )
        session.draft = applied.layout
        try store.commitLayoutEditSession(session)
        return applied.missingFontName
    }

    func testBuiltInPresetsPreserveIDsDeviceClassesAndCoverageMatching() throws {
        XCTAssertEqual(ReaderLayoutPresetStore.builtInIDs, ["default1", "default2", "default3"])

        let phone = ReaderLayoutPreset.presets(for: .phone)
        let notch = ReaderLayoutPreset.presets(for: .notch)
        let pad = ReaderLayoutPreset.presets(for: .pad)

        XCTAssertEqual(phone.map(\.id), ["default1", "default2", "default3"])
        XCTAssertEqual(notch.map(\.id), ["default1", "default2", "default3"])
        XCTAssertEqual(pad.map(\.id), ["default1", "default2", "default3"])

        XCTAssertEqual(phone[0].widgetTitleTop, 0)
        XCTAssertEqual(phone[0].widgetBottom, 0)
        XCTAssertEqual(notch[0].widgetTitleTop, 0)
        XCTAssertEqual(notch[0].widgetBottom, 0)
        XCTAssertEqual(pad[0].horizontalMargin, 72)
        XCTAssertEqual(pad[0].widgetTitleTop, 0)
        XCTAssertEqual(pad[0].widgetBottom, 0)

        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        let default2Entry = ReaderLayoutPresetEntry.builtIn(phone[1])
        let missing = try applyPresetViaCanonicalProductionPath(default2Entry, to: store, deviceClass: .phone)
        XCTAssertNil(missing)
        XCTAssertEqual(presetStore.matchState(for: store.currentLayoutPreferences, deviceClass: .phone), .exact(default2Entry))
        XCTAssertFalse(presetStore.isModified(layout: store.currentLayoutPreferences, deviceClass: .phone))

        // Fields outside built-in coverage (e.g. fontSize, showTime) keep built-in match exact.
        store.fontSize = 26
        store.showTime = true
        XCTAssertEqual(presetStore.matchState(for: store.currentLayoutPreferences, deviceClass: .phone), .exact(default2Entry))

        // Modifying a covered field marks .modified; reverting clears it back to .exact.
        store.lineSpacing = 12
        XCTAssertEqual(presetStore.matchState(for: store.currentLayoutPreferences, deviceClass: .phone), .modified(default2Entry))
        XCTAssertTrue(presetStore.isModified(layout: store.currentLayoutPreferences, deviceClass: .phone))

        store.lineSpacing = phone[1].lineSpacing
        XCTAssertEqual(presetStore.matchState(for: store.currentLayoutPreferences, deviceClass: .phone), .exact(default2Entry))
        XCTAssertFalse(presetStore.isModified(layout: store.currentLayoutPreferences, deviceClass: .phone))
    }

    func testCustomPresetLifecycleMatchStateAndPersistence() throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        var snapshot = ReaderLayoutSnapshot()
        snapshot.fontSize = 23
        snapshot.lineSpacing = 11
        snapshot.paragraphSpacing = 16
        snapshot.horizontalPadding = 26
        snapshot.footerFontSize = 13

        // Create & apply via canonical production path (entry.applied -> makeLayoutEditSession -> commitLayoutEditSession)
        let created = try presetStore.create(name: "清爽阅读", snapshot: snapshot, font: .unspecified)
        XCTAssertEqual(presetStore.customPresets.count, 1)

        // Timestamps are normalized to whole seconds for ISO-8601 round-trip determinism.
        XCTAssertEqual(created.createdAt.timeIntervalSince1970, floor(created.createdAt.timeIntervalSince1970), accuracy: 0.0001)
        XCTAssertEqual(created.updatedAt.timeIntervalSince1970, floor(created.updatedAt.timeIntervalSince1970), accuracy: 0.0001)

        let missing = try applyPresetViaCanonicalProductionPath(.custom(created), to: store, deviceClass: .phone)
        XCTAssertNil(missing)
        if case .exact(let matched) = presetStore.matchState(for: store.currentLayoutPreferences, deviceClass: .phone) {
            XCTAssertEqual(matched.id, created.id)
            XCTAssertTrue(matched.matches(layout: store.currentLayoutPreferences, deviceClass: .phone))
        } else {
            XCTFail("Expected .exact match for created preset")
        }
        XCTAssertFalse(presetStore.isModified(layout: store.currentLayoutPreferences, deviceClass: .phone))

        // Modify -> .modified; revert -> .exact
        store.paragraphSpacing = 22
        if case .modified(let matched) = presetStore.matchState(for: store.currentLayoutPreferences, deviceClass: .phone) {
            XCTAssertEqual(matched.id, created.id)
        } else {
            XCTFail("Expected .modified match after paragraphSpacing change")
        }
        XCTAssertTrue(presetStore.isModified(layout: store.currentLayoutPreferences, deviceClass: .phone))

        store.paragraphSpacing = 16
        XCTAssertEqual(presetStore.matchState(for: store.currentLayoutPreferences, deviceClass: .phone), .exact(.custom(created)))
        XCTAssertFalse(presetStore.isModified(layout: store.currentLayoutPreferences, deviceClass: .phone))

        // Update
        var updatedSnapshot = snapshot
        updatedSnapshot.lineSpacing = 13
        let updated = try presetStore.update(id: created.id, snapshot: updatedSnapshot)
        XCTAssertEqual(updated.snapshot.lineSpacing, 13)
        XCTAssertEqual(updated.updatedAt.timeIntervalSince1970, floor(updated.updatedAt.timeIntervalSince1970), accuracy: 0.0001)
        try applyPresetViaCanonicalProductionPath(.custom(updated), to: store, deviceClass: .phone)
        XCTAssertEqual(presetStore.matchState(for: store.currentLayoutPreferences, deviceClass: .phone), .exact(.custom(updated)))

        // Rename does NOT break match state
        let renamed = try presetStore.rename(id: created.id, to: "晨读方案")
        XCTAssertEqual(renamed.name, "晨读方案")
        XCTAssertEqual(presetStore.matchState(for: store.currentLayoutPreferences, deviceClass: .phone), .exact(.custom(renamed)))
        XCTAssertFalse(presetStore.isModified(layout: store.currentLayoutPreferences, deviceClass: .phone))

        // Duplicate (custom & built-in)
        let dupCustom = try presetStore.duplicate(id: renamed.id, deviceClass: .phone, currentFontSize: 23)
        XCTAssertNotEqual(dupCustom.id, renamed.id)
        XCTAssertTrue(dupCustom.name.hasPrefix("晨读方案 副本"))
        let dupBuiltIn = try presetStore.duplicate(id: "default1", deviceClass: .phone, currentFontSize: 21)
        XCTAssertFalse(ReaderLayoutPresetStore.builtInIDs.contains(dupBuiltIn.id))
        XCTAssertEqual(dupBuiltIn.snapshot.fontSize, 21)

        // Drag-reorder (move & setOrder) does NOT break match state
        let beforeIDs = presetStore.entries(for: .phone).map(\.id)
        XCTAssertEqual(beforeIDs.count, 6)
        try presetStore.move(fromOffsets: IndexSet(integer: 0), toOffset: 4, deviceClass: .phone)
        let movedIDs = presetStore.entries(for: .phone).map(\.id)
        XCTAssertNotEqual(movedIDs, beforeIDs)
        XCTAssertEqual(presetStore.matchState(for: store.currentLayoutPreferences, deviceClass: .phone), .exact(.custom(renamed)))

        let customOrder = ["default3", renamed.id, "default1", dupCustom.id, "default2", dupBuiltIn.id]
        try presetStore.setOrder(customOrder)
        XCTAssertEqual(presetStore.entries(for: .phone).map(\.id), customOrder)
        XCTAssertEqual(presetStore.matchState(for: store.currentLayoutPreferences, deviceClass: .phone), .exact(.custom(renamed)))

        // Persistence across fresh store instance preserves exact ISO-8601 timestamps, IDs, and parameters
        let reloadedStore = ReaderLayoutPresetStore(defaults: defaults)
        XCTAssertEqual(reloadedStore.customPresets.count, 3)
        XCTAssertEqual(reloadedStore.entries(for: .phone).map(\.id), customOrder)
        let reloadedRenamed = try XCTUnwrap(reloadedStore.customPreset(id: renamed.id))
        XCTAssertEqual(reloadedRenamed, renamed)
        XCTAssertEqual(reloadedRenamed.createdAt, renamed.createdAt)
        XCTAssertEqual(reloadedRenamed.updatedAt, renamed.updatedAt)
        if case .exact(let matchedAfterReload) = reloadedStore.matchState(for: store.currentLayoutPreferences, deviceClass: .phone) {
            XCTAssertEqual(matchedAfterReload.id, renamed.id)
            XCTAssertTrue(matchedAfterReload.matches(layout: store.currentLayoutPreferences, deviceClass: .phone))
        } else {
            XCTFail("Expected .exact match after reloading preset store")
        }

        // Delete active preset (and its duplicate copy with identical snapshot) -> keeps current layout params, matchState becomes .unsaved
        try presetStore.delete(id: dupCustom.id)
        try presetStore.delete(id: renamed.id)
        XCTAssertEqual(store.fontSize, 23)
        XCTAssertEqual(store.lineSpacing, 13)
        XCTAssertEqual(store.horizontalPadding, 26)
        XCTAssertEqual(presetStore.matchState(for: store.currentLayoutPreferences, deviceClass: .phone), .unsaved)
    }

    func testPresetNameValidationAndBuiltInProtection() throws {
        // Trims whitespace
        let created = try presetStore.create(name: "  夜间精排  ", snapshot: ReaderLayoutSnapshot())
        XCTAssertEqual(created.name, "夜间精排")

        // Rejects empty, whitespace-only, over-length, duplicate custom, and built-in names
        XCTAssertThrowsError(try presetStore.create(name: "", snapshot: ReaderLayoutSnapshot()))
        XCTAssertThrowsError(try presetStore.create(name: "   \t\n ", snapshot: ReaderLayoutSnapshot()))
        XCTAssertThrowsError(try presetStore.create(name: String(repeating: "字", count: 41), snapshot: ReaderLayoutSnapshot()))
        XCTAssertThrowsError(try presetStore.create(name: "夜间精排", snapshot: ReaderLayoutSnapshot()))
        XCTAssertThrowsError(try presetStore.create(name: "默认排版", snapshot: ReaderLayoutSnapshot()))

        // Prevents mutating, renaming, or deleting built-in IDs
        XCTAssertThrowsError(try presetStore.update(id: "default1", snapshot: ReaderLayoutSnapshot()))
        XCTAssertThrowsError(try presetStore.rename(id: "default2", to: "重命名内置"))
        XCTAssertThrowsError(try presetStore.delete(id: "default3"))
    }

    // MARK: - 4. 3-State Font Specification

    func testThreeStateFontSpecificationResolutionAndPreservation() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.fontName = "PingFangSC-Regular"

        // 1. .unspecified preserves reader's current font
        var snap1 = ReaderLayoutSnapshot()
        snap1.fontSize = 22
        let unspecifiedPreset = try presetStore.create(name: "不指定字体方案", snapshot: snap1, font: .unspecified)
        let missing1 = try applyPresetViaCanonicalProductionPath(.custom(unspecifiedPreset), to: store, deviceClass: .phone)
        XCTAssertNil(missing1)
        XCTAssertEqual(store.fontSize, 22)
        XCTAssertEqual(store.fontName, "PingFangSC-Regular")

        // 2. .system explicitly switches to system default ("")
        var snap2 = ReaderLayoutSnapshot()
        snap2.fontSize = 24
        let systemPreset = try presetStore.create(name: "系统默认字体方案", snapshot: snap2, font: .system)
        let missing2 = try applyPresetViaCanonicalProductionPath(.custom(systemPreset), to: store, deviceClass: .phone)
        XCTAssertNil(missing2)
        XCTAssertEqual(store.fontSize, 24)
        XCTAssertEqual(store.fontName, "")

        // 3. .named with a system-available font applies cleanly
        let systemNamedSpec = ReaderLayoutFontSpec.named(postScriptName: "HelveticaNeue", displayName: "Helvetica Neue")
        var snap3 = ReaderLayoutSnapshot()
        snap3.fontSize = 25
        let systemNamedPreset = try presetStore.create(name: "系统命名字体", snapshot: snap3, font: systemNamedSpec)
        let missing3 = try applyPresetViaCanonicalProductionPath(.custom(systemNamedPreset), to: store, deviceClass: .phone)
        XCTAssertNil(missing3)
        XCTAssertEqual(store.fontSize, 25)
        XCTAssertFalse(store.fontName.isEmpty)

        // 4. .named with guaranteed-missing font: applies other params, keeps current font, returns displayName, preserves spec
        let previousFont = store.fontName
        let missingSpec = ReaderLayoutFontSpec.named(postScriptName: "NonExistent-Font-XYZ-999", displayName: "缺失测试字体")
        var snap4 = ReaderLayoutSnapshot()
        snap4.fontSize = 27
        snap4.lineSpacing = 15
        let missingPreset = try presetStore.create(name: "缺失字体方案", snapshot: snap4, font: missingSpec)
        let missing4 = try applyPresetViaCanonicalProductionPath(.custom(missingPreset), to: store, deviceClass: .phone)
        XCTAssertEqual(missing4, "缺失测试字体")
        XCTAssertEqual(store.fontSize, 27)
        XCTAssertEqual(store.lineSpacing, 15)
        XCTAssertEqual(store.fontName, previousFont)
        XCTAssertEqual(presetStore.customPreset(id: missingPreset.id)?.font, missingSpec)

        // 5. .named with bundled HJMYImportProbe.ttc: apply -> delete -> missing (spec preserved) -> re-import -> resolves again
        if let probeURL = Bundle(for: ReaderUnifiedTypographyTests.self).url(forResource: "HJMYImportProbe", withExtension: "ttc") {
            let imported = try await library.importFont(probeURL)
            let capturedSpec = ReaderLayoutFontSpec.capturing(fontName: imported.postScriptName, appearanceLibrary: library)
            var snap5 = ReaderLayoutSnapshot()
            snap5.fontSize = 29
            snap5.paragraphSpacing = 18
            let probePreset = try presetStore.create(name: "自定义导入字体方案", snapshot: snap5, font: capturedSpec)

            let missingBeforeDelete = try applyPresetViaCanonicalProductionPath(.custom(probePreset), to: store, deviceClass: .phone)
            XCTAssertNil(missingBeforeDelete)
            XCTAssertEqual(store.fontName, imported.postScriptName)
            XCTAssertEqual(store.fontSize, 29)

            // Delete font from library and switch reader to system font
            store.fontName = ""
            try library.deleteFont(imported, selectedName: "")
            XCTAssertFalse(library.fonts.contains(where: { $0.postScriptName == imported.postScriptName }))

            // Re-applying preset applies layout params, keeps "", and preserves the font spec
            store.fontSize = 18
            let appliedAfterDelete = ReaderLayoutPresetEntry.custom(probePreset).applied(
                to: store.currentLayoutPreferences,
                deviceClass: .phone,
                appearanceLibrary: library
            )
            XCTAssertEqual(appliedAfterDelete.layout.fontSize, 29)
            XCTAssertEqual(appliedAfterDelete.layout.paragraphSpacing, 18)
            XCTAssertEqual(presetStore.customPreset(id: probePreset.id)?.font, capturedSpec)

            // Re-importing the font resolves .apply again without modifying the preset
            let reimported = try await library.importFont(probeURL)
            defer { try? library.deleteFont(reimported, selectedName: "") }
            XCTAssertEqual(
                probePreset.font.resolve(appearanceLibrary: library),
                .apply(fontName: reimported.postScriptName)
            )
        }
    }

    func testFontUpdateChoicePreservesMissingFontOnUpdateAndAllowsExplicitReplacement() throws {
        let missingFontSpec = ReaderLayoutFontSpec.named(
            postScriptName: "NonExistentFont-Missing",
            displayName: "缺失定制字体"
        )
        XCTAssertFalse(missingFontSpec.isAvailable(in: library))
        XCTAssertEqual(missingFontSpec.missingDisplayName(in: library), "缺失定制字体")

        var initialSnapshot = ReaderLayoutSnapshot()
        initialSnapshot.fontSize = 21
        initialSnapshot.lineSpacing = 10
        let preset = try presetStore.create(name: "跨设备缺失字体方案", snapshot: initialSnapshot, font: missingFontSpec)

        // Default update choice when preset font is missing MUST be .keepExisting
        let defaultChoice = ReaderLayoutPresetFontUpdateChoice.defaultChoice(
            for: preset.font,
            currentFontName: "",
            appearanceLibrary: library
        )
        XCTAssertEqual(defaultChoice, .keepExisting)

        // Updating lineSpacing with .keepExisting preserves the exact PostScript name & survives export/import
        var tweakedSnapshot = preset.snapshot
        tweakedSnapshot.lineSpacing = 14
        let preservedFont = defaultChoice.resolved(
            existing: preset.font,
            currentFontName: "",
            appearanceLibrary: library
        )
        let updatedPreserved = try presetStore.update(id: preset.id, snapshot: tweakedSnapshot, font: preservedFont)
        XCTAssertEqual(updatedPreserved.snapshot.lineSpacing, 14)
        XCTAssertEqual(updatedPreserved.font, missingFontSpec)

        let exportedData = try ReaderLayoutPresetTransferFile.make(from: .custom(updatedPreserved)).encodeData()
        let decodedTransfer = try ReaderLayoutPresetTransferFile.decode(from: exportedData)
        XCTAssertEqual(decodedTransfer.effectiveFont, missingFontSpec)
        if case .named(let psName, let displayName) = decodedTransfer.effectiveFont {
            XCTAssertEqual(psName, "NonExistentFont-Missing")
            XCTAssertEqual(displayName, "缺失定制字体")
        } else {
            XCTFail("Expected exported transfer file to retain exact missing named font spec")
        }

        // Explicitly choosing .useCurrentFont replaces the missing font spec
        let replacedWithSystem = ReaderLayoutPresetFontUpdateChoice.useCurrentFont.resolved(
            existing: updatedPreserved.font,
            currentFontName: "",
            appearanceLibrary: library
        )
        XCTAssertEqual(replacedWithSystem, .system)
        let updatedToSystem = try presetStore.update(id: preset.id, snapshot: tweakedSnapshot, font: replacedWithSystem)
        XCTAssertEqual(updatedToSystem.font, .system)

        let replacedWithNamed = ReaderLayoutPresetFontUpdateChoice.useCurrentFont.resolved(
            existing: updatedPreserved.font,
            currentFontName: "PingFangSC-Regular",
            appearanceLibrary: library
        )
        if case .named(let psName, _) = replacedWithNamed {
            XCTAssertEqual(psName, "PingFangSC-Regular")
        } else {
            XCTFail("Expected .useCurrentFont to capture PingFangSC-Regular")
        }

        // Explicitly choosing .unspecified clears the saved font specification
        let clearedFont = ReaderLayoutPresetFontUpdateChoice.unspecified.resolved(
            existing: updatedPreserved.font,
            currentFontName: "PingFangSC-Regular",
            appearanceLibrary: library
        )
        XCTAssertEqual(clearedFont, .unspecified)
        let updatedUnspecified = try presetStore.update(id: preset.id, snapshot: tweakedSnapshot, font: clearedFont)
        XCTAssertEqual(updatedUnspecified.font, .unspecified)
    }

    // MARK: - 5. Numeric Input Validation & Special Title Spacing Rules

    func testNumericInputErrorConformsToErrorAndSupportsResultGet() throws {
        let errorValue: Error = ReaderNumericInputError.empty
        XCTAssertEqual(errorValue as? ReaderNumericInputError, .empty)

        let successResult: Result<Double, ReaderNumericInputError> = ReaderNumericInputValidator.parseAndValidate(
            "24",
            inputRange: ReaderTypographyLimits.fontSize,
            allowsDecimal: false
        )
        XCTAssertEqual(try successResult.get(), 24)

        let failureResult: Result<Double, ReaderNumericInputError> = ReaderNumericInputValidator.parseAndValidate(
            "",
            inputRange: ReaderTypographyLimits.fontSize,
            allowsDecimal: false
        )
        XCTAssertThrowsError(try failureResult.get()) { thrown in
            XCTAssertEqual(thrown as? ReaderNumericInputError, .empty)
        }
    }

    func testNumericInputValidatorRangesDecimalsAndRejections() {
        // Negative margins
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("-100", inputRange: ReaderTypographyLimits.widgetTitleTop, allowsDecimal: false),
            .success(-100)
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("200", inputRange: ReaderTypographyLimits.widgetTitleTop, allowsDecimal: false),
            .success(200)
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("-100", inputRange: ReaderTypographyLimits.widgetBottom, allowsDecimal: false),
            .success(-100)
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("120", inputRange: ReaderTypographyLimits.widgetBottom, allowsDecimal: false),
            .success(120)
        )

        // Negative wordSpacing & fontWeight
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("-2", inputRange: ReaderTypographyLimits.wordSpacing, allowsDecimal: true),
            .success(-2)
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("-3", inputRange: ReaderTypographyLimits.fontWeight, allowsDecimal: false),
            .success(-3)
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("6", inputRange: ReaderTypographyLimits.fontWeight, allowsDecimal: false),
            .success(6)
        )

        // Decimal wordSpacing (0.3, 0.5, -1.5) retained accurately & reflected in cacheSignature
        let decimalSamples: [Double] = [0.3, 0.5, -1.5]
        var signatures = Set<String>()
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        for sample in decimalSamples {
            let parsed = ReaderNumericInputValidator.parseAndValidate(
                String(sample),
                inputRange: ReaderTypographyLimits.wordSpacing,
                allowsDecimal: true
            )
            XCTAssertEqual(parsed, .success(sample))
            store.wordSpacing = sample
            XCTAssertEqual(store.wordSpacing, sample, accuracy: 0.0001)
            signatures.insert(store.typographySettings.cacheSignature)
        }
        XCTAssertEqual(signatures.count, decimalSamples.count)

        // Odd horizontalPadding (15, 17, 19) accepted despite step == 2
        for odd in ["15", "17", "19"] {
            XCTAssertEqual(
                ReaderNumericInputValidator.parseAndValidate(odd, inputRange: ReaderTypographyLimits.horizontalPadding, allowsDecimal: false),
                .success(Double(odd)!)
            )
        }

        // Rejections: empty, lone "-", non-numeric, decimal on integer field, out-of-range
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("", inputRange: ReaderTypographyLimits.fontSize, allowsDecimal: false),
            .failure(.empty)
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("-", inputRange: ReaderTypographyLimits.widgetTitleTop, allowsDecimal: false),
            .failure(.incompleteNegative)
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("abc", inputRange: ReaderTypographyLimits.fontSize, allowsDecimal: false),
            .failure(.invalidFormat)
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("20.5", inputRange: ReaderTypographyLimits.fontSize, allowsDecimal: false),
            .failure(.decimalNotAllowed)
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("53", inputRange: ReaderTypographyLimits.fontSize, allowsDecimal: false),
            .failure(.outOfRange(min: 14, max: 52, allowsDecimal: false))
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("13", inputRange: ReaderTypographyLimits.fontSize, allowsDecimal: false),
            .failure(.outOfRange(min: 14, max: 52, allowsDecimal: false))
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("-101", inputRange: ReaderTypographyLimits.widgetTitleTop, allowsDecimal: false),
            .failure(.outOfRange(min: -100, max: 200, allowsDecimal: false))
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("301", inputRange: ReaderTypographyLimits.titleSpacingInput, allowsDecimal: false),
            .failure(.outOfRange(min: 0, max: 300, allowsDecimal: false))
        )
    }

    func testTitleSpacingInputSteppingAndHeightCap() {
        let stepRange = ReaderTypographyLimits.titleSpacingSlider
        let inputRange = ReaderTypographyLimits.titleSpacingInput
        var prefs = ReaderLayoutPreferences(snapshot: ReaderLayoutSnapshot(), fontName: "", layoutPresetID: "default1")
        prefs.topMargin = -53
        prefs.showChapterTitle = false
        prefs.pageInfoBars.headerLeading = []
        let viewportSize = CGSize(width: 393, height: 852)
        let safeAreaInsets = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let reference = ReaderViewportLayout.make(
            for: prefs,
            bounds: CGRect(origin: .zero, size: viewportSize),
            safeAreaInsets: safeAreaInsets,
            isScroll: false
        )
        XCTAssertEqual(reference.chapterHeadingBaselineY, safeAreaInsets.top + ReaderViewportLayout.titleTopSafeSpacing, accuracy: 0.001)
        XCTAssertEqual(reference.maxTitleUpwardShift, reference.chapterHeadingBaselineY, accuracy: 0.001)
        XCTAssertLessThan(reference.body.minY, safeAreaInsets.top)
        let expectedLower = max(
            ReaderTypographyLimits.titleTopSpacingInput.lowerBound,
            -Double(reference.maxTitleUpwardShift.rounded(.down))
        )
        XCTAssertEqual(expectedLower, -67)

        let dynamicRanges = ReaderViewportLayout.effectiveTitleTopSpacingRanges(
            for: prefs,
            viewportSize: viewportSize,
            safeAreaInsets: safeAreaInsets,
            isScroll: false
        )
        XCTAssertEqual(dynamicRanges.step, expectedLower...100)
        XCTAssertEqual(dynamicRanges.input, expectedLower...300)

        // Decoupled baseline: changing body topMargin does not alter dynamic titleTopSpacing range.
        var raisedTopPrefs = prefs
        raisedTopPrefs.topMargin = 40
        let raisedTopRanges = ReaderViewportLayout.effectiveTitleTopSpacingRanges(
            for: raisedTopPrefs,
            viewportSize: viewportSize,
            safeAreaInsets: safeAreaInsets,
            isScroll: false
        )
        XCTAssertEqual(raisedTopRanges.step, dynamicRanges.step)
        XCTAssertEqual(raisedTopRanges.input, dynamicRanges.input)

        // Bottom spacing valid inputs: 100, 101, 180, 300; rejected: 301
        for valid in [100.0, 101.0, 180.0, 300.0] {
            XCTAssertEqual(
                ReaderNumericInputValidator.parseAndValidate("\(Int(valid))", inputRange: inputRange, allowsDecimal: false),
                .success(valid)
            )
        }
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("301", inputRange: inputRange, allowsDecimal: false),
            .failure(.outOfRange(min: 0, max: 300, allowsDecimal: false))
        )

        // Stored cross-device range stays -120...300 while device-dynamic range caps input below expectedLower.
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("-120", inputRange: ReaderTypographyLimits.titleTopSpacingInput, allowsDecimal: false),
            .success(-120)
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("-121", inputRange: ReaderTypographyLimits.titleTopSpacingInput, allowsDecimal: false),
            .failure(.outOfRange(min: -120, max: 300, allowsDecimal: false))
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.parseAndValidate("\(Int(expectedLower - 1))", inputRange: dynamicRanges.input, allowsDecimal: false),
            .failure(.outOfRange(min: expectedLower, max: 300, allowsDecimal: false))
        )

        // Stepping -1 from 180 yields 179 (NOT 100!), and first +1 step from displayed effective expectedLower
        // (with preserved raw -95) lands on expectedLower + 1 with zero wasted step; scroll effective 0 steps to 1.
        let steppedDown = ReaderNumericInputValidator.stepValue(
            180,
            delta: -1,
            stepRange: stepRange,
            inputRange: inputRange,
            step: 1,
            allowsDecimal: false
        )
        XCTAssertEqual(steppedDown, 179)

        let rawCrossDeviceTop = -95.0
        XCTAssertLessThan(rawCrossDeviceTop, expectedLower)
        let displayedEffectiveTop = max(rawCrossDeviceTop, dynamicRanges.step.lowerBound)
        XCTAssertEqual(displayedEffectiveTop, expectedLower)
        XCTAssertEqual(
            ReaderNumericInputValidator.stepValue(
                displayedEffectiveTop,
                delta: 1,
                stepRange: dynamicRanges.step,
                inputRange: dynamicRanges.input,
                step: 1,
                allowsDecimal: false
            ),
            expectedLower + 1
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.stepValue(
                displayedEffectiveTop,
                delta: -1,
                stepRange: dynamicRanges.step,
                inputRange: dynamicRanges.input,
                step: 1,
                allowsDecimal: false
            ),
            expectedLower
        )

        let scrollRanges = ReaderViewportLayout.effectiveTitleTopSpacingRanges(
            for: prefs,
            viewportSize: CGSize(width: 393, height: 852),
            safeAreaInsets: .zero,
            isScroll: true
        )
        XCTAssertEqual(scrollRanges.step, 0...100)
        XCTAssertEqual(
            ReaderNumericInputValidator.stepValue(
                max(rawCrossDeviceTop, scrollRanges.step.lowerBound),
                delta: 1,
                stepRange: scrollRanges.step,
                inputRange: scrollRanges.input,
                step: 1,
                allowsDecimal: false
            ),
            1
        )

        // Stepping +1 at 100 or 180 stays capped (no increase)
        XCTAssertEqual(
            ReaderNumericInputValidator.stepValue(100, delta: 1, stepRange: stepRange, inputRange: inputRange, step: 1, allowsDecimal: false),
            100
        )
        XCTAssertEqual(
            ReaderNumericInputValidator.stepValue(180, delta: 1, stepRange: stepRange, inputRange: inputRange, step: 1, allowsDecimal: false),
            180
        )

        // Safe combined height cap: floor(400 * 0.45) = 180, proportional shrink when both exceed cap
        let singleCap = ReaderTypographyLimits.safeTitleSpacings(top: 0, bottom: 300, availableHeight: 400)
        XCTAssertEqual(singleCap.top, 0)
        XCTAssertEqual(singleCap.bottom, 180)
        let proportionalCap = ReaderTypographyLimits.safeTitleSpacings(top: 150, bottom: 300, availableHeight: 400)
        XCTAssertEqual(proportionalCap.top, 60)
        XCTAssertEqual(proportionalCap.bottom, 120)
    }

    // MARK: - 6. Header/Footer Horizontal Follow & Adaptive Footer Layout

    func testHeaderAndFooterHorizontalFollowPreservesIndependentValues() {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.horizontalPadding = 20
        store.headerHorizontalFollowsBody = false
        store.footerHorizontalFollowsBody = false
        store.widgetTitleLeft = 36
        store.widgetLeft = 14
        store.widgetRight = 28

        XCTAssertEqual(store.effectiveWidgetTitleLeft, 36)
        XCTAssertEqual(store.effectiveWidgetLeft, 14)
        XCTAssertEqual(store.effectiveWidgetRight, 28)

        // Changing horizontalPadding while follow is OFF must not overwrite independent values
        store.horizontalPadding = 32
        XCTAssertEqual(store.widgetTitleLeft, 36)
        XCTAssertEqual(store.widgetLeft, 14)
        XCTAssertEqual(store.widgetRight, 28)
        XCTAssertEqual(store.effectiveWidgetTitleLeft, 36)
        XCTAssertEqual(store.effectiveWidgetLeft, 14)
        XCTAssertEqual(store.effectiveWidgetRight, 28)

        // Turning follow ON tracks horizontalPadding while preserving stored independent values
        store.headerHorizontalFollowsBody = true
        store.footerHorizontalFollowsBody = true
        XCTAssertEqual(store.effectiveWidgetTitleLeft, 32)
        XCTAssertEqual(store.effectiveWidgetLeft, 32)
        XCTAssertEqual(store.effectiveWidgetRight, 32)
        XCTAssertEqual(store.widgetTitleLeft, 36)
        XCTAssertEqual(store.widgetLeft, 14)
        XCTAssertEqual(store.widgetRight, 28)

        store.horizontalPadding = 44
        XCTAssertEqual(store.effectiveWidgetTitleLeft, 44)
        XCTAssertEqual(store.effectiveWidgetLeft, 44)
        XCTAssertEqual(store.effectiveWidgetRight, 44)

        // Turning follow OFF immediately restores stored independent values
        store.headerHorizontalFollowsBody = false
        store.footerHorizontalFollowsBody = false
        XCTAssertEqual(store.effectiveWidgetTitleLeft, 36)
        XCTAssertEqual(store.effectiveWidgetLeft, 14)
        XCTAssertEqual(store.effectiveWidgetRight, 28)
    }

    func testAdaptiveFooterLayoutMetricsAndViewportProtection() {
        let safeArea = UIEdgeInsets(top: 47, left: 0, bottom: 34, right: 0)
        let widgets = ReaderPageWidgetInsets(left: 20, right: 20, bottom: 13, titleLeft: 20, titleTop: 20)
        let sampleSnapshot = ReaderPageInfoSnapshot(clockText: "09:41", batteryLevel: 0.88)

        // 1. 页脚槽位全空 -> 不占位，protectedInsets 释放页脚空间
        let allOffVisibility = ReaderPageInfoVisibility(
            showChapterTitle: true,
            showChapterProgress: false,
            showBookProgress: false,
            showTime: false,
            showBattery: false,
            showBatteryLevel: false
        )
        XCTAssertEqual(ReaderViewportLayout.resolvedFooterHeight(for: allOffVisibility, availableWidth: 320), 0)
        let allOffProtected = ReaderViewportLayout.protectedInsets(
            safeAreaInsets: safeArea,
            widgetInsets: widgets,
            visibility: allOffVisibility,
            isScroll: false,
            availableFooterWidth: 320
        )
        XCTAssertEqual(allOffProtected.bottom, safeArea.bottom + 8, accuracy: 0.01)

        // 2. 左/右单侧、电量未知：显示内容由同一栏求解器决定，预留高度与真实栏高一致
        var leftOnly = allOffVisibility
        leftOnly.pageInfoBars.footerLeading = [.time]
        XCTAssertEqual(
            ReaderViewportLayout.resolvedFooterHeight(for: leftOnly, availableWidth: 320),
            leftOnly.footerStyle.singleLineHeight,
            accuracy: 0.01
        )
        let leftResolved = ReaderPageBarLayoutSolver.resolve(
            leading: [.time], trailing: [], isChapterFirstPage: false,
            bookTitle: "", chapterTitle: "",
            chapterPageText: "", chapterProgressText: "", bookProgressText: "",
            bookPageText: nil, snapshot: sampleSnapshot
        )
        XCTAssertEqual(leftResolved.leading.map(\.kind), [.time])
        XCTAssertTrue(leftResolved.trailing.isEmpty)

        var rightOnly = allOffVisibility
        rightOnly.pageInfoBars.footerTrailing = [.chapterPage, .bookProgress]
        let rightResolved = ReaderPageBarLayoutSolver.resolve(
            leading: [], trailing: [.chapterPage, .bookProgress], isChapterFirstPage: false,
            bookTitle: "", chapterTitle: "",
            chapterPageText: "6/32", chapterProgressText: "", bookProgressText: "45.2%",
            bookPageText: nil, snapshot: sampleSnapshot
        )
        XCTAssertTrue(rightResolved.leading.isEmpty)
        XCTAssertEqual(rightResolved.trailing.map(\.kind), [.chapterPage, nil, .bookProgress])

        // 电量未知时电池图标与电量模块不参与排版
        let unknownBatteryResolved = ReaderPageBarLayoutSolver.resolve(
            leading: [.batteryIcon, .batteryLevel], trailing: [], isChapterFirstPage: false,
            bookTitle: "", chapterTitle: "",
            chapterPageText: "", chapterProgressText: "", bookProgressText: "",
            bookPageText: nil,
            snapshot: ReaderPageInfoSnapshot(clockText: "09:41", batteryLevel: nil)
        )
        XCTAssertTrue(unknownBatteryResolved.leading.isEmpty)

        // 3. 默认 11pt -> 单行真实高度 18pt；全开单行与栏求解器行高一致
        let defaultStyle = ReaderPageFooterStyle()
        XCTAssertEqual(defaultStyle.singleLineHeight, 18)
        let defaultAllOn = ReaderPageInfoVisibility()
        XCTAssertEqual(
            ReaderViewportLayout.resolvedFooterHeight(for: defaultAllOn, availableWidth: 350),
            18,
            accuracy: 0.01
        )
        let defaultResolved = ReaderPageBarLayoutSolver.resolve(
            leading: defaultAllOn.pageInfoBars.footerLeading,
            trailing: defaultAllOn.pageInfoBars.footerTrailing,
            isChapterFirstPage: false,
            bookTitle: "", chapterTitle: "",
            chapterPageText: "12/48", chapterProgressText: "64.5%", bookProgressText: "64.5%",
            bookPageText: nil, snapshot: sampleSnapshot
        )
        let defaultLayout = ReaderPageBarLayoutSolver.layout(
            leading: defaultResolved.leading,
            trailing: defaultResolved.trailing,
            availableWidth: 350,
            styleFontSize: CGFloat(defaultStyle.fontSize),
            styleFontWeight: defaultStyle.fontWeight
        )
        XCTAssertTrue(defaultLayout.hidden.isEmpty)
        XCTAssertEqual(
            ReaderViewportLayout.resolvedFooterHeight(for: defaultAllOn, availableWidth: 350),
            defaultLayout.rowHeight + ReaderPageBarMetrics.verticalPadding,
            accuracy: 0.01
        )

        // 4. 24pt 大字号 + 全开 + 窄屏：栏求解器缩小字号并隐藏溢出项，预留高度 = 实绘行高 + 上下内边距，正文不与页脚相交
        let largeStyle = ReaderPageFooterStyle(fontSize: 24, fontWeight: 2)
        let allOnLargeVisibility = ReaderPageInfoVisibility(
            showChapterTitle: true,
            showChapterProgress: true,
            showBookProgress: true,
            showTime: true,
            showBattery: true,
            showBatteryLevel: true,
            footerStyle: largeStyle
        )

        for narrowWidth: CGFloat in [220, 280] {
            let reservedHeight = ReaderViewportLayout.resolvedFooterHeight(
                for: allOnLargeVisibility,
                availableWidth: narrowWidth
            )
            let resolved = ReaderPageBarLayoutSolver.resolve(
                leading: allOnLargeVisibility.pageInfoBars.footerLeading,
                trailing: allOnLargeVisibility.pageInfoBars.footerTrailing,
                isChapterFirstPage: false,
                bookTitle: "", chapterTitle: "",
                chapterPageText: "9999/9999", chapterProgressText: "99.9%", bookProgressText: "99.9%",
                bookPageText: nil,
                snapshot: ReaderPageInfoSnapshot(clockText: "23:59", batteryLevel: 1)
            )
            let result = ReaderPageBarLayoutSolver.layout(
                leading: resolved.leading,
                trailing: resolved.trailing,
                availableWidth: narrowWidth,
                styleFontSize: CGFloat(largeStyle.fontSize),
                styleFontWeight: largeStyle.fontWeight
            )
            XCTAssertFalse(result.isEmpty)
            XCTAssertFalse(result.hidden.isEmpty, "24pt all-on footer should hide overflowing items at width \(narrowWidth)")
            XCTAssertEqual(reservedHeight, result.rowHeight + ReaderPageBarMetrics.verticalPadding, accuracy: 0.01)
            for placed in result.leading + result.trailing {
                XCTAssertGreaterThanOrEqual(placed.frame.minX, -0.5)
                XCTAssertLessThanOrEqual(placed.frame.maxX, narrowWidth + 0.5)
                XCTAssertLessThanOrEqual(placed.frame.maxY, result.rowHeight + 0.5)
            }

            let viewportBounds = CGRect(x: 0, y: 0, width: narrowWidth + 40, height: 660)
            let viewport = ReaderViewportLayout(
                bounds: viewportBounds,
                safeAreaInsets: safeArea,
                horizontalPadding: 20,
                topMargin: 0,
                bottomMargin: 0,
                widgetInsets: widgets,
                visibility: allOnLargeVisibility,
                allowsDoubleColumn: false,
                fontSize: 20,
                isScroll: false
            )
            XCTAssertEqual(viewport.footer.height, reservedHeight, accuracy: 0.01)
            XCTAssertLessThanOrEqual(viewport.body.maxY, viewport.footer.minY)
            XCTAssertFalse(viewport.body.intersects(viewport.footer))
        }
    }

    // MARK: - 8. Live Preview Invalidation, Early-Exit Pipeline, Reference Size & Extreme Footer Matrix

    func testLivePreviewInvalidationPlannerAndRenderPreviewEarlyExitCancellation() throws {
        let theme = library.theme(for: 0)
        let referenceSize = CGSize(width: 393, height: 852)
        let safeArea = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let longParagraph = "暮色沿着青石长街缓缓漫开，檐下灯笼逐一亮起，暖黄的光晕落在微湿的石板路上，将远处的山影衬得愈发深沉。风从竹林深处穿过来，吹得纸窗微微作响，案上的茶汤尚带着余温，翻开的旧书停在第七章。"
        let longBody = Array(repeating: longParagraph, count: 40).joined(separator: "\n\n")

        let context = ReaderLivePreviewContext(
            chapterTitle: "第七章 山雨欲来",
            contentTitle: "第七章 山雨欲来",
            bodyText: longBody,
            mediaHTML: nil,
            textOffset: 0,
            isSampleContent: false,
            referenceViewportSize: referenceSize,
            referenceSafeAreaInsets: safeArea,
            theme: theme,
            dialogueHighlight: .init(),
            allowsDoubleColumn: false,
            turnPageType: 0,
            currentPageNumber: 1,
            totalPageCount: 20,
            bookProgress: 0.42
        )

        var draft = ReaderLayoutPreferences(
            snapshot: ReaderLayoutSnapshot(),
            fontName: "",
            layoutPresetID: "default1"
        )
        draft.fontSize = 20
        draft.lineSpacing = 10
        draft.wordSpacing = 0
        draft.topMargin = 10
        draft.bottomMargin = 10
        draft.headerFontSize = 12
        draft.headerFontWeight = 0
        draft.footerFontSize = 11
        draft.footerFontWeight = 0

        // 1. Initial plan (previous == nil) -> .fullRebuild
        let initialPlan = ReaderLivePreviewInvalidationPlanner.plan(
            previous: nil,
            draft: draft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .readingAnchor
        )
        if case .fullRebuild = initialPlan.action {
            // Expected
        } else {
            XCTFail("Expected .fullRebuild for initial preview plan, got \(initialPlan.action)")
        }

        // 2. Overlay-only edits: layoutPresetID, headerFontWeight (same height), footerFontWeight (same height)
        var presetIDDraft = draft
        presetIDDraft.layoutPresetID = "default2"
        let presetIDPlan = ReaderLivePreviewInvalidationPlanner.plan(
            previous: initialPlan.nextState,
            draft: presetIDDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .readingAnchor
        )
        if case .overlayOnly = presetIDPlan.action {
            // Expected
        } else {
            XCTFail("Expected .overlayOnly when only layoutPresetID changes, got \(presetIDPlan.action)")
        }

        var headerWeightDraft = presetIDDraft
        headerWeightDraft.headerFontWeight = 2
        let headerWeightPlan = ReaderLivePreviewInvalidationPlanner.plan(
            previous: presetIDPlan.nextState,
            draft: headerWeightDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .chapterStart
        )
        if case .overlayOnly = headerWeightPlan.action {
            // Expected
        } else {
            XCTFail("Expected .overlayOnly when headerFontWeight changes with same height, got \(headerWeightPlan.action)")
        }

        var footerWeightDraft = headerWeightDraft
        footerWeightDraft.footerFontWeight = 2
        let footerWeightPlan = ReaderLivePreviewInvalidationPlanner.plan(
            previous: headerWeightPlan.nextState,
            draft: footerWeightDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .chapterStart
        )
        if case .overlayOnly = footerWeightPlan.action {
            // Expected
        } else {
            XCTFail("Expected .overlayOnly when footerFontWeight changes with same height, got \(footerWeightPlan.action)")
        }

        // 3. Container-only edits: topMargin / bottomMargin -> .resliceOnly (reuses NSAttributedString!)
        var topMarginDraft = footerWeightDraft
        topMarginDraft.topMargin = 32
        let topMarginPlan = ReaderLivePreviewInvalidationPlanner.plan(
            previous: footerWeightPlan.nextState,
            draft: topMarginDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .chapterStart
        )
        if case .resliceOnly = topMarginPlan.action {
            // Expected
        } else {
            XCTFail("Expected .resliceOnly when topMargin changes, got \(topMarginPlan.action)")
        }

        var bottomMarginDraft = topMarginDraft
        bottomMarginDraft.bottomMargin = 36
        let bottomMarginPlan = ReaderLivePreviewInvalidationPlanner.plan(
            previous: topMarginPlan.nextState,
            draft: bottomMarginDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .chapterStart
        )
        if case .resliceOnly = bottomMarginPlan.action {
            // Expected
        } else {
            XCTFail("Expected .resliceOnly when bottomMargin changes, got \(bottomMarginPlan.action)")
        }

        // 4. Typography edits: fontSize, lineSpacing, wordSpacing -> .fullRebuild
        var fontSizeDraft = bottomMarginDraft
        fontSizeDraft.fontSize = 24
        if case .fullRebuild = ReaderLivePreviewInvalidationPlanner.plan(
            previous: bottomMarginPlan.nextState,
            draft: fontSizeDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .chapterStart
        ).action {
            // Expected
        } else {
            XCTFail("Expected .fullRebuild when fontSize changes")
        }

        var lineSpacingDraft = bottomMarginDraft
        lineSpacingDraft.lineSpacing = 14
        if case .fullRebuild = ReaderLivePreviewInvalidationPlanner.plan(
            previous: bottomMarginPlan.nextState,
            draft: lineSpacingDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .chapterStart
        ).action {
            // Expected
        } else {
            XCTFail("Expected .fullRebuild when lineSpacing changes")
        }

        var wordSpacingDraft = bottomMarginDraft
        wordSpacingDraft.wordSpacing = 0.8
        if case .fullRebuild = ReaderLivePreviewInvalidationPlanner.plan(
            previous: bottomMarginPlan.nextState,
            draft: wordSpacingDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .chapterStart
        ).action {
            // Expected
        } else {
            XCTFail("Expected .fullRebuild when wordSpacing changes")
        }

        var titleTopDraft = bottomMarginDraft
        titleTopDraft.titleTopSpacing = 32
        if case .fullRebuild = ReaderLivePreviewInvalidationPlanner.plan(
            previous: bottomMarginPlan.nextState,
            draft: titleTopDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .chapterStart
        ).action {
            // Expected
        } else {
            XCTFail("Expected .fullRebuild when titleTopSpacing changes")
        }

        var titleBottomDraft = bottomMarginDraft
        titleBottomDraft.titleBottomSpacing = 44
        if case .fullRebuild = ReaderLivePreviewInvalidationPlanner.plan(
            previous: bottomMarginPlan.nextState,
            draft: titleBottomDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .chapterStart
        ).action {
            // Expected
        } else {
            XCTFail("Expected .fullRebuild when titleBottomSpacing changes")
        }

        // 5. MTSKReaderTypesettingPipeline.renderPreview early-exit & cancellation
        let config = MTSKReaderTypesettingConfig(
            fontName: draft.fontName,
            fontSize: CGFloat(draft.fontSize),
            lineSpacing: CGFloat(draft.lineSpacing),
            alignmentRaw: draft.alignmentRaw,
            typography: draft.typographySettings,
            typesetStyle: draft.typesetStyle,
            textColor: UIColor(theme.textColor),
            dialogueHighlight: .init(),
            allowsDoubleColumn: false,
            turnPageType: 0,
            viewportBounds: CGRect(origin: .zero, size: referenceSize),
            safeAreaInsets: safeArea,
            horizontalPadding: CGFloat(draft.horizontalPadding),
            topMargin: CGFloat(draft.topMargin),
            bottomMargin: CGFloat(draft.bottomMargin),
            widgetInsets: draft.widgetInsets,
            pageInfoVisibility: draft.pageInfoVisibility
        )

        let fullOutput = MTSKReaderTypesettingPipeline.renderChapter(
            text: longBody,
            chapterTitle: "第七章 山雨欲来",
            config: config
        )
        XCTAssertFalse(fullOutput.isPartial)
        XCTAssertGreaterThan(fullOutput.slices.count, 1)

        let partialOutput = try XCTUnwrap(
            MTSKReaderTypesettingPipeline.renderPreview(
                text: longBody,
                chapterTitle: "第七章 山雨欲来",
                config: config,
                targetUTF16Offset: 0,
                prioritizeChapterStart: true,
                shouldCancel: { false }
            )
        )
        XCTAssertTrue(partialOutput.isPartial)
        XCTAssertEqual(partialOutput.slices.count, 1)
        XCTAssertEqual(partialOutput.pageModels.count, 1)

        let cancelledOutput = MTSKReaderTypesettingPipeline.renderPreview(
            text: longBody,
            chapterTitle: "第七章 山雨欲来",
            config: config,
            targetUTF16Offset: 0,
            prioritizeChapterStart: true,
            shouldCancel: { true }
        )
        XCTAssertNil(cancelledOutput)
    }

    func testPreviewReferenceSizeUnifiedBodyHeightAndExtremeFooterLayoutMatrix() {
        // 1. Landscape reference size 852x393 is preserved verbatim (NOT clamped to 480).
        let landscapeSize = CGSize(width: 852, height: 393)
        let portraitFallback = CGSize(width: 393, height: 852)
        XCTAssertEqual(
            ReaderLivePreviewContext.resolvedReferenceSize(landscapeSize, fallback: portraitFallback),
            landscapeSize
        )
        XCTAssertEqual(
            ReaderLivePreviewContext.resolvedReferenceSize(CGSize(width: 0, height: 393), fallback: portraitFallback),
            portraitFallback
        )

        // 2. ReaderViewportLayout.availableBodyHeight matches ReaderViewportLayout.make(...).body.height.
        var layoutPrefs = ReaderLayoutPreferences(
            snapshot: ReaderLayoutSnapshot(),
            fontName: "",
            layoutPresetID: "default1"
        )
        layoutPrefs.fontSize = 22
        layoutPrefs.topMargin = 18
        layoutPrefs.bottomMargin = 24
        layoutPrefs.footerFontSize = 18
        layoutPrefs.showTime = true
        layoutPrefs.showBatteryView = true
        layoutPrefs.showBatteryLabel = true
        layoutPrefs.showChapterProgress = true
        layoutPrefs.showBookProgress = true

        let portraitSafe = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let portraitBounds = CGRect(origin: .zero, size: portraitFallback)
        XCTAssertEqual(
            ReaderViewportLayout.availableBodyHeight(
                for: layoutPrefs,
                viewportSize: portraitFallback,
                safeAreaInsets: portraitSafe,
                allowsDoubleColumn: false,
                isScroll: false
            ),
            ReaderViewportLayout.make(
                for: layoutPrefs,
                bounds: portraitBounds,
                safeAreaInsets: portraitSafe,
                allowsDoubleColumn: false,
                isScroll: false
            ).body.height,
            accuracy: 0.01
        )

        let landscapeSafe = UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59)
        XCTAssertEqual(
            ReaderViewportLayout.availableBodyHeight(
                for: layoutPrefs,
                viewportSize: landscapeSize,
                safeAreaInsets: landscapeSafe,
                allowsDoubleColumn: false,
                isScroll: true
            ),
            ReaderViewportLayout.make(
                for: layoutPrefs,
                bounds: CGRect(origin: .zero, size: landscapeSize),
                safeAreaInsets: landscapeSafe,
                allowsDoubleColumn: false,
                isScroll: true
            ).body.height,
            accuracy: 0.01
        )

        // 3. Extreme footer stress matrix: 24pt font + 4-digit page numbers + 12:59 PM + all items ON
        //    across narrow phone with extreme margins (180/180), landscape (852x393), and iPad double-column (1024x768).
        let largeFooterStyle = ReaderPageFooterStyle(fontSize: 24, fontWeight: 2)
        let allOnVisibility = ReaderPageInfoVisibility(
            showChapterTitle: true,
            showChapterProgress: true,
            showBookProgress: true,
            showTime: true,
            showBattery: true,
            showBatteryLevel: true,
            footerStyle: largeFooterStyle
        )

        struct MatrixCase {
            let label: String
            let size: CGSize
            let safeArea: UIEdgeInsets
            let widgets: ReaderPageWidgetInsets
            let allowsDoubleColumn: Bool
        }

        let cases: [MatrixCase] = [
            MatrixCase(
                label: "375pt phone extreme margins 180/180",
                size: CGSize(width: 375, height: 667),
                safeArea: UIEdgeInsets(top: 20, left: 0, bottom: 0, right: 0),
                widgets: ReaderPageWidgetInsets(left: 180, right: 180, bottom: 13, titleLeft: 180, titleTop: 20),
                allowsDoubleColumn: false
            ),
            MatrixCase(
                label: "852x393 landscape",
                size: CGSize(width: 852, height: 393),
                safeArea: UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59),
                widgets: ReaderPageWidgetInsets(left: 20, right: 20, bottom: 13, titleLeft: 20, titleTop: 12),
                allowsDoubleColumn: false
            ),
            MatrixCase(
                label: "1024x768 iPad double-column",
                size: CGSize(width: 1024, height: 768),
                safeArea: UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0),
                widgets: ReaderPageWidgetInsets(left: 72, right: 72, bottom: 14, titleLeft: 72, titleTop: 24),
                allowsDoubleColumn: true
            )
        ]

        for testCase in cases {
            let viewport = ReaderViewportLayout(
                bounds: CGRect(origin: .zero, size: testCase.size),
                safeAreaInsets: testCase.safeArea,
                horizontalPadding: 20,
                topMargin: 0,
                bottomMargin: 0,
                widgetInsets: testCase.widgets,
                visibility: allOnVisibility,
                allowsDoubleColumn: testCase.allowsDoubleColumn,
                fontSize: 20,
                isScroll: false
            )
            XCTAssertGreaterThan(viewport.footer.width, 0, "Footer width must remain positive for \(testCase.label)")
            XCTAssertGreaterThan(viewport.title.width, 0, "Title width must remain positive for \(testCase.label)")
            XCTAssertGreaterThan(viewport.footer.height, 0, "Footer height must remain positive for \(testCase.label)")

            let footerResolved = ReaderPageBarLayoutSolver.resolve(
                leading: allOnVisibility.pageInfoBars.footerLeading,
                trailing: allOnVisibility.pageInfoBars.footerTrailing,
                isChapterFirstPage: false,
                bookTitle: "", chapterTitle: "",
                chapterPageText: "9999/9999", chapterProgressText: "99.9%", bookProgressText: "99.9%",
                bookPageText: "9999/9999",
                snapshot: ReaderPageInfoSnapshot(clockText: "12:59 PM", batteryLevel: 1)
            )
            let footerResult = ReaderPageBarLayoutSolver.layout(
                leading: footerResolved.leading,
                trailing: footerResolved.trailing,
                availableWidth: viewport.footer.width,
                styleFontSize: CGFloat(largeFooterStyle.fontSize),
                styleFontWeight: largeFooterStyle.fontWeight
            )
            XCTAssertFalse(footerResult.isEmpty, "Footer should lay out at least 1 row for \(testCase.label)")
            XCTAssertLessThanOrEqual(
                footerResult.rowHeight + ReaderPageBarMetrics.verticalPadding,
                viewport.footer.height + 0.01,
                "Real footer bar height must fit within reserved viewport.footer.height for \(testCase.label)"
            )
            for placed in footerResult.leading + footerResult.trailing {
                XCTAssertGreaterThanOrEqual(placed.frame.minX, -0.5, testCase.label)
                XCTAssertLessThanOrEqual(placed.frame.maxX, viewport.footer.width + 0.5, testCase.label)
            }
            XCTAssertFalse(
                viewport.body.intersects(viewport.footer),
                "Body must never intersect footer for \(testCase.label)"
            )
            XCTAssertLessThanOrEqual(
                viewport.body.maxY,
                viewport.footer.minY + 0.01,
                "Body bottom must stay above footer top for \(testCase.label)"
            )
            if testCase.allowsDoubleColumn {
                XCTAssertTrue(viewport.isDoubleColumn, "Expected double-column mode for \(testCase.label)")
            }
        }
    }

    // MARK: - 7. Single-Preset File Exchange & Full Backup/Restore

    func testPresetTransferFileRoundTripAndStrictRejection() throws {
        // Custom preset round-trip with named font (metadata only, no binary/file path)
        var snapshot = ReaderLayoutSnapshot()
        snapshot.fontSize = 23
        snapshot.wordSpacing = 0.4
        snapshot.footerFontSize = 14
        snapshot.headerHorizontalFollowsBody = false
        snapshot.widgetTitleLeft = 32
        let custom = try presetStore.create(
            name: "分享精排",
            snapshot: snapshot,
            font: .named(postScriptName: "PingFangSC-Regular", displayName: "苹方-简")
        )
        let customTransfer = ReaderLayoutPresetTransferFile.make(from: .custom(custom))
        let encodedCustom = try customTransfer.encodeData()
        let jsonString = try XCTUnwrap(String(data: encodedCustom, encoding: .utf8))
        XCTAssertFalse(jsonString.contains("file://"))
        XCTAssertFalse(jsonString.contains("/Users/"))
        XCTAssertFalse(jsonString.contains("/var/"))
        XCTAssertFalse(jsonString.contains("fontData"))

        let decodedCustom = try ReaderLayoutPresetTransferFile.decode(from: encodedCustom)
        XCTAssertEqual(decodedCustom, customTransfer)

        // Expanded built-in preset -> becomes custom copy with non-colliding ID on import
        let builtInEntry = ReaderLayoutPresetEntry.builtIn(ReaderLayoutPreset.preset(id: "default2", deviceClass: .phone))
        let builtInTransfer = ReaderLayoutPresetTransferFile.make(from: builtInEntry, fallbackFontSize: 22)
        let encodedBuiltIn = try builtInTransfer.encodeData()
        let decodedBuiltIn = try ReaderLayoutPresetTransferFile.decode(from: encodedBuiltIn)
        let importedFromBuiltIn = try presetStore.importTransferFile(decodedBuiltIn)
        XCTAssertFalse(ReaderLayoutPresetStore.builtInIDs.contains(importedFromBuiltIn.id))
        XCTAssertEqual(importedFromBuiltIn.snapshot.fontSize, 22)
        XCTAssertEqual(importedFromBuiltIn.snapshot.lineSpacing, 6)

        // Strict rejections must not mutate presetStore
        let countBeforeRejects = presetStore.customPresets.count

        XCTAssertThrowsError(try ReaderLayoutPresetTransferFile.decode(from: Data()))
        XCTAssertThrowsError(try ReaderLayoutPresetTransferFile.decode(from: Data("{not-valid-json".utf8)))

        let wrongFormat = jsonString.replacingOccurrences(of: "\"hjmy.reader-layout\"", with: "\"other.format\"")
        XCTAssertThrowsError(try ReaderLayoutPresetTransferFile.decode(from: Data(wrongFormat.utf8)))

        let futureVersion = jsonString.replacingOccurrences(
            of: "\"version\" : \(ReaderLayoutPresetTransferFile.currentVersion)",
            with: "\"version\" : 99"
        )
        XCTAssertThrowsError(try ReaderLayoutPresetTransferFile.decode(from: Data(futureVersion.utf8)))

        let outOfRange = jsonString.replacingOccurrences(of: "\"fontSize\" : 23", with: "\"fontSize\" : 99")
        XCTAssertThrowsError(try ReaderLayoutPresetTransferFile.decode(from: Data(outOfRange.utf8)))

        let emptyName = jsonString.replacingOccurrences(of: "\"name\" : \"分享精排\"", with: "\"name\" : \"   \"")
        XCTAssertThrowsError(try ReaderLayoutPresetTransferFile.decode(from: Data(emptyName.utf8)))

        // Legacy transfer file containing only titleParagraphSpacing decodes into titleBottomSpacing (top defaults to 0)
        // and still enforces validateStrict() bounds on the legacy value.
        var legacyObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encodedCustom) as? [String: Any])
        var legacyParameters = try XCTUnwrap(legacyObject["parameters"] as? [String: Any])
        legacyParameters.removeValue(forKey: "titleTopSpacing")
        legacyParameters.removeValue(forKey: "titleBottomSpacing")
        legacyParameters["titleParagraphSpacing"] = 28
        legacyObject["parameters"] = legacyParameters
        let legacyTransferData = try JSONSerialization.data(withJSONObject: legacyObject)
        let decodedLegacyTransfer = try ReaderLayoutPresetTransferFile.decode(from: legacyTransferData)
        XCTAssertEqual(decodedLegacyTransfer.parameters.titleTopSpacing, 0)
        XCTAssertEqual(decodedLegacyTransfer.parameters.titleBottomSpacing, 28)

        legacyParameters["titleParagraphSpacing"] = 350
        legacyObject["parameters"] = legacyParameters
        let outOfRangeLegacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        XCTAssertThrowsError(try ReaderLayoutPresetTransferFile.decode(from: outOfRangeLegacyData))

        XCTAssertEqual(presetStore.customPresets.count, countBeforeRejects)
    }

    func testExportedV2LayoutSnapshotRemainsDecodableByLegacyV2Decoder() throws {
        struct LegacyV2Snapshot: Decodable {
            let fontSize: Double
            let fontWeight: Double
            let lineSpacing: Double
            let paragraphSpacing: Double
            let wordSpacing: Double
            let headIndentCharacters: Double
            let alignmentRaw: Int
            let horizontalPadding: Double
            let topMargin: Double
            let bottomMargin: Double
            let typesetStyleRaw: Int
            let titleFontSizeOffset: Double
            let titleFontWeight: Double
            let titleLineSpacing: Double
            let titleParagraphSpacing: Double
            let titleWordSpacing: Double
            let titleAlignmentRaw: Int
            let showChapterTitle: Bool
            let headerFontSize: Double
            let headerFontWeight: Double
            let widgetTitleTop: Double
            let widgetTitleLeft: Double
            let headerHorizontalFollowsBody: Bool
            let showChapterProgress: Bool
            let showBookProgress: Bool
            let showTime: Bool
            let showBatteryView: Bool
            let showBatteryLabel: Bool
            let footerFontSize: Double
            let footerFontWeight: Double
            let widgetBottom: Double
            let widgetLeft: Double
            let widgetRight: Double
            let footerHorizontalFollowsBody: Bool
        }

        struct LegacyV2TransferFile: Decodable {
            let format: String
            let version: Int
            let name: String
            let parameters: LegacyV2Snapshot
            let font: ReaderLayoutFontSpec?
        }

        var snapshot = ReaderLayoutSnapshot()
        snapshot.titleTopSpacing = -24
        snapshot.titleBottomSpacing = 28
        let custom = try presetStore.create(name: "跨版本兼容方案", snapshot: snapshot, font: .system)
        let transfer = ReaderLayoutPresetTransferFile.make(from: .custom(custom))
        let encoded = try transfer.encodeData()

        // 1. 旧版 v2 解码器（必需 titleParagraphSpacing: Double，不含新键）可无损解码导出文件，不报损坏。
        let legacyDecoded = try JSONDecoder().decode(LegacyV2TransferFile.self, from: encoded)
        XCTAssertEqual(legacyDecoded.format, ReaderLayoutPresetTransferFile.formatIdentifier)
        XCTAssertEqual(legacyDecoded.version, 2)
        XCTAssertEqual(legacyDecoded.name, "跨版本兼容方案")
        XCTAssertEqual(legacyDecoded.parameters.titleParagraphSpacing, 28)

        // 2. 新版解码器仍完整恢复上下间距原值。
        let modernDecoded = try ReaderLayoutPresetTransferFile.decode(from: encoded)
        XCTAssertEqual(modernDecoded.parameters.titleTopSpacing, -24)
        XCTAssertEqual(modernDecoded.parameters.titleBottomSpacing, 28)
    }

    func testFullBackupRoundTripLegacyPreservationAndCorruptRejection() throws {
        // 1. Full round-trip of custom preset library + ordering + new footer/follow/layout keys
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.fontSize = 24
        store.titleAlignmentRaw = 2
        store.typesetStyle = .refined
        store.footerFontSize = 16
        store.footerFontWeight = 2
        store.headerHorizontalFollowsBody = false
        store.footerHorizontalFollowsBody = false
        store.widgetTitleLeft = 34
        store.widgetLeft = 12
        store.widgetRight = 18

        var snapA = ReaderLayoutSnapshot()
        snapA.fontSize = 22
        let presetA = try presetStore.create(name: "备份方案A", snapshot: snapA, font: .system)
        var snapB = ReaderLayoutSnapshot()
        snapB.fontSize = 26
        let presetB = try presetStore.create(name: "备份方案B", snapshot: snapB, font: .unspecified)
        let expectedOrder = ["default2", presetB.id, "default1", presetA.id, "default3"]
        try presetStore.setOrder(expectedOrder)

        let records = try MeViewModel.collectBackupSettings(userDefaults: defaults)
        XCTAssertTrue(records.contains(where: { $0.key == ReaderLayoutPresetStore.storageKey && $0.kind == .string }))
        XCTAssertTrue(records.contains(where: { $0.key == "reader.footer.fontSize" && $0.kind == .double }))
        XCTAssertTrue(records.contains(where: { $0.key == "reader.layout.headerHorizontalFollowsBody" && $0.kind == .bool }))
        XCTAssertTrue(records.contains(where: { $0.key == "reader.layout.footerHorizontalFollowsBody" && $0.kind == .bool }))

        let encoded = try JSONEncoder().encode(records)
        let restoredSuite = "ReaderUnifiedTypographyTests.restored.\(UUID().uuidString)"
        let restoredDefaults = UserDefaults(suiteName: restoredSuite)!
        defer { restoredDefaults.removePersistentDomain(forName: restoredSuite) }

        let decoded = try JSONDecoder().decode([BackupSettingRecord].self, from: encoded)
        let validated = try BackupPackage.validatedSettings(decoded)
        try MeViewModel.applyBackupSettings(validated, userDefaults: restoredDefaults)

        let restoredPresets = ReaderLayoutPresetStore(defaults: restoredDefaults)
        XCTAssertEqual(restoredPresets.customPresets.count, 2)
        XCTAssertEqual(restoredPresets.entries(for: .phone).map(\.id), expectedOrder)

        let restoredPrefs = ReaderPreferencesStore(defaults: restoredDefaults, premiumGate: nil)
        XCTAssertEqual(restoredPrefs.fontSize, 24)
        XCTAssertEqual(restoredPrefs.titleAlignmentRaw, 2)
        XCTAssertEqual(restoredPrefs.typesetStyle, .refined)
        XCTAssertEqual(restoredPrefs.footerFontSize, 16)
        XCTAssertEqual(restoredPrefs.footerFontWeight, 2)
        XCTAssertFalse(restoredPrefs.headerHorizontalFollowsBody)
        XCTAssertFalse(restoredPrefs.footerHorizontalFollowsBody)
        XCTAssertEqual(restoredPrefs.effectiveWidgetTitleLeft, 34)
        XCTAssertEqual(restoredPrefs.effectiveWidgetLeft, 12)
        XCTAssertEqual(restoredPrefs.effectiveWidgetRight, 18)

        // 2. Legacy backup lacking reader.layout.presetLibrary.v1 preserves existing local preset library
        let legacyBackupRecords = [
            BackupSettingRecord(key: "tr_fontSize", kind: .double, value: "25")
        ]
        let validatedLegacy = try BackupPackage.validatedSettings(legacyBackupRecords)
        try MeViewModel.applyBackupSettings(validatedLegacy, userDefaults: restoredDefaults)
        let preservedPresets = ReaderLayoutPresetStore(defaults: restoredDefaults)
        XCTAssertEqual(preservedPresets.customPresets.count, 2)
        XCTAssertEqual(preservedPresets.entries(for: .phone).map(\.id), expectedOrder)
        XCTAssertEqual(restoredDefaults.object(forKey: "tr_fontSize") as? Double, 25)

        // 3. Corrupt reader.layout.presetLibrary.v1 fails validatedSettings() before any mutation
        let corruptRecords = [
            BackupSettingRecord(key: "tr_fontSize", kind: .double, value: "30"),
            BackupSettingRecord(key: ReaderLayoutPresetStore.storageKey, kind: .string, value: "{corrupt-library-json")
        ]
        XCTAssertThrowsError(try BackupPackage.validatedSettings(corruptRecords))
        XCTAssertEqual(restoredDefaults.object(forKey: "tr_fontSize") as? Double, 25)
    }

    // MARK: - 8. Round 2 Regression Tests (External Trial, Async Preview Race, Legacy Migration Persistence)

    func testExternalTrialPresetSemanticsCancelCommitMissingFontAndOverrideIsolation() throws {
        // Seed default preferences (non-default fontSize 21 so tr_fontSize is persisted) plus enabled global (fontSize 18) and per-book (fontSize 16) overrides.
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.fontSize = 21
        store.fontName = "PingFangSC-Regular"
        let baseStandard = store.currentLayoutPreferences

        var globalDay = baseStandard
        globalDay.fontSize = 18
        let globalProfile = ReaderBookAppearanceProfile(
            enabled: true,
            mode: .day,
            day: .init(themeIndex: 0, layout: globalDay),
            night: .init(themeIndex: 11, layout: globalDay)
        )
        let globalJSON = try XCTUnwrap(String(data: try JSONEncoder().encode(globalProfile), encoding: .utf8))
        defaults.set(globalJSON, forKey: ReaderPreferencesStore.globalAppearanceStorageKey)

        var bookDay = baseStandard
        bookDay.fontSize = 16
        let bookProfile = ReaderBookAppearanceProfile(
            enabled: true,
            mode: .day,
            day: .init(themeIndex: 1, layout: bookDay),
            night: .init(themeIndex: 11, layout: bookDay)
        )
        defaults.set(try JSONEncoder().encode(bookProfile), forKey: ReaderPreferencesStore.bookAppearanceStoragePrefix + "book-override")

        store.syncStandardPreferencesFromDefaults()
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-override", systemIsDark: false))
        XCTAssertEqual(store.fontSize, 16)

        // Import external transfer file (fontSize 26 + missing font) into preset library.
        var trialSnapshot = ReaderLayoutSnapshot()
        trialSnapshot.fontSize = 26
        trialSnapshot.lineSpacing = 13
        let transfer = ReaderLayoutPresetTransferFile(
            name: "外部试用26号",
            parameters: trialSnapshot,
            font: .named(postScriptName: "NonExistent-ExternalTrial-Font-999", displayName: "测试缺失外部字体")
        )
        let importedPreset = try presetStore.importTransferFile(transfer)
        XCTAssertTrue(presetStore.customPresets.contains(where: { $0.id == importedPreset.id }))

        // 1. Open trial session forced to standard scope: initialLayout stays 21, draft holds 26, missing font reported.
        let firstTrial = ReaderUnifiedTypographyEditorView.makeInitialSession(
            preferences: store,
            forceStandardScope: true,
            initialTrialPreset: importedPreset,
            deviceClass: .phone,
            appearance: library
        )
        XCTAssertEqual(firstTrial.session.scopeToken, .standard)
        XCTAssertEqual(firstTrial.session.scopeBadgeText, "默认设置")
        XCTAssertEqual(firstTrial.session.initialLayout.fontSize, 21)
        XCTAssertEqual(firstTrial.session.draft.fontSize, 26)
        XCTAssertEqual(firstTrial.session.draft.lineSpacing, 13)
        XCTAssertEqual(firstTrial.session.draft.fontName, "PingFangSC-Regular")
        XCTAssertEqual(firstTrial.missingFontName, "测试缺失外部字体")
        XCTAssertTrue(firstTrial.session.hasUnsavedChanges)

        // 2. Simulate tapping「取消」(discard session without committing):
        //    default fontSize remains 21, imported preset remains in library, active overrides remain untouched.
        let afterCancelStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertEqual(afterCancelStore.fontSize, 21)
        XCTAssertEqual(defaults.object(forKey: "tr_fontSize") as? Double, 21)
        XCTAssertTrue(presetStore.customPresets.contains(where: { $0.id == importedPreset.id }))
        XCTAssertEqual(store.fontSize, 16)

        // 3. Re-try and commit via「完成」: default fontSize becomes 26, global & per-book overrides remain isolated.
        let secondTrial = ReaderUnifiedTypographyEditorView.makeInitialSession(
            preferences: store,
            forceStandardScope: true,
            initialTrialPreset: importedPreset,
            deviceClass: .phone,
            appearance: library
        )
        try store.commitLayoutEditSession(secondTrial.session)

        let afterCommitStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertEqual(afterCommitStore.fontSize, 26)
        XCTAssertEqual(afterCommitStore.lineSpacing, 13)
        XCTAssertEqual(afterCommitStore.fontName, "PingFangSC-Regular")
        XCTAssertEqual(defaults.object(forKey: "tr_fontSize") as? Double, 26)

        // Verify global day/night (18) and per-book (16) overrides were NOT altered.
        afterCommitStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-other", systemIsDark: false))
        XCTAssertEqual(afterCommitStore.fontSize, 18)
        afterCommitStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-override", systemIsDark: false))
        XCTAssertEqual(afterCommitStore.fontSize, 16)
    }

    func testLivePreviewAsyncRaceMidChapterAnchorDoesNotStickOnPageZero() throws {
        let theme = library.theme(for: 0)
        let referenceSize = CGSize(width: 393, height: 852)
        let safeArea = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let longParagraph = "暮色沿着青石长街缓缓漫开，檐下灯笼逐一亮起，暖黄的光晕落在微湿的石板路上，将远处的山影衬得愈发深沉。风从竹林深处穿过来，吹得纸窗微微作响，案上的茶汤尚带着余温，翻开的旧书停在第七章。"
        let longBody = Array(repeating: longParagraph, count: 40).joined(separator: "\n\n")

        var draft = ReaderLayoutPreferences(
            snapshot: ReaderLayoutSnapshot(),
            fontName: "",
            layoutPresetID: "default1"
        )
        draft.fontSize = 20
        draft.lineSpacing = 10
        draft.topMargin = 10
        draft.bottomMargin = 10

        func makeConfig(for layout: ReaderLayoutPreferences) -> MTSKReaderTypesettingConfig {
            MTSKReaderTypesettingConfig(
                fontName: layout.fontName,
                fontSize: CGFloat(layout.fontSize),
                lineSpacing: CGFloat(layout.lineSpacing),
                alignmentRaw: layout.alignmentRaw,
                typography: layout.typographySettings,
                typesetStyle: layout.typesetStyle,
                textColor: UIColor(theme.textColor),
                dialogueHighlight: .init(),
                allowsDoubleColumn: false,
                turnPageType: 0,
                viewportBounds: CGRect(origin: .zero, size: referenceSize),
                safeAreaInsets: safeArea,
                horizontalPadding: CGFloat(layout.horizontalPadding),
                topMargin: CGFloat(layout.topMargin),
                bottomMargin: CGFloat(layout.bottomMargin),
                widgetInsets: layout.widgetInsets,
                pageInfoVisibility: layout.pageInfoVisibility
            )
        }

        let fullOutput = MTSKReaderTypesettingPipeline.renderChapter(
            text: longBody,
            chapterTitle: "第七章 山雨欲来",
            config: makeConfig(for: draft)
        )
        XCTAssertGreaterThanOrEqual(fullOutput.pageModels.count, 5)
        let targetOffset = fullOutput.pageModels[3].sourceUTF16Range.location + 10

        let context = ReaderLivePreviewContext(
            chapterTitle: "第七章 山雨欲来",
            contentTitle: "第七章 山雨欲来",
            bodyText: longBody,
            mediaHTML: nil,
            textOffset: targetOffset,
            isSampleContent: false,
            referenceViewportSize: referenceSize,
            referenceSafeAreaInsets: safeArea,
            theme: theme,
            dialogueHighlight: .init(),
            allowsDoubleColumn: false,
            turnPageType: 0,
            currentPageNumber: 4,
            totalPageCount: fullOutput.pageModels.count,
            bookProgress: 0.42
        )

        // 1. Settled reading-anchor preview (fullscreen) covering page 3+
        let initialBodyPlan = ReaderLivePreviewInvalidationPlanner.plan(
            previous: nil,
            draft: draft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .readingAnchor
        )
        let settledBodyState = ReaderLivePreviewRenderState(
            textKey: initialBodyPlan.nextState.textKey,
            geometryKey: initialBodyPlan.nextState.geometryKey,
            viewportLayout: initialBodyPlan.nextState.viewportLayout,
            isPartial: true,
            maxSlicedUTF16Offset: NSMaxRange(fullOutput.pageModels[3].sourceUTF16Range)
        )

        // 2. Switch to .chapterStart -> reuses settled output via .overlayOnly
        let toTitlePlan = ReaderLivePreviewInvalidationPlanner.plan(
            previous: settledBodyState,
            draft: draft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .chapterStart
        )
        if case .overlayOnly = toTitlePlan.action {
            // Expected
        } else {
            XCTFail("Expected .overlayOnly switching to .chapterStart with existing output, got \(toTitlePlan.action)")
        }

        // 3. Edit fontSize while in .chapterStart -> schedules .fullRebuild whose in-flight state only promises page 0
        var fontEditedDraft = draft
        fontEditedDraft.fontSize = 24
        let inFlightTitleRebuild = ReaderLivePreviewInvalidationPlanner.plan(
            previous: toTitlePlan.nextState,
            draft: fontEditedDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .chapterStart
        )
        if case .fullRebuild = inFlightTitleRebuild.action {
            // Expected
        } else {
            XCTFail("Expected .fullRebuild when editing fontSize in .chapterStart, got \(inFlightTitleRebuild.action)")
        }
        XCTAssertTrue(inFlightTitleRebuild.nextState.isPartial)
        XCTAssertLessThan(inFlightTitleRebuild.nextState.maxSlicedUTF16Offset, targetOffset)

        // 4. Immediately switch to .readingAnchor (fullscreen) BEFORE the .chapterStart rebuild finishes:
        //    probing the in-flight state MUST NOT return .overlayOnly!
        let raceProbeToBody = ReaderLivePreviewInvalidationPlanner.plan(
            previous: inFlightTitleRebuild.nextState,
            draft: fontEditedDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .readingAnchor
        )
        switch raceProbeToBody.action {
        case .resliceOnly, .fullRebuild:
            break
        case .overlayOnly:
            XCTFail("Race regression: returning to .readingAnchor while chapter-start rebuild is in flight must not be treated as .overlayOnly")
        }

        // 5. Same race for geometry-only .resliceOnly in .chapterStart (topMargin change -> immediately switch to .readingAnchor)
        var marginEditedDraft = draft
        marginEditedDraft.topMargin = 36
        let inFlightTitleReslice = ReaderLivePreviewInvalidationPlanner.plan(
            previous: toTitlePlan.nextState,
            draft: marginEditedDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .chapterStart
        )
        if case .resliceOnly = inFlightTitleReslice.action {
            // Expected
        } else {
            XCTFail("Expected .resliceOnly when editing topMargin in .chapterStart, got \(inFlightTitleReslice.action)")
        }
        XCTAssertTrue(inFlightTitleReslice.nextState.isPartial)
        XCTAssertLessThan(inFlightTitleReslice.nextState.maxSlicedUTF16Offset, targetOffset)

        let raceProbeToFooter = ReaderLivePreviewInvalidationPlanner.plan(
            previous: inFlightTitleReslice.nextState,
            draft: marginEditedDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .readingAnchor
        )
        switch raceProbeToFooter.action {
        case .resliceOnly, .fullRebuild:
            break
        case .overlayOnly:
            XCTFail("Race regression: returning to .readingAnchor while chapter-start reslice is in flight must not be treated as .overlayOnly")
        }

        // 6. Verify completion-time coverage guard & reslice lands on the page containing targetOffset (not page 0).
        let partialStartOutput = try XCTUnwrap(
            MTSKReaderTypesettingPipeline.renderPreview(
                text: longBody,
                chapterTitle: "第七章 山雨欲来",
                config: makeConfig(for: fontEditedDraft),
                targetUTF16Offset: targetOffset,
                prioritizeChapterStart: true,
                shouldCancel: { false }
            )
        )
        XCTAssertTrue(partialStartOutput.isPartial)
        XCTAssertFalse(partialStartOutput.coversUTF16Offset(targetOffset))

        let committedPartialState = ReaderLivePreviewRenderState(
            textKey: inFlightTitleRebuild.nextState.textKey,
            geometryKey: inFlightTitleRebuild.nextState.geometryKey,
            viewportLayout: partialStartOutput.viewportLayout,
            isPartial: partialStartOutput.isPartial,
            maxSlicedUTF16Offset: partialStartOutput.maxSlicedUTF16Offset
        )
        let followUpPlan = ReaderLivePreviewInvalidationPlanner.plan(
            previous: committedPartialState,
            draft: fontEditedDraft,
            context: context,
            referenceSize: referenceSize,
            focusMode: .readingAnchor
        )
        if case .resliceOnly = followUpPlan.action {
            // Expected: reuses cached NSAttributedString to slice to targetOffset
        } else {
            XCTFail("Expected .resliceOnly follow-up when partial page-0 output does not cover targetOffset, got \(followUpPlan.action)")
        }

        let reslicedOutput = try XCTUnwrap(
            MTSKReaderTypesettingPipeline.renderPreview(
                text: longBody,
                chapterTitle: "第七章 山雨欲来",
                config: makeConfig(for: fontEditedDraft),
                targetUTF16Offset: targetOffset,
                prioritizeChapterStart: false,
                cachedAttributedString: partialStartOutput.attributedString,
                shouldCancel: { false }
            )
        )
        XCTAssertTrue(reslicedOutput.coversUTF16Offset(targetOffset))
        let resolvedPageIndex = MTSKReaderTypesettingPipeline.pageIndex(
            forUTF16Offset: targetOffset,
            in: reslicedOutput.pageModels
        )
        XCTAssertGreaterThan(resolvedPageIndex, 0)
        XCTAssertTrue(
            NSLocationInRange(targetOffset, reslicedOutput.pageModels[resolvedPageIndex].sourceUTF16Range),
            "Final rendered page UTF-16 range must contain mid-chapter targetOffset"
        )
    }

    func testLegacyGlobalAndBookProfileFirstLoadPersistsMigrationIndependentlyOfLaterDefaultChanges() throws {
        // Seed initial legacy default settings before migrating old 23-field profiles.
        defaults.set(15.0, forKey: "reader.header.fontSize")
        defaults.set(2.0, forKey: "reader.header.fontWeight")
        defaults.set(true, forKey: "tr_showTime")
        defaults.set(false, forKey: "tr_showCpTitle")
        defaults.set(13.0, forKey: "reader.footer.fontSize")
        defaults.set(1, forKey: "reader.typography.titleAlignment")
        defaults.set(ReaderTypesetStyle.refined.rawValue, forKey: "reader.typeset.style")

        let legacy23LayoutJSON = """
        {
          "fontName": "",
          "fontSize": 22,
          "layoutPresetID": "default1",
          "alignmentRaw": 3,
          "lineSpacing": 10,
          "horizontalPadding": 20,
          "verticalPadding": 0,
          "topMargin": 8,
          "bottomMargin": 8,
          "widgetLeft": 14,
          "widgetRight": 18,
          "widgetBottom": 13,
          "widgetTitleLeft": 30,
          "widgetTitleTop": 20,
          "headIndentCharacters": 2,
          "fontWeight": 0,
          "wordSpacing": 0,
          "paragraphSpacing": 14,
          "titleWordSpacing": 0,
          "titleLineSpacing": 10,
          "titleParagraphSpacing": 14,
          "titleFontWeight": 3,
          "titleFontSizeOffset": 1
        }
        """
        let legacyGlobalJSON = """
        {
          "enabled": true,
          "mode": "day",
          "day": { "themeIndex": 1, "layout": \(legacy23LayoutJSON) },
          "night": { "themeIndex": 11, "layout": \(legacy23LayoutJSON) }
        }
        """
        let legacyBookJSON = """
        {
          "enabled": true,
          "mode": "day",
          "day": { "themeIndex": 2, "layout": \(legacy23LayoutJSON) },
          "night": { "themeIndex": 12, "layout": \(legacy23LayoutJSON) }
        }
        """

        let globalKey = ReaderPreferencesStore.globalAppearanceStorageKey
        let bookKey = ReaderPreferencesStore.bookAppearanceStoragePrefix + "book-legacy-persist"
        defaults.set(legacyGlobalJSON, forKey: globalKey)
        defaults.set(Data(legacyBookJSON.utf8), forKey: bookKey)

        // 1. Pure read-only decode detects backfill needed and does NOT mutate defaults.
        let readOnlyGlobal1 = try XCTUnwrap(
            ReaderPreferencesStore.decodeAppearanceProfileWithMigrationInfo(defaults: defaults, key: globalKey)
        )
        XCTAssertTrue(readOnlyGlobal1.didBackfillLegacyFields)
        let readOnlyGlobal2 = try XCTUnwrap(
            ReaderPreferencesStore.decodeAppearanceProfileWithMigrationInfo(defaults: defaults, key: globalKey)
        )
        XCTAssertTrue(readOnlyGlobal2.didBackfillLegacyFields)

        // 2. Live ReaderPreferencesStore load + bindBookAppearance migrates & persists once.
        let firstStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        firstStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-legacy-persist", systemIsDark: false))
        XCTAssertEqual(firstStore.headerFontSize, 15)
        XCTAssertEqual(firstStore.headerFontWeight, 2)
        XCTAssertTrue(firstStore.showTime)
        XCTAssertFalse(firstStore.showChapterTitle)
        XCTAssertEqual(firstStore.footerFontSize, 13)
        XCTAssertEqual(firstStore.titleAlignmentRaw, 1)
        XCTAssertEqual(firstStore.typesetStyle, .refined)

        let postLoadGlobal = try XCTUnwrap(
            ReaderPreferencesStore.decodeAppearanceProfileWithMigrationInfo(defaults: defaults, key: globalKey)
        )
        XCTAssertFalse(postLoadGlobal.didBackfillLegacyFields)
        let postLoadBook = try XCTUnwrap(
            ReaderPreferencesStore.decodeAppearanceProfileWithMigrationInfo(defaults: defaults, key: bookKey)
        )
        XCTAssertFalse(postLoadBook.didBackfillLegacyFields)

        // 3. Mutate default settings AFTER migration; neither migrated global nor migrated book profile should drift.
        defaults.set(22.0, forKey: "reader.header.fontSize")
        defaults.set(0.0, forKey: "reader.header.fontWeight")
        defaults.set(false, forKey: "tr_showTime")
        defaults.set(true, forKey: "tr_showCpTitle")
        defaults.set(19.0, forKey: "reader.footer.fontSize")
        defaults.set(0, forKey: "reader.typography.titleAlignment")
        defaults.set(ReaderTypesetStyle.classic.rawValue, forKey: "reader.typeset.style")

        let reloadedStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        // Unbound standard defaults reflect the new default values.
        XCTAssertEqual(reloadedStore.headerFontSize, 22)
        XCTAssertFalse(reloadedStore.showTime)
        XCTAssertTrue(reloadedStore.showChapterTitle)

        // Migrated per-book profile stays completely independent of later default changes.
        reloadedStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-legacy-persist", systemIsDark: false))
        XCTAssertEqual(reloadedStore.headerFontSize, 15)
        XCTAssertEqual(reloadedStore.headerFontWeight, 2)
        XCTAssertTrue(reloadedStore.showTime)
        XCTAssertFalse(reloadedStore.showChapterTitle)
        XCTAssertEqual(reloadedStore.footerFontSize, 13)
        XCTAssertEqual(reloadedStore.titleAlignmentRaw, 1)
        XCTAssertEqual(reloadedStore.titleTopSpacing, 0)
        XCTAssertEqual(reloadedStore.titleBottomSpacing, 14)
        XCTAssertEqual(reloadedStore.typesetStyle, .refined)

        // Migrated global day/night profile also stays completely independent of later default changes.
        reloadedStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-unconfigured", systemIsDark: false))
        XCTAssertEqual(reloadedStore.headerFontSize, 15)
        XCTAssertEqual(reloadedStore.headerFontWeight, 2)
        XCTAssertTrue(reloadedStore.showTime)
        XCTAssertFalse(reloadedStore.showChapterTitle)
        XCTAssertEqual(reloadedStore.footerFontSize, 13)
        XCTAssertEqual(reloadedStore.titleAlignmentRaw, 1)
        XCTAssertEqual(reloadedStore.titleTopSpacing, 0)
        XCTAssertEqual(reloadedStore.titleBottomSpacing, 14)
        XCTAssertEqual(reloadedStore.typesetStyle, .refined)
    }
}
