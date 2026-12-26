import XCTest
@testable import mtsk

final class DrawerMenuConfigurationTests: XCTestCase {
    private let techGroup = BookshelfCustomGroup(id: "tech", name: "技术资料")
    private let novelGroup = BookshelfCustomGroup(id: "novel", name: "小说")

    private func flattenedIndex(_ entryID: String, in rows: [DrawerMenuConfiguration.FlatRow]) -> Int? {
        rows.firstIndex { row in
            if case .entry(let entry) = row { return entry.id == entryID }
            return false
        }
    }

    func testDefaultConfigurationMatchesDengxiaMenuAndCandidates() {
        let groups = [techGroup, novelGroup]
        let config = DrawerMenuConfiguration.standard(customGroups: groups)

        XCTAssertEqual(config.sections.map(\.section), [.shelves, .tools, .more])
        XCTAssertEqual(config.sections[0].entries.map(\.id), [
            "defaultShelf", "customShelf.tech", "customShelf.novel", "manageGroups", "shelfCustomization"
        ])
        XCTAssertEqual(config.sections[1].entries.map(\.id), [
            "readingStats", "readingHistory", "siteManager", "themeManager",
            "rssSubscriptions", "cloudBackup", "cacheManagement", "lanReading", "wifiTransfer"
        ])
        XCTAssertEqual(config.sections[2].entries.map(\.id), ["settings", "about"])

        XCTAssertEqual(config.sections[1].entries.filter(\.isEnabled).map(\.id), [
            "readingStats", "readingHistory", "siteManager", "themeManager",
            "rssSubscriptions", "cloudBackup", "lanReading"
        ])
        XCTAssertTrue(config.isEnabled(DrawerMenuEntryID.lanReading))
        XCTAssertFalse(config.isEnabled(DrawerMenuEntryID.wifiTransfer))
        XCTAssertTrue(config.isEnabled(DrawerMenuEntryID.readingStats))
        XCTAssertFalse(config.isEnabled(DrawerMenuEntryID.cacheManagement))
        XCTAssertTrue(config.isEnabled(DrawerMenuEntryID.themeManager))
        XCTAssertTrue(config.isEnabled(DrawerMenuEntryID.settings))
        XCTAssertTrue(config.isEnabled(DrawerMenuEntryID.about))

        // 公告、配置管理和书源调试器不在候选内。
        XCTAssertFalse(DrawerMenuConfiguration.fixedEntryIDs.contains("announcement"))
        XCTAssertFalse(DrawerMenuConfiguration.fixedEntryIDs.contains("configTransfer"))
        XCTAssertFalse(DrawerMenuConfiguration.fixedEntryIDs.contains("sourceDebugger"))
    }

    func testLegacyDefaultToolOrderMigratesToNewOrderAndKeepsToggles() {
        let legacyJSON = """
        {
          "sections": [
            {
              "section": "tools",
              "entries": [
                { "id": "readingHistory", "isEnabled": true },
                { "id": "siteManager", "isEnabled": true },
                { "id": "rssSubscriptions", "isEnabled": true },
                { "id": "cloudBackup", "isEnabled": true },
                { "id": "readingStats", "isEnabled": true },
                { "id": "cacheManagement", "isEnabled": false },
                { "id": "themeManager", "isEnabled": false }
              ]
            }
          ]
        }
        """
        let migrated = DrawerMenuConfiguration.decoded(from: legacyJSON)
        let tools = migrated.sections.first(where: { $0.section == .tools })?.entries ?? []
        XCTAssertEqual(tools.map(\.id), [
            "readingStats", "readingHistory", "siteManager", "themeManager",
            "rssSubscriptions", "cloudBackup", "cacheManagement", "lanReading", "wifiTransfer"
        ])
        XCTAssertTrue(migrated.isEnabled(DrawerMenuEntryID.readingStats))
        XCTAssertFalse(migrated.isEnabled(DrawerMenuEntryID.cacheManagement))
        XCTAssertFalse(migrated.isEnabled(DrawerMenuEntryID.themeManager))
    }

    func testSettingsAlwaysEnabledWhileAboutCanBeDisabled() {
        var config = DrawerMenuConfiguration.standard(customGroups: [])
        XCTAssertFalse(config.setEnabled(false, forEntryID: DrawerMenuEntryID.settings))
        XCTAssertTrue(config.isEnabled(DrawerMenuEntryID.settings))

        XCTAssertTrue(config.setEnabled(false, forEntryID: DrawerMenuEntryID.about))
        XCTAssertFalse(config.isEnabled(DrawerMenuEntryID.about))
        XCTAssertFalse(config.setEnabled(true, forEntryID: "not-an-entry"))
    }

