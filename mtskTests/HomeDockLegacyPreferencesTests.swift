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

        // 旧版 5 项自定义配置升级后不得顶掉用户已开启的「添加书籍」或「搜索」。
        let fiveItemOldJSON = """
        [
          {"id":"shelf","isEnabled":true},
          {"id":"discover","isEnabled":true},
          {"id":"stats","isEnabled":true},
          {"id":"importBooks","isEnabled":true},
          {"id":"search","isEnabled":true}
        ]
        """
        let upgradedFive = HomeDockConfiguration.decoded(from: fiveItemOldJSON)
        XCTAssertEqual(
            upgradedFive.visibleItems(showsStats: true),
            [.shelf, .discover, .stats, .importBooks, .search]
        )
        XCTAssertFalse(upgradedFive.isEnabled(.settings))

        // 旧版 4 项默认配置升级后自动补齐「设置」并保持「搜索」在末尾。
        let fourItemOldJSON = """
        [
          {"id":"shelf","isEnabled":true},
          {"id":"discover","isEnabled":true},
          {"id":"stats","isEnabled":true},
          {"id":"importBooks","isEnabled":false},
          {"id":"search","isEnabled":true}
        ]
        """
        let upgradedFour = HomeDockConfiguration.decoded(from: fourItemOldJSON)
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
    }

    func testHomeDockGreetingMatchesLocalHourBands() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))

        func greeting(hour: Int, minute: Int = 0) throws -> String {
            let date = try XCTUnwrap(calendar.date(from: DateComponents(
                year: 2026, month: 12, day: 25, hour: hour, minute: minute
            )))
            return HomeDockGreeting.subtitle(for: date, calendar: calendar)
        }

        XCTAssertEqual(try greeting(hour: 5, minute: 0), String(localized: "早上好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 8, minute: 59), String(localized: "早上好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 9, minute: 0), String(localized: "上午好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 11, minute: 59), String(localized: "上午好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 12, minute: 0), String(localized: "中午好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 13, minute: 59), String(localized: "中午好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 14, minute: 26), String(localized: "下午好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 17, minute: 59), String(localized: "下午好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 18, minute: 0), String(localized: "晚上好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 22, minute: 59), String(localized: "晚上好，接着读吧"))
        XCTAssertEqual(try greeting(hour: 23, minute: 0), String(localized: "夜深了，接着读吧"))
        XCTAssertEqual(try greeting(hour: 3, minute: 30), String(localized: "夜深了，接着读吧"))
    }
}
