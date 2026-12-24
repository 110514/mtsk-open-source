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
        XCTAssertEqual(configuration.visibleItems(showsStats: true), [.discover, .stats, .importBooks, .shelf])
        XCTAssertFalse(configuration.isEnabled(.search))
        XCTAssertEqual(configuration.visibleItems(showsStats: false), [.discover, .importBooks, .shelf])
        XCTAssertTrue(HomeDockLegacyPreferences.showsText(fromLegacyDisplayMode: 0))
        XCTAssertFalse(HomeDockLegacyPreferences.showsText(fromLegacyDisplayMode: 1))
        XCTAssertTrue(HomeDockLegacyPreferences.isValidLegacyOrder("shelf,discover,importBooks"))
        XCTAssertFalse(HomeDockLegacyPreferences.isValidLegacyOrder("shelf,discover,bogus"))
        XCTAssertFalse(HomeDockLegacyPreferences.isValidLegacyOrder("shelf,shelf,discover"))
    }
}