    func testFlattenedMoveAcrossSectionsMovesItemsAndSettingsRemainEnabled() throws {
        var config = DrawerMenuConfiguration.standard(customGroups: [techGroup])

        var rows = config.flatRows
        let themeIndex = try XCTUnwrap(flattenedIndex(DrawerMenuEntryID.themeManager, in: rows))
        let aboutIndex = try XCTUnwrap(flattenedIndex(DrawerMenuEntryID.about, in: rows))
        XCTAssertTrue(config.applyFlattenedMove(
            fromOffsets: IndexSet(integer: themeIndex),
            toOffset: aboutIndex
        ))
        rows = config.flatRows

        XCTAssertEqual(config.sections.first(where: { $0.section == .tools })?.entries.map(\.id), [
            "readingStats", "readingHistory", "siteManager",
            "rssSubscriptions", "cloudBackup", "cacheManagement", "lanReading", "wifiTransfer"
        ])
        XCTAssertEqual(config.sections.first(where: { $0.section == .more })?.entries.map(\.id), [
            "settings", "themeManager", "about"
        ])
        XCTAssertTrue(config.isEnabled(DrawerMenuEntryID.themeManager))

        // 设置项可以跨分组拖动排序，但始终开启。
        let settingsIndex = try XCTUnwrap(flattenedIndex(DrawerMenuEntryID.settings, in: rows))
        let cloudIndex = try XCTUnwrap(flattenedIndex(DrawerMenuEntryID.cloudBackup, in: rows))
        XCTAssertTrue(config.applyFlattenedMove(
            fromOffsets: IndexSet(integer: settingsIndex),
            toOffset: cloudIndex
        ))
        XCTAssertEqual(config.sections.first(where: { $0.section == .tools })?.entries.map(\.id), [
            "readingStats", "readingHistory", "siteManager", "rssSubscriptions",
            "settings", "cloudBackup", "cacheManagement", "lanReading", "wifiTransfer"
        ])
        XCTAssertEqual(config.sections.first(where: { $0.section == .more })?.entries.map(\.id), [
            "themeManager", "about"
        ])
        XCTAssertTrue(config.isEnabled(DrawerMenuEntryID.settings))
    }

    func testFlattenedMoveRejectsSectionCaptions() {
        var config = DrawerMenuConfiguration.standard(customGroups: [])
        let original = config
        XCTAssertFalse(config.applyFlattenedMove(fromOffsets: IndexSet(integer: 0), toOffset: 3))
        XCTAssertEqual(config, original)
    }

    func testResolvedCustomGroupsDropsDeletedAndAppendsNewGroups() {
        let config = DrawerMenuConfiguration.standard(customGroups: [techGroup])
        let extraGroup = BookshelfCustomGroup(id: "history", name: "历史")
        let resolved = config.resolved(customGroups: [novelGroup, extraGroup])

        XCTAssertNil(resolved.entry(for: "customShelf.tech"))
        XCTAssertEqual(resolved.entry(for: "customShelf.novel")?.isEnabled, true)
        XCTAssertEqual(resolved.entry(for: "customShelf.history")?.isEnabled, true)
        XCTAssertEqual(resolved.sections[0].entries.map(\.id), [
            "defaultShelf", "customShelf.novel", "customShelf.history", "manageGroups", "shelfCustomization"
        ])
    }

