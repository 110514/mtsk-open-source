import Foundation
#if canImport(UIKit)
import UIKit
#endif
import XCTest
@testable import mtsk

@MainActor
final class ThemeIndependenceTests: XCTestCase {
    func testRetiredThemeMigratesWithoutResettingPaper() throws {
        let suite = "ThemeMigration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let previous = AppTheme.current
        defer {
            AppTheme.current = previous
            defaults.removePersistentDomain(forName: suite)
        }
        defaults.set("builtin.blackhole", forKey: "app.theme")
        defaults.set("night", forKey: "blackHole.appearance")
        defaults.set(21, forKey: "reader.theme.index")
        let store = AppSkinStore(defaults: defaults)
        XCTAssertEqual(store.theme.id, AppTheme.refined.id)
        XCTAssertEqual(defaults.string(forKey: "app.theme"), AppTheme.refined.id)
        XCTAssertEqual(AppSkin.persisted(in: defaults), .refined)
        XCTAssertNil(defaults.object(forKey: "blackHole.appearance"))
        XCTAssertNil(store.theme.requiredFeature)
        XCTAssertFalse(AppTheme.builtins.contains { $0.id == "builtin.blackhole" })
        XCTAssertEqual(defaults.integer(forKey: "reader.theme.index"), 21)
        XCTAssertTrue(ReaderThemeOption.option(forStorageIndex: 21).isDark)
        XCTAssertFalse(ReaderThemeOption.option(forStorageIndex: 20).isDark)
    }

    func testSkinSwitchLeavesDayNightAndCustomPaperAlone() throws {
        let suite = "ThemeIndependence.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let previous = AppTheme.current
        defer {
            AppTheme.current = previous
            InkPaperAppearance.apply()
            defaults.removePersistentDomain(forName: suite)
        }
        let store = AppSkinStore(defaults: defaults, notifications: NotificationCenter())
        for index in [0, 11, 20, 21, 22, -5] {
            defaults.set(index, forKey: "reader.theme.index")
            for theme in AppTheme.builtins {
                try store.apply(themeID: theme.id)
                XCTAssertEqual(store.theme.id, theme.id)
                XCTAssertEqual(defaults.integer(forKey: "reader.theme.index"), index, theme.id)
            }
        }
    }

