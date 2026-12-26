import XCTest
@testable import mtsk

final class ReaderToolsMenuConfigurationTests: XCTestCase {
    func testDefaultConfigurationShowsAllItemsInOriginalOrder() {
        let config = ReaderToolsMenuConfiguration.default
        XCTAssertEqual(config.enabledItems, [
            .refresh,
            .search,
            .autoRead,
            .filter,
            .fanjian,
            .exportTXT,
            .exportEPUB,
            .diagnostics,
            .selectionToolbar,
            .retryCatalog,
            .bottomMenu,
            .addToBookshelf
        ])
        XCTAssertTrue(config.hiddenItems.isEmpty)
        XCTAssertTrue(config.isDefault)
        XCTAssertFalse(ReaderToolsMenuItem.addToBookshelf.title.isEmpty)
        XCTAssertEqual(ReaderToolsMenuItem.addToBookshelf.systemImage, "plus")
        XCTAssertEqual(ReaderToolsMenuItem.addToBookshelf.accessibilityIdentifier, "reader.addToBookshelf")
    }

    func testHideShowMovesItemsBetweenSectionsAtSectionEnd() {
        var config = ReaderToolsMenuConfiguration.default
        config.setEnabled(false, for: .filter)
        XCTAssertEqual(config.hiddenItems, [.filter])
        XCTAssertEqual(config.enabledItems, [.refresh, .search, .autoRead, .fanjian, .exportTXT, .exportEPUB, .diagnostics, .selectionToolbar, .retryCatalog, .bottomMenu, .addToBookshelf])
        XCTAssertFalse(config.isEnabled(.filter))

        config.setEnabled(false, for: .exportTXT)
        XCTAssertEqual(config.hiddenItems, [.filter, .exportTXT])

        // 重新显示时追加到已显示区末尾
        config.setEnabled(true, for: .filter)
        XCTAssertEqual(config.enabledItems, [.refresh, .search, .autoRead, .fanjian, .exportTXT, .exportEPUB, .diagnostics, .selectionToolbar, .retryCatalog, .bottomMenu, .addToBookshelf, .filter])
        XCTAssertEqual(config.hiddenItems, [.exportTXT])
    }

    func testAllItemsCanBeHidden() {
        var config = ReaderToolsMenuConfiguration.default
        for item in ReaderToolsMenuItem.allCases {
            config.setEnabled(false, for: item)
        }
        XCTAssertTrue(config.enabledItems.isEmpty)
        XCTAssertEqual(config.hiddenItems, ReaderToolsMenuItem.allCases)
        XCTAssertFalse(config.isDefault)
    }

    func testMoveBeforeReordersWithinSectionAndAcrossSections() {
        var config = ReaderToolsMenuConfiguration.default
        // 区内排序：把「诊断」拖到「刷新」之前
        config.move(.diagnostics, before: .refresh)
        XCTAssertEqual(config.enabledItems, [.diagnostics, .refresh, .search, .autoRead, .filter, .fanjian, .exportTXT, .exportEPUB, .selectionToolbar, .retryCatalog, .bottomMenu, .addToBookshelf])

        // 跨区拖动：把已显示的「全文搜索」拖到隐藏的「过滤」之前 → 变为隐藏
        config.setEnabled(false, for: .filter)
        config.move(.search, before: .filter)
        XCTAssertEqual(config.enabledItems, [.diagnostics, .refresh, .autoRead, .fanjian, .exportTXT, .exportEPUB, .selectionToolbar, .retryCatalog, .bottomMenu, .addToBookshelf])
        XCTAssertEqual(config.hiddenItems, [.search, .filter])

        // 跨区拖回：把隐藏的「过滤」拖到已显示的「刷新」之前 → 变为显示
        config.move(.filter, before: .refresh)
        XCTAssertEqual(config.enabledItems, [.diagnostics, .filter, .refresh, .autoRead, .fanjian, .exportTXT, .exportEPUB, .selectionToolbar, .retryCatalog, .bottomMenu, .addToBookshelf])
        XCTAssertEqual(config.hiddenItems, [.search])

        // 拖到自身不发生变化
        let unchanged = config
        config.move(.refresh, before: .refresh)
        XCTAssertEqual(config, unchanged)
    }