    func testDecodedConfigurationNormalizesUnknownDuplicatesMissingAndSettings() {
        let json = """
        {
          "sections": [
            {
              "section": "more",
              "entries": [
                { "id": "settings", "isEnabled": false },
                { "id": "about", "isEnabled": false },
                { "id": "unknown_future_item", "isEnabled": true },
                { "id": "readingStats", "isEnabled": true },
                { "id": "readingStats", "isEnabled": true },
                { "id": "customShelf.keep", "isEnabled": false }
              ]
            },
            {
              "section": "shelves",
              "entries": [
                { "id": "defaultShelf", "isEnabled": false }
              ]
            }
          ]
        }
        """
        let keep = BookshelfCustomGroup(id: "keep", name: "保留")
        let decoded = DrawerMenuConfiguration.decoded(from: json, customGroups: [keep])

        XCTAssertEqual(decoded.sections.map(\.section), [.shelves, .tools, .more])
        XCTAssertEqual(decoded.entry(for: "defaultShelf")?.isEnabled, false)
        XCTAssertTrue(decoded.isEnabled(DrawerMenuEntryID.settings))
        XCTAssertFalse(decoded.isEnabled(DrawerMenuEntryID.about))
        XCTAssertTrue(decoded.isEnabled(DrawerMenuEntryID.readingStats))
        XCTAssertFalse(decoded.isEnabled("customShelf.keep"))
        XCTAssertNil(decoded.entry(for: "unknown_future_item"))
        XCTAssertEqual(decoded.sections.flatMap(\.entries).filter { $0.id == "readingStats" }.count, 1)
        XCTAssertNotNil(decoded.entry(for: "readingStats"))
        XCTAssertEqual(decoded.sections.first(where: { $0.section == .more })?.entries.map(\.id), [
            "settings", "about", "readingStats", "customShelf.keep"
        ])

        // 缺失的候选默认关闭，其余缺失项按默认值补全。
        XCTAssertFalse(decoded.isEnabled(DrawerMenuEntryID.cacheManagement))
        XCTAssertTrue(decoded.isEnabled(DrawerMenuEntryID.themeManager))
        XCTAssertTrue(decoded.isEnabled(DrawerMenuEntryID.readingHistory))
        XCTAssertTrue(decoded.isEnabled(DrawerMenuEntryID.lanReading))
        XCTAssertFalse(decoded.isEnabled(DrawerMenuEntryID.wifiTransfer))
        XCTAssertEqual(decoded.sections.flatMap(\.entries).count, DrawerMenuConfiguration.fixedEntryIDs.count + 1)

        // 非法 JSON 回退默认配置。
        let fallback = DrawerMenuConfiguration.decoded(from: "{bad", customGroups: [keep])
        XCTAssertEqual(fallback, DrawerMenuConfiguration.standard(customGroups: [keep]))
        XCTAssertFalse(DrawerMenuConfiguration.isValidEncodedJSON("{bad"))
    }

    func testPersistenceAndConfigTransferRegistration() throws {
        let suiteName = "DrawerMenuConfigurationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var config = DrawerMenuConfiguration.standard(customGroups: [techGroup])
        XCTAssertTrue(config.setEnabled(true, forEntryID: DrawerMenuEntryID.cacheManagement))
        XCTAssertTrue(config.setEnabled(false, forEntryID: DrawerMenuEntryID.themeManager))
        XCTAssertTrue(config.setEnabled(false, forEntryID: DrawerMenuEntryID.about))
        config.save(to: defaults)

        let loaded = DrawerMenuConfiguration.current(customGroups: [techGroup], defaults: defaults)
        XCTAssertEqual(loaded, config)
        XCTAssertTrue(loaded.isEnabled(DrawerMenuEntryID.cacheManagement))
        XCTAssertFalse(loaded.isEnabled(DrawerMenuEntryID.themeManager))
        XCTAssertFalse(loaded.isEnabled(DrawerMenuEntryID.about))

        let encoded = try XCTUnwrap(loaded.encodedJSONString())
        XCTAssertTrue(DrawerMenuConfiguration.isValidEncodedJSON(encoded))
        XCTAssertEqual(BackupConstants.settingKinds[DrawerMenuConfiguration.storageKey], .string)

        let item = try XCTUnwrap(ConfigTransferCatalog.switchesByKey[DrawerMenuConfiguration.storageKey])
        XCTAssertEqual(item.kind, .string)
        XCTAssertTrue(item.validator?(.string(encoded)) ?? false)
        XCTAssertFalse(item.validator?(.string("{bad")) ?? true)
    }

    func testDrawerMenuItemMappingIncludesCandidatesAndDynamicGroups() {
        XCTAssertEqual(DrawerMenuItem(menuEntryID: DrawerMenuEntryID.readingStats, customGroups: []), .readingStats)
        XCTAssertEqual(DrawerMenuItem(menuEntryID: DrawerMenuEntryID.cacheManagement, customGroups: []), .cacheManagement)
        XCTAssertEqual(DrawerMenuItem(menuEntryID: DrawerMenuEntryID.themeManager, customGroups: []), .themeManager)
        XCTAssertEqual(DrawerMenuItem(menuEntryID: DrawerMenuEntryID.lanReading, customGroups: []), .lanReading)
        XCTAssertEqual(DrawerMenuItem(menuEntryID: DrawerMenuEntryID.wifiTransfer, customGroups: []), .wifiTransfer)
        XCTAssertEqual(DrawerMenuItem(menuEntryID: "customShelf.tech", customGroups: [techGroup]), .customShelf(techGroup))
        XCTAssertNil(DrawerMenuItem(menuEntryID: "announcement", customGroups: []))
        XCTAssertNil(DrawerMenuItem(menuEntryID: "customShelf.missing", customGroups: [techGroup]))
        XCTAssertEqual(DrawerMenuItem(menuEntryID: DrawerMenuEntryID.cacheManagement, customGroups: [])?.title, "存储与缓存")
    }

