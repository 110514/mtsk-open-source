import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import mtsk

/// 壁纸与日 / 夜模式分离后的切换规则、迁移与可读性测试。
@MainActor
final class ReaderAppearanceSeparationTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var libraryDir: URL!
    private var library: ReaderAppearanceLibrary!
    private var previousGate: PremiumGate?

    override func setUp() {
        super.setUp()
        suiteName = "ReaderAppearanceSeparationTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        libraryDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderAppearanceSeparationTests-\(UUID().uuidString)", isDirectory: true)
        previousGate = PremiumGate.current
        PremiumGate.current = nil
        library = ReaderAppearanceLibrary(directory: libraryDir, defaults: defaults)
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: libraryDir)
        library = nil
        libraryDir = nil
        defaults = nil
        suiteName = nil
        PremiumGate.current = previousGate
        previousGate = nil
        super.tearDown()
    }

    private func palette(_ index: Int, isDark: Bool) throws -> ReaderColorTheme {
        try XCTUnwrap(library.colorTheme(for: index, isDark: isDark), "缺少配色主题 \(index)")
    }

    private func wallpaper(_ index: Int) throws -> ReaderWallpaper {
        try XCTUnwrap(library.wallpapers.first(where: { $0.storageIndex == index }), "缺少壁纸 \(index)")
    }

    // MARK: - 切换规则

    func testSelectingLightPaperInNightModeKeepsNightModeAndDimsWallpaper() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.setAppearanceMode(.night)
        let nightPalette = try palette(21, isDark: true)
        let appliedPalette = try await library.selectColorTheme(nightPalette, for: store, systemScheme: .light)
        XCTAssertTrue(appliedPalette)
        let appliedWallpaper = try await library.selectWallpaper(try wallpaper(22), for: store)
        XCTAssertTrue(appliedWallpaper)

        let selection = store.activeAppearanceSelection
        XCTAssertEqual(selection.mode, .night)
        XCTAssertEqual(selection.nightThemeIndex, 21)
        XCTAssertEqual(selection.dayThemeIndex, 0)
        XCTAssertEqual(selection.wallpaperIndex, 22)

        let resolved = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertTrue(resolved.isDark)
        XCTAssertEqual(resolved.palette.storageIndex, 21)
        XCTAssertEqual(resolved.wallpaper?.storageIndex, 22)
        XCTAssertEqual(resolved.wallpaperOpacity, ReaderWallpaper.lightNightOpacity)
        XCTAssertEqual(resolved.option.customBundledImageName, "ReaderPaperYelanDay")
        XCTAssertEqual(resolved.option.textColor, nightPalette.textColor)
    }

    func testSelectingDarkPaperInDayModeKeepsDayModeAndWashesWallpaper() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.setAppearanceMode(.day)
        let dayPalette = try palette(3, isDark: false)
        let appliedPalette = try await library.selectColorTheme(dayPalette, for: store, systemScheme: .light)
        XCTAssertTrue(appliedPalette)
        let appliedWallpaper = try await library.selectWallpaper(try wallpaper(24), for: store)
        XCTAssertTrue(appliedWallpaper)

        let selection = store.activeAppearanceSelection
        XCTAssertEqual(selection.mode, .day)
        XCTAssertEqual(selection.dayThemeIndex, 3)
        XCTAssertEqual(selection.nightThemeIndex, 11)
        XCTAssertEqual(selection.wallpaperIndex, 24)

        let resolved = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertFalse(resolved.isDark)
        XCTAssertEqual(resolved.palette.storageIndex, 3)
        XCTAssertEqual(resolved.wallpaper?.storageIndex, 24)
        XCTAssertEqual(resolved.wallpaperOpacity, ReaderWallpaper.darkDayOpacity)
        XCTAssertEqual(resolved.option.customBundledImageName, "ReaderPaperYelanNight")
        XCTAssertEqual(resolved.option.textColor, dayPalette.textColor)
    }

    func testDayNightToggleKeepsSharedWallpaperAndRemembersEachPalette() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.setAppearanceMode(.day)
        _ = try await library.selectColorTheme(try palette(3, isDark: false), for: store, systemScheme: .light)
        XCTAssertTrue(store.applyColorThemeSelection(index: 2, isDark: true, customID: nil, clearsWallpaper: false))
        _ = try await library.selectWallpaper(try wallpaper(22), for: store)

        let dayTheme = library.readingTheme(for: store, systemScheme: .light)
        library.toggleNight(for: store, current: dayTheme, followsSystem: true)
        let night = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertEqual(store.activeAppearanceMode, .night)
        XCTAssertEqual(night.palette.storageIndex, 2)
        XCTAssertEqual(night.wallpaper?.storageIndex, 22)
        XCTAssertEqual(night.wallpaperOpacity, ReaderWallpaper.lightNightOpacity)

        library.toggleNight(for: store, current: night.option, followsSystem: true)
        let day = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertEqual(store.activeAppearanceMode, .day)
        XCTAssertEqual(day.palette.storageIndex, 3)
        XCTAssertEqual(day.wallpaper?.storageIndex, 22)
        XCTAssertEqual(day.wallpaperOpacity, 1.0)
    }

    func testFollowSystemKeepsWallpaperAndSessionOverrideDoesNotPersist() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertEqual(store.activeAppearanceMode, .system)
        XCTAssertTrue(store.autoDarkMode)
        XCTAssertTrue(store.applyColorThemeSelection(index: 3, isDark: false, customID: nil, clearsWallpaper: false))
        XCTAssertTrue(store.applyColorThemeSelection(index: 21, isDark: true, customID: nil, clearsWallpaper: false))
        _ = try await library.selectWallpaper(try wallpaper(24), for: store)

        let light = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertFalse(light.isDark)
        XCTAssertEqual(light.palette.storageIndex, 3)
        XCTAssertEqual(light.wallpaper?.storageIndex, 24)
        XCTAssertEqual(light.wallpaperOpacity, ReaderWallpaper.darkDayOpacity)

        let dark = library.readingAppearance(for: store, systemScheme: .dark)
        XCTAssertTrue(dark.isDark)
        XCTAssertEqual(dark.palette.storageIndex, 21)
        XCTAssertEqual(dark.wallpaper?.storageIndex, 24)
        XCTAssertEqual(dark.wallpaperOpacity, 1.0)

        // 跟随系统时手动切夜：只写会话覆盖，不落盘，重开阅读器恢复跟随系统。
        library.toggleNight(for: store, current: light.option, followsSystem: true)
        let overriddenScheme = try XCTUnwrap(store.sessionAppearanceOverride)
        let overridden = library.readingAppearance(for: store, systemScheme: overriddenScheme)
        XCTAssertTrue(overridden.isDark)
        XCTAssertEqual(overridden.palette.storageIndex, 21)
        XCTAssertEqual(overridden.wallpaper?.storageIndex, 24)

        let reloaded = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertEqual(reloaded.activeAppearanceMode, .system)
        XCTAssertNil(reloaded.sessionAppearanceOverride)
        let reloadedLight = library.readingAppearance(for: reloaded, systemScheme: .light)
        XCTAssertEqual(reloadedLight.palette.storageIndex, 3)
        XCTAssertEqual(reloadedLight.wallpaper?.storageIndex, 24)
    }

    func testSelectingPureColorThemeOnlyUpdatesCurrentModeAndClearsWallpaper() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.setAppearanceMode(.night)
        XCTAssertTrue(store.applyColorThemeSelection(index: 3, isDark: false, customID: nil, clearsWallpaper: false))
        _ = try await library.selectWallpaper(try wallpaper(22), for: store)

        let applied = try await library.selectColorTheme(try palette(2, isDark: true), for: store, systemScheme: .light)
        XCTAssertTrue(applied)
        let selection = store.activeAppearanceSelection
        XCTAssertEqual(selection.mode, .night)
        XCTAssertEqual(selection.nightThemeIndex, 2)
        XCTAssertEqual(selection.dayThemeIndex, 3)
        XCTAssertNil(selection.wallpaperIndex)
        let resolved = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertEqual(resolved.palette.storageIndex, 2)
        XCTAssertNil(resolved.wallpaper)

        // 夜间模式下选择日间纯色主题：日 / 夜壁纸互通，作为日夜共用的纯色壁纸按当前模式（夜间）浓度适配，
        // 不切回日间、也不篡改两套主题槽。
        let crossTone = try await library.selectColorTheme(try palette(3, isDark: false), for: store, systemScheme: .light)
        XCTAssertTrue(crossTone)
        let afterCrossTone = store.activeAppearanceSelection
        XCTAssertEqual(afterCrossTone.mode, .night)
        XCTAssertEqual(afterCrossTone.nightThemeIndex, 2)
        XCTAssertEqual(afterCrossTone.dayThemeIndex, 3)
        XCTAssertEqual(afterCrossTone.wallpaperIndex, 3)
        let crossResolved = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertTrue(crossResolved.isDark)
        XCTAssertEqual(crossResolved.palette.storageIndex, 2)
        XCTAssertEqual(crossResolved.wallpaper?.storageIndex, 3)
        XCTAssertEqual(crossResolved.wallpaper?.isSolidColor, true)
        XCTAssertEqual(crossResolved.wallpaperOpacity, ReaderWallpaper.lightNightOpacity)
        XCTAssertNil(crossResolved.option.customBundledImageName)
        XCTAssertNil(crossResolved.option.customImageFileName)
        Self.assertColor(
            crossResolved.option.fallbackBackgroundColor,
            equals: Self.composite(try palette(3).baseColor, over: try palette(2).baseColor, opacity: ReaderWallpaper.lightNightOpacity)
        )
        XCTAssertEqual(crossResolved.option.textColor, try palette(2).textColor)

        // 再选回同色调主题：只改本次模式主题槽并清空纯色壁纸。
        let backToSameTone = try await library.selectColorTheme(try palette(21, isDark: true), for: store, systemScheme: .light)
        XCTAssertTrue(backToSameTone)
        XCTAssertEqual(store.activeAppearanceSelection.nightThemeIndex, 21)
        XCTAssertEqual(store.activeAppearanceSelection.dayThemeIndex, 3)
        XCTAssertNil(store.activeAppearanceSelection.wallpaperIndex)
    }

    func testDayModeUsesNightPureColorAsSharedSolidWallpaperAndKeepsBothModeSlots() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.setAppearanceMode(.day)
        let darkTheme = try palette(2, isDark: true)

        let applied = try await library.selectColorTheme(darkTheme, for: store, systemScheme: .light)
        XCTAssertTrue(applied)
        let selection = store.activeAppearanceSelection
        XCTAssertEqual(selection.mode, .day)
        XCTAssertEqual(selection.dayThemeIndex, ReaderColorTheme.dayFallbackIndex)
        XCTAssertEqual(selection.nightThemeIndex, ReaderColorTheme.nightFallbackIndex)
        XCTAssertEqual(selection.wallpaperIndex, 2)

        let day = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertFalse(day.isDark)
        XCTAssertEqual(day.palette.storageIndex, ReaderColorTheme.dayFallbackIndex)
        XCTAssertEqual(day.wallpaper?.storageIndex, 2)
        XCTAssertEqual(day.wallpaper?.isSolidColor, true)
        XCTAssertEqual(day.wallpaperOpacity, ReaderWallpaper.darkDayOpacity)
        Self.assertColor(
            day.option.fallbackBackgroundColor,
            equals: Self.composite(darkTheme.baseColor, over: day.palette.baseColor, opacity: ReaderWallpaper.darkDayOpacity)
        )

        // 切到夜间后同一张纯色壁纸原样铺满，文字仍取夜间模式配色主题。
        library.toggleNight(for: store, current: day.option, followsSystem: true)
        let night = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertEqual(store.activeAppearanceMode, .night)
        XCTAssertTrue(night.isDark)
        XCTAssertEqual(night.wallpaper?.storageIndex, 2)
        XCTAssertEqual(night.wallpaperOpacity, ReaderWallpaper.darkNightOpacity)
        Self.assertColor(night.option.fallbackBackgroundColor, equals: darkTheme.baseColor)
        XCTAssertEqual(night.option.textColor, night.palette.textColor)
    }

    func testFollowSystemKeepsCrossTonePureColorWallpaperAcrossAutomaticSwitches() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertEqual(store.activeAppearanceMode, .system)

        // 跟随系统、当前浅色：选择夜间纯色「夜间」，作为共用纯色壁纸保存。
        let nightTheme = try palette(11, isDark: true)
        XCTAssertTrue(try await library.selectColorTheme(nightTheme, for: store, systemScheme: .light))
        XCTAssertEqual(store.activeAppearanceSelection.wallpaperIndex, 11)

        let light = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertFalse(light.isDark)
        XCTAssertEqual(light.palette.storageIndex, ReaderColorTheme.dayFallbackIndex)
        XCTAssertEqual(light.wallpaper?.storageIndex, 11)
        XCTAssertEqual(light.wallpaperOpacity, ReaderWallpaper.darkDayOpacity)

        // 手机切到深色：同一张壁纸保留，由淡化变为原样，两套主题槽各自生效。
        let dark = library.readingAppearance(for: store, systemScheme: .dark)
        XCTAssertTrue(dark.isDark)
        XCTAssertEqual(dark.palette.storageIndex, ReaderColorTheme.nightFallbackIndex)
        XCTAssertEqual(dark.wallpaper?.storageIndex, 11)
        XCTAssertEqual(dark.wallpaperOpacity, ReaderWallpaper.darkNightOpacity)
        Self.assertColor(dark.option.fallbackBackgroundColor, equals: nightTheme.baseColor)

        // 深色下再选日间纯色「白色」：同样作为共用纯色壁纸，夜间压暗显示。
        let whiteTheme = try palette(0, isDark: false)
        XCTAssertTrue(try await library.selectColorTheme(whiteTheme, for: store, systemScheme: .dark))
        XCTAssertEqual(store.activeAppearanceSelection.wallpaperIndex, 0)
        XCTAssertEqual(store.activeAppearanceSelection.dayThemeIndex, ReaderColorTheme.dayFallbackIndex)
        XCTAssertEqual(store.activeAppearanceSelection.nightThemeIndex, ReaderColorTheme.nightFallbackIndex)
        let whiteAtNight = library.readingAppearance(for: store, systemScheme: .dark)
        XCTAssertTrue(whiteAtNight.isDark)
        XCTAssertEqual(whiteAtNight.wallpaperOpacity, ReaderWallpaper.lightNightOpacity)
        Self.assertColor(
            whiteAtNight.option.fallbackBackgroundColor,
            equals: Self.composite(whiteTheme.baseColor, over: whiteAtNight.palette.baseColor, opacity: ReaderWallpaper.lightNightOpacity)
        )

        // 手机切回浅色：白色纯色壁纸原样铺满。
        let whiteInDay = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertFalse(whiteInDay.isDark)
        XCTAssertEqual(whiteInDay.wallpaper?.storageIndex, 0)
        XCTAssertEqual(whiteInDay.wallpaperOpacity, ReaderWallpaper.lightDayOpacity)
        Self.assertColor(whiteInDay.option.fallbackBackgroundColor, equals: whiteTheme.baseColor)

        // 列表在两套明暗下都列出全部纯色壁纸。
        XCTAssertEqual(library.colorThemes.count, library.colorThemes(for: false).count + library.colorThemes(for: true).count)
        XCTAssertTrue(library.wallpapers.contains { $0.storageIndex == 11 && $0.isSolidColor })
        XCTAssertTrue(library.wallpapers.contains { $0.storageIndex == 0 && $0.isSolidColor })
    }

    func testProfileCrossTonePureColorSelectionWritesSharedWallpaperSlot() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: true))
        var draft = try await store.editGlobalAppearance(using: library, systemIsDark: true)
        draft.globalProfile.enabled = true
        draft.globalProfile.mode = .system
        draft.globalProfile.day.themeIndex = 3
        draft.globalProfile.night.themeIndex = 2
        draft.globalProfile.wallpaperIndex = nil
        try await store.saveBookAppearance(draft, using: library)

        // 夜间（跟随系统深色）下选择日间纯色「白色」：写方案共用壁纸槽，不改两个变体的配色主题。
        XCTAssertTrue(try await library.selectColorTheme(try palette(0, isDark: false), for: store, systemScheme: .dark))
        let selection = store.activeAppearanceSelection
        XCTAssertEqual(selection.mode, .system)
        XCTAssertEqual(selection.dayThemeIndex, 3)
        XCTAssertEqual(selection.nightThemeIndex, 2)
        XCTAssertEqual(selection.wallpaperIndex, 0)
        let dark = library.readingAppearance(for: store, systemScheme: .dark)
        XCTAssertTrue(dark.isDark)
        XCTAssertEqual(dark.palette.storageIndex, 2)
        XCTAssertEqual(dark.wallpaper?.storageIndex, 0)
        XCTAssertEqual(dark.wallpaperOpacity, ReaderWallpaper.lightNightOpacity)

        // 同一方案切回浅色仍是这张纯色壁纸，原样铺满并使用日间配色主题。
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: false))
        let light = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertFalse(light.isDark)
        XCTAssertEqual(light.palette.storageIndex, 3)
        XCTAssertEqual(light.wallpaper?.storageIndex, 0)
        XCTAssertEqual(light.wallpaperOpacity, ReaderWallpaper.lightDayOpacity)

        let stored = try XCTUnwrap(ReaderPreferencesStore.decodeAppearanceProfile(
            defaults: defaults,
            key: ReaderPreferencesStore.globalAppearanceStorageKey
        ))
        XCTAssertEqual(stored.day.themeIndex, 3)
        XCTAssertEqual(stored.night.themeIndex, 2)
        XCTAssertEqual(stored.wallpaperIndex, 0)
    }

    func testCustomPureColorThemeSelectedCrossToneBecomesSolidWallpaperAndClearsOnDelete() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.setAppearanceMode(.night)
        let imported = try await library.addTheme(
            title: "自定义日间纯色",
            imageData: nil,
            background: "F4EFE4",
            text: "222222",
            secondary: "666666"
        )
        let customPalette = try XCTUnwrap(library.colorThemes.first(where: { $0.storageIndex == imported.storageIndex }))
        XCTAssertEqual(library.customThemeTarget(for: imported), .colorTheme(customPalette))

        XCTAssertTrue(try await library.selectColorTheme(customPalette, for: store, systemScheme: .light))
        let selection = store.activeAppearanceSelection
        XCTAssertEqual(selection.mode, .night)
        XCTAssertEqual(selection.nightThemeIndex, ReaderColorTheme.nightFallbackIndex)
        XCTAssertEqual(selection.dayThemeIndex, ReaderColorTheme.dayFallbackIndex)
        XCTAssertEqual(selection.wallpaperIndex, imported.storageIndex)
        XCTAssertEqual(defaults.integer(forKey: ReaderPreferencesStore.nightThemeIndexStorageKey), ReaderColorTheme.nightFallbackIndex)
        XCTAssertNil(defaults.object(forKey: ReaderPreferencesStore.nightThemeCustomIDStorageKey))
        XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey) as? Int, imported.storageIndex)
        XCTAssertEqual(defaults.string(forKey: ReaderPreferencesStore.wallpaperCustomIDStorageKey), imported.id.uuidString)

        let resolved = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertTrue(resolved.isDark)
        XCTAssertEqual(resolved.wallpaper?.storageIndex, imported.storageIndex)
        XCTAssertEqual(resolved.wallpaper?.isSolidColor, true)
        XCTAssertEqual(resolved.wallpaperOpacity, ReaderWallpaper.lightNightOpacity)

        let report = library.themeReferences(for: imported, selectedIndex: store.themeIndex)
        XCTAssertTrue(report.usesDefaultWallpaper)
        XCTAssertTrue(report.isReferenced)
        try library.deleteThemeClearingReferences(imported)
        XCTAssertNil(store.activeAppearanceSelection.wallpaperIndex)
        XCTAssertNil(defaults.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey))
        XCTAssertNil(defaults.object(forKey: ReaderPreferencesStore.wallpaperCustomIDStorageKey))
        XCTAssertEqual(store.activeAppearanceSelection.nightThemeIndex, ReaderColorTheme.nightFallbackIndex)
    }

    func testBackupRestoreReconcilesCustomPureColorSolidWallpaperByID() async throws {
        _ = try await library.addTheme(
            title: "设备占位纯色",
            imageData: nil,
            background: "EEF2F5",
            text: "222222",
            secondary: "666666"
        )
        let imported = try await library.addTheme(
            title: "自定义纯色壁纸",
            imageData: nil,
            background: "F4EFE4",
            text: "222222",
            secondary: "666666"
        )
        XCTAssertEqual(imported.storageIndex, -2)

        // 另一设备备份里该自定义纯色主题占用了 -1：恢复时按 UUID 重新匹配到本机 -2。
        defaults.set(-1, forKey: ReaderPreferencesStore.wallpaperIndexStorageKey)
        defaults.set(imported.id.uuidString, forKey: ReaderPreferencesStore.wallpaperCustomIDStorageKey)
        let result = ReaderPreferencesStore.reconcileStandardAppearanceForRestore(
            in: defaults,
            using: library,
            incomingKeys: [
                ReaderPreferencesStore.wallpaperIndexStorageKey,
                ReaderPreferencesStore.wallpaperCustomIDStorageKey,
                ReaderPreferencesStore.wallpaperVersionStorageKey
            ]
        )
        XCTAssertFalse(result.wallpaperFellBack)
        XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey) as? Int, -2)
        XCTAssertEqual(defaults.string(forKey: ReaderPreferencesStore.wallpaperCustomIDStorageKey), imported.id.uuidString)
        let restored = library.readingAppearance(
            for: ReaderPreferencesStore(defaults: defaults, premiumGate: nil),
            systemScheme: .dark
        )
        XCTAssertEqual(restored.wallpaper?.storageIndex, -2)
        XCTAssertEqual(restored.wallpaper?.isSolidColor, true)
    }

    // MARK: - 旧数据迁移

    func testLegacyStandardThemeMigratesToSeparateSlots() throws {
        defaults.set(24, forKey: "reader.theme.index")
        defaults.set(3, forKey: "reader.theme.previousIndex")
        defaults.set(21, forKey: "reader.theme.preferredNightIndex")
        defaults.set(false, forKey: "tr_autoDarkModel")
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        let selection = store.activeAppearanceSelection
        XCTAssertEqual(selection.mode, .night)
        XCTAssertEqual(selection.dayThemeIndex, 3)
        XCTAssertEqual(selection.nightThemeIndex, 21)
        XCTAssertEqual(selection.wallpaperIndex, 24)
        XCTAssertTrue(selection.hasExplicitWallpaper)

        let resolved = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertTrue(resolved.isDark)
        XCTAssertEqual(resolved.palette.storageIndex, 21)
        XCTAssertEqual(resolved.wallpaper?.storageIndex, 24)
        // 迁移只读旧键，不改写它们。
        XCTAssertEqual(defaults.integer(forKey: "reader.theme.index"), 24)

        // 切回日间：只换配色主题，深宵壁纸保留并按日间浓度淡化。
        library.toggleNight(for: store, current: resolved.option, followsSystem: true)
        let day = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertFalse(day.isDark)
        XCTAssertEqual(day.palette.storageIndex, 3)
        XCTAssertEqual(day.wallpaper?.storageIndex, 24)
        XCTAssertEqual(day.wallpaperOpacity, ReaderWallpaper.darkDayOpacity)
    }

    func testLegacyPureColorThemeDoesNotCreateWallpaper() throws {
        let legacySuite = "\(suiteName!).pure"
        let legacyDefaults = try XCTUnwrap(UserDefaults(suiteName: legacySuite))
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        legacyDefaults.set(21, forKey: "reader.theme.index")
        legacyDefaults.set(20, forKey: "reader.theme.previousIndex")

        let store = ReaderPreferencesStore(defaults: legacyDefaults, premiumGate: nil)
        let selection = store.activeAppearanceSelection
        XCTAssertEqual(selection.mode, .system)
        XCTAssertEqual(selection.dayThemeIndex, 20)
        XCTAssertEqual(selection.nightThemeIndex, 21)
        XCTAssertNil(selection.wallpaperIndex)
    }

    func testLegacyPaperThemeMigratesDayAndNightFallbackPalettes() throws {
        let legacySuite = "\(suiteName!).paper"
        let legacyDefaults = try XCTUnwrap(UserDefaults(suiteName: legacySuite))
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        legacyDefaults.set(22, forKey: "reader.theme.index")

        let store = ReaderPreferencesStore(defaults: legacyDefaults, premiumGate: nil)
        let selection = store.activeAppearanceSelection
        XCTAssertEqual(selection.mode, .system)
        XCTAssertEqual(selection.dayThemeIndex, 12)
        XCTAssertEqual(selection.nightThemeIndex, 11)
        XCTAssertEqual(selection.wallpaperIndex, 22)

        let day = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertEqual(day.palette.storageIndex, 12)
        XCTAssertEqual(day.wallpaper?.storageIndex, 22)
        XCTAssertEqual(day.wallpaperOpacity, 1.0)
        let night = library.readingAppearance(for: store, systemScheme: .dark)
        XCTAssertEqual(night.palette.storageIndex, 11)
        XCTAssertEqual(night.wallpaper?.storageIndex, 22)
        XCTAssertEqual(night.wallpaperOpacity, ReaderWallpaper.lightNightOpacity)
    }

    func testLegacyProfileDerivesStableSharedWallpaperAcrossSystemScheme() throws {
        var layout = ReaderLayoutPreferences(snapshot: ReaderLayoutSnapshot(), fontName: "", layoutPresetID: "default1")
        layout.fontSize = 21
        let legacy = ReaderBookAppearanceProfile(
            enabled: true,
            mode: .system,
            day: .init(themeIndex: 22, layout: layout),
            night: .init(themeIndex: 11, layout: layout)
        )
        XCTAssertNil(legacy.wallpaperVersion)
        defaults.set(try JSONEncoder().encode(legacy), forKey: ReaderPreferencesStore.bookAppearanceStoragePrefix + "book-legacy")

        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-legacy", systemIsDark: false))
        XCTAssertTrue(store.isPerBookAppearanceEnabled)
        let light = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertFalse(light.isDark)
        XCTAssertEqual(light.palette.storageIndex, 12)
        XCTAssertEqual(light.wallpaper?.storageIndex, 22)
        XCTAssertEqual(light.wallpaperOpacity, 1.0)

        // 跟随系统变暗后仍是同一张共用壁纸（来自白天变体的素纸），不会消失或换成另一张。
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-legacy", systemIsDark: true))
        let dark = library.readingAppearance(for: store, systemScheme: .dark)
        XCTAssertTrue(dark.isDark)
        XCTAssertEqual(dark.palette.storageIndex, 11)
        XCTAssertEqual(dark.wallpaper?.storageIndex, 22)
        XCTAssertEqual(dark.wallpaperOpacity, ReaderWallpaper.lightNightOpacity)
    }

    // MARK: - 单书 / 全局方案

    func testProfileSharesSingleWallpaperAcrossDayAndNight() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: false))
        var draft = try await store.editGlobalAppearance(using: library, systemIsDark: false)
        draft.globalProfile.enabled = true
        draft.globalProfile.mode = .system
        draft.globalProfile.day.themeIndex = 3
        draft.globalProfile.night.themeIndex = 2
        draft.globalProfile.wallpaperIndex = 22
        draft.globalProfile.wallpaperCustomID = nil
        try await store.saveBookAppearance(draft, using: library)

        let light = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertEqual(light.palette.storageIndex, 3)
        XCTAssertEqual(light.wallpaper?.storageIndex, 22)
        XCTAssertEqual(light.wallpaperOpacity, 1.0)

        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-a", systemIsDark: true))
        let dark = library.readingAppearance(for: store, systemScheme: .dark)
        XCTAssertEqual(dark.palette.storageIndex, 2)
        XCTAssertEqual(dark.wallpaper?.storageIndex, 22)
        XCTAssertEqual(dark.wallpaperOpacity, ReaderWallpaper.lightNightOpacity)
    }

    func testDisablingGlobalSchemeRestoresDefaultWallpaperAndTheme() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertTrue(store.applyColorThemeSelection(index: 3, isDark: false, customID: nil, clearsWallpaper: false))
        _ = try await library.selectWallpaper(try wallpaper(24), for: store)
        store.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-b", systemIsDark: false))

        var draft = try await store.editGlobalAppearance(using: library, systemIsDark: false)
        draft.globalProfile.enabled = true
        draft.globalProfile.mode = .day
        draft.globalProfile.day.themeIndex = 5
        draft.globalProfile.wallpaperIndex = nil
        try await store.saveBookAppearance(draft, using: library)
        let withScheme = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertEqual(withScheme.palette.storageIndex, 5)
        XCTAssertNil(withScheme.wallpaper)

        var disableDraft = try await store.editGlobalAppearance(using: library, systemIsDark: false)
        disableDraft.globalProfile.enabled = false
        try await store.saveBookAppearance(disableDraft, using: library)
        let restored = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertEqual(restored.palette.storageIndex, 3)
        XCTAssertEqual(restored.wallpaper?.storageIndex, 24)
    }

    // MARK: - 自定义壁纸与删除引用

    func testCustomImageWallpaperSelectsWithoutChangingModeOrPalette() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.setAppearanceMode(.night)
        _ = try await library.selectColorTheme(try palette(11, isDark: true), for: store, systemScheme: .light)

        let imported = try await library.addTheme(title: "浅色测试图", imageData: Self.solidImageData(white: 0.93))
        let customWallpaper = try XCTUnwrap(library.wallpapers.first(where: { $0.storageIndex == imported.storageIndex }))
        XCTAssertTrue(customWallpaper.isCustom)
        XCTAssertTrue(customWallpaper.isLightTone)

        let applied = try await library.selectWallpaper(customWallpaper, for: store)
        XCTAssertTrue(applied)
        let resolved = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertEqual(store.activeAppearanceMode, .night)
        XCTAssertEqual(resolved.palette.storageIndex, 11)
        XCTAssertEqual(resolved.wallpaper?.storageIndex, imported.storageIndex)
        XCTAssertEqual(resolved.wallpaperOpacity, ReaderWallpaper.lightNightOpacity)
        XCTAssertEqual(defaults.string(forKey: ReaderPreferencesStore.wallpaperCustomIDStorageKey), imported.id.uuidString)
        XCTAssertEqual(defaults.integer(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey), imported.storageIndex)
    }

    func testDeletingCustomWallpaperClearsWallpaperSlotWithoutChangingModeOrPalette() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.setAppearanceMode(.night)
        _ = try await library.selectColorTheme(try palette(21, isDark: true), for: store, systemScheme: .light)
        let imported = try await library.addTheme(title: "待删除壁纸", imageData: Self.solidImageData(white: 0.93))
        let customWallpaper = try XCTUnwrap(library.wallpapers.first(where: { $0.storageIndex == imported.storageIndex }))
        _ = try await library.selectWallpaper(customWallpaper, for: store)

        let report = library.themeReferences(for: imported, selectedIndex: store.themeIndex)
        XCTAssertTrue(report.usesDefaultWallpaper)
        XCTAssertTrue(report.isReferenced)

        try library.deleteThemeClearingReferences(imported)
        let resolved = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertEqual(store.activeAppearanceMode, .night)
        XCTAssertEqual(resolved.palette.storageIndex, 21)
        XCTAssertNil(resolved.wallpaper)
        XCTAssertNil(store.activeAppearanceSelection.wallpaperIndex)
    }

    // MARK: - 关闭自动深色保持当前外观

    func testDisablingAutoDarkKeepsCurrentBrightnessPaletteAndSharedWallpaper() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertEqual(store.activeAppearanceMode, .system)
        XCTAssertTrue(store.applyColorThemeSelection(index: 3, isDark: false, customID: nil, clearsWallpaper: false))
        XCTAssertTrue(store.applyColorThemeSelection(index: 2, isDark: true, customID: nil, clearsWallpaper: false))
        _ = try await library.selectWallpaper(try wallpaper(24), for: store)

        // 系统深色时关闭自动深色：锁定为夜间，配色主题与壁纸保持关闭前的解析结果。
        let darkBefore = library.readingAppearance(for: store, systemScheme: .dark)
        XCTAssertTrue(darkBefore.isDark)
        store.setGlobalOrStandardAutoDarkMode(false, systemIsDark: true)
        XCTAssertEqual(store.activeAppearanceMode, .night)
        let darkAfter = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertTrue(darkAfter.isDark)
        XCTAssertEqual(darkAfter.palette.storageIndex, darkBefore.palette.storageIndex)
        XCTAssertEqual(darkAfter.wallpaper?.storageIndex, darkBefore.wallpaper?.storageIndex)
        XCTAssertEqual(darkAfter.wallpaperOpacity, darkBefore.wallpaperOpacity)

        // 重新跟随系统后，在系统浅色时关闭：锁定为日间，同样不改变配色主题与壁纸。
        store.setGlobalOrStandardAutoDarkMode(true, systemIsDark: true)
        XCTAssertEqual(store.activeAppearanceMode, .system)
        let lightBefore = library.readingAppearance(for: store, systemScheme: .light)
        XCTAssertFalse(lightBefore.isDark)
        store.setGlobalOrStandardAutoDarkMode(false, systemIsDark: false)
        XCTAssertEqual(store.activeAppearanceMode, .day)
        let lightAfter = library.readingAppearance(for: store, systemScheme: .dark)
        XCTAssertFalse(lightAfter.isDark)
        XCTAssertEqual(lightAfter.palette.storageIndex, lightBefore.palette.storageIndex)
        XCTAssertEqual(lightAfter.wallpaper?.storageIndex, lightBefore.wallpaper?.storageIndex)
        XCTAssertEqual(lightAfter.wallpaperOpacity, lightBefore.wallpaperOpacity)
    }

    func testPDFImageLayoutDayNightToggleFromFollowSystemTurnsNightFirst() {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertEqual(store.activeAppearanceMode, .system)
        let initial = library.readingAppearance(for: store, systemScheme: nil)
        XCTAssertFalse(initial.isDark)

        library.toggleNight(for: store, current: initial.option, followsSystem: false)
        XCTAssertEqual(store.activeAppearanceMode, .night)
        let night = library.readingAppearance(for: store, systemScheme: nil)
        XCTAssertTrue(night.isDark)
        XCTAssertEqual(night.palette.storageIndex, ReaderColorTheme.nightFallbackIndex)

        library.toggleNight(for: store, current: night.option, followsSystem: false)
        XCTAssertEqual(store.activeAppearanceMode, .day)
        XCTAssertFalse(library.readingAppearance(for: store, systemScheme: nil).isDark)
    }

    func testExplicitAutoDarkModeSetterLocksCurrentDisplayedBrightness() {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertTrue(store.applyColorThemeSelection(index: 3, isDark: false, customID: nil, clearsWallpaper: false))
        XCTAssertTrue(store.applyColorThemeSelection(index: 2, isDark: true, customID: nil, clearsWallpaper: false))

        store.setAutoDarkMode(false, systemIsDark: true)
        XCTAssertEqual(store.activeAppearanceMode, .night)
        XCTAssertFalse(store.autoDarkMode)
        XCTAssertTrue(library.readingAppearance(for: store, systemScheme: .light).isDark)
        XCTAssertEqual(library.readingAppearance(for: store, systemScheme: .light).palette.storageIndex, 2)

        store.setAutoDarkMode(true, systemIsDark: false)
        XCTAssertEqual(store.activeAppearanceMode, .system)
        XCTAssertTrue(store.autoDarkMode)
        XCTAssertFalse(library.readingAppearance(for: store, systemScheme: .light).isDark)

        store.setAutoDarkMode(false, systemIsDark: false)
        XCTAssertEqual(store.activeAppearanceMode, .day)
        XCTAssertFalse(store.autoDarkMode)
        XCTAssertFalse(library.readingAppearance(for: store, systemScheme: .dark).isDark)
        XCTAssertEqual(library.readingAppearance(for: store, systemScheme: .dark).palette.storageIndex, 3)
    }

    // MARK: - 默认层自定义配色主题的 ID 持久化与跨设备恢复

    func testCustomColorThemeCustomIDPersistsAndClearsForStandardSlot() async throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        let imported = try await library.addTheme(
            title: "自定义日间纯色",
            imageData: nil,
            background: "F4EFE4",
            text: "222222",
            secondary: "666666"
        )
        let customPalette = try XCTUnwrap(library.colorThemes.first(where: { $0.storageIndex == imported.storageIndex }))
        let applied = try await library.selectColorTheme(customPalette, for: store, systemScheme: .light)
        XCTAssertTrue(applied)
        XCTAssertEqual(defaults.integer(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey), imported.storageIndex)
        XCTAssertEqual(defaults.string(forKey: ReaderPreferencesStore.dayThemeCustomIDStorageKey), imported.id.uuidString)

        // 改回内置纯色主题时移除自定义 ID。
        XCTAssertTrue(store.applyColorThemeSelection(index: 3, isDark: false, customID: nil, clearsWallpaper: false))
        XCTAssertEqual(defaults.integer(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey), 3)
        XCTAssertNil(defaults.object(forKey: ReaderPreferencesStore.dayThemeCustomIDStorageKey))

        // 删除被引用的自定义纯色主题：主题槽回退默认日间主题，同时清理自定义 ID。
        _ = try await library.selectColorTheme(customPalette, for: store, systemScheme: .light)
        try library.deleteThemeClearingReferences(imported)
        XCTAssertEqual(defaults.integer(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey), ReaderColorTheme.dayFallbackIndex)
        XCTAssertNil(defaults.object(forKey: ReaderPreferencesStore.dayThemeCustomIDStorageKey))
        XCTAssertEqual(store.activeAppearanceSelection.dayThemeIndex, ReaderColorTheme.dayFallbackIndex)
    }

    func testBackupRestoreReconcilesStandardCustomThemeByIDAcrossDevices() async throws {
        // 设备 A：导入一个自定义日间纯色主题并选为默认日间主题（本机索引 -1）。
        let suiteA = "\(suiteName!).restoreA"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suiteA))
        let dirA = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderAppearanceSeparationTests-restoreA-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            try? FileManager.default.removeItem(at: dirA)
        }
        let libraryA = ReaderAppearanceLibrary(directory: dirA, defaults: defaultsA)
        let storeA = ReaderPreferencesStore(defaults: defaultsA, premiumGate: nil)
        let imported = try await libraryA.addTheme(
            title: "自定义日间纯色",
            imageData: nil,
            background: "F4EFE4",
            text: "222222",
            secondary: "666666"
        )
        let paletteA = try XCTUnwrap(libraryA.colorThemes.first(where: { $0.storageIndex == imported.storageIndex }))
        XCTAssertTrue(try await libraryA.selectColorTheme(paletteA, for: storeA, systemScheme: .light))
        let records = try MeViewModel.collectBackupSettings(userDefaults: defaultsA, appearanceLibrary: libraryA)
        let validated = try BackupPackage.validatedSettings(records)

        // 设备 B：同一 UUID 的自定义主题落在另一个负索引 -2（本机 -1 是另一款主题），恢复后应按 ID 重映射。
        let suiteB = "\(suiteName!).restoreB"
        let defaultsB = try XCTUnwrap(UserDefaults(suiteName: suiteB))
        let dirB = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderAppearanceSeparationTests-restoreB-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaultsB.removePersistentDomain(forName: suiteB)
            try? FileManager.default.removeItem(at: dirB)
        }
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let unrelated = ReaderImportedTheme(
            id: UUID(), storageIndex: -1, title: "本机其他自定义", imageFileName: nil, bundledImageName: nil,
            style: .fill, backgroundHex: "EEF2F5", textHex: "222222", secondaryHex: "666666", imageOpacity: nil
        )
        let matching = ReaderImportedTheme(
            id: imported.id, storageIndex: -2, title: imported.title, imageFileName: nil, bundledImageName: nil,
            style: .fill, backgroundHex: "F4EFE4", textHex: "222222", secondaryHex: "666666", imageOpacity: nil
        )
        let manifest = try JSONEncoder().encode(
            RestoreTestManifest(fonts: [], themes: [unrelated, matching], nextThemeIndex: -3)
        )
        try manifest.write(to: dirB.appendingPathComponent("manifest.json"), options: .atomic)
        let libraryB = ReaderAppearanceLibrary(directory: dirB, defaults: defaultsB)
        XCTAssertNil(libraryB.loadError)

        let fallbackB = try MeViewModel.applyBackupSettings(validated, userDefaults: defaultsB, appearanceLibrary: libraryB)
        XCTAssertFalse(fallbackB.hasFallback)
        XCTAssertEqual(defaultsB.object(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey) as? Int, -2)
        XCTAssertEqual(defaultsB.string(forKey: ReaderPreferencesStore.dayThemeCustomIDStorageKey), imported.id.uuidString)
        let storeB = ReaderPreferencesStore(defaults: defaultsB, premiumGate: nil)
        let resolvedB = libraryB.readingAppearance(for: storeB, systemScheme: .light)
        XCTAssertEqual(resolvedB.palette.id, imported.id.uuidString)
        XCTAssertEqual(resolvedB.palette.storageIndex, -2)

        // 设备 C：没有该 UUID 的自定义主题，恢复时回退默认日间主题并上报。
        let suiteC = "\(suiteName!).restoreC"
        let defaultsC = try XCTUnwrap(UserDefaults(suiteName: suiteC))
        let dirC = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderAppearanceSeparationTests-restoreC-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaultsC.removePersistentDomain(forName: suiteC)
            try? FileManager.default.removeItem(at: dirC)
        }
        let libraryC = ReaderAppearanceLibrary(directory: dirC, defaults: defaultsC)
        let fallbackC = try MeViewModel.applyBackupSettings(validated, userDefaults: defaultsC, appearanceLibrary: libraryC)
        XCTAssertTrue(fallbackC.standardDayFellBack)
        XCTAssertFalse(fallbackC.standardNightFellBack)
        XCTAssertTrue(fallbackC.hasFallback)
        XCTAssertEqual(defaultsC.object(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey) as? Int, ReaderColorTheme.dayFallbackIndex)
        XCTAssertNil(defaultsC.object(forKey: ReaderPreferencesStore.dayThemeCustomIDStorageKey))
        XCTAssertTrue(fallbackC.noticeMessage?.contains("默认日间") == true)
    }

    // MARK: - 恢复兼容性（已迁移目标 / 无壁纸语义 / 活跃 store 同步）

    func testLegacyBackupRestoreMigratesIntoNewSlotsOnMigratedTarget() throws {
        // 已升级并落盘新槽的目标：日间配色 0、模式 day、带壁纸 22。
        let storeBefore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        storeBefore.setAppearanceMode(.day)
        XCTAssertTrue(storeBefore.applyColorThemeSelection(index: 0, isDark: false, customID: nil, clearsWallpaper: false))
        XCTAssertTrue(storeBefore.applyWallpaperSelection(index: 22, customID: nil))
        XCTAssertEqual(defaults.string(forKey: ReaderPreferencesStore.appearanceModeStorageKey), "day")
        XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey) as? Int, 0)
        XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey) as? Int, 22)
        let activeStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)

        // 旧包只含旧键：另一内置日间主题 4 + 自动深色开启。
        let legacyRecords = try BackupPackage.validatedSettings([
            BackupSettingRecord(key: "reader.theme.index", kind: .int, value: "4"),
            BackupSettingRecord(key: "tr_autoDarkModel", kind: .bool, value: "true")
        ])
        _ = try MeViewModel.applyBackupSettings(
            legacyRecords,
            userDefaults: defaults,
            appearanceLibrary: library,
            migrationSafeArea: .zero
        )

        XCTAssertEqual(defaults.string(forKey: ReaderPreferencesStore.appearanceModeStorageKey), "system")
        XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey) as? Int, 4)
        XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.nightThemeIndexStorageKey) as? Int, ReaderColorTheme.nightFallbackIndex)
        XCTAssertNil(defaults.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey))
        XCTAssertNil(defaults.object(forKey: ReaderPreferencesStore.wallpaperCustomIDStorageKey))
        XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.wallpaperVersionStorageKey) as? Int, 1)
        XCTAssertEqual(defaults.integer(forKey: "reader.theme.index"), 4)
        XCTAssertEqual(defaults.object(forKey: "tr_autoDarkModel") as? Bool, true)

        let recreated = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertEqual(recreated.activeAppearanceSelection.mode, .system)
        XCTAssertEqual(recreated.activeAppearanceSelection.dayThemeIndex, 4)
        XCTAssertEqual(recreated.activeAppearanceSelection.nightThemeIndex, ReaderColorTheme.nightFallbackIndex)
        XCTAssertNil(recreated.activeAppearanceSelection.wallpaperIndex)
        XCTAssertTrue(recreated.autoDarkMode)

        // 已打开的活跃 store 经通知同步到相同结果。
        XCTAssertEqual(activeStore.standardAppearanceMode, .system)
        XCTAssertEqual(activeStore.standardDayThemeIndex, 4)
        XCTAssertEqual(activeStore.standardNightThemeIndex, ReaderColorTheme.nightFallbackIndex)
        XCTAssertNil(activeStore.standardWallpaperIndex)
    }

    func testLegacyBackupRestoreMapsPaperAndDarkThemesIntoNewSlots() throws {
        // 已迁移目标（日间 3、壁纸 24）恢复旧包中的纸张主题 22。
        let paperSuite = "\(suiteName!).legacyPaperRestore"
        let paperDefaults = try XCTUnwrap(UserDefaults(suiteName: paperSuite))
        defer { paperDefaults.removePersistentDomain(forName: paperSuite) }
        let paperStore = ReaderPreferencesStore(defaults: paperDefaults, premiumGate: nil)
        paperStore.setAppearanceMode(.day)
        XCTAssertTrue(paperStore.applyColorThemeSelection(index: 3, isDark: false, customID: nil, clearsWallpaper: false))
        XCTAssertTrue(paperStore.applyWallpaperSelection(index: 24, customID: nil))
        let paperLegacyRecords = try BackupPackage.validatedSettings([
            BackupSettingRecord(key: "reader.theme.index", kind: .int, value: "22"),
            BackupSettingRecord(key: "tr_autoDarkModel", kind: .bool, value: "true")
        ])
        _ = try MeViewModel.applyBackupSettings(
            paperLegacyRecords,
            userDefaults: paperDefaults,
            appearanceLibrary: library,
            migrationSafeArea: .zero
        )
        let paperRecreated = ReaderPreferencesStore(defaults: paperDefaults, premiumGate: nil)
        XCTAssertEqual(paperRecreated.activeAppearanceSelection.mode, .system)
        XCTAssertEqual(paperRecreated.activeAppearanceSelection.dayThemeIndex, ReaderColorTheme.dayFallbackIndex)
        XCTAssertEqual(paperRecreated.activeAppearanceSelection.nightThemeIndex, ReaderColorTheme.nightFallbackIndex)
        XCTAssertEqual(paperRecreated.activeAppearanceSelection.wallpaperIndex, 22)
        XCTAssertEqual(paperDefaults.object(forKey: ReaderPreferencesStore.wallpaperVersionStorageKey) as? Int, 1)

        // 空目标恢复旧包：固定夜间的深色配色 21。
        let darkSuite = "\(suiteName!).legacyDarkRestore"
        let darkDefaults = try XCTUnwrap(UserDefaults(suiteName: darkSuite))
        defer { darkDefaults.removePersistentDomain(forName: darkSuite) }
        let darkLegacyRecords = try BackupPackage.validatedSettings([
            BackupSettingRecord(key: "reader.theme.index", kind: .int, value: "21"),
            BackupSettingRecord(key: "tr_autoDarkModel", kind: .bool, value: "false")
        ])
        _ = try MeViewModel.applyBackupSettings(
            darkLegacyRecords,
            userDefaults: darkDefaults,
            appearanceLibrary: library,
            migrationSafeArea: .zero
        )
        let darkRecreated = ReaderPreferencesStore(defaults: darkDefaults, premiumGate: nil)
        XCTAssertEqual(darkRecreated.activeAppearanceSelection.mode, .night)
        XCTAssertEqual(darkRecreated.activeAppearanceSelection.dayThemeIndex, ReaderColorTheme.dayFallbackIndex)
        XCTAssertEqual(darkRecreated.activeAppearanceSelection.nightThemeIndex, 21)
        XCTAssertNil(darkRecreated.activeAppearanceSelection.wallpaperIndex)
        XCTAssertEqual(darkDefaults.integer(forKey: "reader.theme.index"), 21)
        XCTAssertEqual(darkDefaults.object(forKey: "tr_autoDarkModel") as? Bool, false)
    }

    func testLayoutOnlyRestoreKeepsMigratedAppearanceAndWallpaper() throws {
        let store = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        store.setAppearanceMode(.day)
        XCTAssertTrue(store.applyColorThemeSelection(index: 3, isDark: false, customID: nil, clearsWallpaper: false))
        XCTAssertTrue(store.applyWallpaperSelection(index: 22, customID: nil))

        _ = try MeViewModel.applyBackupSettings(
            [BackupSettingRecord(key: "tr_fontSize", kind: .double, value: "26")],
            userDefaults: defaults,
            appearanceLibrary: library,
            migrationSafeArea: .zero
        )

        XCTAssertEqual(defaults.string(forKey: ReaderPreferencesStore.appearanceModeStorageKey), "day")
        XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey) as? Int, 3)
        XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.nightThemeIndexStorageKey) as? Int, ReaderColorTheme.nightFallbackIndex)
        XCTAssertNil(defaults.object(forKey: ReaderPreferencesStore.dayThemeCustomIDStorageKey))
        XCTAssertNil(defaults.object(forKey: ReaderPreferencesStore.nightThemeCustomIDStorageKey))
        XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey) as? Int, 22)
        XCTAssertNil(defaults.object(forKey: ReaderPreferencesStore.wallpaperCustomIDStorageKey))
        XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.wallpaperVersionStorageKey) as? Int, 1)
        XCTAssertEqual(defaults.integer(forKey: "reader.theme.index"), 3)
        XCTAssertEqual(defaults.object(forKey: "tr_autoDarkModel") as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: "tr_fontSize") as? Double, 26)
    }

    func testNewFormatBackupWithoutWallpaperClearsTargetWallpaper() throws {
        // 源设备：先选壁纸 24，再切回纯色主题 3（清除壁纸）。
        let sourceSuite = "\(suiteName!).noWallpaperSource"
        let sourceDefaults = try XCTUnwrap(UserDefaults(suiteName: sourceSuite))
        defer { sourceDefaults.removePersistentDomain(forName: sourceSuite) }
        let sourceStore = ReaderPreferencesStore(defaults: sourceDefaults, premiumGate: nil)
        sourceStore.setAppearanceMode(.day)
        XCTAssertTrue(sourceStore.applyColorThemeSelection(index: 5, isDark: false, customID: nil, clearsWallpaper: false))
        XCTAssertTrue(sourceStore.applyWallpaperSelection(index: 24, customID: nil))
        XCTAssertTrue(sourceStore.applyColorThemeSelection(index: 3, isDark: false, customID: nil, clearsWallpaper: true))
        XCTAssertNil(sourceDefaults.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey))
        XCTAssertEqual(sourceDefaults.object(forKey: ReaderPreferencesStore.wallpaperVersionStorageKey) as? Int, 1)

        let records = try MeViewModel.collectBackupSettings(userDefaults: sourceDefaults, appearanceLibrary: library)
        XCTAssertTrue(records.contains { $0.key == ReaderPreferencesStore.wallpaperVersionStorageKey && $0.value == "1" })
        XCTAssertFalse(records.contains { $0.key == ReaderPreferencesStore.wallpaperIndexStorageKey })
        let validated = try BackupPackage.validatedSettings(records)

        // 目标设备：已升级，带壁纸 22 与日间配色 5。
        let targetStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        targetStore.setAppearanceMode(.day)
        XCTAssertTrue(targetStore.applyColorThemeSelection(index: 5, isDark: false, customID: nil, clearsWallpaper: false))
        XCTAssertTrue(targetStore.applyWallpaperSelection(index: 22, customID: nil))
        let activeTarget = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)

        _ = try MeViewModel.applyBackupSettings(
            validated,
            userDefaults: defaults,
            appearanceLibrary: library,
            migrationSafeArea: .zero
        )

        // 源设备明确无壁纸 → 清掉目标旧壁纸并同步活跃 store。
        XCTAssertNil(defaults.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey))
        XCTAssertNil(defaults.object(forKey: ReaderPreferencesStore.wallpaperCustomIDStorageKey))
        XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.wallpaperVersionStorageKey) as? Int, 1)
        XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey) as? Int, 3)
        XCTAssertNil(activeTarget.standardWallpaperIndex)
        XCTAssertNil(activeTarget.activeAppearanceSelection.wallpaperIndex)

        // 对照：不含外观槽键的恢复（仅排版）不触碰目标壁纸。
        let untouchedStore = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        XCTAssertTrue(untouchedStore.applyWallpaperSelection(index: 24, customID: nil))
        _ = try MeViewModel.applyBackupSettings(
            [BackupSettingRecord(key: "reader.line.spacing", kind: .double, value: "10")],
            userDefaults: defaults,
            appearanceLibrary: library,
            migrationSafeArea: .zero
        )
        XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey) as? Int, 24)
    }

    func testNewFormatBackupWithAppearanceKeysButNoVersionRecordStillClearsTargetWallpaper() throws {
        // 兼容尚未写入版本标记的新格式记录：含配色槽键但无壁纸记录，同样视为源设备明确无壁纸。
        let compatSuite = "\(suiteName!).compatNoVersion"
        let compatDefaults = try XCTUnwrap(UserDefaults(suiteName: compatSuite))
        defer { compatDefaults.removePersistentDomain(forName: compatSuite) }
        let compatStore = ReaderPreferencesStore(defaults: compatDefaults, premiumGate: nil)
        compatStore.setAppearanceMode(.day)
        XCTAssertTrue(compatStore.applyColorThemeSelection(index: 3, isDark: false, customID: nil, clearsWallpaper: false))
        XCTAssertTrue(compatStore.applyWallpaperSelection(index: 24, customID: nil))

        _ = try MeViewModel.applyBackupSettings(
            [
                BackupSettingRecord(key: ReaderPreferencesStore.appearanceModeStorageKey, kind: .string, value: "day"),
                BackupSettingRecord(key: ReaderPreferencesStore.dayThemeIndexStorageKey, kind: .int, value: "5"),
                BackupSettingRecord(key: ReaderPreferencesStore.nightThemeIndexStorageKey, kind: .int, value: "11")
            ],
            userDefaults: compatDefaults,
            appearanceLibrary: library,
            migrationSafeArea: .zero
        )

        XCTAssertNil(compatDefaults.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey))
        XCTAssertNil(compatDefaults.object(forKey: ReaderPreferencesStore.wallpaperCustomIDStorageKey))
        XCTAssertEqual(compatDefaults.object(forKey: ReaderPreferencesStore.wallpaperVersionStorageKey) as? Int, 1)
        XCTAssertEqual(compatDefaults.object(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey) as? Int, 5)
    }

    func testRestoringCustomThemeIntoActiveStoreKeepsUUIDAndReexportsIt() async throws {
        // 设备 A：导入自定义日间纯色主题并选为默认日间主题。
        let suiteA = "\(suiteName!).activeRestoreA"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suiteA))
        let dirA = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderAppearanceSeparationTests-activeRestoreA-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            try? FileManager.default.removeItem(at: dirA)
        }
        let libraryA = ReaderAppearanceLibrary(directory: dirA, defaults: defaultsA)
        let storeA = ReaderPreferencesStore(defaults: defaultsA, premiumGate: nil)
        let imported = try await libraryA.addTheme(
            title: "自定义日间纯色",
            imageData: nil,
            background: "F4EFE4",
            text: "222222",
            secondary: "666666"
        )
        let paletteA = try XCTUnwrap(libraryA.colorThemes.first(where: { $0.storageIndex == imported.storageIndex }))
        XCTAssertTrue(try await libraryA.selectColorTheme(paletteA, for: storeA, systemScheme: .light))
        let recordsA = try MeViewModel.collectBackupSettings(userDefaults: defaultsA, appearanceLibrary: libraryA)
        let validated = try BackupPackage.validatedSettings(recordsA)
        XCTAssertTrue(validated.contains {
            $0.key == ReaderPreferencesStore.dayThemeCustomIDStorageKey && $0.value == imported.id.uuidString
        })

        // 设备 B：先创建活跃 store（日间为内置色、无壁纸），再恢复同一 UUID 落在另一负索引的主题。
        let suiteB = "\(suiteName!).activeRestoreB"
        let defaultsB = try XCTUnwrap(UserDefaults(suiteName: suiteB))
        let dirB = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderAppearanceSeparationTests-activeRestoreB-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaultsB.removePersistentDomain(forName: suiteB)
            try? FileManager.default.removeItem(at: dirB)
        }
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let unrelated = ReaderImportedTheme(
            id: UUID(), storageIndex: -1, title: "本机其他自定义", imageFileName: nil, bundledImageName: nil,
            style: .fill, backgroundHex: "EEF2F5", textHex: "222222", secondaryHex: "666666", imageOpacity: nil
        )
        let matching = ReaderImportedTheme(
            id: imported.id, storageIndex: -2, title: imported.title, imageFileName: nil, bundledImageName: nil,
            style: .fill, backgroundHex: "F4EFE4", textHex: "222222", secondaryHex: "666666", imageOpacity: nil
        )
        try JSONEncoder().encode(
            RestoreTestManifest(fonts: [], themes: [unrelated, matching], nextThemeIndex: -3)
        ).write(to: dirB.appendingPathComponent("manifest.json"), options: .atomic)
        let libraryB = ReaderAppearanceLibrary(directory: dirB, defaults: defaultsB)
        XCTAssertNil(libraryB.loadError)

        let activeStore = ReaderPreferencesStore(defaults: defaultsB, premiumGate: nil)
        activeStore.setAppearanceMode(.day)
        XCTAssertTrue(activeStore.applyColorThemeSelection(index: 3, isDark: false, customID: nil, clearsWallpaper: true))
        XCTAssertEqual(defaultsB.object(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey) as? Int, 3)
        XCTAssertNil(defaultsB.object(forKey: ReaderPreferencesStore.dayThemeCustomIDStorageKey))

        let fallback = try MeViewModel.applyBackupSettings(
            validated,
            userDefaults: defaultsB,
            appearanceLibrary: libraryB,
            migrationSafeArea: .zero
        )
        XCTAssertFalse(fallback.hasFallback)

        // 落盘保留恢复的负索引与 UUID（不被活跃 store 的 didSet 用内存旧 nil 覆盖）。
        XCTAssertEqual(defaultsB.object(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey) as? Int, -2)
        XCTAssertEqual(defaultsB.string(forKey: ReaderPreferencesStore.dayThemeCustomIDStorageKey), imported.id.uuidString)
        XCTAssertNil(defaultsB.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey))
        XCTAssertNil(defaultsB.object(forKey: ReaderPreferencesStore.wallpaperCustomIDStorageKey))

        // 活跃 store 同步到恢复后的内存状态。
        XCTAssertEqual(activeStore.standardDayThemeIndex, -2)
        XCTAssertEqual(activeStore.activeAppearanceSelection.dayThemeIndex, -2)
        XCTAssertNil(activeStore.activeAppearanceSelection.wallpaperIndex)
        XCTAssertEqual(libraryB.readingAppearance(for: activeStore, systemScheme: .light).palette.id, imported.id.uuidString)

        // 再次导出仍携带同一 UUID，跨设备恢复不会回退为默认。
        let reexported = try MeViewModel.collectBackupSettings(userDefaults: defaultsB, appearanceLibrary: libraryB)
        XCTAssertTrue(reexported.contains {
            $0.key == ReaderPreferencesStore.dayThemeIndexStorageKey && $0.value == "-2"
        })
        XCTAssertTrue(reexported.contains {
            $0.key == ReaderPreferencesStore.dayThemeCustomIDStorageKey && $0.value == imported.id.uuidString
        })
    }

    func testLegacySameWallpaperReselectionMaterializesFullSlotsBeforeVersionMarker() throws {
        // 固定夜间对照：旧键只有 reader.theme.index=24（深宵）与 tr_autoDarkModel=false。
        let nightSuite = "\(suiteName!).legacySameWallpaperNight"
        let nightDefaults = try XCTUnwrap(UserDefaults(suiteName: nightSuite))
        defer { nightDefaults.removePersistentDomain(forName: nightSuite) }
        nightDefaults.set(24, forKey: "reader.theme.index")
        nightDefaults.set(false, forKey: "tr_autoDarkModel")

        let nightStore = ReaderPreferencesStore(defaults: nightDefaults, premiumGate: nil)
        XCTAssertEqual(nightStore.activeAppearanceSelection.mode, .night)
        XCTAssertEqual(nightStore.activeAppearanceSelection.dayThemeIndex, ReaderColorTheme.dayFallbackIndex)
        XCTAssertEqual(nightStore.activeAppearanceSelection.nightThemeIndex, ReaderColorTheme.nightFallbackIndex)
        XCTAssertEqual(nightStore.activeAppearanceSelection.wallpaperIndex, 24)
        XCTAssertNil(nightDefaults.object(forKey: ReaderPreferencesStore.wallpaperVersionStorageKey))
        XCTAssertNil(nightDefaults.object(forKey: ReaderPreferencesStore.appearanceModeStorageKey))

        // 尚未落盘完整新槽时重选同一张壁纸：必须物化完整外观槽，而不是只写壁纸 + 版本标记。
        XCTAssertTrue(nightStore.applyWallpaperSelection(index: 24, customID: nil))
        XCTAssertEqual(nightDefaults.string(forKey: ReaderPreferencesStore.appearanceModeStorageKey), "night")
        XCTAssertEqual(nightDefaults.object(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey) as? Int, ReaderColorTheme.dayFallbackIndex)
        XCTAssertEqual(nightDefaults.object(forKey: ReaderPreferencesStore.nightThemeIndexStorageKey) as? Int, ReaderColorTheme.nightFallbackIndex)
        XCTAssertEqual(nightDefaults.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey) as? Int, 24)
        XCTAssertEqual(nightDefaults.object(forKey: ReaderPreferencesStore.wallpaperVersionStorageKey) as? Int, 1)
        XCTAssertEqual(nightDefaults.object(forKey: "tr_autoDarkModel") as? Bool, false)

        // 重启 store 仍为固定夜间与壁纸 24。
        let nightReloaded = ReaderPreferencesStore(defaults: nightDefaults, premiumGate: nil)
        XCTAssertEqual(nightReloaded.activeAppearanceSelection.mode, .night)
        XCTAssertFalse(nightReloaded.autoDarkMode)
        XCTAssertEqual(nightReloaded.activeAppearanceSelection.dayThemeIndex, ReaderColorTheme.dayFallbackIndex)
        XCTAssertEqual(nightReloaded.activeAppearanceSelection.nightThemeIndex, ReaderColorTheme.nightFallbackIndex)
        XCTAssertEqual(nightReloaded.activeAppearanceSelection.wallpaperIndex, 24)
        let nightResolved = library.readingAppearance(for: nightReloaded, systemScheme: .light)
        XCTAssertTrue(nightResolved.isDark)
        XCTAssertEqual(nightResolved.wallpaper?.storageIndex, 24)

        // 固定日间对照：旧键只有 reader.theme.index=22（白天纸张）与 tr_autoDarkModel=false。
        let daySuite = "\(suiteName!).legacySameWallpaperDay"
        let dayDefaults = try XCTUnwrap(UserDefaults(suiteName: daySuite))
        defer { dayDefaults.removePersistentDomain(forName: daySuite) }
        dayDefaults.set(22, forKey: "reader.theme.index")
        dayDefaults.set(false, forKey: "tr_autoDarkModel")

        let dayStore = ReaderPreferencesStore(defaults: dayDefaults, premiumGate: nil)
        XCTAssertEqual(dayStore.activeAppearanceSelection.mode, .day)
        XCTAssertEqual(dayStore.activeAppearanceSelection.wallpaperIndex, 22)
        XCTAssertTrue(dayStore.applyWallpaperSelection(index: 22, customID: nil))
        XCTAssertEqual(dayDefaults.string(forKey: ReaderPreferencesStore.appearanceModeStorageKey), "day")
        XCTAssertEqual(dayDefaults.object(forKey: ReaderPreferencesStore.dayThemeIndexStorageKey) as? Int, ReaderColorTheme.dayFallbackIndex)
        XCTAssertEqual(dayDefaults.object(forKey: ReaderPreferencesStore.nightThemeIndexStorageKey) as? Int, ReaderColorTheme.nightFallbackIndex)
        XCTAssertEqual(dayDefaults.object(forKey: ReaderPreferencesStore.wallpaperIndexStorageKey) as? Int, 22)
        XCTAssertEqual(dayDefaults.object(forKey: ReaderPreferencesStore.wallpaperVersionStorageKey) as? Int, 1)

        let dayReloaded = ReaderPreferencesStore(defaults: dayDefaults, premiumGate: nil)
        XCTAssertEqual(dayReloaded.activeAppearanceSelection.mode, .day)
        XCTAssertFalse(dayReloaded.autoDarkMode)
        XCTAssertEqual(dayReloaded.activeAppearanceSelection.wallpaperIndex, 22)
        let dayResolved = library.readingAppearance(for: dayReloaded, systemScheme: .dark)
        XCTAssertFalse(dayResolved.isDark)
        XCTAssertEqual(dayResolved.wallpaper?.storageIndex, 22)
    }

    private struct RestoreTestManifest: Encodable {
        let fonts: [ReaderImportedFont]
        let themes: [ReaderImportedTheme]
        let nextThemeIndex: Int
    }

    private struct RGB: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
    }

    private static func rgb(_ color: Color) -> RGB {
        let c = rgba(color)
        return RGB(r: c.r, g: c.g, b: c.b)
    }

    /// 与实现相同的「top 以 opacity 叠在 base 上」混合，用于断言纯色壁纸的组合底色。
    private static func composite(_ top: Color, over base: Color, opacity: Double) -> RGB {
        let t = rgb(top)
        let b = rgb(base)
        let o = CGFloat(opacity)
        return RGB(
            r: t.r * o + b.r * (1 - o),
            g: t.g * o + b.g * (1 - o),
            b: t.b * o + b.b * (1 - o)
        )
    }

    private static func assertColor(
        _ color: Color,
        equals expected: RGB,
        accuracy: CGFloat = 0.002,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let actual = rgb(color)
        XCTAssertEqual(actual.r, expected.r, accuracy: accuracy, "r \(actual) != \(expected)", file: file, line: line)
        XCTAssertEqual(actual.g, expected.g, accuracy: accuracy, "g \(actual) != \(expected)", file: file, line: line)
        XCTAssertEqual(actual.b, expected.b, accuracy: accuracy, "b \(actual) != \(expected)", file: file, line: line)
    }

    private static func assertColor(
        _ color: Color,
        equals expected: Color,
        accuracy: CGFloat = 0.002,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        assertColor(color, equals: rgb(expected), accuracy: accuracy, file: file, line: line)
    }

    // MARK: - 可读性

    func testAllBuiltInPaletteWallpaperModeCombinationsMeetBodyContrast() throws {
        let papers = library.wallpapers.filter { !$0.isCustom }
        XCTAssertFalse(papers.isEmpty)
        XCTAssertTrue(papers.contains { $0.isSolidColor })
        XCTAssertTrue(papers.contains { !$0.isSolidColor })
        for isDark in [false, true] {
            let palettes = library.colorThemes(for: isDark)
            XCTAssertFalse(palettes.isEmpty)
            for palette in palettes {
                for wallpaper in papers {
                    let resolved = ReaderResolvedAppearance(isDark: isDark, palette: palette, wallpaper: wallpaper)
                    let background = Self.compositedBackground(option: resolved.option, wallpaper: wallpaper, isDark: isDark)
                    let text = Self.effectiveText(resolved.option.textColor, over: background)
                    let ratio = Self.contrastRatio(text, background)
                    XCTAssertGreaterThanOrEqual(
                        ratio,
                        4.5,
                        "\(palette.title) × \(wallpaper.title) × \(isDark ? "夜间" : "日间") 对比度 \(ratio)"
                    )
                }
            }
        }
    }

    // MARK: - 辅助

    private static func solidImageData(white: CGFloat) -> Data {
        let size = CGSize(width: 32, height: 32)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(white: white, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return image.pngData()!
    }

    private static func rgba(_ color: Color) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        let ui = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if ui.getRed(&r, green: &g, blue: &b, alpha: &a) { return (r, g, b, a) }
        var white: CGFloat = 0
        if ui.getWhite(&white, alpha: &a) { return (white, white, white, a) }
        return (0, 0, 0, 1)
    }

    /// 以内置纸张的实测平均亮度近似图片壁纸色调、以纯色壁纸自身底色为色调，按解析后的浓度叠到配色主题底色上。
    private static func compositedBackground(
        option: ReaderThemeOption,
        wallpaper: ReaderWallpaper,
        isDark: Bool
    ) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let base = rgba(option.fallbackBackgroundColor)
        let tone: (r: CGFloat, g: CGFloat, b: CGFloat)
        if let solid = wallpaper.solidColor {
            let c = rgba(solid)
            tone = (c.r, c.g, c.b)
        } else {
            let value: CGFloat = wallpaper.isLightTone ? (237.8 / 255) : (25.2 / 255)
            tone = (value, value, value)
        }
        let opacity = CGFloat(wallpaper.opacity(isDark: isDark))
        return (
            base.r + opacity * (tone.r - base.r),
            base.g + opacity * (tone.g - base.g),
            base.b + opacity * (tone.b - base.b)
        )
    }

    private static func effectiveText(
        _ color: Color,
        over background: (r: CGFloat, g: CGFloat, b: CGFloat)
    ) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let text = rgba(color)
        return (
            text.r * text.a + background.r * (1 - text.a),
            text.g * text.a + background.g * (1 - text.a),
            text.b * text.a + background.b * (1 - text.a)
        )
    }

    private static func linear(_ channel: CGFloat) -> CGFloat {
        channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
    }

    private static func luminance(_ rgb: (r: CGFloat, g: CGFloat, b: CGFloat)) -> CGFloat {
        0.2126 * linear(rgb.r) + 0.7152 * linear(rgb.g) + 0.0722 * linear(rgb.b)
    }

    private static func contrastRatio(
        _ foreground: (r: CGFloat, g: CGFloat, b: CGFloat),
        _ background: (r: CGFloat, g: CGFloat, b: CGFloat)
    ) -> CGFloat {
        let first = luminance(foreground)
        let second = luminance(background)
        let lighter = max(first, second)
        let darker = min(first, second)
        return (lighter + 0.05) / (darker + 0.05)
    }
}