    func testMoveToSectionEndSwitchesVisibilityAndAppends() {
        var config = ReaderToolsMenuConfiguration.default
        // 同区拖到末尾
        config.moveToEnd(.autoRead, enabled: true)
        XCTAssertEqual(config.enabledItems.last, .autoRead)

        // 拖到候选区末尾 → 隐藏
        config.moveToEnd(.refresh, enabled: false)
        XCTAssertEqual(config.hiddenItems, [.refresh])

        // 再把隐藏项拖回显示区末尾
        config.moveToEnd(.refresh, enabled: true)
        XCTAssertEqual(config.enabledItems.last, .refresh)
        XCTAssertTrue(config.hiddenItems.isEmpty)
    }

    func testPersistenceRoundTripAndReset() {
        let suiteName = "ReaderToolsMenuConfigurationTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Failed to create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var config = ReaderToolsMenuConfiguration.default
        config.move(.diagnostics, before: .refresh)
        config.setEnabled(false, for: .filter)
        config.save(to: defaults)

        let loaded = ReaderToolsMenuConfiguration.current(defaults: defaults)
        XCTAssertEqual(loaded, config)
        XCTAssertEqual(loaded.enabledItems.first, .diagnostics)
        XCTAssertFalse(loaded.isEnabled(.filter))

        var reset = loaded
        reset.resetToDefault()
        XCTAssertEqual(reset, .default)
        XCTAssertTrue(reset.isDefault)
    }

    func testDecodeNormalizesUnknownMissingDuplicateAndMixedOrder() {
        // 未知项、重复项、隐藏项排在显示项之前，且缺少部分功能
        let json = """
        {"entries": [
            {"item": "filter", "isEnabled": false},
            {"item": "unknownFeature", "isEnabled": true},
            {"item": "refresh", "isEnabled": true},
            {"item": "filter", "isEnabled": true},
            {"item": "diagnostics", "isEnabled": false}
        ]}
        """
        let decoded = ReaderToolsMenuConfiguration.decoded(from: json)
        // 已显示项按已有顺序排在前面，缺失项按默认顺序追加在已显示区末尾，隐藏项排在最后
        XCTAssertEqual(decoded.enabledItems, [.refresh, .search, .autoRead, .fanjian, .exportTXT, .exportEPUB, .selectionToolbar, .retryCatalog, .bottomMenu, .addToBookshelf])
        XCTAssertEqual(decoded.hiddenItems, [.filter, .diagnostics])

        // 旧配置缺少新增工具项时，默认显示在已显示区末尾
        let legacyWithoutAdd = ReaderToolsMenuConfiguration.decoded(from: """
        {"layoutVersion": 4, "entries": [
            {"item": "refresh", "isEnabled": true},
            {"item": "filter", "isEnabled": false}
        ]}
        """)
        XCTAssertTrue(legacyWithoutAdd.isEnabled(.addToBookshelf))
        XCTAssertEqual(legacyWithoutAdd.enabledItems.last, .addToBookshelf)

        // 非法 JSON 回退默认配置
        XCTAssertEqual(ReaderToolsMenuConfiguration.decoded(from: "not-json"), .default)
        XCTAssertEqual(ReaderToolsMenuConfiguration.decoded(from: nil), .default)
    }