    func testOneTimeDefaultToolsMigrationEnablesStatsAndThemePreservesCustomGroupsAndRespectsOptOut() throws {
        // 1. 已有保存配置：一次性开启 readingStats / themeManager，保留自定义分组与其他开关。
        let suiteName = "DrawerMenuConfigurationTests.migration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let savedJSON = """
        {
          "sections": [
            {
              "section": "shelves",
              "entries": [
                { "id": "defaultShelf", "isEnabled": true },
                { "id": "customShelf.tech", "isEnabled": false },
                { "id": "manageGroups", "isEnabled": true },
                { "id": "shelfCustomization", "isEnabled": true }
              ]
            },
            {
              "section": "tools",
              "entries": [
                { "id": "readingStats", "isEnabled": false },
                { "id": "readingHistory", "isEnabled": true },
                { "id": "siteManager", "isEnabled": true },
                { "id": "themeManager", "isEnabled": false },
                { "id": "rssSubscriptions", "isEnabled": true },
                { "id": "cloudBackup", "isEnabled": true },
                { "id": "cacheManagement", "isEnabled": false },
                { "id": "lanReading", "isEnabled": true },
                { "id": "wifiTransfer", "isEnabled": false }
              ]
            },
            {
              "section": "more",
              "entries": [
                { "id": "settings", "isEnabled": true },
                { "id": "about", "isEnabled": false }
              ]
            }
          ]
        }
        """
        defaults.set(savedJSON, forKey: DrawerMenuConfiguration.storageKey)

        XCTAssertTrue(DrawerMenuConfiguration.migrateDefaultToolsIfNeeded(in: defaults))
        XCTAssertTrue(defaults.bool(forKey: DrawerMenuConfiguration.defaultToolsMigrationKey))

        let migrated = DrawerMenuConfiguration.current(customGroups: [techGroup], defaults: defaults)
        XCTAssertTrue(migrated.isEnabled(DrawerMenuEntryID.readingStats))
        XCTAssertTrue(migrated.isEnabled(DrawerMenuEntryID.themeManager))
        XCTAssertEqual(migrated.entry(for: "customShelf.tech")?.isEnabled, false)
        XCTAssertFalse(migrated.isEnabled(DrawerMenuEntryID.about))
        XCTAssertFalse(migrated.isEnabled(DrawerMenuEntryID.cacheManagement))
        XCTAssertFalse(DrawerMenuConfiguration.migrateDefaultToolsIfNeeded(in: defaults))

        // 2. 迁移后用户主动关闭：后续启动不得再次强制开启。
        var optedOut = migrated
        XCTAssertTrue(optedOut.setEnabled(false, forEntryID: DrawerMenuEntryID.readingStats))
        XCTAssertTrue(optedOut.setEnabled(false, forEntryID: DrawerMenuEntryID.themeManager))
        optedOut.save(to: defaults)

        XCTAssertFalse(DrawerMenuConfiguration.migrateDefaultToolsIfNeeded(in: defaults))
        let reloaded = DrawerMenuConfiguration.current(customGroups: [techGroup], defaults: defaults)
        XCTAssertFalse(reloaded.isEnabled(DrawerMenuEntryID.readingStats))
        XCTAssertFalse(reloaded.isEnabled(DrawerMenuEntryID.themeManager))

        // 3. 新装用户无历史记录：标记完成且不写入存储；后续主动关闭同样被保留。
        let freshSuite = "DrawerMenuConfigurationTests.fresh.\(UUID().uuidString)"
        let freshDefaults = try XCTUnwrap(UserDefaults(suiteName: freshSuite))
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }

        XCTAssertFalse(DrawerMenuConfiguration.migrateDefaultToolsIfNeeded(in: freshDefaults))
        XCTAssertTrue(freshDefaults.bool(forKey: DrawerMenuConfiguration.defaultToolsMigrationKey))
        XCTAssertNil(freshDefaults.object(forKey: DrawerMenuConfiguration.storageKey))

        var freshOptOut = DrawerMenuConfiguration.standard(customGroups: [])
        XCTAssertTrue(freshOptOut.setEnabled(false, forEntryID: DrawerMenuEntryID.readingStats))
        freshOptOut.save(to: freshDefaults)
        XCTAssertFalse(DrawerMenuConfiguration.migrateDefaultToolsIfNeeded(in: freshDefaults))
        XCTAssertFalse(DrawerMenuConfiguration.current(defaults: freshDefaults).isEnabled(DrawerMenuEntryID.readingStats))
    }
}
