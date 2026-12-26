import Combine
import CoreText
import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import mtsk

@MainActor
final class ReaderGlobalAppearanceTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var libraryDir: URL!
    private var library: ReaderAppearanceLibrary!

    override func setUp() {
        super.setUp()
        suiteName = "ReaderGlobalAppearanceTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        libraryDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderGlobalAppearanceTests-\(UUID().uuidString)", isDirectory: true)
        library = ReaderAppearanceLibrary(directory: libraryDir, defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: libraryDir)
        library = nil
        libraryDir = nil
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testGlobalSchemeAppliesToAllBooksAndRestoresDefaultsWhenDisabled() async throws {
        let storeA = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        storeA.fontSize = 19
        storeA.lineSpacing = 9
        storeA.themeIndex = 3
        storeA.setAutoDarkMode(false, systemIsDark: false)
        storeA.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: false))
        XCTAssertEqual(storeA.appearanceSchemeSummary, "默认")
        XCTAssertEqual(storeA.activeEditingScopeLabel, "默认设置")

        let rawDraft = try await storeA.editBookAppearance(using: library)
        var draft = try XCTUnwrap(rawDraft)
        XCTAssertEqual(draft.initialTab, .global)
        draft.globalProfile.enabled = true
        draft.globalProfile.mode = .system
        draft.globalProfile.day.themeIndex = 4
        draft.globalProfile.day.layout.fontSize = 24
        draft.globalProfile.night.themeIndex = 11
        draft.globalProfile.night.layout.fontSize = 28
        try await storeA.saveBookAppearance(draft)

        XCTAssertTrue(storeA.isGlobalAppearanceEnabled)
        XCTAssertFalse(storeA.isPerBookAppearanceEnabled)
        XCTAssertEqual(storeA.appearanceSchemeSummary, "全局方案")
        XCTAssertEqual(storeA.activeEditingScopeLabel, "全局方案")
        XCTAssertEqual(storeA.fontSize, 24)
        XCTAssertEqual(storeA.themeIndex, 4)

        // Saving global scheme must not overwrite standard defaults in UserDefaults.
        XCTAssertEqual(defaults.object(forKey: "tr_fontSize") as? Double, 19)
        XCTAssertEqual(defaults.integer(forKey: "reader.theme.index"), 3)
        XCTAssertFalse(defaults.bool(forKey: "tr_autoDarkModel"))

        // Another book in dark system appearance receives the global night background with unified day layout.
        let storeB = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        storeB.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-b", systemIsDark: true))
        XCTAssertTrue(storeB.isGlobalAppearanceEnabled)
        XCTAssertEqual(storeB.activeEditingScopeLabel, "全局方案")
        XCTAssertEqual(storeB.fontSize, 24)
        XCTAssertEqual(storeB.themeIndex, 11)

        // Disabling global scheme restores original default settings cleanly.
        let rawDisable = try await storeA.editBookAppearance(using: library)
        var disableDraft = try XCTUnwrap(rawDisable)
        disableDraft.globalProfile.enabled = false
        try await storeA.saveBookAppearance(disableDraft)

        XCTAssertFalse(storeA.isGlobalAppearanceEnabled)
        XCTAssertEqual(storeA.appearanceSchemeSummary, "默认")
        XCTAssertEqual(storeA.fontSize, 19)
        XCTAssertEqual(storeA.lineSpacing, 9)
        XCTAssertEqual(storeA.themeIndex, 3)
        XCTAssertFalse(storeA.autoDarkMode)

        XCTAssertFalse(storeB.isGlobalAppearanceEnabled)
        XCTAssertEqual(storeB.fontSize, 19)
        XCTAssertEqual(storeB.themeIndex, 3)
    }

    func testPerBookOverrideTakesPrecedenceWithoutAffectingOtherBooks() async throws {
        let storeA = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        storeA.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: false))

        let rawDraft = try await storeA.editBookAppearance(using: library)
        var draft = try XCTUnwrap(rawDraft)
        draft.globalProfile.enabled = true
        draft.globalProfile.mode = .day
        draft.globalProfile.day.layout.fontSize = 22
        draft.bookProfile.enabled = true
        draft.bookProfile.mode = .day
        draft.bookProfile.day.layout.fontSize = 30
        try await storeA.saveBookAppearance(draft)

        XCTAssertTrue(storeA.isPerBookAppearanceEnabled)
        XCTAssertEqual(storeA.appearanceSchemeSummary, "仅本书")
        XCTAssertEqual(storeA.activeEditingScopeLabel, "仅本书方案")
        XCTAssertEqual(storeA.fontSize, 30)

        // Editing per-book layout does not mutate global scheme.
        storeA.fontSize = 32
        XCTAssertEqual(storeA.fontSize, 32)

        let storeB = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        storeB.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-b", systemIsDark: false))
        XCTAssertTrue(storeB.isGlobalAppearanceEnabled)
        XCTAssertFalse(storeB.isPerBookAppearanceEnabled)
        XCTAssertEqual(storeB.fontSize, 22)

        // Disabling per-book override on book A falls back cleanly to the global scheme.
        let rawDraft2 = try await storeA.editBookAppearance(using: library)
        var draft2 = try XCTUnwrap(rawDraft2)
        XCTAssertEqual(draft2.initialTab, .book)
        draft2.bookProfile.enabled = false
        try await storeA.saveBookAppearance(draft2)

        XCTAssertFalse(storeA.isPerBookAppearanceEnabled)
        XCTAssertTrue(storeA.isGlobalAppearanceEnabled)
        XCTAssertEqual(storeA.fontSize, 22)
    }

    func testNewGlobalSchemeReadsLatestPersistedDefaultsInsteadOfStaleMemoryCache() async throws {
        // Simulate ReaderSettingsPage holding a long-lived ReaderPreferencesStore
        // while @AppStorage updates UserDefaults directly.
        let settingsStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertEqual(settingsStore.fontSize, 20)

        defaults.set(27.0, forKey: "tr_fontSize")
        defaults.set(15.0, forKey: "reader.line.spacing")
        defaults.set(22.0, forKey: "reader.typography.paragraphSpacing")
        defaults.set(0.0, forKey: "reader.typography.headIndentCharacters")
        defaults.set(0, forKey: "reader.alignment")
        defaults.set("PingFangSC-Regular", forKey: "tr_fontName")
        defaults.set(5, forKey: "reader.theme.index")

        let draft = try await settingsStore.editGlobalAppearance(using: library, systemIsDark: false)
        XCTAssertEqual(draft.globalProfile.day.layout.fontSize, 27)
        XCTAssertEqual(draft.globalProfile.day.layout.lineSpacing, 15)
        XCTAssertEqual(draft.globalProfile.day.layout.paragraphSpacing, 22)
        XCTAssertEqual(draft.globalProfile.day.layout.headIndentCharacters, 0)
        XCTAssertEqual(draft.globalProfile.day.layout.alignmentRaw, 0)
        XCTAssertEqual(draft.globalProfile.day.layout.fontName, "PingFangSC-Regular")
        XCTAssertEqual(draft.globalProfile.day.themeIndex, 5)
        XCTAssertEqual(draft.globalProfile.night.layout.fontSize, 27)
    }

    func testAutoDarkModeDefaultsToEnabledAndRespectsExplicitOptOut() {
        let freshStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertTrue(freshStore.autoDarkMode)
        XCTAssertTrue(freshStore.globalOrStandardAutoDarkMode)
        // 默认值不依赖落盘：同步最新 UserDefaults 后仍保持开启，也不会凭空写入键值。
        freshStore.syncStandardPreferencesFromDefaults()
        XCTAssertTrue(freshStore.autoDarkMode)
        XCTAssertNil(defaults.object(forKey: "tr_autoDarkModel"))

        // 用户显式关闭后落盘 false，重新创建与再次同步都以用户选择为准。
        freshStore.setAutoDarkMode(false, systemIsDark: false)
        XCTAssertFalse(freshStore.autoDarkMode)
        XCTAssertEqual(defaults.object(forKey: "tr_autoDarkModel") as? Bool, false)

        let reloaded = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertFalse(reloaded.autoDarkMode)
        reloaded.syncStandardPreferencesFromDefaults()
        XCTAssertFalse(reloaded.autoDarkMode)

        reloaded.setAutoDarkMode(true, systemIsDark: false)
        XCTAssertTrue(reloaded.autoDarkMode)
        XCTAssertEqual(defaults.object(forKey: "tr_autoDarkModel") as? Bool, true)
    }

    func testAutoDarkModeUnifiedControlDoesNotCrossOverwriteLayers() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.setAutoDarkMode(true, systemIsDark: false)
        XCTAssertTrue(defaults.bool(forKey: "tr_autoDarkModel"))

        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-auto", systemIsDark: false))

        // Enable global scheme in fixed day mode: standardAutoDarkMode must remain true.
        let rawDraft = try await store.editBookAppearance(using: library)
        var draft = try XCTUnwrap(rawDraft)
        draft.globalProfile.enabled = true
        draft.globalProfile.mode = .day
        try await store.saveBookAppearance(draft)

        XCTAssertFalse(store.autoDarkMode)
        XCTAssertFalse(store.globalOrStandardAutoDarkMode)
        XCTAssertTrue(defaults.bool(forKey: "tr_autoDarkModel"))

        // Toggling autoDarkMode while global scheme is active flips global mode to .system.
        store.setAutoDarkMode(true, systemIsDark: false)
        XCTAssertTrue(store.autoDarkMode)
        XCTAssertTrue(store.globalOrStandardAutoDarkMode)

        // Toggling globalOrStandardAutoDarkMode off updates global mode without touching standard default.
        store.setGlobalOrStandardAutoDarkMode(false, systemIsDark: true)
        XCTAssertFalse(store.autoDarkMode)
        XCTAssertTrue(defaults.bool(forKey: "tr_autoDarkModel"))

        // Enable per-book scheme in .system mode: global stays non-system, standard stays true.
        let rawBookDraft = try await store.editBookAppearance(using: library)
        var bookDraft = try XCTUnwrap(rawBookDraft)
        bookDraft.bookProfile.enabled = true
        bookDraft.bookProfile.mode = .system
        try await store.saveBookAppearance(bookDraft)

        XCTAssertTrue(store.autoDarkMode)
        XCTAssertFalse(store.globalOrStandardAutoDarkMode)

        // Turning off autoDarkMode on per-book scheme only updates per-book mode.
        store.setAutoDarkMode(false, systemIsDark: false)
        XCTAssertFalse(store.autoDarkMode)
        XCTAssertTrue(defaults.bool(forKey: "tr_autoDarkModel"))

        // Disable both per-book and global schemes -> restores standardAutoDarkMode (true).
        let rawDisable = try await store.editBookAppearance(using: library)
        var disableDraft = try XCTUnwrap(rawDisable)
        disableDraft.bookProfile.enabled = false
        disableDraft.globalProfile.enabled = false
        try await store.saveBookAppearance(disableDraft)

        XCTAssertTrue(store.autoDarkMode)
        XCTAssertTrue(store.globalOrStandardAutoDarkMode)
    }

    func testUnboundOriginalPDFOrEPUBScopeIsIsolatedFromGlobalNovelScheme() async throws {
        let novelStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        novelStore.themeIndex = 0
        novelStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "novel-1", systemIsDark: false))

        let rawDraft = try await novelStore.editBookAppearance(using: library)
        var draft = try XCTUnwrap(rawDraft)
        draft.globalProfile.enabled = true
        draft.globalProfile.mode = .day
        draft.globalProfile.day.themeIndex = 4
        draft.globalProfile.night.themeIndex = 11
        draft.globalProfile.day.layout.fontSize = 25
        try await novelStore.saveBookAppearance(draft)

        // Simulate PDF original or EPUB original where bindBookAppearance(to: nil) is used.
        let originalReaderStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        originalReaderStore.bindBookAppearance(to: nil)

        XCTAssertFalse(originalReaderStore.isGlobalAppearanceEnabled)
        XCTAssertFalse(originalReaderStore.isBookAppearanceEnabled)
        XCTAssertNil(originalReaderStore.bookAppearanceIsDark)
        XCTAssertFalse(originalReaderStore.toggleBookAppearance())

        // Changing theme or dark mode on original PDF/EPUB must not mutate the global novel scheme.
        originalReaderStore.themeIndex = 11
        XCTAssertEqual(novelStore.themeIndex, 4)
        XCTAssertEqual(novelStore.fontSize, 25)
        XCTAssertEqual(novelStore.bookAppearanceIsDark, false)
    }

    func testGlobalAppearanceAndTitleSpacingBackupRoundTrip() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.titleTopSpacing = -45
        store.titleBottomSpacing = 128
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-backup", systemIsDark: false))

        let rawDraft = try await store.editBookAppearance(using: library)
        var draft = try XCTUnwrap(rawDraft)
        draft.globalProfile.enabled = true
        draft.globalProfile.mode = .system
        draft.globalProfile.day.themeIndex = 5
        draft.globalProfile.day.layout.fontSize = 23
        draft.globalProfile.night.themeIndex = 11
        draft.globalProfile.night.layout.fontSize = 26
        try await store.saveBookAppearance(draft)

        let records = try MeViewModel.collectBackupSettings(userDefaults: defaults)
        XCTAssertTrue(records.contains(where: { $0.key == ReaderPreferencesStore.globalAppearanceStorageKey && $0.kind == .string }))
        XCTAssertTrue(records.contains(where: { $0.key == "reader.typography.titleTopSpacing" && $0.kind == .double }))
        XCTAssertTrue(records.contains(where: { $0.key == "reader.typography.titleBottomSpacing" && $0.kind == .double }))
        XCTAssertFalse(records.contains(where: { $0.key == "reader.typography.titleParagraphSpacing" }))

        let encoded = try JSONEncoder().encode(records)
        let restoredSuite = "ReaderGlobalAppearanceTests.restored.\(UUID().uuidString)"
        let restoredDefaults = UserDefaults(suiteName: restoredSuite)!
        defer { restoredDefaults.removePersistentDomain(forName: restoredSuite) }

        let decoded = try JSONDecoder().decode([BackupSettingRecord].self, from: encoded)
        let validated = try BackupPackage.validatedSettings(decoded)
        try MeViewModel.applyBackupSettings(validated, userDefaults: restoredDefaults)

        let restoredStore = ReaderPreferencesStore(defaults: restoredDefaults, premiumGate: nil)
        XCTAssertTrue(restoredStore.hasEnabledGlobalAppearance)
        XCTAssertEqual(restoredStore.titleTopSpacing, -45)
        XCTAssertEqual(restoredStore.titleBottomSpacing, 128)

        restoredStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-after-restore", systemIsDark: true))
        XCTAssertTrue(restoredStore.isGlobalAppearanceEnabled)
        XCTAssertEqual(restoredStore.themeIndex, 11)
        XCTAssertEqual(restoredStore.fontSize, 23)

        // Legacy backup with only reader.typography.titleParagraphSpacing migrates cleanly to titleBottomSpacing (top defaults to 0).
        let legacySuite = "ReaderGlobalAppearanceTests.legacyBackup.\(UUID().uuidString)"
        let legacyDefaults = UserDefaults(suiteName: legacySuite)!
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        try MeViewModel.applyBackupSettings(
            [BackupSettingRecord(key: "reader.typography.titleParagraphSpacing", kind: .double, value: "64")],
            userDefaults: legacyDefaults
        )
        let legacyStore = ReaderPreferencesStore(defaults: legacyDefaults, premiumGate: nil)
        XCTAssertEqual(legacyStore.titleTopSpacing, 0)
        XCTAssertEqual(legacyStore.titleBottomSpacing, 64)
        XCTAssertNil(legacyDefaults.object(forKey: "reader.typography.titleParagraphSpacing"))
    }

    func testDayAndNightShareUnifiedLayoutUsingDayAsCanonical() throws {
        var dayLayout = ReaderLayoutPreferences(snapshot: ReaderLayoutSnapshot(), fontName: "", layoutPresetID: "default1")
        dayLayout.fontSize = 22
        dayLayout.lineSpacing = 10
        var nightLayout = ReaderLayoutPreferences(snapshot: ReaderLayoutSnapshot(), fontName: "", layoutPresetID: "default1")
        nightLayout.fontSize = 30
        nightLayout.lineSpacing = 16

        let diverged = ReaderBookAppearanceProfile(
            enabled: true,
            mode: .system,
            day: .init(themeIndex: 4, layout: dayLayout),
            night: .init(themeIndex: 11, layout: nightLayout)
        )
        let encoded = try JSONEncoder().encode(diverged)
        defaults.set(String(data: encoded, encoding: .utf8), forKey: ReaderPreferencesStore.globalAppearanceStorageKey)
        defaults.set(encoded, forKey: ReaderPreferencesStore.bookAppearanceStoragePrefix + "book-legacy")

        // Global scheme unifies night layout to day layout while preserving distinct backgrounds.
        let globalStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        globalStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-global", systemIsDark: false))
        XCTAssertEqual(globalStore.themeIndex, 4)
        XCTAssertEqual(globalStore.fontSize, 22)
        XCTAssertEqual(globalStore.lineSpacing, 10)

        globalStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-global", systemIsDark: true))
        XCTAssertEqual(globalStore.themeIndex, 11)
        XCTAssertEqual(globalStore.fontSize, 22)
        XCTAssertEqual(globalStore.lineSpacing, 10)

        // Modifying typography in night mode also updates day mode.
        globalStore.fontSize = 25
        globalStore.lineSpacing = 12
        globalStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-global", systemIsDark: false))
        XCTAssertEqual(globalStore.themeIndex, 4)
        XCTAssertEqual(globalStore.fontSize, 25)
        XCTAssertEqual(globalStore.lineSpacing, 12)

        // Modifying typography in day mode stays identical in night mode.
        globalStore.fontSize = 27
        globalStore.lineSpacing = 14
        globalStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-global", systemIsDark: true))
        XCTAssertEqual(globalStore.themeIndex, 11)
        XCTAssertEqual(globalStore.fontSize, 27)
        XCTAssertEqual(globalStore.lineSpacing, 14)

        // Per-book legacy scheme also unifies night layout to day layout while keeping distinct backgrounds.
        let bookStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        bookStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-legacy", systemIsDark: true))
        XCTAssertEqual(bookStore.themeIndex, 11)
        XCTAssertEqual(bookStore.fontSize, 22)
        XCTAssertEqual(bookStore.lineSpacing, 10)
    }

    func testSingleSidedNightLayoutGlobalAppearanceDecodes() throws {
        let nightOnlyJSON = """
        {
          "enabled": true,
          "mode": "system",
          "day": { "themeIndex": 12 },
          "night": { "themeIndex": 11, "layout": { "fontSize": 21, "lineSpacing": 10 } }
        }
        """
        let decoded = try JSONDecoder().decode(ReaderBookAppearanceProfile.self, from: Data(nightOnlyJSON.utf8))
        XCTAssertEqual(decoded.day.layout.fontSize, 21)
        XCTAssertEqual(decoded.night.layout.fontSize, 21)
    }

    func testLegacyDivergedDayNightLayoutUpgradeAndRollbackPreservesNightLayout() throws {
        var dayLayout = ReaderLayoutPreferences(snapshot: ReaderLayoutSnapshot(), fontName: "", layoutPresetID: "default1")
        dayLayout.fontSize = 18
        var nightLayout = ReaderLayoutPreferences(snapshot: ReaderLayoutSnapshot(), fontName: "", layoutPresetID: "default1")
        nightLayout.fontSize = 24

        let legacyProfile = ReaderBookAppearanceProfile(
            enabled: true,
            mode: .system,
            day: .init(themeIndex: 4, layout: dayLayout),
            night: .init(themeIndex: 11, layout: nightLayout)
        )
        let encoded = try JSONEncoder().encode(legacyProfile)
        let encodedJSON = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        defaults.set(encodedJSON, forKey: ReaderPreferencesStore.globalAppearanceStorageKey)
        defaults.set(encoded, forKey: ReaderPreferencesStore.bookAppearanceStoragePrefix + "book-18-24")

        // 1. Upgrade: loading and reading in both day and night applies unified day layout (18) at runtime.
        let globalStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        globalStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-global", systemIsDark: false))
        XCTAssertEqual(globalStore.fontSize, 18)
        XCTAssertEqual(globalStore.themeIndex, 4)

        globalStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-global", systemIsDark: true))
        XCTAssertEqual(globalStore.fontSize, 18)
        XCTAssertEqual(globalStore.themeIndex, 11)

        // Switching mode without editing typography must not clobber persisted night.layout (24).
        XCTAssertTrue(globalStore.toggleBookAppearance())
        XCTAssertEqual(globalStore.fontSize, 18)

        let bookStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        bookStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-18-24", systemIsDark: true))
        XCTAssertEqual(bookStore.fontSize, 18)
        XCTAssertEqual(bookStore.themeIndex, 11)

        // 2. Rollback simulation: persisted UserDefaults still retain day=18 / night=24 for pre-unification code.
        let storedGlobalJSON = try XCTUnwrap(defaults.string(forKey: ReaderPreferencesStore.globalAppearanceStorageKey))
        let rolledBackGlobal = try JSONDecoder().decode(ReaderBookAppearanceProfile.self, from: Data(storedGlobalJSON.utf8))
        XCTAssertEqual(rolledBackGlobal.day.layout.fontSize, 18)
        XCTAssertEqual(rolledBackGlobal.night.layout.fontSize, 24)

        let storedBookData = try XCTUnwrap(defaults.data(forKey: ReaderPreferencesStore.bookAppearanceStoragePrefix + "book-18-24"))
        let rolledBackBook = try JSONDecoder().decode(ReaderBookAppearanceProfile.self, from: storedBookData)
        XCTAssertEqual(rolledBackBook.day.layout.fontSize, 18)
        XCTAssertEqual(rolledBackBook.night.layout.fontSize, 24)

        // 3. Explicit typography edit unifies both sides when persisted.
        globalStore.fontSize = 20
        let updatedGlobalJSON = try XCTUnwrap(defaults.string(forKey: ReaderPreferencesStore.globalAppearanceStorageKey))
        let updatedGlobal = try JSONDecoder().decode(ReaderBookAppearanceProfile.self, from: Data(updatedGlobalJSON.utf8))
        XCTAssertEqual(updatedGlobal.day.layout.fontSize, 20)
        XCTAssertEqual(updatedGlobal.night.layout.fontSize, 20)
    }

    func testCustomThemeDeletionReferenceScanAndCleanup() async throws {
        let customDay = try await library.addTheme(
            title: "晨雾米纸",
            imageData: nil,
            background: "F4EFE4",
            text: "222222",
            secondary: "666666"
        )
        let unusedTheme = try await library.addTheme(
            title: "未引用纯色",
            imageData: nil,
            background: "EEF2F5",
            text: "222222",
            secondary: "666666"
        )

        // Unreferenced custom theme can be deleted directly.
        XCTAssertFalse(library.themeReferences(for: unusedTheme).isReferenced)
        try library.deleteTheme(unusedTheme, selectedIndex: 0)
        XCTAssertFalse(library.themes.contains(where: { $0.id == unusedTheme.id }))

        // Reference customDay in default theme, global day scheme, and a per-book day scheme.
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.themeIndex = customDay.storageIndex
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-ref", systemIsDark: false))

        let rawDraft = try await store.editBookAppearance(using: library)
        var draft = try XCTUnwrap(rawDraft)
        draft.globalProfile.enabled = true
        draft.globalProfile.day.themeIndex = customDay.storageIndex
        draft.bookProfile.enabled = true
        draft.bookProfile.day.themeIndex = customDay.storageIndex
        try await store.saveBookAppearance(draft)

        let report = library.themeReferences(for: customDay, selectedIndex: store.themeIndex)
        XCTAssertTrue(report.isReferenced)
        XCTAssertTrue(report.usesDefaultTheme)
        XCTAssertTrue(report.usesGlobalDay)
        XCTAssertFalse(report.usesGlobalNight)
        XCTAssertEqual(report.bookDayIDs, ["book-ref"])
        XCTAssertTrue(report.bookNightIDs.isEmpty)
        let descriptions = report.referenceDescriptions()
        XCTAssertTrue(descriptions.contains("默认背景"))
        XCTAssertTrue(descriptions.contains("全局白天方案"))
        XCTAssertTrue(descriptions.contains(where: { $0.contains("单书白天方案") && $0.contains("1 本书") }))

        // Direct deleteTheme rejects referenced themes.
        XCTAssertThrowsError(try library.deleteTheme(customDay, selectedIndex: store.themeIndex))
        XCTAssertTrue(library.themes.contains(where: { $0.id == customDay.id }))

        // Confirmed cleanup resets default/global/per-book references to fallback day theme and removes the theme.
        let cleared = try library.deleteThemeClearingReferences(customDay)
        XCTAssertEqual(cleared, report)
        XCTAssertFalse(library.themes.contains(where: { $0.id == customDay.id }))
        XCTAssertEqual(defaults.integer(forKey: ReaderPreferencesStore.themeIndexStorageKey), ReaderAppearanceLibrary.defaultDayFallbackThemeIndex)

        let updatedGlobal = try XCTUnwrap(
            ReaderPreferencesStore.decodeAppearanceProfile(defaults: defaults, key: ReaderPreferencesStore.globalAppearanceStorageKey)
        )
        XCTAssertEqual(updatedGlobal.day.themeIndex, ReaderAppearanceLibrary.defaultDayFallbackThemeIndex)

        let updatedBook = try XCTUnwrap(
            ReaderPreferencesStore.decodeAppearanceProfile(defaults: defaults, key: ReaderPreferencesStore.bookAppearanceStoragePrefix + "book-ref")
        )
        XCTAssertEqual(updatedBook.day.themeIndex, ReaderAppearanceLibrary.defaultDayFallbackThemeIndex)
        XCTAssertEqual(store.themeIndex, ReaderAppearanceLibrary.defaultDayFallbackThemeIndex)
    }

    func testTitleSpacingLimitsAndPaginationProtection() {
        XCTAssertEqual(ReaderTypographyLimits.defaultTitleTopSpacing, 0)
        XCTAssertEqual(ReaderTypographyLimits.defaultTitleBottomSpacing, 14)
        XCTAssertEqual(ReaderTypographyLimits.titleSpacingStep, 1)
        XCTAssertEqual(ReaderTypographyLimits.titleSpacingSlider, 0...100)
        XCTAssertEqual(ReaderTypographyLimits.titleSpacingInput, 0...300)
        XCTAssertEqual(ReaderTypographyLimits.titleTopSpacingInput, -120...300)

        var zeroSafePrefs = ReaderLayoutPreferences(snapshot: ReaderLayoutSnapshot(), fontName: "", layoutPresetID: "default1")
        zeroSafePrefs.showChapterTitle = false
        zeroSafePrefs.pageInfoBars.headerLeading = []
        let dynamicIslandRanges = ReaderViewportLayout.effectiveTitleTopSpacingRanges(
            for: zeroSafePrefs,
            viewportSize: CGSize(width: 393, height: 852),
            safeAreaInsets: UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0),
            isScroll: false
        )
        XCTAssertEqual(dynamicIslandRanges.step, -67...100)
        XCTAssertEqual(dynamicIslandRanges.input, -67...300)

        var protectedPrefs = zeroSafePrefs
        protectedPrefs.showChapterTitle = true
        protectedPrefs.pageInfoBars.headerLeading = [.chapterTitle]
        let protectedRange = ReaderViewportLayout.effectiveTitleTopSpacingRanges(
            for: protectedPrefs, viewportSize: CGSize(width: 393, height: 852),
            safeAreaInsets: UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0), isScroll: false
        )
        // 页眉可见时，章首大标题最多上移「页眉与正文基础留白 - 4pt」（至少保留 4pt 间距）。
        XCTAssertEqual(
            protectedRange.input.lowerBound,
            -Double(ReaderPageLayout.titleToBodySpacing - 4),
            accuracy: 0.001
        )

        var decoupledPrefs = zeroSafePrefs
        decoupledPrefs.topMargin = 55
        decoupledPrefs.showChapterTitle = false
        let decoupledRanges = ReaderViewportLayout.effectiveTitleTopSpacingRanges(
            for: decoupledPrefs,
            viewportSize: CGSize(width: 393, height: 852),
            safeAreaInsets: UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0),
            isScroll: false
        )
        XCTAssertEqual(decoupledRanges.step, -67...100)
        XCTAssertEqual(decoupledRanges.input, -67...300)

        var flatPrefs = zeroSafePrefs
        flatPrefs.showChapterTitle = false
        let zeroSafeRanges = ReaderViewportLayout.effectiveTitleTopSpacingRanges(
            for: flatPrefs,
            viewportSize: CGSize(width: 393, height: 852),
            safeAreaInsets: .zero,
            isScroll: false
        )
        XCTAssertEqual(zeroSafeRanges.step, -8...100)
        XCTAssertEqual(zeroSafeRanges.input, -8...300)

        let scrollRanges = ReaderViewportLayout.effectiveTitleTopSpacingRanges(
            for: zeroSafePrefs,
            viewportSize: CGSize(width: 393, height: 852),
            safeAreaInsets: UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0),
            isScroll: true
        )
        XCTAssertEqual(scrollRanges.step, 0...100)
        XCTAssertEqual(scrollRanges.input, 0...300)

        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertEqual(store.titleTopSpacing, 0)
        XCTAssertEqual(store.titleBottomSpacing, 14)

        store.titleTopSpacing = 120
        store.titleBottomSpacing = 240
        XCTAssertEqual(store.titleTopSpacing, 120)
        XCTAssertEqual(store.titleBottomSpacing, 240)

        store.titleTopSpacing = 999
        store.titleBottomSpacing = 999
        XCTAssertEqual(store.titleTopSpacing, 300)
        XCTAssertEqual(store.titleBottomSpacing, 300)

        store.titleTopSpacing = -50
        store.titleBottomSpacing = -50
        XCTAssertEqual(store.titleTopSpacing, -50)
        XCTAssertEqual(store.titleBottomSpacing, 0)

        store.titleTopSpacing = -999
        XCTAssertEqual(store.titleTopSpacing, -120)
        store.titleTopSpacing = .nan
        XCTAssertEqual(store.titleTopSpacing, 0)

        XCTAssertEqual(ReaderTypographyLimits.safeTitleSpacing(.nan), 0)
        XCTAssertEqual(ReaderTypographyLimits.safeTitleSpacing(500), 300)
        XCTAssertEqual(ReaderTypographyLimits.safeTitleTopSpacing(.nan), 0)
        XCTAssertEqual(ReaderTypographyLimits.safeTitleTopSpacing(-200), -120)
        XCTAssertEqual(ReaderTypographyLimits.safeTitleTopSpacing(500), 300)

        let cappedSingle = ReaderTypographyLimits.safeTitleSpacings(top: 0, bottom: 300, availableHeight: 400)
        XCTAssertEqual(cappedSingle.top, 0)
        XCTAssertEqual(cappedSingle.bottom, 180)

        // 45% cap applies only to positive spacing; negative upward shift stays bounded by maxNegativeTopSpacing.
        let cappedNegativeWithPositiveBottom = ReaderTypographyLimits.safeTitleSpacings(
            top: -40,
            bottom: 300,
            availableHeight: 400,
            maxNegativeTopSpacing: 50
        )
        XCTAssertEqual(cappedNegativeWithPositiveBottom.top, -40)
        XCTAssertEqual(cappedNegativeWithPositiveBottom.bottom, 180)

        let clampedBySafeArea = ReaderTypographyLimits.safeTitleSpacings(
            top: -80,
            bottom: 14,
            availableHeight: 400,
            maxNegativeTopSpacing: 20
        )
        XCTAssertEqual(clampedBySafeArea.top, -20)
        XCTAssertEqual(clampedBySafeArea.bottom, 14)

        let cappedProportional = ReaderTypographyLimits.safeTitleSpacings(top: 100, bottom: 200, availableHeight: 400)
        XCTAssertEqual(cappedProportional.top, 60)
        XCTAssertEqual(cappedProportional.bottom, 120)

        let cappedEqual = ReaderTypographyLimits.safeTitleSpacings(top: 300, bottom: 300, availableHeight: 400)
        XCTAssertEqual(cappedEqual.top, 90)
        XCTAssertEqual(cappedEqual.bottom, 90)

        // Absolute spacing: independent of bodyFontSize (no gapRatio offset).
        let absSmall = try? XCTUnwrap(MTSKChapterTitleBlock.make(
            title: "第一章",
            bodyFontSize: 16,
            style: MTSKChapterTitleStyle(topSpacing: 10, bottomSpacing: 24),
            width: 320
        ))
        let absLarge = try? XCTUnwrap(MTSKChapterTitleBlock.make(
            title: "第一章",
            bodyFontSize: 32,
            style: MTSKChapterTitleStyle(topSpacing: 10, bottomSpacing: 24),
            width: 320
        ))
        XCTAssertEqual(absSmall?.topSpacing, 10)
        XCTAssertEqual(absSmall?.bottomSpacing, 24)
        XCTAssertEqual(absLarge?.topSpacing, 10)
        XCTAssertEqual(absLarge?.bottomSpacing, 24)
        if let absSmall {
            XCTAssertEqual(absSmall.height, absSmall.topSpacing + absSmall.textHeight + absSmall.bottomSpacing)
        }

        // Large title spacings + long multi-line title must never starve page 1 body text in single or double column.
        let body = NSAttributedString(
            string: "正文第一段用于验证分页保护不会因为超大标题上下间距或长标题产生空白首页或文字重叠。",
            attributes: [.font: UIFont.systemFont(ofSize: 20)]
        )
        for columnCount in [1, 2] {
            let titleBlock = MTSKChapterTitleBlock.make(
                title: "第一章 这是一个非常长非常长会自动换行的章节标题用来验证极端上下间距下的分页保护逻辑",
                bodyFontSize: 20,
                style: MTSKChapterTitleStyle(topSpacing: 300, bottomSpacing: 300),
                width: 320,
                availableHeight: 320
            )
            XCTAssertNotNil(titleBlock)
            let fitted = titleBlock?.fitting(body: body, columnSize: CGSize(width: 320, height: 320), columnCount: columnCount)
            XCTAssertNotNil(fitted)
            if let fitted {
                XCTAssertEqual(fitted.height, fitted.topSpacing + fitted.textHeight + fitted.bottomSpacing)
                XCTAssertLessThanOrEqual(fitted.topSpacing + fitted.bottomSpacing, floor(320 * 0.45))
                XCTAssertLessThan(fitted.height, 320)
                XCTAssertGreaterThan(320 - fitted.height, 20)
            }
        }

        // Continuous scroll container uses absolute top/bottom spacings (no hardcoded 48 pt topSpacing)
        // and invalidates its header metrics cache when either spacing changes.
        let scroll = MTSKReadScrollContainer()
        let defaultMetrics = scroll.chapterHeaderMetrics(for: "第一章 山雨欲来", width: 320)
        XCTAssertEqual(defaultMetrics.topSpacing, 0)
        XCTAssertEqual(defaultMetrics.bottomSpacing, 14)
        XCTAssertEqual(defaultMetrics.totalHeight, defaultMetrics.textHeight + 14)

        scroll.titleStyle = MTSKChapterTitleStyle(topSpacing: 28, bottomSpacing: 36)
        let updatedMetrics = scroll.chapterHeaderMetrics(for: "第一章 山雨欲来", width: 320)
        XCTAssertEqual(updatedMetrics.topSpacing, 28)
        XCTAssertEqual(updatedMetrics.bottomSpacing, 36)
        XCTAssertEqual(updatedMetrics.totalHeight, updatedMetrics.topSpacing + updatedMetrics.textHeight + updatedMetrics.bottomSpacing)

        // End-to-end pipeline verification: single-column, double-column, scroll mode, extreme spacings & offset restoration.
        let longBody = Array(repeating: "暮色沿着青石长街缓缓漫开，檐下灯笼逐一亮起，暖黄的光晕落在微湿的石板路上。", count: 30).joined(separator: "\n\n")
        let longTitle = "第一章 这是一段足够长的章节标题用于验证单栏双栏与滚动模式下的排版表现"
        let singleBaseline = MTSKReaderTypesettingPipeline.renderChapter(
            text: longBody,
            chapterTitle: longTitle,
            config: makeTypesettingConfig(topSpacing: 12, bottomSpacing: 24)
        )
        XCTAssertEqual(singleBaseline.titleBlock?.topSpacing, 12)
        XCTAssertEqual(singleBaseline.titleBlock?.bottomSpacing, 24)
        XCTAssertFalse(singleBaseline.pageModels.isEmpty)
        XCTAssertGreaterThan(singleBaseline.pageModels[0].sourceUTF16Range.length, 0)

        let singleExtreme = MTSKReaderTypesettingPipeline.renderChapter(
            text: longBody,
            chapterTitle: longTitle,
            config: makeTypesettingConfig(topSpacing: 300, bottomSpacing: 300)
        )
        XCTAssertFalse(singleExtreme.pageModels.isEmpty)
        XCTAssertGreaterThan(singleExtreme.pageModels[0].sourceUTF16Range.length, 0)
        if let block = singleExtreme.titleBlock {
            XCTAssertLessThanOrEqual(block.topSpacing + block.bottomSpacing, floor(singleExtreme.viewportLayout.titleSpacingReferenceHeight * 0.45))
        }

        var snap = ReaderLayoutSnapshot()
        snap.titleTopSpacing = -120
        XCTAssertNoThrow(try snap.validateStrict())
        snap.titleTopSpacing = -121
        XCTAssertThrowsError(try snap.validateStrict())

        // Reading progress restoration across title spacing change
        let anchorOffset = min(400, max(0, (longBody as NSString).length - 10))
        let restoredPage = MTSKReaderTypesettingPipeline.pageIndex(forUTF16Offset: anchorOffset, in: singleExtreme.pageModels)
        XCTAssertTrue((0..<singleExtreme.pageModels.count).contains(restoredPage))
        let restoredModel = singleExtreme.pageModels[restoredPage]
        let coversAnchor = NSLocationInRange(anchorOffset, restoredModel.sourceUTF16Range)
            || (restoredModel.secondarySourceUTF16Range.map { NSLocationInRange(anchorOffset, $0) } ?? false)
        XCTAssertTrue(coversAnchor)

        let doubleColExtreme = MTSKReaderTypesettingPipeline.renderChapter(
            text: longBody,
            chapterTitle: longTitle,
            config: makeTypesettingConfig(allowsDoubleColumn: true, topSpacing: 300, bottomSpacing: 300)
        )
        XCTAssertTrue(doubleColExtreme.viewportLayout.isDoubleColumn)
        XCTAssertFalse(doubleColExtreme.pageModels.isEmpty)
        XCTAssertGreaterThan(doubleColExtreme.pageModels[0].sourceUTF16Range.length, 0)

        let scrollOutput = MTSKReaderTypesettingPipeline.renderChapter(
            text: longBody,
            chapterTitle: longTitle,
            config: makeTypesettingConfig(turnPageType: 3, topSpacing: 20, bottomSpacing: 30)
        )
        XCTAssertEqual(scrollOutput.titleBlock?.topSpacing, 20)
        XCTAssertEqual(scrollOutput.titleBlock?.bottomSpacing, 30)
        XCTAssertFalse(scrollOutput.slices.isEmpty)
    }

    private func makeTypesettingConfig(
        fontSize: CGFloat = 20,
        lineSpacing: CGFloat = 10,
        allowsDoubleColumn: Bool = false,
        turnPageType: Int = 0,
        viewportBounds: CGRect? = nil,
        topSpacing: Double = 0,
        bottomSpacing: Double = 14,
        titleFontSizeOffset: Double = 1,
        visibility: ReaderPageInfoVisibility = ReaderPageInfoVisibility()
    ) -> MTSKReaderTypesettingConfig {
        let base = ReaderTypographySettings.standardReader
        let typography = ReaderTypographySettings(
            headIndentCharacters: base.headIndentCharacters,
            fontWeight: base.fontWeight,
            wordSpacing: base.wordSpacing,
            paragraphSpacing: base.paragraphSpacing,
            titleWordSpacing: base.titleWordSpacing,
            titleLineSpacing: base.titleLineSpacing,
            titleTopSpacing: topSpacing,
            titleBottomSpacing: bottomSpacing,
            titleFontWeight: base.titleFontWeight,
            titleFontSizeOffset: titleFontSizeOffset,
            titleAlignmentRaw: base.titleAlignmentRaw
        )
        let resolvedBounds = viewportBounds ?? (
            allowsDoubleColumn
                ? CGRect(x: 0, y: 0, width: 1024, height: 768)
                : CGRect(x: 0, y: 0, width: 393, height: 852)
        )
        return MTSKReaderTypesettingConfig(
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            typography: typography,
            allowsDoubleColumn: allowsDoubleColumn,
            turnPageType: turnPageType,
            viewportBounds: resolvedBounds,
            horizontalPadding: 20,
            topMargin: 0,
            bottomMargin: 0,
            pageInfoVisibility: visibility
        )
    }

    func testChapterFirstPageHeaderDeduplicationAndReuse() throws {
        let longBody = Array(repeating: "暮色沿着青石长街缓缓漫开，檐下灯笼逐一亮起，暖黄的光晕落在微湿的石板路上。", count: 40).joined(separator: "\n\n")
        let longTitle = "第一章 这是一段足够长的章节标题用于验证章首页页眉去重与跨章翻页复用"
        let viewportBounds = CGRect(x: 0, y: 0, width: 393, height: 852)
        let doubleColBounds = CGRect(x: 0, y: 0, width: 1024, height: 768)

        var visibleHeader = ReaderPageInfoVisibility(
            showChapterTitle: true,
            showChapterProgress: true,
            showBookProgress: true,
            showTime: true,
            showBattery: true,
            showBatteryLevel: true
        )
        visibleHeader.pageInfoBars.headerLeading = [.chapterTitle]
        let hiddenHeader = ReaderPageInfoVisibility(
            showChapterTitle: false,
            showChapterProgress: true,
            showBookProgress: true,
            showTime: true,
            showBattery: true,
            showBatteryLevel: true
        )

        let ch1 = MTSKReaderTypesettingPipeline.renderChapter(
            text: longBody,
            chapterTitle: longTitle,
            chapterIndex: 0,
            config: makeTypesettingConfig(visibility: visibleHeader)
        )
        let ch2 = MTSKReaderTypesettingPipeline.renderChapter(
            text: longBody,
            chapterTitle: "第二章 新章启程",
            chapterIndex: 1,
            config: makeTypesettingConfig(visibility: visibleHeader)
        )
        XCTAssertGreaterThanOrEqual(ch1.pageModels.count, 2)
        XCTAssertGreaterThanOrEqual(ch2.pageModels.count, 2)

        let ch1Page0 = ch1.pageModels[0]
        let ch1Page1 = ch1.pageModels[1]
        let ch2Page0 = ch2.pageModels[0]
        XCTAssertNotNil(ch1Page0.titleBlock)
        XCTAssertNil(ch1Page1.titleBlock)
        XCTAssertNotNil(ch2Page0.titleBlock)

        let vc = MTSKReadPageViewController()
        vc.loadViewIfNeeded()
        vc.view.frame = viewportBounds
        vc.viewportLayout = ch1.viewportLayout
        vc.pageInfoVisibility = visibleHeader
        vc.pageInfoSnapshot = ReaderPageInfoSnapshot(clockText: "09:41", batteryLevel: 0.8)
        vc.totalChapterCount = 5
        func headerText() -> String? {
            vc.headerBarView.subviews.compactMap { $0 as? UILabel }
                .first { $0.accessibilityIdentifier == "reader.page.title" }?.text
        }

        // 1. Page 0 with valid titleBlock: header hidden, footer/time/battery/progress intact, body rect unchanged.
        vc.pageModel = ch1Page0
        vc.view.layoutIfNeeded()
        XCTAssertTrue(vc.headerBarView.isHidden)
        XCTAssertNil(headerText())
        XCTAssertFalse(vc.footerBarView.isHidden)
        let labels = vc.footerBarView.subviews.compactMap { $0 as? UILabel }
        XCTAssertTrue(labels.contains { $0.text == "09:41" })
        XCTAssertTrue(labels.contains { $0.accessibilityIdentifier == "reader.progress" })
        XCTAssertTrue(vc.footerBarView.subviews.contains { $0 is MTSKBatteryIndicatorView })
        let expectedHeadingHeight = ch1Page0.titleBlock?.height ?? 0
        XCTAssertEqual(vc.textViewL.frame.minY, ch1.viewportLayout.body.minY + expectedHeadingHeight, accuracy: 0.5)
        XCTAssertEqual(vc.textViewL.frame.height, ch1.viewportLayout.columnSize.height - expectedHeadingHeight, accuracy: 0.5)

        // 2. Forward flip to Page 1+: header restores when showChapterTitle == true.
        vc.pageModel = ch1Page1
        vc.view.layoutIfNeeded()
        XCTAssertFalse(vc.headerBarView.isHidden)
        XCTAssertEqual(headerText(), longTitle)
        XCTAssertEqual(vc.textViewL.frame, ch1.viewportLayout.body)

        // Respects user setting when showChapterTitle == false on Page 1+.
        vc.pageInfoVisibility = hiddenHeader
        vc.view.layoutIfNeeded()
        XCTAssertTrue(vc.headerBarView.isHidden)
        XCTAssertNil(headerText())
        vc.pageInfoVisibility = visibleHeader
        vc.view.layoutIfNeeded()
        XCTAssertFalse(vc.headerBarView.isHidden)

        // 3. Cross-chapter forward flip (Ch1 P1 -> Ch2 P0): hides header again.
        vc.pageModel = ch2Page0
        vc.view.layoutIfNeeded()
        XCTAssertTrue(vc.headerBarView.isHidden)
        XCTAssertNil(headerText())

        // 4. Reverse cross-chapter flip (Ch2 P0 -> Ch1 P1): restores Ch1 header.
        vc.pageModel = ch1Page1
        vc.view.layoutIfNeeded()
        XCTAssertFalse(vc.headerBarView.isHidden)
        XCTAssertEqual(headerText(), longTitle)

        // 5. Reverse flip back to Ch1 P0: hides header again.
        vc.pageModel = ch1Page0
        vc.view.layoutIfNeeded()
        XCTAssertTrue(vc.headerBarView.isHidden)

        // 6. Page 0 without valid titleBlock (titleBlock == nil): keeps header visible per user setting.
        let ch1Page0NoTitleBlock = MTSKPageViewModel(
            chapterIndex: 0,
            chapterTitle: longTitle,
            pageIndex: 0,
            totalPages: ch1Page0.totalPages,
            attributedString: ch1Page0.attributedString,
            sourceUTF16Range: ch1Page0.sourceUTF16Range,
            titleBlock: nil
        )
        vc.pageModel = ch1Page0NoTitleBlock
        vc.view.layoutIfNeeded()
        XCTAssertFalse(vc.headerBarView.isHidden)
        XCTAssertEqual(headerText(), longTitle)

        // Nil reset leaves no stale header text.
        vc.pageModel = nil
        vc.view.layoutIfNeeded()
        XCTAssertTrue(vc.headerBarView.isHidden)
        XCTAssertNil(headerText())

        // 7. iPad double-column spread: Page 0 hides header, Page 1 shows header.
        let doubleCol = MTSKReaderTypesettingPipeline.renderChapter(
            text: longBody,
            chapterTitle: "第三章 双栏测试",
            chapterIndex: 2,
            config: makeTypesettingConfig(allowsDoubleColumn: true, visibility: visibleHeader)
        )
        XCTAssertTrue(doubleCol.viewportLayout.isDoubleColumn)
        XCTAssertGreaterThanOrEqual(doubleCol.pageModels.count, 2)
        vc.isDoubleColumn = true
        vc.viewportLayout = doubleCol.viewportLayout
        vc.view.frame = doubleColBounds
        vc.pageModel = doubleCol.pageModels[0]
        vc.view.layoutIfNeeded()
        XCTAssertTrue(vc.headerBarView.isHidden)
        vc.pageModel = doubleCol.pageModels[1]
        vc.view.layoutIfNeeded()
        XCTAssertFalse(vc.headerBarView.isHidden)
        XCTAssertEqual(headerText(), "第三章 双栏测试")

        // 8. Fullscreen vs editor preview visibility & focus mode parity.
        // Fullscreen strictly enforces chapter-first-page header deduplication regardless of activeSection.
        for section in [ReaderTypographySection.body, .title, .header, .footer] {
            let fullscreenPage0 = ReaderLivePreviewView.effectiveTopElementVisibility(
                for: ch1Page0,
                visibility: visibleHeader,
                viewportLayout: ch1.viewportLayout,
                isScrollMode: false,
                isFullscreen: true,
                activeSection: section
            )
            XCTAssertFalse(fullscreenPage0.pageInfoVisibility.showChapterTitle)
            XCTAssertTrue(fullscreenPage0.showsChapterHeading)
            XCTAssertTrue(fullscreenPage0.pageInfoVisibility.showTime)
            XCTAssertTrue(fullscreenPage0.pageInfoVisibility.showChapterProgress)
        }

        let fullscreenPage1 = ReaderLivePreviewView.effectiveTopElementVisibility(
            for: ch1Page1,
            visibility: visibleHeader,
            viewportLayout: ch1.viewportLayout,
            isScrollMode: false,
            isFullscreen: true
        )
        XCTAssertTrue(fullscreenPage1.pageInfoVisibility.showChapterTitle)
        XCTAssertFalse(fullscreenPage1.showsChapterHeading)

        let fullscreenNoHeading = ReaderLivePreviewView.effectiveTopElementVisibility(
            for: ch1Page0NoTitleBlock,
            visibility: visibleHeader,
            viewportLayout: ch1.viewportLayout,
            isScrollMode: false,
            isFullscreen: true
        )
        XCTAssertTrue(fullscreenNoHeading.pageInfoVisibility.showChapterTitle)
        XCTAssertFalse(fullscreenNoHeading.showsChapterHeading)

        let fullscreenScroll = ReaderLivePreviewView.effectiveTopElementVisibility(
            for: ch1Page0,
            visibility: visibleHeader,
            viewportLayout: ch1.viewportLayout,
            isScrollMode: true,
            isFullscreen: true
        )
        XCTAssertTrue(fullscreenScroll.pageInfoVisibility.showChapterTitle)

        // A visible header now reserves space above the heading, even at zero spacing.
        XCTAssertGreaterThanOrEqual(ch1.viewportLayout.chapterHeadingBaselineY, ch1.viewportLayout.title.maxY)
        let editorDefaultBody = ReaderLivePreviewView.effectiveTopElementVisibility(
            for: ch1Page0,
            visibility: visibleHeader,
            viewportLayout: ch1.viewportLayout,
            isScrollMode: false,
            isFullscreen: false,
            activeSection: .body
        )
        XCTAssertTrue(editorDefaultBody.pageInfoVisibility.showChapterTitle)
        XCTAssertTrue(editorDefaultBody.showsChapterHeading)

        let editorDefaultHeaderFocus = ReaderLivePreviewView.effectiveTopElementVisibility(
            for: ch1Page0,
            visibility: visibleHeader,
            viewportLayout: ch1.viewportLayout,
            isScrollMode: false,
            isFullscreen: false,
            activeSection: .header
        )
        XCTAssertTrue(editorDefaultHeaderFocus.pageInfoVisibility.showChapterTitle)
        XCTAssertTrue(editorDefaultHeaderFocus.showsChapterHeading)

        let ch1NonOverlap = MTSKReaderTypesettingPipeline.renderChapter(
            text: longBody,
            chapterTitle: longTitle,
            chapterIndex: 0,
            config: makeTypesettingConfig(topSpacing: 24, visibility: visibleHeader)
        )
        let ch1NonOverlapPage0 = try XCTUnwrap(ch1NonOverlap.pageModels.first)
        let editorNonOverlap = ReaderLivePreviewView.effectiveTopElementVisibility(
            for: ch1NonOverlapPage0,
            visibility: visibleHeader,
            viewportLayout: ch1NonOverlap.viewportLayout,
            isScrollMode: false,
            isFullscreen: false,
            activeSection: .body
        )
        XCTAssertTrue(editorNonOverlap.pageInfoVisibility.showChapterTitle)
        XCTAssertTrue(editorNonOverlap.showsChapterHeading)
        XCTAssertEqual(ReaderPreviewFocusMode(isFullscreen: false), .chapterStart)
        XCTAssertEqual(ReaderPreviewFocusMode(isFullscreen: true), .readingAnchor)

        // 9. Scroll preview title metrics match MTSKReadScrollContainer 1:1, and effective guide metrics never mutate draft.
        var draft = ReaderLayoutPreferences(
            snapshot: ReaderLayoutSnapshot(),
            fontName: "",
            layoutPresetID: "default1"
        )
        draft.titleTopSpacing = 300
        draft.titleBottomSpacing = 300
        let scrollGuideConfig = makeTypesettingConfig(turnPageType: 3, topSpacing: 300, bottomSpacing: 300)
        let scrollPreviewOut = MTSKReaderTypesettingPipeline.renderChapter(
            text: longBody,
            chapterTitle: "第一章 滚动对比",
            config: scrollGuideConfig
        )
        let scrollContainer = MTSKReadScrollContainer()
        scrollContainer.viewportLayout = scrollPreviewOut.viewportLayout
        scrollContainer.titleStyle = scrollGuideConfig.titleStyle
        let scrollMetrics = scrollContainer.chapterHeaderMetrics(
            for: "第一章 滚动对比",
            width: scrollPreviewOut.viewportLayout.columnSize.width
        )
        let scrollGuideMetrics = ReaderLivePreviewView.effectiveTitleGuideMetrics(
            titleBlock: scrollPreviewOut.titleBlock,
            draft: draft,
            layout: scrollPreviewOut.viewportLayout,
            isScrollMode: true
        )
        XCTAssertEqual(scrollGuideMetrics.topSpacing, scrollMetrics.topSpacing, accuracy: 0.5)
        XCTAssertEqual(scrollGuideMetrics.textHeight, scrollMetrics.textHeight, accuracy: 0.5)
        XCTAssertEqual(scrollGuideMetrics.bottomSpacing, scrollMetrics.bottomSpacing, accuracy: 0.5)
        XCTAssertEqual(scrollGuideMetrics.totalHeight, scrollMetrics.totalHeight, accuracy: 0.5)
        XCTAssertLessThanOrEqual(scrollGuideMetrics.topSpacing + scrollGuideMetrics.bottomSpacing, floor(scrollPreviewOut.viewportLayout.columnSize.height * 0.45))
        // Raw draft inputs remain preserved (never overwritten by temporary cap).
        XCTAssertEqual(draft.titleTopSpacing, 300)
        XCTAssertEqual(draft.titleBottomSpacing, 300)
    }

    func testLongTitleReservationAboveMinus40FitsDrawnBodyAndSinglePageHeaderPreview() throws {
        // 1. Trigger titleBlock.height > columnSize.height - 40 while page 1 still fits body line 1.
        let longTitle = "第一章 这是一段特别长特别长会在窄屏下自动折成很多很多行的章节标题用来验证预留高度超过可用高度减四十像素时分页与绘制仍严格一致绝不会裁切或漏字"
        let columnWidth: CGFloat = 220
        let horizontalPadding: CGFloat = 20
        let rawTitle = try XCTUnwrap(
            MTSKChapterTitleBlock.make(
                title: longTitle,
                bodyFontSize: 14,
                style: MTSKChapterTitleStyle(sizeOffset: 2, topSpacing: 0, bottomSpacing: 0),
                width: columnWidth
            )
        )

        let minimalVisibility = ReaderPageInfoVisibility(
            showChapterTitle: false,
            showChapterProgress: false,
            showBookProgress: false,
            showTime: false,
            showBattery: false,
            showBatteryLevel: false
        )
        let probeConfig = makeTypesettingConfig(
            fontSize: 14,
            lineSpacing: 2,
            viewportBounds: CGRect(x: 0, y: 0, width: columnWidth + horizontalPadding * 2, height: rawTitle.textHeight + 100),
            topSpacing: 0,
            bottomSpacing: 0,
            titleFontSizeOffset: 2,
            visibility: minimalVisibility
        )
        let probeLayout = MTSKReaderTypesettingPipeline.viewportLayout(for: probeConfig)
        let verticalInsetOverhead = probeConfig.viewportBounds.height - probeLayout.columnSize.height
        // Leave ~26 pt (< 40 pt) below the long title: enough for 1 body line (14+2 = 16 pt),
        // forcing titleBlock.height > columnSize.height - 40.
        let exactBounds = CGRect(
            x: 0,
            y: 0,
            width: columnWidth + horizontalPadding * 2,
            height: rawTitle.textHeight + 26 + verticalInsetOverhead
        )
        var exactConfig = probeConfig
        exactConfig.viewportBounds = exactBounds

        let body = Array(repeating: "第一行正文必须完整容纳在章首页剩余绘制区域内，不能因为分页与绘制高度不一致而被裁切或漏字。", count: 8)
            .joined(separator: "\n\n")
        let output = MTSKReaderTypesettingPipeline.renderChapter(
            text: body,
            chapterTitle: longTitle,
            config: exactConfig
        )
        let titleBlock = try XCTUnwrap(output.titleBlock)
        let page0 = try XCTUnwrap(output.pageModels.first)
        XCTAssertGreaterThan(titleBlock.height, output.viewportLayout.columnSize.height - 40)
        XCTAssertGreaterThan(page0.attributedString.length, 0)

        let vc = MTSKReadPageViewController()
        vc.loadViewIfNeeded()
        vc.view.frame = exactBounds
        vc.viewportLayout = output.viewportLayout
        vc.pageInfoVisibility = minimalVisibility
        vc.pageModel = page0
        vc.view.layoutIfNeeded()

        let expectedBodyHeight = output.viewportLayout.columnSize.height - titleBlock.height
        XCTAssertEqual(vc.textViewL.frame.height, expectedBodyHeight, accuracy: 0.5)

        // Verify 100% of page 0's sliced attributedString fits in the actual drawn textViewL frame.
        let ctLayout = MTSKHyphenatedLayout(page0.attributedString)
        let framesetter = CTFramesetterCreateWithAttributedString(ctLayout.text)
        let drawPath = CGPath(rect: CGRect(origin: .zero, size: vc.textViewL.frame.size), transform: nil)
        let ctFrame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, 0), drawPath, nil)
        let visibleRange = CTFrameGetVisibleStringRange(ctFrame)
        XCTAssertEqual(visibleRange.location, 0)
        XCTAssertEqual(visibleRange.length, ctLayout.text.length)

        if output.pageModels.count >= 2 {
            XCTAssertEqual(NSMaxRange(page0.sourceUTF16Range), output.pageModels[1].sourceUTF16Range.location)
        }

        // 2. Editor preview keeps header on page 0 when non-overlapping across tabs (no section special-casing),
        //    whereas fullscreen applies real chapter-first-page deduplication even on single-page chapters.
        let showHeaderVisibility = ReaderPageInfoVisibility(showChapterTitle: true)
        let singlePageConfig = makeTypesettingConfig(topSpacing: 24, visibility: showHeaderVisibility)
        let singlePageOutput = MTSKReaderTypesettingPipeline.renderChapter(
            text: "短短两句正文，整章只有一页。",
            chapterTitle: "第一章 单页测试",
            config: singlePageConfig
        )
        XCTAssertEqual(singlePageOutput.pageModels.count, 1)
        let singlePage0 = try XCTUnwrap(singlePageOutput.pageModels.first)
        XCTAssertNotNil(singlePage0.titleBlock)

        let editorTop = ReaderLivePreviewView.effectiveTopElementVisibility(
            for: singlePage0,
            visibility: showHeaderVisibility,
            viewportLayout: singlePageOutput.viewportLayout,
            isScrollMode: false,
            isFullscreen: false,
            activeSection: .title
        )
        XCTAssertTrue(editorTop.pageInfoVisibility.showChapterTitle)
        XCTAssertTrue(editorTop.showsChapterHeading)

        let fullscreenTop = ReaderLivePreviewView.effectiveTopElementVisibility(
            for: singlePage0,
            visibility: showHeaderVisibility,
            viewportLayout: singlePageOutput.viewportLayout,
            isScrollMode: false,
            isFullscreen: true,
            activeSection: .header
        )
        XCTAssertFalse(fullscreenTop.pageInfoVisibility.showChapterTitle)
        XCTAssertTrue(fullscreenTop.showsChapterHeading)

        let hiddenHeaderTop = ReaderLivePreviewView.effectiveTopElementVisibility(
            for: singlePage0,
            visibility: ReaderPageInfoVisibility(showChapterTitle: false),
            viewportLayout: singlePageOutput.viewportLayout,
            isScrollMode: false,
            isFullscreen: false,
            activeSection: .header
        )
        XCTAssertFalse(hiddenHeaderTop.pageInfoVisibility.showChapterTitle)
        XCTAssertTrue(hiddenHeaderTop.showsChapterHeading)

        vc.view.frame = singlePageConfig.viewportBounds
        vc.viewportLayout = singlePageOutput.viewportLayout
        vc.pageInfoVisibility = showHeaderVisibility
        vc.pageModel = singlePage0
        vc.view.layoutIfNeeded()
        XCTAssertTrue(vc.headerBarView.isHidden)
        let headerTitleLabels = vc.headerBarView.subviews.compactMap { $0 as? UILabel }
            .filter { $0.accessibilityIdentifier == "reader.page.title" }
        XCTAssertTrue(headerTitleLabels.isEmpty)
    }

    func testNegativeTitleTopSpacingPaginationDrawOverlapAndCacheKey() throws {
        let safeArea = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let showHeader = ReaderPageInfoVisibility(showChapterTitle: true)
        let baseConfig = MTSKReaderTypesettingConfig(
            fontSize: 20,
            lineSpacing: 10,
            typography: ReaderTypographySettings(
                headIndentCharacters: 2,
                fontWeight: 0,
                wordSpacing: 0,
                paragraphSpacing: 14,
                titleWordSpacing: 0,
                titleLineSpacing: 10,
                titleTopSpacing: -120,
                titleBottomSpacing: 10,
                titleFontWeight: 3,
                titleFontSizeOffset: 1
            ),
            allowsDoubleColumn: false,
            turnPageType: 0,
            viewportBounds: CGRect(x: 0, y: 0, width: 393, height: 852),
            safeAreaInsets: safeArea,
            horizontalPadding: 20,
            topMargin: 20,
            bottomMargin: 0,
            pageInfoVisibility: ReaderPageInfoVisibility(showChapterTitle: false)
        )
        let baseBody = Array(repeating: "暮色沿着青石长街缓缓漫开，檐下灯笼逐一亮起，暖黄的光晕落在微湿的石板路上。", count: 35)
            .joined(separator: "\n\n")

        // 1. Paginated chapter heading uses an independent baseline (safeAreaTop + 8), allowing upward shift
        //    into safe area down to physical screen top (y = 0) regardless of body topMargin.
        let clampedOut = MTSKReaderTypesettingPipeline.renderChapter(
            text: baseBody,
            chapterTitle: "第一章",
            config: baseConfig
        )
        let expectedBaseline = safeArea.top + ReaderViewportLayout.titleTopSafeSpacing
        XCTAssertEqual(clampedOut.viewportLayout.chapterHeadingBaselineY, expectedBaseline, accuracy: 0.01)
        XCTAssertEqual(clampedOut.viewportLayout.maxTitleUpwardShift, expectedBaseline, accuracy: 0.01)
        XCTAssertEqual(clampedOut.titleBlock?.topSpacing ?? 0, -expectedBaseline, accuracy: 0.01)

        // When topMargin pulls body inside safe area (body.minY < safeAreaTop) or to 0,
        // heading baseline and upward shift remain decoupled and body is not mutated.
        var intrudingConfig = baseConfig
        intrudingConfig.topMargin = -80
        let intrudingOut = MTSKReaderTypesettingPipeline.renderChapter(
            text: baseBody,
            chapterTitle: "第一章",
            config: intrudingConfig
        )
        let expectedIntrudingLayout = MTSKReaderTypesettingPipeline.viewportLayout(for: intrudingConfig)
        XCTAssertEqual(intrudingOut.viewportLayout.body, expectedIntrudingLayout.body)
        XCTAssertLessThan(intrudingOut.viewportLayout.body.minY, safeArea.top)
        XCTAssertEqual(intrudingOut.viewportLayout.chapterHeadingBaselineY, expectedBaseline, accuracy: 0.01)
        XCTAssertEqual(intrudingOut.viewportLayout.maxTitleUpwardShift, expectedBaseline, accuracy: 0.01)
        XCTAssertEqual(intrudingOut.titleBlock?.topSpacing ?? 0, -expectedBaseline, accuracy: 0.01)

        var edgeConfig = baseConfig
        edgeConfig.topMargin = -100
        let edgeOut = MTSKReaderTypesettingPipeline.renderChapter(
            text: baseBody,
            chapterTitle: "第一章",
            config: edgeConfig
        )
        XCTAssertEqual(edgeOut.viewportLayout.body.minY, 0, accuracy: 0.01)
        XCTAssertEqual(edgeOut.viewportLayout.maxTitleUpwardShift, expectedBaseline, accuracy: 0.01)
        XCTAssertEqual(edgeOut.titleBlock?.topSpacing ?? 0, -expectedBaseline, accuracy: 0.01)

        // Actual-size default .title focus uses chapterHeadingBaselineY so negative topSpacing stays unclipped.
        let focusTopY = ReaderLivePreviewView.actualSizeTitleDefaultTopY(
            layout: clampedOut.viewportLayout,
            topSpacing: clampedOut.titleBlock?.topSpacing
        )
        XCTAssertEqual(focusTopY, 0, accuracy: 0.01)
        let midFocusY = ReaderLivePreviewView.actualSizeTitleDefaultTopY(
            layout: clampedOut.viewportLayout,
            topSpacing: -20
        )
        XCTAssertEqual(midFocusY, max(0, expectedBaseline - 20 - 14), accuracy: 0.01)

        // 2. Scroll mode clamps negative topSpacing to 0 while keeping raw setting intact.
        var scrollConfig = baseConfig
        scrollConfig.turnPageType = 3
        let scrollOut = MTSKReaderTypesettingPipeline.renderChapter(
            text: baseBody,
            chapterTitle: "第一章",
            config: scrollConfig
        )
        XCTAssertEqual(scrollOut.titleBlock?.topSpacing ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(scrollConfig.titleStyle.topSpacing, -120)

        // 3. Zero reservation height (topSpacing + textHeight + bottomSpacing <= 0 -> height == 0):
        //    chapterHeadingLabel still renders at negative offset and body starts at body.minY.
        let zeroReservedBlock = try XCTUnwrap(
            MTSKChapterTitleBlock.make(
                title: "第一章",
                bodyFontSize: 16,
                style: MTSKChapterTitleStyle(topSpacing: -60, bottomSpacing: 4),
                width: 353,
                availableHeight: clampedOut.viewportLayout.columnSize.height,
                maxNegativeTopSpacing: 60
            )
        )
        XCTAssertLessThan(zeroReservedBlock.textHeight, 56)
        XCTAssertEqual(zeroReservedBlock.height, 0, accuracy: 0.01)

        var zeroConfig = baseConfig
        zeroConfig.fontSize = 16
        zeroConfig.typography = ReaderTypographySettings(
            headIndentCharacters: 2,
            fontWeight: 0,
            wordSpacing: 0,
            paragraphSpacing: 14,
            titleWordSpacing: 0,
            titleLineSpacing: 10,
            titleTopSpacing: -60,
            titleBottomSpacing: 4,
            titleFontWeight: 3,
            titleFontSizeOffset: 1
        )
        let zeroOut = MTSKReaderTypesettingPipeline.renderChapter(
            text: baseBody,
            chapterTitle: "第一章",
            config: zeroConfig
        )
        let zeroTitleBlock = try XCTUnwrap(zeroOut.titleBlock)
        let zeroPage0 = try XCTUnwrap(zeroOut.pageModels.first)
        XCTAssertGreaterThan(zeroTitleBlock.textHeight, 0)
        XCTAssertEqual(zeroTitleBlock.height, 0, accuracy: 0.01)

        let vc = MTSKReadPageViewController()
        vc.loadViewIfNeeded()
        vc.view.frame = zeroConfig.viewportBounds
        vc.viewportLayout = zeroOut.viewportLayout
        vc.pageInfoVisibility = showHeader
        vc.pageModel = zeroPage0
        vc.view.layoutIfNeeded()
        let headingLabel = try XCTUnwrap(
            vc.view.subviews.compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == "reader.page.heading" }
        )
        XCTAssertFalse(headingLabel.isHidden)
        XCTAssertEqual(headingLabel.frame.minY, zeroOut.viewportLayout.chapterHeadingBaselineY + zeroTitleBlock.topSpacing, accuracy: 0.5)
        XCTAssertEqual(headingLabel.frame.height, zeroTitleBlock.textHeight, accuracy: 0.5)
        XCTAssertEqual(vc.textViewL.frame.minY, zeroOut.viewportLayout.body.minY, accuracy: 0.5)

        // Zero reservation also holds when a large body topMargin places body.minY below heading + bottomSpacing:
        // heading stays anchored at chapterHeadingBaselineY while body begins cleanly at body.minY.
        var largeBodyTopConfig = zeroConfig
        largeBodyTopConfig.topMargin = 70
        largeBodyTopConfig.typography = ReaderTypographySettings(
            headIndentCharacters: 2,
            fontWeight: 0,
            wordSpacing: 0,
            paragraphSpacing: 14,
            titleWordSpacing: 0,
            titleLineSpacing: 10,
            titleTopSpacing: 0,
            titleBottomSpacing: 14,
            titleFontWeight: 3,
            titleFontSizeOffset: 1
        )
        let largeBodyTopOut = MTSKReaderTypesettingPipeline.renderChapter(
            text: baseBody,
            chapterTitle: "第一章",
            config: largeBodyTopConfig
        )
        let largeBodyTitle = try XCTUnwrap(largeBodyTopOut.titleBlock)
        XCTAssertGreaterThan(largeBodyTitle.textHeight, 0)
        XCTAssertEqual(largeBodyTitle.height, 0, accuracy: 0.01)
        vc.viewportLayout = largeBodyTopOut.viewportLayout
        vc.pageModel = largeBodyTopOut.pageModels.first
        vc.view.layoutIfNeeded()
        XCTAssertFalse(headingLabel.isHidden)
        XCTAssertEqual(headingLabel.frame.minY, largeBodyTopOut.viewportLayout.chapterHeadingBaselineY, accuracy: 0.5)
        XCTAssertEqual(vc.textViewL.frame.minY, largeBodyTopOut.viewportLayout.body.minY, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(vc.textViewL.frame.minY - headingLabel.frame.maxY, largeBodyTitle.bottomSpacing - 0.5)

        // Editor collision visibility priority without changing body reservation:
        // - With decoupled baseline, titleTopSpacing = -60 lifts heading above the header (no intersection -> both show).
        // - At titleTopSpacing = 0 (largeBodyTopOut), heading shares the header baseline and intersects:
        //   * editing .header -> shows header, temporarily hides heading.
        //   * editing .title/.body/.footer -> shows heading, temporarily hides header.
        let liftedAboveHeader = ReaderLivePreviewView.effectiveTopElementVisibility(
            for: zeroPage0,
            visibility: showHeader,
            viewportLayout: zeroOut.viewportLayout,
            isScrollMode: false,
            isFullscreen: false,
            activeSection: .header
        )
        XCTAssertTrue(liftedAboveHeader.pageInfoVisibility.showChapterTitle)
        XCTAssertTrue(liftedAboveHeader.showsChapterHeading)

        let overlappedPage0 = try XCTUnwrap(largeBodyTopOut.pageModels.first)
        let overlappedEditingHeader = ReaderLivePreviewView.effectiveTopElementVisibility(
            for: overlappedPage0,
            visibility: showHeader,
            viewportLayout: largeBodyTopOut.viewportLayout,
            isScrollMode: false,
            isFullscreen: false,
            activeSection: .header
        )
        XCTAssertTrue(overlappedEditingHeader.pageInfoVisibility.showChapterTitle)
        XCTAssertFalse(overlappedEditingHeader.showsChapterHeading)

        for section in [ReaderTypographySection.title, .body, .footer] {
            let overlappedOther = ReaderLivePreviewView.effectiveTopElementVisibility(
                for: overlappedPage0,
                visibility: showHeader,
                viewportLayout: largeBodyTopOut.viewportLayout,
                isScrollMode: false,
                isFullscreen: false,
                activeSection: section
            )
            XCTAssertFalse(overlappedOther.pageInfoVisibility.showChapterTitle)
            XCTAssertTrue(overlappedOther.showsChapterHeading)
        }

        // Empty header text never hides heading even on collision.
        let emptyHeaderPage0 = MTSKPageViewModel(
            chapterIndex: 0,
            chapterTitle: "   ",
            pageIndex: 0,
            totalPages: overlappedPage0.totalPages,
            attributedString: overlappedPage0.attributedString,
            sourceUTF16Range: overlappedPage0.sourceUTF16Range,
            titleBlock: overlappedPage0.titleBlock
        )
        let emptyHeaderResult = ReaderLivePreviewView.effectiveTopElementVisibility(
            for: emptyHeaderPage0,
            visibility: showHeader,
            viewportLayout: largeBodyTopOut.viewportLayout,
            isScrollMode: false,
            isFullscreen: false,
            activeSection: .header
        )
        XCTAssertTrue(emptyHeaderResult.showsChapterHeading)

        // When negative topSpacing lifts heading completely above header without intersection, both show.
        var aboveHeaderConfig = zeroConfig
        aboveHeaderConfig.safeAreaInsets = .zero
        aboveHeaderConfig.topMargin = 0
        aboveHeaderConfig.widgetInsets = ReaderPageWidgetInsets(left: 20, right: 20, bottom: 0, titleLeft: 20, titleTop: 50)
        aboveHeaderConfig.typography = ReaderTypographySettings(
            headIndentCharacters: 2,
            fontWeight: 0,
            wordSpacing: 0,
            paragraphSpacing: 14,
            titleWordSpacing: 0,
            titleLineSpacing: 10,
            titleTopSpacing: -74,
            titleBottomSpacing: 4,
            titleFontWeight: 3,
            titleFontSizeOffset: -2
        )
        let aboveHeaderOut = MTSKReaderTypesettingPipeline.renderChapter(
            text: baseBody,
            chapterTitle: "第一章",
            config: aboveHeaderConfig
        )
        let abovePage0 = try XCTUnwrap(aboveHeaderOut.pageModels.first)
        XCTAssertEqual(abovePage0.titleBlock?.topSpacing ?? 0, -8, accuracy: 0.01)
        let aboveVisibility = ReaderLivePreviewView.effectiveTopElementVisibility(
            for: abovePage0,
            visibility: showHeader,
            viewportLayout: aboveHeaderOut.viewportLayout,
            isScrollMode: false,
            isFullscreen: false,
            activeSection: .header
        )
        XCTAssertTrue(aboveVisibility.pageInfoVisibility.showChapterTitle)
        XCTAssertTrue(aboveVisibility.showsChapterHeading)

        // 4. Extreme long title + negative topSpacing + double column: fits drawn body 100% cleanly.
        var doubleColConfig = baseConfig
        doubleColConfig.allowsDoubleColumn = true
        doubleColConfig.viewportBounds = CGRect(x: 0, y: 0, width: 1024, height: 520)
        doubleColConfig.typography = ReaderTypographySettings(
            headIndentCharacters: 2,
            fontWeight: 0,
            wordSpacing: 0,
            paragraphSpacing: 14,
            titleWordSpacing: 0,
            titleLineSpacing: 10,
            titleTopSpacing: -40,
            titleBottomSpacing: 220,
            titleFontWeight: 3,
            titleFontSizeOffset: 4
        )
        let extremeDouble = MTSKReaderTypesettingPipeline.renderChapter(
            text: baseBody,
            chapterTitle: "第一章 这是一段足够长的章节标题用来测试负上间距与双栏模式下长标题保护和正文完整绘制一致性",
            config: doubleColConfig
        )
        XCTAssertTrue(extremeDouble.viewportLayout.isDoubleColumn)
        let doublePage0 = try XCTUnwrap(extremeDouble.pageModels.first)
        let doubleTitle = try XCTUnwrap(doublePage0.titleBlock)
        XCTAssertLessThanOrEqual(
            doubleTitle.bottomSpacing,
            floor(extremeDouble.viewportLayout.titleSpacingReferenceHeight * 0.45)
        )

        vc.isDoubleColumn = true
        vc.view.frame = doubleColConfig.viewportBounds
        vc.viewportLayout = extremeDouble.viewportLayout
        vc.pageModel = doublePage0
        vc.view.layoutIfNeeded()
        XCTAssertEqual(vc.textViewL.frame.height, extremeDouble.viewportLayout.columnSize.height - doubleTitle.height, accuracy: 0.5)
        XCTAssertEqual(vc.textViewR.frame.height, vc.textViewL.frame.height, accuracy: 0.5)
        for (sliceAttr, frame) in [(doublePage0.attributedString, vc.textViewL.frame), (doublePage0.secondaryAttributedString, vc.textViewR.frame)] {
            guard let sliceAttr else { continue }
            let ct = MTSKHyphenatedLayout(sliceAttr)
            let framesetter = CTFramesetterCreateWithAttributedString(ct.text)
            let ctFrame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, 0), CGPath(rect: CGRect(origin: .zero, size: frame.size), transform: nil), nil)
            XCTAssertEqual(CTFrameGetVisibleStringRange(ctFrame).length, ct.text.length)
        }

        // Extreme short body viewport with positive anchorOffset: spanBudget <= 0 hides heading cleanly with 0 reservation.
        let impossibleHeadingBlock = try XCTUnwrap(
            MTSKChapterTitleBlock.make(
                title: "第一章",
                bodyFontSize: 20,
                style: MTSKChapterTitleStyle(topSpacing: 0, bottomSpacing: 14),
                width: 353,
                availableHeight: 400,
                maxNegativeTopSpacing: 67,
                anchorOffset: 67
            )
        )
        let hiddenMetrics = impossibleHeadingBlock.resolvedMetrics(maxHeight: 40)
        XCTAssertEqual(hiddenMetrics.textHeight, 0)
        XCTAssertEqual(hiddenMetrics.totalHeight, 0)

        // 5. Same columnSize.height with inverse topMargin / bottomMargin (10,20 -> 20,10):
        //    - When chapter heading is present, decoupled anchorOffset changes so planner must return .resliceOnly
        //      and first-page reservation adjusts accordingly.
        //    - When a pure overlay toggle changes under identical columnSize & anchorOffset, planner returns .overlayOnly.
        let theme = ReaderAppearanceLibrary.shared.theme(for: 0)
        let context = ReaderLivePreviewContext(
            chapterTitle: "第一章",
            contentTitle: "第一章",
            bodyText: baseBody,
            mediaHTML: nil,
            textOffset: 0,
            isSampleContent: false,
            referenceViewportSize: CGSize(width: 393, height: 852),
            referenceSafeAreaInsets: safeArea,
            theme: theme,
            dialogueHighlight: .init(),
            allowsDoubleColumn: false,
            turnPageType: 0,
            currentPageNumber: 1,
            totalPageCount: 5,
            bookProgress: 0.1
        )
        var draftA = ReaderLayoutPreferences(snapshot: ReaderLayoutSnapshot(), fontName: "", layoutPresetID: "default1")
        draftA.titleTopSpacing = 0
        draftA.titleBottomSpacing = 60
        draftA.topMargin = 10
        draftA.bottomMargin = 20
        var draftB = draftA
        draftB.topMargin = 20
        draftB.bottomMargin = 10

        let planA = ReaderLivePreviewInvalidationPlanner.plan(
            previous: nil,
            draft: draftA,
            context: context,
            referenceSize: CGSize(width: 393, height: 852),
            focusMode: .chapterStart
        )
        let planB = ReaderLivePreviewInvalidationPlanner.plan(
            previous: planA.nextState,
            draft: draftB,
            context: context,
            referenceSize: CGSize(width: 393, height: 852),
            focusMode: .chapterStart
        )
        XCTAssertEqual(planA.nextState.viewportLayout.columnSize.height, planB.nextState.viewportLayout.columnSize.height, accuracy: 0.01)
        XCTAssertEqual(planA.nextState.viewportLayout.maxTitleUpwardShift, planB.nextState.viewportLayout.maxTitleUpwardShift, accuracy: 0.01)
        XCTAssertNotEqual(planA.nextState.viewportLayout.chapterHeadingAnchorOffset, planB.nextState.viewportLayout.chapterHeadingAnchorOffset)
        XCTAssertFalse(planA.nextState.viewportLayout.isApproximatelyEqual(to: planB.nextState.viewportLayout))
        if case .resliceOnly = planB.action {
            // Expected: body.minY moved down 10pt while decoupled heading baseline stayed fixed.
        } else {
            XCTFail("Expected .resliceOnly when chapterHeadingAnchorOffset changes under identical columnSize, got \(planB.action)")
        }

        var overlayDraft = draftB
        overlayDraft.showBookProgress.toggle()
        let planOverlay = ReaderLivePreviewInvalidationPlanner.plan(
            previous: planB.nextState,
            draft: overlayDraft,
            context: context,
            referenceSize: CGSize(width: 393, height: 852),
            focusMode: .chapterStart
        )
        if case .overlayOnly = planOverlay.action {
            // Expected: non-geometry chrome toggle keeps columnSize and anchorOffset identical.
        } else {
            XCTFail("Expected .overlayOnly when columnSize and anchorOffset stay unchanged, got \(planOverlay.action)")
        }

        // 6. MTSKReaderEngineHostViewController adjacent pagination cache must invalidate when inverse topMargin/bottomMargin
        //    keep columnSize.height identical while changing chapterHeadingAnchorOffset.
        let host = MTSKReaderEngineHostViewController()
        host.requiresAttachedWindow = false
        host.viewportInsets = safeArea
        host.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        host.fontSize = 20
        host.lineSpacing = 10
        host.paragraphSpacing = 14
        host.horizontalPadding = 20
        host.topMargin = 10
        host.bottomMargin = 20
        host.titleStyle = MTSKChapterTitleStyle(topSpacing: 0, bottomSpacing: 60)

        let nextChapterItem = ChapterItem(sourceID: "test", title: "第二章 远山", url: "https://example.com/2", index: 1)
        let candidate1 = ReaderAdjacentChapterPageCandidate(
            id: "c1",
            bookID: "book-1",
            chapter: nextChapterItem,
            chapterIndex: 1,
            contentRevision: "rev-1",
            sourceID: "test",
            finalURL: "https://example.com/2",
            cleanContent: "",
            contentTitle: "",
            nativeDisplayText: baseBody,
            nativeChapterID: "ch-1"
        )
        host.updateContent(
            text: baseBody,
            contentRevision: "rev-0",
            chapterTitle: "第一章",
            chapterIndex: 0,
            chapterID: "ch-0",
            sourceID: "test",
            adjacentCandidates: [candidate1]
        )
        host.view.layoutIfNeeded()
        let adjBefore = try XCTUnwrap(host.adjacentPages(chapterIndex: 1).first)
        let adjHeightBefore = try XCTUnwrap(adjBefore.titleBlock?.height)
        XCTAssertGreaterThan(adjHeightBefore, 20)

        host.updateTypography(
            fontSize: 20,
            lineSpacing: 10,
            paragraphSpacing: 14,
            wordSpacing: 0,
            fontName: "",
            headIndentCharacters: 2,
            horizontalPadding: 20,
            topMargin: 20,
            bottomMargin: 10,
            textColor: .label,
            backgroundColor: .systemBackground,
            titleStyle: MTSKChapterTitleStyle(topSpacing: 0, bottomSpacing: 60)
        )
        let adjAfter = try XCTUnwrap(host.adjacentPages(chapterIndex: 1).first)
        let adjHeightAfter = try XCTUnwrap(adjAfter.titleBlock?.height)
        XCTAssertEqual(adjHeightBefore - adjHeightAfter, 10, accuracy: 0.5)

        // 7. Fullscreen preview uses true 1:1 presentation (scale=1, padding=0, cornerRadius=0, no auto-focus pan)
        //    and shares ReaderSystemStatusBarPolicy with the real reader.
        let fullscreenFit = ReaderLivePreviewView.canvasPresentation(
            isFullscreen: true,
            mode: .fitPage,
            containerSize: CGSize(width: 393, height: 852),
            referenceSize: CGSize(width: 393, height: 852)
        )
        XCTAssertEqual(fullscreenFit.scale, 1)
        XCTAssertEqual(fullscreenFit.padding, 0)
        XCTAssertEqual(fullscreenFit.cornerRadius, 0)
        XCTAssertFalse(fullscreenFit.usesAutoFocusPan)

        let fullscreenActual = ReaderLivePreviewView.canvasPresentation(
            isFullscreen: true,
            mode: .actualSize,
            containerSize: CGSize(width: 393, height: 852),
            referenceSize: CGSize(width: 393, height: 852)
        )
        XCTAssertEqual(fullscreenActual.scale, 1)
        XCTAssertEqual(fullscreenActual.padding, 0)
        XCTAssertEqual(fullscreenActual.cornerRadius, 0)
        XCTAssertFalse(fullscreenActual.usesAutoFocusPan)

        let editorFit = ReaderLivePreviewView.canvasPresentation(
            isFullscreen: false,
            mode: .fitPage,
            containerSize: CGSize(width: 393, height: 420),
            referenceSize: CGSize(width: 393, height: 852)
        )
        XCTAssertEqual(editorFit.padding, 12)
        XCTAssertEqual(editorFit.cornerRadius, 10)
        XCTAssertLessThan(editorFit.scale, 1)
        XCTAssertFalse(editorFit.usesAutoFocusPan)

        XCTAssertTrue(
            ReaderSystemStatusBarPolicy.resolved(
                storedMode: ReaderStatusBarMode.automatic.rawValue,
                storedVisibility: ReaderStatusBarVisibility.hidden.rawValue,
                menuVisible: false,
                backgroundColor: .white,
                inheritedScheme: .light
            ).hidden
        )
        XCTAssertTrue(
            ReaderSystemStatusBarPolicy.resolved(
                storedMode: ReaderStatusBarMode.automatic.rawValue,
                storedVisibility: ReaderStatusBarVisibility.menu.rawValue,
                menuVisible: false,
                backgroundColor: .white,
                inheritedScheme: .light
            ).hidden
        )
        let alwaysLightBg = ReaderSystemStatusBarPolicy.resolved(
            storedMode: ReaderStatusBarMode.automatic.rawValue,
            storedVisibility: ReaderStatusBarVisibility.always.rawValue,
            menuVisible: false,
            backgroundColor: .white,
            inheritedScheme: .dark
        )
        XCTAssertFalse(alwaysLightBg.hidden)
        XCTAssertEqual(alwaysLightBg.colorScheme, .light)

        let whiteGlyphStatusBar = ReaderSystemStatusBarPolicy.resolved(
            storedMode: ReaderStatusBarMode.light.rawValue,
            storedVisibility: ReaderStatusBarVisibility.always.rawValue,
            menuVisible: false,
            backgroundColor: .white,
            inheritedScheme: .light
        )
        XCTAssertFalse(whiteGlyphStatusBar.hidden)
        XCTAssertEqual(whiteGlyphStatusBar.colorScheme, .dark)
    }

    func testCrossDeviceGlobalAppearanceBackupFallsBackWhenCustomBackgroundIndexCollides() async throws {
        // Device A: custom light theme at -1 and custom dark theme at -2.
        let deviceADayTheme = try await library.addTheme(
            title: "设备A宣纸",
            imageData: nil,
            background: "F4EFE4",
            text: "222222",
            secondary: "666666"
        )
        let deviceANightTheme = try await library.addTheme(
            title: "设备A墨夜",
            imageData: nil,
            background: "181B20",
            text: "D8DCE2",
            secondary: "8A92A0"
        )
        XCTAssertEqual(deviceADayTheme.storageIndex, -1)
        XCTAssertEqual(deviceANightTheme.storageIndex, -2)

        let storeA = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        storeA.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: false))
        let rawDraft = try await storeA.editBookAppearance(using: library)
        var draft = try XCTUnwrap(rawDraft)
        draft.globalProfile.enabled = true
        draft.globalProfile.mode = .system
        draft.globalProfile.day.themeIndex = deviceADayTheme.storageIndex
        draft.globalProfile.night.themeIndex = deviceANightTheme.storageIndex
        try await storeA.saveBookAppearance(draft, using: library)

        let records = try MeViewModel.collectBackupSettings(userDefaults: defaults, appearanceLibrary: library)
        let encoded = try JSONEncoder().encode(records)
        let decoded = try JSONDecoder().decode([BackupSettingRecord].self, from: encoded)
        let validated = try BackupPackage.validatedSettings(decoded)

        // Device B: completely separate defaults & library with DIFFERENT custom themes occupying -1 and -2.
        let suiteB = "ReaderGlobalAppearanceTests.deviceB.\(UUID().uuidString)"
        let defaultsB = UserDefaults(suiteName: suiteB)!
        let libraryDirB = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderGlobalAppearanceTests-deviceB-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaultsB.removePersistentDomain(forName: suiteB)
            try? FileManager.default.removeItem(at: libraryDirB)
        }
        let libraryB = ReaderAppearanceLibrary(directory: libraryDirB, defaults: defaultsB)
        let deviceBDayTheme = try await libraryB.addTheme(
            title: "设备B青瓷",
            imageData: nil,
            background: "E8F2EC",
            text: "1E2B24",
            secondary: "5B6D62"
        )
        let deviceBNightTheme = try await libraryB.addTheme(
            title: "设备B深蓝",
            imageData: nil,
            background: "121926",
            text: "D5DFEE",
            secondary: "7B8EA8"
        )
        XCTAssertEqual(deviceBDayTheme.storageIndex, -1)
        XCTAssertEqual(deviceBNightTheme.storageIndex, -2)
        XCTAssertNotEqual(deviceADayTheme.id, deviceBDayTheme.id)
        XCTAssertNotEqual(deviceANightTheme.id, deviceBNightTheme.id)

        let fallback = try MeViewModel.applyBackupSettings(
            validated,
            userDefaults: defaultsB,
            appearanceLibrary: libraryB
        )
        XCTAssertTrue(fallback.dayFellBack)
        XCTAssertTrue(fallback.nightFellBack)
        XCTAssertTrue(fallback.hasFallback)
        let notice = try XCTUnwrap(fallback.noticeMessage)
        XCTAssertTrue(notice.contains("回退"))

        let restoredProfile = try XCTUnwrap(
            ReaderPreferencesStore.decodeAppearanceProfile(
                defaults: defaultsB,
                key: ReaderPreferencesStore.globalAppearanceStorageKey
            )
        )
        XCTAssertEqual(restoredProfile.day.themeIndex, ReaderAppearanceLibrary.defaultDayFallbackThemeIndex)
        XCTAssertNil(restoredProfile.day.customThemeID)
        XCTAssertEqual(restoredProfile.night.themeIndex, ReaderAppearanceLibrary.defaultNightFallbackThemeIndex)
        XCTAssertNil(restoredProfile.night.customThemeID)

        let storeBDay = ReaderPreferencesStore(defaults: defaultsB, premiumGate: nil)
        storeBDay.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-b", systemIsDark: false))
        XCTAssertEqual(storeBDay.themeIndex, ReaderAppearanceLibrary.defaultDayFallbackThemeIndex)
        XCTAssertNotEqual(storeBDay.themeIndex, deviceBDayTheme.storageIndex)

        let storeBNight = ReaderPreferencesStore(defaults: defaultsB, premiumGate: nil)
        storeBNight.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-b", systemIsDark: true))
        XCTAssertEqual(storeBNight.themeIndex, ReaderAppearanceLibrary.defaultNightFallbackThemeIndex)
        XCTAssertNotEqual(storeBNight.themeIndex, deviceBNightTheme.storageIndex)
    }

    func testCrossDeviceGlobalAppearanceBackupRemapsMatchingCustomBackgroundIDToLocalIndex() async throws {
        // Device A has custom theme A at -1.
        let deviceADayTheme = try await library.addTheme(
            title: "跨设备同名米纸",
            imageData: nil,
            background: "F4EFE4",
            text: "222222",
            secondary: "666666"
        )
        XCTAssertEqual(deviceADayTheme.storageIndex, -1)

        let storeA = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        storeA.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: false))
        let rawDraft = try await storeA.editBookAppearance(using: library)
        var draft = try XCTUnwrap(rawDraft)
        draft.globalProfile.enabled = true
        draft.globalProfile.mode = .system
        draft.globalProfile.day.themeIndex = deviceADayTheme.storageIndex
        draft.globalProfile.night.themeIndex = 11
        try await storeA.saveBookAppearance(draft, using: library)

        let records = try MeViewModel.collectBackupSettings(userDefaults: defaults, appearanceLibrary: library)
        let validated = try BackupPackage.validatedSettings(
            try JSONDecoder().decode([BackupSettingRecord].self, from: try JSONEncoder().encode(records))
        )

        // Device B has a different custom theme at -1, and the SAME custom theme ID as Device A at -2.
        let suiteB = "ReaderGlobalAppearanceTests.deviceBRemap.\(UUID().uuidString)"
        let defaultsB = UserDefaults(suiteName: suiteB)!
        let libraryDirB = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderGlobalAppearanceTests-deviceBRemap-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaultsB.removePersistentDomain(forName: suiteB)
            try? FileManager.default.removeItem(at: libraryDirB)
        }
        try FileManager.default.createDirectory(at: libraryDirB, withIntermediateDirectories: true)

        struct TestManifest: Encodable {
            let fonts: [ReaderImportedFont]
            let themes: [ReaderImportedTheme]
            let nextThemeIndex: Int
        }
        let unrelatedB = ReaderImportedTheme(
            id: UUID(),
            storageIndex: -1,
            title: "设备B占坑主题",
            imageFileName: nil,
            bundledImageName: nil,
            style: .fill,
            backgroundHex: "E8F2EC",
            textHex: "1E2B24",
            secondaryHex: "5B6D62",
            imageOpacity: nil
        )
        let matchingOnB = ReaderImportedTheme(
            id: deviceADayTheme.id,
            storageIndex: -2,
            title: deviceADayTheme.title,
            imageFileName: nil,
            bundledImageName: nil,
            style: .fill,
            backgroundHex: deviceADayTheme.backgroundHex,
            textHex: deviceADayTheme.textHex,
            secondaryHex: deviceADayTheme.secondaryHex,
            imageOpacity: nil
        )
        let manifestData = try JSONEncoder().encode(
            TestManifest(fonts: [], themes: [unrelatedB, matchingOnB], nextThemeIndex: -3)
        )
        try manifestData.write(to: libraryDirB.appendingPathComponent("manifest.json"), options: .atomic)

        let libraryB = ReaderAppearanceLibrary(directory: libraryDirB, defaults: defaultsB)
        XCTAssertNil(libraryB.loadError)
        XCTAssertEqual(libraryB.themes.count, 2)

        let fallback = try MeViewModel.applyBackupSettings(
            validated,
            userDefaults: defaultsB,
            appearanceLibrary: libraryB
        )
        XCTAssertFalse(fallback.hasFallback)
        XCTAssertNil(fallback.noticeMessage)

        let restoredProfile = try XCTUnwrap(
            ReaderPreferencesStore.decodeAppearanceProfile(
                defaults: defaultsB,
                key: ReaderPreferencesStore.globalAppearanceStorageKey
            )
        )
        XCTAssertEqual(restoredProfile.day.themeIndex, -2)
        XCTAssertEqual(restoredProfile.day.customThemeID, deviceADayTheme.id.uuidString)
        XCTAssertEqual(restoredProfile.night.themeIndex, 11)
        XCTAssertNil(restoredProfile.night.customThemeID)

        let storeB = ReaderPreferencesStore(defaults: defaultsB, premiumGate: nil)
        storeB.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-b", systemIsDark: false))
        XCTAssertEqual(storeB.themeIndex, -2)
        let resolvedOption = libraryB.readingTheme(for: storeB, systemScheme: .light)
        XCTAssertEqual(resolvedOption.id, deviceADayTheme.id.uuidString)
        XCTAssertEqual(resolvedOption.storageIndex, -2)
    }

    func testLegacyGlobalAppearanceBackupWithoutCustomThemeIDFallsBackSafelyInsteadOfColliding() async throws {
        // Simulate a backup created before customThemeID existed, referencing local index -1.
        let storeA = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        let rawDraft = try await storeA.editGlobalAppearance(using: library, systemIsDark: false)
        var legacyProfile = rawDraft.globalProfile
        legacyProfile.enabled = true
        legacyProfile.mode = .day
        legacyProfile.day.themeIndex = -1
        legacyProfile.day.customThemeID = nil
        let legacyJSON = try XCTUnwrap(String(data: try JSONEncoder().encode(legacyProfile), encoding: .utf8))
        let validated = try BackupPackage.validatedSettings([
            BackupSettingRecord(
                key: ReaderPreferencesStore.globalAppearanceStorageKey,
                kind: .string,
                value: legacyJSON
            )
        ])

        // Device B has its own custom light theme at -1.
        let suiteB = "ReaderGlobalAppearanceTests.deviceBLegacy.\(UUID().uuidString)"
        let defaultsB = UserDefaults(suiteName: suiteB)!
        let libraryDirB = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderGlobalAppearanceTests-deviceBLegacy-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaultsB.removePersistentDomain(forName: suiteB)
            try? FileManager.default.removeItem(at: libraryDirB)
        }
        let libraryB = ReaderAppearanceLibrary(directory: libraryDirB, defaults: defaultsB)
        let deviceBTheme = try await libraryB.addTheme(
            title: "设备B自定义背景",
            imageData: nil,
            background: "EFECE6",
            text: "222222",
            secondary: "666666"
        )
        XCTAssertEqual(deviceBTheme.storageIndex, -1)

        let fallback = try MeViewModel.applyBackupSettings(
            validated,
            userDefaults: defaultsB,
            appearanceLibrary: libraryB
        )
        XCTAssertTrue(fallback.dayFellBack)
        XCTAssertFalse(fallback.nightFellBack)
        XCTAssertNotNil(fallback.noticeMessage)

        let restoredProfile = try XCTUnwrap(
            ReaderPreferencesStore.decodeAppearanceProfile(
                defaults: defaultsB,
                key: ReaderPreferencesStore.globalAppearanceStorageKey
            )
        )
        XCTAssertEqual(restoredProfile.day.themeIndex, ReaderAppearanceLibrary.defaultDayFallbackThemeIndex)
        XCTAssertNil(restoredProfile.day.customThemeID)
    }

    func testFullBackupRestoreWithLocalNotesAndGlobalAppearanceReloadsAppearanceOnce() async throws {
        let dbFilename = "backup-global-appearance-notes-\(UUID().uuidString).sqlite"
        let appSupportDir = try XCTUnwrap(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ).appendingPathComponent("mtsk")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: appSupportDir.appendingPathComponent(dbFilename + suffix))
            }
        }

        _ = try await library.addTheme(
            title: "本机自定义浅色背景",
            imageData: nil,
            background: "EFECE6",
            text: "222222",
            secondary: "666666"
        )

        let seedStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        let seedDraft = try await seedStore.editGlobalAppearance(using: library, systemIsDark: false)
        var remoteProfile = seedDraft.globalProfile
        remoteProfile.enabled = true
        remoteProfile.mode = .day
        remoteProfile.day.themeIndex = -1
        remoteProfile.day.customThemeID = UUID().uuidString
        remoteProfile.day.layout.lineSpacing = 8
        let remoteProfileJSON = try XCTUnwrap(String(data: try JSONEncoder().encode(remoteProfile), encoding: .utf8))

        let localBook = LocalBook(
            id: "local-book-global-appearance-1",
            title: "测试本地书",
            author: "Tester",
            format: .txt,
            chapters: [],
            navigation: [],
            coverPath: nil,
            importedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let localBookID = LocalBookReadAloudSource.bookID(for: localBook)
        let noteDate = Date(timeIntervalSince1970: 1_710_000_000)
        let localNote = BookAnnotationEntry(
            id: "note-global-appearance-1",
            bookID: localBookID,
            chapterTitle: "第一章",
            chapterIndex: 0,
            utf16Location: 12,
            utf16Length: 6,
            quoteText: "雨声渐起",
            noteText: "同步笔记",
            createdAt: noteDate,
            updatedAt: noteDate
        )

        let package = BackupPackage(
            version: BackupConstants.version,
            exportedAt: noteDate,
            sources: [],
            readingProgress: [],
            searchHistory: [],
            settings: [
                BackupSettingRecord(
                    key: ReaderPreferencesStore.globalAppearanceStorageKey,
                    kind: .string,
                    value: remoteProfileJSON
                )
            ],
            localBookAnnotations: [localNote],
            includesSearchHistory: false
        )

        let container = DependencyContainer(databaseFilename: dbFilename)
        let viewModel = MeViewModel(
            sourceRepository: container.sourceRepository,
            cacheRepository: container.cacheRepository,
            progressRepository: container.progressRepository,
            coverStore: container.coverStore,
            fetchSearchHistoryUseCase: FetchSearchHistoryUseCase(defaults: defaults),
            saveSearchHistoryUseCase: SaveSearchHistoryUseCase(defaults: defaults),
            fetchBookDetailUseCase: container.fetchBookDetailUseCase,
            fetchChapterListUseCase: container.fetchChapterListUseCase,
            fetchChapterContentUseCase: container.fetchChapterContentUseCase,
            userDefaults: defaults,
            bookDataStore: container.backupBookDataStore,
            appearanceLibrary: library
        )

        var globalReloadCount = 0
        let cancellable = ReaderPreferencesStore.globalAppearanceUpdates.sink { [defaults] update in
            if update.defaults === defaults {
                globalReloadCount += 1
            }
        }
        defer { cancellable.cancel() }

        await viewModel.restoreValidatedBackup(package, localBooks: [localBook])

        XCTAssertEqual(globalReloadCount, 1)
        let restoredNotes = try await container.bookAnnotationRepository.fetch(bookID: localBookID)
        XCTAssertEqual(restoredNotes.count, 1)
        XCTAssertEqual(restoredNotes.first?.noteText, "同步笔记")

        let restoredProfile = try XCTUnwrap(
            ReaderPreferencesStore.decodeAppearanceProfile(
                defaults: defaults,
                key: ReaderPreferencesStore.globalAppearanceStorageKey
            )
        )
        XCTAssertEqual(restoredProfile.day.themeIndex, ReaderAppearanceLibrary.defaultDayFallbackThemeIndex)
        XCTAssertNil(restoredProfile.day.customThemeID)

        let msg = try XCTUnwrap(viewModel.actionMessage)
        XCTAssertTrue(msg.contains("已恢复本地书籍笔记 1 条"), "Expected local note restore summary in: \(msg)")
        XCTAssertTrue(msg.contains("全局白天自定义背景"), "Expected global appearance fallback notice in: \(msg)")
    }
}