    func testLegacySavedOrderMovesBottomMenuAfterRetryCatalogOnce() {
        // 旧版（无 layoutVersion）保存的配置：底部菜单在重试目录之前
        let legacyJSON = """
        {"entries": [
            {"item": "autoRead", "isEnabled": true},
            {"item": "refresh", "isEnabled": true},
            {"item": "bottomMenu", "isEnabled": true},
            {"item": "retryCatalog", "isEnabled": true},
            {"item": "diagnostics", "isEnabled": false}
        ]}
        """
        let migrated = ReaderToolsMenuConfiguration.decoded(from: legacyJSON)
        XCTAssertEqual(migrated.layoutVersion, ReaderToolsMenuConfiguration.currentLayoutVersion)
        // 依次完成 v1→v2（底部菜单到重试目录后）、v2→v3（选字工具到重试目录前）、v3→v4（自动阅读到全文搜索后）
        XCTAssertEqual(migrated.enabledItems, [.refresh, .selectionToolbar, .retryCatalog, .bottomMenu, .search, .autoRead, .filter, .fanjian, .exportTXT, .exportEPUB, .addToBookshelf])
        XCTAssertEqual(migrated.hiddenItems, [.diagnostics])

        // 迁移写回后会带上 layoutVersion；用户之后再把底部菜单拖到重试目录之前，重新读取仍保留用户顺序
        var customized = migrated
        customized.move(.bottomMenu, before: .retryCatalog)
        let reloaded = ReaderToolsMenuConfiguration.decoded(from: customized.encodedJSONString())
        XCTAssertEqual(reloaded.enabledItems.prefix(4), [.refresh, .selectionToolbar, .bottomMenu, .retryCatalog])
        XCTAssertEqual(reloaded.layoutVersion, ReaderToolsMenuConfiguration.currentLayoutVersion)

        // 前者被隐藏、分区不同时不强行挪动
        let mixedJSON = """
        {"entries": [
            {"item": "bottomMenu", "isEnabled": false},
            {"item": "retryCatalog", "isEnabled": true}
        ]}
        """
        let mixed = ReaderToolsMenuConfiguration.decoded(from: mixedJSON)
        XCTAssertEqual(mixed.enabledItems.first, .selectionToolbar)
        XCTAssertTrue(mixed.enabledItems.contains(.retryCatalog))
        XCTAssertEqual(mixed.hiddenItems.first, .bottomMenu)
    }

    func testV2SavedOrderMigratesSelectionToolbarAndAutoRead() {
        // v2 保存的配置：选字工具排在重试目录之后
        let v2JSON = """
        {"layoutVersion": 2, "entries": [
            {"item": "autoRead", "isEnabled": true},
            {"item": "retryCatalog", "isEnabled": true},
            {"item": "bottomMenu", "isEnabled": true},
            {"item": "selectionToolbar", "isEnabled": true}
        ]}
        """
        let migrated = ReaderToolsMenuConfiguration.decoded(from: v2JSON)
        XCTAssertEqual(migrated.layoutVersion, ReaderToolsMenuConfiguration.currentLayoutVersion)
        let items = migrated.enabledItems
        XCTAssertEqual(items.prefix(4), [.selectionToolbar, .retryCatalog, .bottomMenu, .refresh])
        XCTAssertEqual(items.firstIndex(of: .autoRead), items.firstIndex(of: .search)! + 1)

        // 迁移写回后保留用户自定义顺序：再把选字工具拖到末尾，重新读取不再迁移
        var customized = migrated
        customized.moveToEnd(.selectionToolbar, enabled: true)
        let reloaded = ReaderToolsMenuConfiguration.decoded(from: customized.encodedJSONString())
        XCTAssertEqual(reloaded.enabledItems.prefix(4), [.retryCatalog, .bottomMenu, .refresh, .search])
    }

    func testV3SavedOrderMovesAutoReadAfterSearchOnce() {
        // v3 保存的配置：自动阅读在全文搜索之前
        let v3JSON = """
        {"layoutVersion": 3, "entries": [
            {"item": "autoRead", "isEnabled": true},
            {"item": "refresh", "isEnabled": true},
            {"item": "search", "isEnabled": true}
        ]}
        """
        let migrated = ReaderToolsMenuConfiguration.decoded(from: v3JSON)
        XCTAssertEqual(migrated.layoutVersion, ReaderToolsMenuConfiguration.currentLayoutVersion)
        XCTAssertEqual(migrated.enabledItems, [.refresh, .search, .autoRead, .filter, .fanjian, .exportTXT, .exportEPUB, .diagnostics, .selectionToolbar, .retryCatalog, .bottomMenu, .addToBookshelf])

        // v4 之后保留用户自定义顺序：再把自动阅读拖回全文搜索之前，重新读取不迁移
        var customized = migrated
        customized.move(.autoRead, before: .search)
        let reloaded = ReaderToolsMenuConfiguration.decoded(from: customized.encodedJSONString())
        XCTAssertEqual(reloaded.enabledItems.prefix(3), [.refresh, .autoRead, .search])
    }
}