    func testMixedImportedLayoutKeepsSameReadingShortcuts() throws {
        let data = Data(#"{"schemaVersion":1,"id":"test.mix","name":"混合","base":"classic","layout":{"readerChrome":"ink","catalog":"classic","discoverTabs":"ink"}}"#.utf8)
        let mixed = try ThemeManifest.parse(data).theme
        let previous = AppTheme.current
        defer { AppTheme.current = previous }
        let current = ReaderThemeOption.option(forStorageIndex: 12)
        let expected = ReaderQuickThemeChoice.shortcuts(current: current)
        XCTAssertTrue(expected.last?.opensThemePanel == true)
        for theme in AppTheme.builtins + [mixed] {
            AppTheme.current = theme
            XCTAssertEqual(ReaderQuickThemeChoice.shortcuts(current: current), expected)
        }
    }

    func testResumeIgnoresPinOrderAndUnreadImports() {
        func book(_ id: String, read: TimeInterval?) -> LocalBook {
            LocalBook(id: id, title: id, author: "", format: .txt, chapters: [], navigation: [],
                      coverPath: nil, importedAt: Date(timeIntervalSince1970: 100),
                      lastReadAt: read.map { Date(timeIntervalSince1970: $0) })
        }
        let pinned = book("pinned", read: 1)
        let latest = book("latest", read: 3)
        let unread = book("unread", read: nil)
        let online = BookshelfItemViewData(
            bookID: "online", sourceID: "source", detailURL: nil, title: "书", author: "",
            coverURL: nil, localCoverPath: nil, progressText: "", chapterURL: "chapter",
            chapterTitle: "第一章", chapterIndex: 0, cachedChapters: nil, isUpdatePaused: false,
            createdAt: .distantPast, updatedAt: Date(timeIntervalSince1970: 2)
        )
        XCTAssertNil(ShelfResumeBook.latest(online: [], local: [unread], lastReading: nil))
        XCTAssertEqual(ShelfResumeBook.latest(online: [online], local: [pinned, unread], lastReading: nil)?.id, .online("online"))
        XCTAssertEqual(ShelfResumeBook.latest(online: [online], local: [pinned, latest, unread], lastReading: nil)?.id, .local("latest"))
        let last = LastActualReadingRecord(bookID: pinned.id, sourceID: "", mediaKind: "text", isLocal: true)
        XCTAssertEqual(ShelfResumeBook.latest(online: [online], local: [latest, pinned], lastReading: last)?.id,
                       .local(pinned.id))
        XCTAssertEqual(ShelfResumeBook.latest(online: [online], local: [latest], lastReading: last)?.id,
                       .local(latest.id))
        XCTAssertNil(ShelfResumeBook.latest(online: [], local: [unread], lastReading: last))
        let remote = LastActualReadingRecord(bookID: online.bookID, sourceID: online.sourceID,
                                             mediaKind: "text", isLocal: false)
        XCTAssertEqual(ShelfResumeBook.latest(online: [online], local: [latest], lastReading: remote)?.id,
                       .online(online.bookID))
    }

    func testManualNightToggleRestoresSavedPaperAcrossSkins() throws {
        let suite = "ThemeNight.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let previous = AppTheme.current
        defer {
            AppTheme.current = previous
            defaults.removePersistentDomain(forName: suite)
        }
        let preferences = ReaderPreferencesStore(defaults: defaults, premiumGate: nil)
        preferences.autoDarkMode = false
        preferences.themeIndex = 20
        preferences.preferredNightThemeIndex = 21
        let library = ReaderAppearanceLibrary.shared
        for theme in AppTheme.builtins {
            AppTheme.current = theme
            let day = library.readingTheme(for: preferences, systemScheme: .light)
            library.toggleNight(for: preferences, current: day, followsSystem: true)
            let night = library.readingTheme(for: preferences, systemScheme: .light)
            XCTAssertEqual(night.storageIndex, 21)
            library.toggleNight(for: preferences, current: night, followsSystem: true)
            XCTAssertEqual(preferences.themeIndex, 20)
        }
    }

    func testSkinSwitchPreservesBookshelfAndDiscoverPreferences() throws {
        let suite = "ThemeUserPrefs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let previous = AppTheme.current
        defer {
            AppTheme.current = previous
            InkPaperAppearance.apply()
            defaults.removePersistentDomain(forName: suite)
        }
        let sortRaw = BookshelfSortMode.addedTime.rawValue
        let displayRaw = BookshelfDisplayMode.cover.rawValue
        defaults.set(true, forKey: "bs_tapCoverOpensDetail")
        defaults.set(sortRaw, forKey: "bs_sortType")
        defaults.set(displayRaw, forKey: "bookshelf.display.mode")
        defaults.set(DiscoverDisplayModePreference.curated.rawValue, forKey: DiscoverDisplayModePreference.discoverModeStorageKey)
        defaults.set(BookshelfResumeCardPreference.show.rawValue, forKey: BookshelfResumeCardPreference.resumeCardStorageKey)

        let store = AppSkinStore(defaults: defaults, notifications: NotificationCenter())
        for theme in AppTheme.builtins {
            try store.apply(themeID: theme.id)
            XCTAssertEqual(store.theme.id, theme.id)
            XCTAssertTrue(defaults.bool(forKey: "bs_tapCoverOpensDetail"), theme.id)
            XCTAssertEqual(defaults.string(forKey: "bs_sortType"), sortRaw, theme.id)
            XCTAssertEqual(defaults.string(forKey: "bookshelf.display.mode"), displayRaw, theme.id)
            XCTAssertEqual(
                defaults.string(forKey: DiscoverDisplayModePreference.discoverModeStorageKey),
                DiscoverDisplayModePreference.curated.rawValue,
                theme.id
            )
            XCTAssertEqual(
                defaults.string(forKey: BookshelfResumeCardPreference.resumeCardStorageKey),
                BookshelfResumeCardPreference.show.rawValue,
                theme.id
            )
        }
    }

    func testThemePresentationDefaultsAndTriStateResolutionWithoutMutatingDefaults() throws {
        let suite = "ThemePresentationDefaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(AppTheme.classic.presentationDefaults, .init(discoverDisplayMode: .list, showsBookshelfResumeCard: false, bookshelfSortPlacement: .settingsOnly))
        XCTAssertEqual(AppTheme.refined.presentationDefaults, .init(discoverDisplayMode: .list, showsBookshelfResumeCard: false, bookshelfSortPlacement: .settingsOnly))
        XCTAssertEqual(AppTheme.dengxia.presentationDefaults, .init(discoverDisplayMode: .curated, showsBookshelfResumeCard: true, bookshelfSortPlacement: .settingsOnly))
        XCTAssertEqual(AppTheme.yelan.presentationDefaults, .init(discoverDisplayMode: .curated, showsBookshelfResumeCard: false, bookshelfSortPlacement: .settingsOnly))

        // 跟随主题（defaults 为空）时逐主题解析默认值，且不写入 UserDefaults
        let expectedDiscover: [DiscoverDisplayMode] = [.list, .list, .curated, .curated]
        let expectedResume = [false, false, true, false]
        for (index, theme) in AppTheme.builtins.enumerated() {
            XCTAssertEqual(
                DiscoverDisplayModePreference.resolved(in: defaults, themeDefault: theme.presentationDefaults.discoverDisplayMode),
                expectedDiscover[index],
                theme.id
            )
            XCTAssertEqual(
                BookshelfResumeCardPreference.resolved(in: defaults, themeDefault: theme.presentationDefaults.showsBookshelfResumeCard),
                expectedResume[index],
                theme.id
            )
        }
        XCTAssertNil(defaults.object(forKey: DiscoverDisplayModePreference.discoverModeStorageKey))
        XCTAssertNil(defaults.object(forKey: BookshelfResumeCardPreference.resumeCardStorageKey))

        // 显式覆盖优先于主题默认，切回 followTheme 后恢复对应主题默认
        defaults.set(DiscoverDisplayModePreference.list.rawValue, forKey: DiscoverDisplayModePreference.discoverModeStorageKey)
        defaults.set(BookshelfResumeCardPreference.hide.rawValue, forKey: BookshelfResumeCardPreference.resumeCardStorageKey)
        XCTAssertEqual(DiscoverDisplayModePreference.resolved(in: defaults, themeDefault: AppTheme.dengxia.presentationDefaults.discoverDisplayMode), .list)
        XCTAssertFalse(BookshelfResumeCardPreference.resolved(in: defaults, themeDefault: AppTheme.dengxia.presentationDefaults.showsBookshelfResumeCard))

        defaults.set(DiscoverDisplayModePreference.followTheme.rawValue, forKey: DiscoverDisplayModePreference.discoverModeStorageKey)
        defaults.set(BookshelfResumeCardPreference.followTheme.rawValue, forKey: BookshelfResumeCardPreference.resumeCardStorageKey)
        XCTAssertEqual(DiscoverDisplayModePreference.resolved(in: defaults, themeDefault: AppTheme.dengxia.presentationDefaults.discoverDisplayMode), .curated)
        XCTAssertTrue(BookshelfResumeCardPreference.resolved(in: defaults, themeDefault: AppTheme.dengxia.presentationDefaults.showsBookshelfResumeCard))
        XCTAssertEqual(DiscoverDisplayModePreference.resolved(in: defaults, themeDefault: AppTheme.yelan.presentationDefaults.discoverDisplayMode), .curated)
        XCTAssertFalse(BookshelfResumeCardPreference.resolved(in: defaults, themeDefault: AppTheme.yelan.presentationDefaults.showsBookshelfResumeCard))

        // 精选页多标签判定（用于决定夜阑/精选内联操作栏）
        let categoryEntry = DiscoverFilterEntry(id: "cat.1", label: "玄幻", actionKey: "a", filterKey: nil, filterValue: nil, group: .category)
        let rankingEntry = DiscoverFilterEntry(id: "rank.1", label: "热榜", actionKey: "r", filterKey: nil, filterValue: nil, group: .ranking)
        let singleCategoryOnly = [DiscoverFilterEntry(id: "cat.0", label: "全部", actionKey: "a", filterKey: nil, filterValue: nil, group: .category)]
        XCTAssertFalse(DiscoverCollectionsLayout.hasMultipleTabs(categoryEntries: [], rankingEntries: []))
        XCTAssertTrue(DiscoverCollectionsLayout.hasMultipleTabs(categoryEntries: singleCategoryOnly, rankingEntries: []))
        XCTAssertTrue(DiscoverCollectionsLayout.hasMultipleTabs(categoryEntries: [categoryEntry], rankingEntries: [rankingEntry]))
        XCTAssertTrue(DiscoverCollectionsLayout.hasMultipleTabs(categoryEntries: [rankingEntry], rankingEntries: []))
        let dataEntry = DiscoverFilterEntry(
            id: "data.1", label: "喜欢数", actionKey: "data.likes", filterKey: nil, filterValue: nil,
            group: .data, metricKey: "likes"
        )
        XCTAssertTrue(DiscoverCollectionsLayout.hasMultipleTabs(
            categoryEntries: [categoryEntry], rankingEntries: [rankingEntry], dataEntries: [dataEntry]
        ))
        XCTAssertTrue(DiscoverCollectionsLayout.hasMultipleTabs(categoryEntries: [], rankingEntries: [], dataEntries: [dataEntry]))
    }

    func testLegacyDiscoverPrefersCuratedMigratesToTriState() throws {
        let suite = "LegacyDiscoverMigration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // 无旧键时不写入任何默认值
        XCTAssertFalse(DiscoverDisplayModePreference.migrateLegacyIfNeeded(in: defaults))
        XCTAssertNil(defaults.object(forKey: DiscoverDisplayModePreference.discoverModeStorageKey))

        // true -> curated，并移除旧键
        defaults.set(true, forKey: DiscoverDisplayModePreference.legacyBoolKey)
        XCTAssertEqual(DiscoverDisplayModePreference.stored(in: defaults), .curated)
        XCTAssertTrue(DiscoverDisplayModePreference.migrateLegacyIfNeeded(in: defaults))
        XCTAssertEqual(defaults.string(forKey: DiscoverDisplayModePreference.discoverModeStorageKey), DiscoverDisplayModePreference.curated.rawValue)
        XCTAssertNil(defaults.object(forKey: DiscoverDisplayModePreference.legacyBoolKey))

        // false -> list，并移除旧键；覆盖灯下默认，切回 followTheme 后恢复精选
        defaults.removeObject(forKey: DiscoverDisplayModePreference.discoverModeStorageKey)
        defaults.set(false, forKey: DiscoverDisplayModePreference.legacyBoolKey)
        XCTAssertEqual(DiscoverDisplayModePreference.stored(in: defaults), .list)
        XCTAssertTrue(DiscoverDisplayModePreference.migrateLegacyIfNeeded(in: defaults))
        XCTAssertEqual(defaults.string(forKey: DiscoverDisplayModePreference.discoverModeStorageKey), DiscoverDisplayModePreference.list.rawValue)
        XCTAssertNil(defaults.object(forKey: DiscoverDisplayModePreference.legacyBoolKey))
        XCTAssertEqual(
            DiscoverDisplayModePreference.resolved(in: defaults, themeDefault: AppTheme.dengxia.presentationDefaults.discoverDisplayMode),
            .list
        )
        defaults.set(DiscoverDisplayModePreference.followTheme.rawValue, forKey: DiscoverDisplayModePreference.discoverModeStorageKey)
        XCTAssertEqual(
            DiscoverDisplayModePreference.resolved(in: defaults, themeDefault: AppTheme.dengxia.presentationDefaults.discoverDisplayMode),
            .curated
        )

        // 新键已存在时保留新键，仅清理旧键
        defaults.set(DiscoverDisplayModePreference.list.rawValue, forKey: DiscoverDisplayModePreference.discoverModeStorageKey)
        defaults.set(true, forKey: DiscoverDisplayModePreference.legacyBoolKey)
        XCTAssertFalse(DiscoverDisplayModePreference.migrateLegacyIfNeeded(in: defaults))
        XCTAssertEqual(defaults.string(forKey: DiscoverDisplayModePreference.discoverModeStorageKey), DiscoverDisplayModePreference.list.rawValue)
        XCTAssertNil(defaults.object(forKey: DiscoverDisplayModePreference.legacyBoolKey))
    }

    func testBuiltinThemesResolveDistinctActionLayoutAppearances() {
        let previous = AppTheme.current
        defer { AppTheme.current = previous }

        AppTheme.current = AppTheme.classic
        XCTAssertEqual(BookDetailAppearanceKind.active, .classic)
        XCTAssertFalse(BookDetailAppearanceKind.active.usesInkLayout)
        XCTAssertEqual(CatalogAppearanceKind.active, .classic)
        XCTAssertFalse(CatalogAppearanceKind.active.usesInkLayout)
        XCTAssertEqual(ShelfCoverAppearanceKind.active.headerStyle, .standard)
        XCTAssertEqual(HomeHeaderAppearanceKind.active.headerStyle, .standard)
        XCTAssertEqual(DiscoverAppearanceKind.active, .classic)
        XCTAssertEqual(DiscoverAppearanceKind.active.tabBarStyle, .classicUnderline)

        AppTheme.current = AppTheme.refined
        XCTAssertEqual(BookDetailAppearanceKind.active, .ink)
        XCTAssertTrue(BookDetailAppearanceKind.active.usesInkLayout)
        XCTAssertEqual(CatalogAppearanceKind.active, .ink)
        XCTAssertTrue(CatalogAppearanceKind.active.usesInkLayout)
        XCTAssertEqual(ShelfCoverAppearanceKind.active.headerStyle, .standard)
        XCTAssertEqual(HomeHeaderAppearanceKind.active.headerStyle, .standard)
        XCTAssertEqual(DiscoverAppearanceKind.active, .ink)
        XCTAssertEqual(DiscoverAppearanceKind.active.tabBarStyle, .capsule)

        AppTheme.current = AppTheme.dengxia
        XCTAssertEqual(BookDetailAppearanceKind.active, .dengxia)
        XCTAssertTrue(BookDetailAppearanceKind.active.usesCenteredCoverHero)
        XCTAssertEqual(CatalogAppearanceKind.active, .dengxia)
        XCTAssertTrue(CatalogAppearanceKind.active.usesInkLayout)
        XCTAssertEqual(ShelfCoverAppearanceKind.active.headerStyle, .masthead)
        XCTAssertEqual(HomeHeaderAppearanceKind.active.headerStyle, .dengxia)
        XCTAssertEqual(DiscoverAppearanceKind.active, .dengxia)
        XCTAssertEqual(DiscoverAppearanceKind.active.tabBarStyle, .plainText)

        AppTheme.current = AppTheme.yelan
        XCTAssertEqual(BookDetailAppearanceKind.active, .yelan)
        XCTAssertTrue(BookDetailAppearanceKind.active.usesSpreadCoverHero)
        XCTAssertEqual(CatalogAppearanceKind.active, .ink)
        XCTAssertTrue(CatalogAppearanceKind.active.usesInkLayout)
        XCTAssertEqual(ShelfCoverAppearanceKind.active.headerStyle, .standard)
        XCTAssertEqual(HomeHeaderAppearanceKind.active.headerStyle, .standard)
        XCTAssertEqual(DiscoverAppearanceKind.active, .yelan)
        XCTAssertEqual(DiscoverAppearanceKind.active.tabBarStyle, .capsule)
    }

    func testDiscoverAppearancePropertiesMatchTheirVariants() {
        let previous = AppTheme.current
        defer { AppTheme.current = previous }

        AppTheme.current = AppTheme.classic
        XCTAssertFalse(DiscoverAppearanceKind.active.keepsActionsInSourceRow)
        XCTAssertTrue(DiscoverAppearanceKind.active.usesGroupedCategoryFlow)
        XCTAssertFalse(DiscoverAppearanceKind.active.highlightsSelectedCategory)
        XCTAssertFalse(DiscoverAppearanceKind.active.usesSpreadHeroCard)
        XCTAssertFalse(DiscoverAppearanceKind.active.usesCircularCollectionTopBarButtons)

        AppTheme.current = AppTheme.refined
        XCTAssertFalse(DiscoverAppearanceKind.active.keepsActionsInSourceRow)
        XCTAssertTrue(DiscoverAppearanceKind.active.usesGroupedCategoryFlow)
        XCTAssertTrue(DiscoverAppearanceKind.active.highlightsSelectedCategory)
        XCTAssertFalse(DiscoverAppearanceKind.active.usesSpreadHeroCard)
        XCTAssertFalse(DiscoverAppearanceKind.active.usesCircularCollectionTopBarButtons)

        AppTheme.current = AppTheme.dengxia
        XCTAssertTrue(DiscoverAppearanceKind.active.keepsActionsInSourceRow)
        XCTAssertFalse(DiscoverAppearanceKind.active.usesGroupedCategoryFlow)
        XCTAssertFalse(DiscoverAppearanceKind.active.highlightsSelectedCategory)
        XCTAssertFalse(DiscoverAppearanceKind.active.usesSpreadHeroCard)
        XCTAssertTrue(DiscoverAppearanceKind.active.usesCircularCollectionTopBarButtons)

        AppTheme.current = AppTheme.yelan
        XCTAssertFalse(DiscoverAppearanceKind.active.keepsActionsInSourceRow)
        XCTAssertFalse(DiscoverAppearanceKind.active.usesGroupedCategoryFlow)
        XCTAssertFalse(DiscoverAppearanceKind.active.highlightsSelectedCategory)
        XCTAssertTrue(DiscoverAppearanceKind.active.usesSpreadHeroCard)
        XCTAssertTrue(DiscoverAppearanceKind.active.usesCircularCollectionTopBarButtons)
    }

    func testMixedImportedLayoutResolvesComponentKindsIndependently() throws {
        let previous = AppTheme.current
        defer { AppTheme.current = previous }

        let dataA = Data(#"{"schemaVersion":1,"id":"test.mix.classic","name":"混搭经典","base":"classic","layout":{"bookDetail":"ink","catalog":"classic","shelfCover":"ink","discoverTabs":"classic","readerChrome":"ink"}}"#.utf8)
        AppTheme.current = try ThemeManifest.parse(dataA).theme
        XCTAssertEqual(BookDetailAppearanceKind.active, .ink)
        XCTAssertEqual(CatalogAppearanceKind.active, .classic)
        XCTAssertEqual(ShelfCoverAppearanceKind.active, .ink)
        XCTAssertEqual(ShelfCoverAppearanceKind.active.headerStyle, .standard)
        XCTAssertEqual(HomeHeaderAppearanceKind.active.headerStyle, .standard)
        XCTAssertEqual(DiscoverAppearanceKind.active, .classic)
        XCTAssertEqual(ReaderChromeAppearanceKind.active, .ink)

        let dataB = Data(#"{"schemaVersion":1,"id":"test.mix.refined","name":"混搭纸墨","base":"refined","layout":{"bookDetail":"classic","catalog":"ink","shelfCover":"classic","discoverTabs":"classic","readerChrome":"classic"}}"#.utf8)
        AppTheme.current = try ThemeManifest.parse(dataB).theme
        XCTAssertEqual(BookDetailAppearanceKind.active, .classic)
        XCTAssertFalse(BookDetailAppearanceKind.active.usesInkLayout)
        XCTAssertEqual(CatalogAppearanceKind.active, .ink)
        XCTAssertTrue(CatalogAppearanceKind.active.usesInkLayout)
        XCTAssertEqual(ShelfCoverAppearanceKind.active, .classic)
        XCTAssertEqual(ShelfCoverAppearanceKind.active.headerStyle, .standard)
        XCTAssertEqual(HomeHeaderAppearanceKind.active.headerStyle, .standard)
        XCTAssertEqual(DiscoverAppearanceKind.active, .classic)
        XCTAssertEqual(ReaderChromeAppearanceKind.active, .classic)
    }

    func testSkinSwitchPreservesReaderMotionPreferences() throws {
        let suite = "ThemeMotionPrefs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let previous = AppTheme.current
        defer {
            AppTheme.current = previous
            InkPaperAppearance.apply()
            defaults.removePersistentDomain(forName: suite)
        }
        defaults.set(false, forKey: "reader.page.turn.animation")
        defaults.set(false, forKey: ReaderPreferencesStore.followsSystemReduceMotionKey)

        let store = AppSkinStore(defaults: defaults, notifications: NotificationCenter())
        for theme in AppTheme.builtins {
            try store.apply(themeID: theme.id)
            XCTAssertEqual(defaults.object(forKey: "reader.page.turn.animation") as? Bool, false, theme.id)
            XCTAssertEqual(defaults.object(forKey: ReaderPreferencesStore.followsSystemReduceMotionKey) as? Bool, false, theme.id)
        }
    }

    func testBuiltinThemesDefaultCatalogDismissDirectionToRightWithoutInferringSlidesUp() throws {
        let suite = "ThemeCatalogDirectionDefaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // 确认内置主题的合并 behavior 中确有 readerCatalogSlidesUp == true（纸墨/灯下/夜阑），
        // 但目录返回方向绝不据此推断，四套内置主题统一缺省 .right。
        XCTAssertFalse(AppTheme.classic.behavior.readerCatalogSlidesUp)
        XCTAssertTrue(AppTheme.refined.behavior.readerCatalogSlidesUp)
        XCTAssertTrue(AppTheme.dengxia.behavior.readerCatalogSlidesUp)
        XCTAssertTrue(AppTheme.yelan.behavior.readerCatalogSlidesUp)

        for theme in AppTheme.builtins {
            XCTAssertEqual(
                ReaderCatalogDismissDirectionPreference.resolved(for: theme, in: defaults),
                .right,
                theme.id
            )
            XCTAssertNil(
                ReaderCatalogDismissDirectionPreference.stored(forThemeID: theme.id, in: defaults),
                theme.id
            )
            XCTAssertFalse(
                ReaderCatalogDismissDirectionPreference.hasCustomDirection(forThemeID: theme.id, in: defaults),
                theme.id
            )
        }
        XCTAssertNil(defaults.object(forKey: ReaderCatalogDismissDirectionPreference.storageKey))
        XCTAssertTrue(ConfigTransferCatalog.excludedKeys.contains(ReaderCatalogDismissDirectionPreference.storageKey))
        XCTAssertNil(ConfigTransferCatalog.switchesByKey[ReaderCatalogDismissDirectionPreference.storageKey])
    }

    func testBuiltinThemesShelfStaggeredAppearDefaults() {
        // 纸墨、灯下、夜阑在书架首次出现时逐行浮入；经典保持直接显示。
        XCTAssertFalse(AppTheme.classic.behavior.staggeredShelfAppear)
        XCTAssertTrue(AppTheme.refined.behavior.staggeredShelfAppear)
        XCTAssertTrue(AppTheme.dengxia.behavior.staggeredShelfAppear)
        XCTAssertTrue(AppTheme.yelan.behavior.staggeredShelfAppear)
    }

    func testCatalogDismissDirectionPerThemeIsolationSwitchPersistenceAndReset() throws {
        let suite = "ThemeCatalogDirectionIsolation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let previous = AppTheme.current
        defer {
            AppTheme.current = previous
            InkPaperAppearance.apply()
            defaults.removePersistentDomain(forName: suite)
        }

        // 修改灯下为向下、夜阑为向上，经典与纸墨保持默认向右。
        ReaderCatalogDismissDirectionPreference.set(.down, forThemeID: AppTheme.dengxia.id, in: defaults)
        ReaderCatalogDismissDirectionPreference.set(.up, forThemeID: AppTheme.yelan.id, in: defaults)

        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: .classic, in: defaults), .right)
        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: .refined, in: defaults), .right)
        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: .dengxia, in: defaults), .down)
        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: .yelan, in: defaults), .up)

        // 切换主题来回往返，各主题本机方向保持独立且不互相污染。
        let store = AppSkinStore(defaults: defaults, notifications: NotificationCenter())
        try store.apply(themeID: AppTheme.dengxia.id)
        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: store.theme, in: defaults), .down)
        try store.apply(themeID: AppTheme.classic.id)
        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: store.theme, in: defaults), .right)
        try store.apply(themeID: AppTheme.yelan.id)
        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: store.theme, in: defaults), .up)
        try store.apply(themeID: AppTheme.dengxia.id)
        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: store.theme, in: defaults), .down)

        // 本机仅重置灯下，不影响夜阑。
        ReaderCatalogDismissDirectionPreference.reset(forThemeID: AppTheme.dengxia.id, in: defaults)
        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: .dengxia, in: defaults), .right)
        XCTAssertFalse(ReaderCatalogDismissDirectionPreference.hasCustomDirection(forThemeID: AppTheme.dengxia.id, in: defaults))
        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: .yelan, in: defaults), .up)

        // 重置最后一个自定义主题后清空字典键。
        ReaderCatalogDismissDirectionPreference.reset(forThemeID: AppTheme.yelan.id, in: defaults)
        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: .yelan, in: defaults), .right)
        XCTAssertNil(defaults.object(forKey: ReaderCatalogDismissDirectionPreference.storageKey))
    }

    func testCatalogDismissDirectionInvalidRawValuesFallbackCleanly() throws {
        let suite = "ThemeCatalogDirectionInvalid.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertNil(ReaderCatalogDismissDirection.fromRaw(nil))
        XCTAssertNil(ReaderCatalogDismissDirection.fromRaw(""))
        XCTAssertNil(ReaderCatalogDismissDirection.fromRaw("diagonal"))
        XCTAssertNil(ReaderCatalogDismissDirection.fromRaw("RIGHT"))
        XCTAssertEqual(ReaderCatalogDismissDirection.fromRawOrDefault("invalid"), .right)

        // 非字典脏值直接回退默认 .right。
        defaults.set("corrupted", forKey: ReaderCatalogDismissDirectionPreference.storageKey)
        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: .classic, in: defaults), .right)

        // 混合合法与非法条目：非法条目回退 .right，合法条目不受影响。
        let mixedRaw: [String: Any] = [
            AppTheme.classic.id: "diagonal",
            AppTheme.refined.id: 123,
            AppTheme.dengxia.id: "left",
            AppTheme.retiredClearID: "up"
        ]
        defaults.set(mixedRaw, forKey: ReaderCatalogDismissDirectionPreference.storageKey)
        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: .classic, in: defaults), .right)
        XCTAssertNil(ReaderCatalogDismissDirectionPreference.stored(forThemeID: AppTheme.classic.id, in: defaults))
        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: .refined, in: defaults), .right)
        // 规范 ID（builtin.dengxia）优先于旧退役 ID（builtin.clear）。
        XCTAssertEqual(ReaderCatalogDismissDirectionPreference.resolved(for: .dengxia, in: defaults), .left)
    }

    func testCatalogDismissDirectionLegacyPackUndeclaredVsExplicitConflict() throws {
        let suite = "ThemeCatalogDirectionLegacy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // 旧 V1 包基于 refined（合并后 behavior.readerCatalogSlidesUp == true），但原包未显式声明。
        let undeclaredData = Data(#"{"schemaVersion":1,"id":"legacy.undeclared","name":"未声明旧包","base":"refined","behavior":{"coverFadeIn":false}}"#.utf8)
        let undeclaredParsed = try ThemeManifest.parse(undeclaredData)
        XCTAssertTrue(undeclaredParsed.theme.behavior.readerCatalogSlidesUp)
        XCTAssertFalse(undeclaredParsed.theme.behavior.coverFadeIn)
        XCTAssertNil(ReaderCatalogDismissDirectionPreference.explicitLegacyDeclaration(in: undeclaredData))

        let undeclaredResolution = ReaderCatalogDismissDirectionPreference.resolve(
            forThemeID: undeclaredParsed.theme.id,
            in: defaults,
            rawManifestData: undeclaredData
        )
        XCTAssertEqual(undeclaredResolution.direction, .right)
        XCTAssertEqual(undeclaredResolution.source, .defaultValue)
        XCTAssertNil(undeclaredResolution.legacyConflict)

        // 显式声明 behavior.readerCatalogSlidesUp = true 的旧包：不改写旧包行为，默认仍 .right 并单独报告冲突。
        let explicitData = Data(#"{"schemaVersion":1,"id":"legacy.explicit","name":"显式旧包","base":"classic","behavior":{"readerCatalogSlidesUp":true,"coverFadeIn":true}}"#.utf8)
        let explicitParsed = try ThemeManifest.parse(explicitData)
        XCTAssertTrue(explicitParsed.theme.behavior.readerCatalogSlidesUp)
        XCTAssertTrue(explicitParsed.theme.behavior.coverFadeIn)

        let defaultResolution = ReaderCatalogDismissDirectionPreference.resolve(
            forThemeID: explicitParsed.theme.id,
            in: defaults,
            rawManifestData: explicitData
        )
        XCTAssertEqual(defaultResolution.direction, .right)
        XCTAssertEqual(defaultResolution.source, .defaultValue)
        XCTAssertEqual(defaultResolution.legacyConflict?.declaredSlidesUp, true)
        XCTAssertEqual(defaultResolution.legacyConflict?.impliedDirection, .down)
        XCTAssertEqual(defaultResolution.legacyConflict?.effectiveDirection, .right)

        // 本机选择优先级最高：若用户显式选择 .down 与旧包一致，则无冲突；改选 .left 则生效 .left 并报告冲突。
        ReaderCatalogDismissDirectionPreference.set(.down, forThemeID: explicitParsed.theme.id, in: defaults)
        let alignedResolution = ReaderCatalogDismissDirectionPreference.resolve(
            forThemeID: explicitParsed.theme.id,
            in: defaults,
            rawManifestData: explicitData
        )
        XCTAssertEqual(alignedResolution.direction, .down)
        XCTAssertEqual(alignedResolution.source, .localPreference)
        XCTAssertNil(alignedResolution.legacyConflict)

        ReaderCatalogDismissDirectionPreference.set(.left, forThemeID: explicitParsed.theme.id, in: defaults)
        let overriddenResolution = ReaderCatalogDismissDirectionPreference.resolve(
            forThemeID: explicitParsed.theme.id,
            in: defaults,
            rawManifestData: explicitData
        )
        XCTAssertEqual(overriddenResolution.direction, .left)
        XCTAssertEqual(overriddenResolution.source, .localPreference)
        XCTAssertEqual(overriddenResolution.legacyConflict?.effectiveDirection, .left)
    }

    #if canImport(UIKit)
    func testShelfResumeCardArrowForegroundUsesOpaqueHighContrastForYelanPalette() {
        for style in [UIUserInterfaceStyle.dark, .light] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let foreground = ShelfResumeCard.arrowForegroundUI(in: AppTheme.yelan.palette, traitCollection: traits)
                .resolvedColor(with: traits)
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            XCTAssertTrue(foreground.getRed(&r, green: &g, blue: &b, alpha: &a))
            XCTAssertEqual(a, 1.0, accuracy: 0.001)
            XCTAssertEqual(r, 1.0, accuracy: 0.001)
            XCTAssertEqual(g, 1.0, accuracy: 0.001)
            XCTAssertEqual(b, 1.0, accuracy: 0.001)
        }
    }

    func testShelfResumeCardArrowForegroundSwitchesToOpaqueDarkOnLightAccentCustomTheme() throws {
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        let lightAccentData = Data(
            ##"{"schemaVersion":2,"id":"test.light-accent","name":"浅强调暗色","version":"1.0.0","base":"refined","colors":{"inkCanvas":"#121212","inkSurface":"#202020","inkAccent":"#F5E4B0"}}"##.utf8
        )
        let parsed = try ThemeManifest.parse(lightAccentData)
        let foreground = ShelfResumeCard.arrowForegroundUI(in: parsed.theme.palette, traitCollection: dark)
            .resolvedColor(with: dark)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        XCTAssertTrue(foreground.getRed(&r, green: &g, blue: &b, alpha: &a))
        XCTAssertEqual(a, 1.0, accuracy: 0.001)
        XCTAssertLessThan(r, 0.2)
        XCTAssertLessThan(g, 0.2)
        XCTAssertLessThan(b, 0.2)
    }
    #endif

    func testAppearanceModeAppliesAcrossBuiltinsAndRespectsFixedImportedTheme() throws {
        for theme in AppTheme.builtins {
            XCTAssertNil(AppAppearanceMode.resolvedColorScheme(for: theme, rawValue: AppAppearanceMode.system.rawValue), theme.id)
            XCTAssertEqual(AppAppearanceMode.resolvedColorScheme(for: theme, rawValue: AppAppearanceMode.day.rawValue), .light, theme.id)
            XCTAssertEqual(AppAppearanceMode.resolvedColorScheme(for: theme, rawValue: AppAppearanceMode.night.rawValue), .dark, theme.id)
            XCTAssertNil(AppAppearanceMode.resolvedColorScheme(for: theme, rawValue: "invalid"), theme.id)
        }

        let fixedDarkData = Data(
            ##"{"schemaVersion":2,"id":"test.fixed-dark","name":"固定暗色","version":"1.0.0","base":"refined","colors":{"inkCanvas":"#121212","inkSurface":"#202020","pageCanvas":"#121212"}}"##.utf8
        )
        let fixedDarkTheme = try ThemeManifest.parse(fixedDarkData).theme
        XCTAssertEqual(AppAppearanceMode.resolvedColorScheme(for: fixedDarkTheme, rawValue: AppAppearanceMode.day.rawValue), .dark)
        XCTAssertEqual(AppAppearanceMode.resolvedColorScheme(for: fixedDarkTheme, rawValue: AppAppearanceMode.system.rawValue), .dark)
    }

    func testLegacyYelanAppearanceMigrationAndSkinSwitchPreservation() throws {
        let suite = "AppAppearanceMigration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let previous = AppTheme.current
        defer {
            AppTheme.current = previous
            InkPaperAppearance.apply()
            defaults.removePersistentDomain(forName: suite)
        }

        // 非夜阑主题启动时：一次性清理旧键，不写入全局外观，避免后续切到夜阑再重启时突然生效。
        defaults.set("night", forKey: AppAppearanceMode.legacyYelanDefaultsKey)
        XCTAssertFalse(AppAppearanceMode.migrateLegacyYelanIfNeeded(resolvedThemePresetID: AppTheme.refined.id, in: defaults))
        XCTAssertNil(defaults.string(forKey: AppAppearanceMode.defaultsKey))
        XCTAssertNil(defaults.object(forKey: AppAppearanceMode.legacyYelanDefaultsKey))
        XCTAssertFalse(AppAppearanceMode.migrateLegacyYelanIfNeeded(resolvedThemePresetID: AppTheme.yelanID, in: defaults))
        XCTAssertNil(defaults.string(forKey: AppAppearanceMode.defaultsKey))

        // 夜阑主题启动且无新键时：一次性迁移旧键并删除旧键。
        defaults.set("night", forKey: AppAppearanceMode.legacyYelanDefaultsKey)
        XCTAssertTrue(AppAppearanceMode.migrateLegacyYelanIfNeeded(resolvedThemePresetID: AppTheme.yelanID, in: defaults))
        XCTAssertEqual(defaults.string(forKey: AppAppearanceMode.defaultsKey), AppAppearanceMode.night.rawValue)
        XCTAssertNil(defaults.object(forKey: AppAppearanceMode.legacyYelanDefaultsKey))
        XCTAssertFalse(AppAppearanceMode.migrateLegacyYelanIfNeeded(resolvedThemePresetID: AppTheme.yelanID, in: defaults))

        // 已有新键时：绝不覆盖用户设置，但仍清理残留旧键。
        defaults.set(AppAppearanceMode.day.rawValue, forKey: AppAppearanceMode.defaultsKey)
        defaults.set("night", forKey: AppAppearanceMode.legacyYelanDefaultsKey)
        XCTAssertFalse(AppAppearanceMode.migrateLegacyYelanIfNeeded(resolvedThemePresetID: AppTheme.yelanID, in: defaults))
        XCTAssertEqual(defaults.string(forKey: AppAppearanceMode.defaultsKey), AppAppearanceMode.day.rawValue)
        XCTAssertNil(defaults.object(forKey: AppAppearanceMode.legacyYelanDefaultsKey))

        let store = AppSkinStore(defaults: defaults, notifications: NotificationCenter())
        for theme in AppTheme.builtins {
            try store.apply(themeID: theme.id)
            XCTAssertEqual(defaults.string(forKey: AppAppearanceMode.defaultsKey), AppAppearanceMode.day.rawValue, theme.id)
        }
    }
}
