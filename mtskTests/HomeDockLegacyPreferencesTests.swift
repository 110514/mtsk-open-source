//
//  HomeDockLegacyPreferencesTests.swift
//  mtskTests
//
//  旧自绘悬浮导航栏（HomeDockLayout）偏好迁移到原生标签栏配置的回归测试。
//

import Foundation
import XCTest
@testable import mtsk

final class HomeDockLegacyPreferencesTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "home-dock-legacy.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testLegacyOrderAndDisplayModeMigrateToNativeDockPreferences() {
        defaults.set("shelf,discover,search", forKey: HomeDockLegacyPreferences.orderKey)
        defaults.set(1, forKey: HomeDockLegacyPreferences.displayModeKey)
        defaults.set(2, forKey: HomeDockLegacyPreferences.positionKey)
        defaults.set(false, forKey: HomeDockLegacyPreferences.autoShrinkKey)

        XCTAssertTrue(HomeDockLegacyPreferences.migrateIfNeeded(in: defaults))

        let configuration = HomeDockConfiguration.decoded(
            from: defaults.string(forKey: HomeDockConfiguration.dockConfigStorageKey)
        )
        XCTAssertEqual(configuration.visibleItems(showsStats: true), [.shelf, .discover, .search])
        XCTAssertFalse(configuration.isEnabled(.stats))
        XCTAssertFalse(configuration.isEnabled(.importBooks))
        XCTAssertEqual(defaults.object(forKey: HomeDockSettings.showsTextKey) as? Bool, false)
        for key in HomeDockLegacyPreferences.allKeys {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
        // 已迁移后再次启动不会重复写或重复触发。
        XCTAssertFalse(HomeDockLegacyPreferences.migrateIfNeeded(in: defaults))
    }

    func testImportBooksIsCandidateFeatureDisabledByDefault() {
        let standard = HomeDockConfiguration.standard
        XCTAssertTrue(HomeDockItemID.importBooks.isCandidateFeature)
        XCTAssertFalse(HomeDockItemID.importBooks.isDefaultEnabled)
        XCTAssertEqual(HomeDockItemID.importBooks.category, .tools)
        XCTAssertFalse(standard.isEnabled(.importBooks))
        XCTAssertFalse(HomeDockItemID.settings.isCandidateFeature)
        XCTAssertTrue(HomeDockItemID.settings.isDefaultEnabled)
        XCTAssertEqual(HomeDockItemID.settings.category, .navigation)
        XCTAssertEqual(HomeDockItemID.settings.page, .settings)
        XCTAssertEqual(HomeDockItemID.settings.symbolName, "gearshape.fill")
        XCTAssertEqual(standard.visibleItems(showsStats: true), [.shelf, .discover, .stats, .settings, .search])
        // 已达 5 项上限时不可直接开启候选工具；关闭任一非固定项后可开启。
        var enabled = standard
        XCTAssertFalse(enabled.setEnabled(true, for: .importBooks))
        XCTAssertTrue(enabled.setEnabled(false, for: .settings))
        XCTAssertTrue(enabled.setEnabled(true, for: .importBooks))
        XCTAssertTrue(enabled.isEnabled(.importBooks))
    }

    func testNewPreferencesWinOverLegacyValues() throws {
        let custom = HomeDockConfiguration(entries: [
            .init(id: .shelf, isEnabled: true),
            .init(id: .discover, isEnabled: true),
            .init(id: .stats, isEnabled: true),
            .init(id: .search, isEnabled: false),
            .init(id: .importBooks, isEnabled: true)
        ])
        let customJSON = try XCTUnwrap(custom.encodedJSONString())
        defaults.set(customJSON, forKey: HomeDockConfiguration.dockConfigStorageKey)
        defaults.set(true, forKey: HomeDockSettings.showsTextKey)
        defaults.set("shelf,discover", forKey: HomeDockLegacyPreferences.orderKey)
        defaults.set(1, forKey: HomeDockLegacyPreferences.displayModeKey)

        XCTAssertFalse(HomeDockLegacyPreferences.migrateIfNeeded(in: defaults))
        XCTAssertEqual(defaults.string(forKey: HomeDockConfiguration.dockConfigStorageKey), customJSON)
        XCTAssertEqual(defaults.object(forKey: HomeDockSettings.showsTextKey) as? Bool, true)
        XCTAssertNil(defaults.object(forKey: HomeDockLegacyPreferences.orderKey))
        XCTAssertNil(defaults.object(forKey: HomeDockLegacyPreferences.displayModeKey))
    }

    func testLegacyOrderMappingKeepsHiddenItemsDisabledAndPreservesExpressibleOrder() {
        let configuration = HomeDockLegacyPreferences.configuration(
            fromLegacyOrder: "discover,stats,importBooks,shelf"
        )
        // 「添加书籍」是候选工具；未出现在旧顺序里的「设置」「搜索」保持关闭。
        XCTAssertEqual(configuration.visibleItems(showsStats: true), [.discover, .stats, .shelf])
        XCTAssertFalse(configuration.isEnabled(.importBooks))
        XCTAssertFalse(configuration.isEnabled(.settings))
        XCTAssertFalse(configuration.isEnabled(.search))
        XCTAssertEqual(configuration.visibleItems(showsStats: false), [.discover, .shelf])
        XCTAssertEqual(configuration.entries.map(\.id), [.discover, .stats, .importBooks, .shelf, .settings, .search])
        XCTAssertTrue(HomeDockLegacyPreferences.showsText(fromLegacyDisplayMode: 0))
        XCTAssertFalse(HomeDockLegacyPreferences.showsText(fromLegacyDisplayMode: 1))
        XCTAssertTrue(HomeDockLegacyPreferences.isValidLegacyOrder("shelf,discover,importBooks"))
        XCTAssertFalse(HomeDockLegacyPreferences.isValidLegacyOrder("shelf,discover,bogus"))
        XCTAssertFalse(HomeDockLegacyPreferences.isValidLegacyOrder("shelf,shelf,discover"))
    }

    func testSettingsTabIsEnabledByDefaultAndUpgradePreservesFiveCustomItems() throws {
        XCTAssertEqual(HomeDockItemID.settings.page, .settings)
        XCTAssertEqual(HomeDockItemID.settings.symbolName, "gearshape.fill")
        XCTAssertEqual(HomeDockItemID.settings.accessibilityID, "home.dock.settings")
        XCTAssertTrue(HomeDockItemID.settings.isDefaultEnabled)
        XCTAssertEqual(
            HomeDockConfiguration.standard.visibleItems(showsStats: true),
            [.shelf, .discover, .stats, .settings, .search]
        )
        XCTAssertFalse(HomeDockConfiguration.standard.isEnabled(.importBooks))

        // 更早未包含 settings 字段的 5 项自定义配置：解码补齐后超上限优先裁掉新增的设置项，不得顶掉用户已开启的项。
        let fiveItemLegacyWithoutSettingsJSON = """
        [
          {"id":"shelf","isEnabled":true},
          {"id":"discover","isEnabled":true},
          {"id":"stats","isEnabled":true},
          {"id":"importBooks","isEnabled":true},
          {"id":"search","isEnabled":true}
        ]
        """
        let upgradedFive = HomeDockConfiguration.decoded(from: fiveItemLegacyWithoutSettingsJSON)
        XCTAssertEqual(
            upgradedFive.visibleItems(showsStats: true),
            [.shelf, .discover, .stats, .importBooks, .search]
        )
        XCTAssertFalse(upgradedFive.isEnabled(.settings))

        // 更早未包含 settings 字段的 4 项配置：缺失的 settings 按新默认值自动补齐并保持搜索在末尾。
        let fourItemLegacyWithoutSettingsJSON = """
        [
          {"id":"shelf","isEnabled":true},
          {"id":"discover","isEnabled":true},
          {"id":"stats","isEnabled":true},
          {"id":"importBooks","isEnabled":false},
          {"id":"search","isEnabled":true}
        ]
        """
        let upgradedFour = HomeDockConfiguration.decoded(from: fourItemLegacyWithoutSettingsJSON)
        XCTAssertEqual(
            upgradedFour.visibleItems(showsStats: true),
            [.shelf, .discover, .stats, .settings, .search]
        )

        // 局部旧配置缺省多项补齐时，超出 5 项优先裁掉非末尾固定项，不得把末尾「搜索」静默关闭。
        let partialThreeJSON = #"[{"id":"discover","isEnabled":true},{"id":"shelf","isEnabled":true},{"id":"importBooks","isEnabled":true}]"#
        let upgradedPartial = HomeDockConfiguration.decoded(from: partialThreeJSON)
        XCTAssertEqual(
            upgradedPartial.visibleItems(showsStats: false),
            [.discover, .shelf, .importBooks, .search]
        )
        XCTAssertTrue(upgradedPartial.isEnabled(.search))

        // 基线 37c6ac7 完整 6 项编码中显式 settings:false 时，纯解码必须保留显式 false（供配置导入与用户关闭场景使用）。
        let baselineSixItemDefaultJSON = """
        [
          {"id":"shelf","isEnabled":true},
          {"id":"discover","isEnabled":true},
          {"id":"stats","isEnabled":true},
          {"id":"importBooks","isEnabled":false},
          {"id":"settings","isEnabled":false},
          {"id":"search","isEnabled":true}
        ]
        """
        let pureDecodedBaseline = HomeDockConfiguration.decoded(from: baselineSixItemDefaultJSON)
        XCTAssertEqual(
            pureDecodedBaseline.visibleItems(showsStats: true),
            [.shelf, .discover, .stats, .search]
        )
        XCTAssertFalse(pureDecodedBaseline.isEnabled(.settings))
    }

    func testOneTimeMigrationUpgradesBaselineSixItemDefaultWithoutReenablingUserOptOut() throws {
        // 1. 基线 37c6ac7 真实持久化出的完整 6 项默认四项配置：首次启动一次性升级为新版默认五项（含设置）。
        let baselineSixItemDefaultJSON = """
        [
          {"id":"shelf","isEnabled":true},
          {"id":"discover","isEnabled":true},
          {"id":"stats","isEnabled":true},
          {"id":"importBooks","isEnabled":false},
          {"id":"settings","isEnabled":false},
          {"id":"search","isEnabled":true}
        ]
        """
        defaults.set(baselineSixItemDefaultJSON, forKey: HomeDockConfiguration.dockConfigStorageKey)

        XCTAssertTrue(HomeDockLegacyPreferences.migrateIfNeeded(in: defaults))
        let migrated = HomeDockConfiguration.decoded(
            from: defaults.string(forKey: HomeDockConfiguration.dockConfigStorageKey)
        )
        XCTAssertEqual(migrated, .standard)
        XCTAssertEqual(migrated.visibleItems(showsStats: true), [.shelf, .discover, .stats, .settings, .search])
        XCTAssertTrue(defaults.bool(forKey: HomeDockLegacyPreferences.settingsDefaultMigrationKey))
        // 幂等：再次启动不再重复写入。
        XCTAssertFalse(HomeDockLegacyPreferences.migrateIfNeeded(in: defaults))

        // 2. 升级后用户主动关闭「设置」：再次启动绝不得再强制打开。
        var userOptedOut = migrated
        XCTAssertTrue(userOptedOut.setEnabled(false, for: .settings))
        let optOutJSON = try XCTUnwrap(userOptedOut.encodedJSONString())
        defaults.set(optOutJSON, forKey: HomeDockConfiguration.dockConfigStorageKey)

        XCTAssertFalse(HomeDockLegacyPreferences.migrateIfNeeded(in: defaults))
        let afterRelaunch = HomeDockConfiguration.decoded(
            from: defaults.string(forKey: HomeDockConfiguration.dockConfigStorageKey)
        )
        XCTAssertFalse(afterRelaunch.isEnabled(.settings))
        XCTAssertEqual(afterRelaunch.visibleItems(showsStats: true), [.shelf, .discover, .stats, .search])
    }

    func testOneTimeMigrationPreservesBaselineSixItemCustomChoicesAndFreshOptOut() throws {
        func makeIsolatedDefaults() throws -> (String, UserDefaults) {
            let name = "home-dock-migration.\(UUID().uuidString)"
            let isolated = try XCTUnwrap(UserDefaults(suiteName: name))
            isolated.removePersistentDomain(forName: name)
            return (name, isolated)
        }

        // 1. 基线 6 项满 5 项自定义（开启了添加书籍）：保留满 5 项，不打开设置。
        do {
            let (name, isolated) = try makeIsolatedDefaults()
            defer { isolated.removePersistentDomain(forName: name) }
            let fiveItemBaselineJSON = """
            [
              {"id":"shelf","isEnabled":true},
              {"id":"discover","isEnabled":true},
              {"id":"stats","isEnabled":true},
              {"id":"importBooks","isEnabled":true},
              {"id":"settings","isEnabled":false},
              {"id":"search","isEnabled":true}
            ]
            """
            isolated.set(fiveItemBaselineJSON, forKey: HomeDockConfiguration.dockConfigStorageKey)
            XCTAssertFalse(HomeDockLegacyPreferences.migrateIfNeeded(in: isolated))
            let result = HomeDockConfiguration.decoded(
                from: isolated.string(forKey: HomeDockConfiguration.dockConfigStorageKey)
            )
            XCTAssertEqual(result.visibleItems(showsStats: true), [.shelf, .discover, .stats, .importBooks, .search])
            XCTAssertFalse(result.isEnabled(.settings))
        }

        // 2. 基线 6 项自定义顺序（调整了书架/发现顺序）或关闭了统计/搜索：视为自定义选择，原样保留。
        for (rawJSON, expected) in [
            (
                """
                [
                  {"id":"discover","isEnabled":true},
                  {"id":"shelf","isEnabled":true},
                  {"id":"stats","isEnabled":true},
                  {"id":"importBooks","isEnabled":false},
                  {"id":"settings","isEnabled":false},
                  {"id":"search","isEnabled":true}
                ]
                """,
                [HomeDockItemID.discover, .shelf, .stats, .search]
            ),
            (
                """
                [
                  {"id":"shelf","isEnabled":true},
                  {"id":"discover","isEnabled":true},
                  {"id":"stats","isEnabled":false},
                  {"id":"importBooks","isEnabled":false},
                  {"id":"settings","isEnabled":false},
                  {"id":"search","isEnabled":true}
                ]
                """,
                [HomeDockItemID.shelf, .discover, .search]
            ),
            (
                """
                [
                  {"id":"shelf","isEnabled":true},
                  {"id":"discover","isEnabled":true},
                  {"id":"stats","isEnabled":true},
                  {"id":"importBooks","isEnabled":false},
                  {"id":"settings","isEnabled":false},
                  {"id":"search","isEnabled":false}
                ]
                """,
                [HomeDockItemID.shelf, .discover, .stats]
            )
        ] {
            let (name, isolated) = try makeIsolatedDefaults()
            defer { isolated.removePersistentDomain(forName: name) }
            isolated.set(rawJSON, forKey: HomeDockConfiguration.dockConfigStorageKey)
            XCTAssertFalse(HomeDockLegacyPreferences.migrateIfNeeded(in: isolated))
            let result = HomeDockConfiguration.decoded(
                from: isolated.string(forKey: HomeDockConfiguration.dockConfigStorageKey)
            )
            XCTAssertEqual(result.visibleItems(showsStats: true), expected)
            XCTAssertFalse(result.isEnabled(.settings))
        }

        // 3. 更早省略 settings 字段的 5 项默认配置：一次性迁移规范化写入 `.standard` 顺序且幂等。
        do {
            let (name, isolated) = try makeIsolatedDefaults()
            defer { isolated.removePersistentDomain(forName: name) }
            let preBaselineFiveItemDefaultJSON = """
            [
              {"id":"shelf","isEnabled":true},
              {"id":"discover","isEnabled":true},
              {"id":"stats","isEnabled":true},
              {"id":"importBooks","isEnabled":false},
              {"id":"search","isEnabled":true}
            ]
            """
            isolated.set(preBaselineFiveItemDefaultJSON, forKey: HomeDockConfiguration.dockConfigStorageKey)
            XCTAssertTrue(HomeDockLegacyPreferences.migrateIfNeeded(in: isolated))
            let result = HomeDockConfiguration.decoded(
                from: isolated.string(forKey: HomeDockConfiguration.dockConfigStorageKey)
            )
            XCTAssertEqual(result, .standard)
            XCTAssertFalse(HomeDockLegacyPreferences.migrateIfNeeded(in: isolated))
        }

        // 4. 新装用户首次启动无本地键，后续在设置中主动关闭「设置」再重启：不得被强制重新开启。
        do {
            let (name, isolated) = try makeIsolatedDefaults()
            defer { isolated.removePersistentDomain(forName: name) }
            XCTAssertFalse(HomeDockLegacyPreferences.migrateIfNeeded(in: isolated))
            XCTAssertTrue(isolated.bool(forKey: HomeDockLegacyPreferences.settingsDefaultMigrationKey))

            var custom = HomeDockConfiguration.standard
            XCTAssertTrue(custom.setEnabled(false, for: .settings))
            isolated.set(try XCTUnwrap(custom.encodedJSONString()), forKey: HomeDockConfiguration.dockConfigStorageKey)

            XCTAssertFalse(HomeDockLegacyPreferences.migrateIfNeeded(in: isolated))
            let result = HomeDockConfiguration.decoded(
                from: isolated.string(forKey: HomeDockConfiguration.dockConfigStorageKey)
            )
            XCTAssertFalse(result.isEnabled(.settings))
            XCTAssertEqual(result.visibleItems(showsStats: true), [.shelf, .discover, .stats, .search])
        }
    }

    func testHomeDockGreetingMatchesLocalHourBands() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))

        func greeting(hour: Int, minute: Int = 0) throws -> String {
            let date = try XCTUnwrap(calendar.date(from: DateComponents(
                year: 2026, month: 12, day: 25, hour: hour, minute: minute
            )))
            return HomeShelfGreeting.subtitle(at: date, calendar: calendar)
        }

        XCTAssertEqual(try greeting(hour: 5, minute: 0), String(localized: "早上好，读几页吧"))
        XCTAssertEqual(try greeting(hour: 8, minute: 59), String(localized: "早上好，读几页吧"))
        XCTAssertEqual(try greeting(hour: 9, minute: 0), String(localized: "上午好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 11, minute: 59), String(localized: "上午好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 12, minute: 0), String(localized: "中午好，午休前读几页吧"))
        XCTAssertEqual(try greeting(hour: 13, minute: 59), String(localized: "中午好，午休前读几页吧"))
        XCTAssertEqual(try greeting(hour: 14, minute: 26), String(localized: "下午好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 16, minute: 59), String(localized: "下午好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 17, minute: 30), String(localized: "傍晚好，暮色里读几页吧"))
        XCTAssertEqual(try greeting(hour: 18, minute: 0), String(localized: "晚上好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 22, minute: 59), String(localized: "晚上好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 23, minute: 0), String(localized: "夜深了，读完这章就休息吧"))
        XCTAssertEqual(try greeting(hour: 3, minute: 30), String(localized: "夜深了，读完这章就休息吧"))
    }
}
