//
//  ConfigTransferServiceTests.swift
//  mtskTests
//
//  配置管理的行为测试。
//

import Foundation
import XCTest
@testable import mtsk

final class ConfigTransferServiceTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "config.transfer.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    @MainActor
    func testBackupFallbacksAreNotExportedAndExplicitValuesSurvive() {
        XCTAssertEqual(ICloudBackupController.intervalHours(in: defaults), 24)
        XCTAssertTrue(ICloudBackupController.includesLocalBooks(in: defaults))
        XCTAssertTrue(ConfigTransferService.collectCurrent(from: defaults).isEmpty)
        defaults.set(false, forKey: ICloudBackupController.includeBooksKey)
        defaults.set(12, forKey: ICloudBackupController.intervalKey)
        defaults.set(DiscoverDisplayModePreference.curated.rawValue, forKey: DiscoverDisplayModePreference.discoverModeStorageKey)
        defaults.set(BookshelfResumeCardPreference.show.rawValue, forKey: BookshelfResumeCardPreference.resumeCardStorageKey)
        defaults.set(false, forKey: "reader.swipeGesture.showHint")
        XCTAssertFalse(ICloudBackupController.includesLocalBooks(in: defaults))
        XCTAssertEqual(ICloudBackupController.intervalHours(in: defaults), 12)
        XCTAssertEqual(Set(ConfigTransferService.collectCurrent(from: defaults).map(\.key)), [
            ICloudBackupController.includeBooksKey, ICloudBackupController.intervalKey,
            DiscoverDisplayModePreference.discoverModeStorageKey,
            BookshelfResumeCardPreference.resumeCardStorageKey,
            "reader.swipeGesture.showHint"
        ])
    }

    func testLegacyDiscoverPrefersCuratedTransfersAndResetsAsTriState() throws {
        // 1. 仅存在旧布尔键时，导出为规范三态键
        defaults.set(true, forKey: DiscoverDisplayModePreference.legacyBoolKey)
        let exported = ConfigTransferService.collectCurrent(from: defaults)
        XCTAssertEqual(exported, [
            ConfigTransferEntry(key: DiscoverDisplayModePreference.discoverModeStorageKey, kind: .string, value: "curated")
        ])

        // 2. 导入旧布尔包 -> 规范化写入并移除旧键；撤销后还原
        let legacyPackage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: DiscoverDisplayModePreference.legacyBoolKey, kind: .bool, value: "false")
        ])
        let targetSuite = "config.transfer.legacy.\(UUID().uuidString)"
        let targetDefaults = try XCTUnwrap(UserDefaults(suiteName: targetSuite))
        defer { targetDefaults.removePersistentDomain(forName: targetSuite) }
        targetDefaults.set(true, forKey: DiscoverDisplayModePreference.legacyBoolKey)

        let result = try ConfigTransferService.apply(legacyPackage, to: targetDefaults)
        XCTAssertEqual(targetDefaults.string(forKey: DiscoverDisplayModePreference.discoverModeStorageKey), "list")
        XCTAssertNil(targetDefaults.object(forKey: DiscoverDisplayModePreference.legacyBoolKey))

        ConfigTransferService.revert(undoSnapshot: result.undoSnapshot, in: targetDefaults)
        XCTAssertNil(targetDefaults.object(forKey: DiscoverDisplayModePreference.discoverModeStorageKey))
        XCTAssertEqual(targetDefaults.object(forKey: DiscoverDisplayModePreference.legacyBoolKey) as? Bool, true)

        // 3. 新旧并存时规范键优先
        let precedencePackage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: DiscoverDisplayModePreference.legacyBoolKey, kind: .bool, value: "true"),
            ConfigTransferEntry(key: DiscoverDisplayModePreference.discoverModeStorageKey, kind: .string, value: "list")
        ])
        let validated = try ConfigTransferService.validate(precedencePackage)
        XCTAssertEqual(validated.entries.count, 1)
        XCTAssertEqual(validated.entries.first?.item.key, DiscoverDisplayModePreference.discoverModeStorageKey)
        XCTAssertEqual(validated.entries.first?.value, .string("list"))

        // 4. 非法三态值必须拒绝
        let invalidPackage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: DiscoverDisplayModePreference.discoverModeStorageKey, kind: .string, value: "invalid")
        ])
        XCTAssertThrowsError(try ConfigTransferService.validate(invalidPackage))

        // 5. resetToDefaults 同时清理旧键，并写入新安装默认值
        let removed = ConfigTransferService.resetToDefaults(in: defaults)
        XCTAssertEqual(removed, 1 + AppInstallDefaults.currentValues.count)
        XCTAssertNil(defaults.object(forKey: DiscoverDisplayModePreference.legacyBoolKey))
    }

    func testLegacyYelanAppearanceTransfersPrecedenceRevertAndReset() throws {
        // 1. 仅存在旧键时，导出为规范键 app.appearance
        defaults.set("night", forKey: AppSettingLegacyNormalizer.legacyYelanAppearanceKey)
        let exported = ConfigTransferService.collectCurrent(from: defaults)
        XCTAssertEqual(exported, [
            ConfigTransferEntry(key: AppSettingLegacyNormalizer.canonicalAppAppearanceKey, kind: .string, value: "night")
        ])

        // 2. 当前为 app.appearance=day，导入旧配置 yelan.appearance=night -> 归一化生效并清理旧键，撤销后还原
        let legacyPackage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: AppSettingLegacyNormalizer.legacyYelanAppearanceKey, kind: .string, value: "night")
        ])
        let targetSuite = "config.transfer.legacy.appearance.\(UUID().uuidString)"
        let targetDefaults = try XCTUnwrap(UserDefaults(suiteName: targetSuite))
        defer { targetDefaults.removePersistentDomain(forName: targetSuite) }
        targetDefaults.set("day", forKey: AppSettingLegacyNormalizer.canonicalAppAppearanceKey)
        targetDefaults.set("system", forKey: AppSettingLegacyNormalizer.legacyYelanAppearanceKey)

        let preview = try ConfigTransferService.preview(legacyPackage, against: targetDefaults, fileName: "legacy.mtskconfig")
        XCTAssertEqual(preview.differences.map(\.key), [AppSettingLegacyNormalizer.canonicalAppAppearanceKey])
        XCTAssertEqual(preview.differences.first?.change, .changed)
        XCTAssertEqual(preview.differences.first?.incoming, .string("night"))

        let result = try ConfigTransferService.apply(legacyPackage, to: targetDefaults)
        XCTAssertEqual(targetDefaults.string(forKey: AppSettingLegacyNormalizer.canonicalAppAppearanceKey), "night")
        XCTAssertNil(targetDefaults.object(forKey: AppSettingLegacyNormalizer.legacyYelanAppearanceKey))

        ConfigTransferService.revert(undoSnapshot: result.undoSnapshot, in: targetDefaults)
        XCTAssertEqual(targetDefaults.string(forKey: AppSettingLegacyNormalizer.canonicalAppAppearanceKey), "day")
        XCTAssertEqual(targetDefaults.string(forKey: AppSettingLegacyNormalizer.legacyYelanAppearanceKey), "system")

        // 3. 新旧键同包时以规范键为准
        let precedencePackage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: AppSettingLegacyNormalizer.legacyYelanAppearanceKey, kind: .string, value: "night"),
            ConfigTransferEntry(key: AppSettingLegacyNormalizer.canonicalAppAppearanceKey, kind: .string, value: "day")
        ])
        let validated = try ConfigTransferService.validate(precedencePackage)
        XCTAssertEqual(validated.entries.count, 1)
        XCTAssertEqual(validated.entries.first?.item.key, AppSettingLegacyNormalizer.canonicalAppAppearanceKey)
        XCTAssertEqual(validated.entries.first?.value, .string("day"))

        // 4. 非法取值必须拒绝
        let invalidLegacy = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: AppSettingLegacyNormalizer.legacyYelanAppearanceKey, kind: .string, value: "sepia")
        ])
        let invalidCanonical = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: AppSettingLegacyNormalizer.canonicalAppAppearanceKey, kind: .string, value: "sepia")
        ])
        XCTAssertThrowsError(try ConfigTransferService.validate(invalidLegacy))
        XCTAssertThrowsError(try ConfigTransferService.validate(invalidCanonical))

        // 5. resetToDefaults 同步清理旧键
        let removed = ConfigTransferService.resetToDefaults(in: defaults)
        XCTAssertEqual(removed, 1 + AppInstallDefaults.currentValues.count)
        XCTAssertNil(defaults.object(forKey: AppSettingLegacyNormalizer.legacyYelanAppearanceKey))
    }

    func testLegacyHomeDockPreferencesNormalizeImportUndoExportAndReset() throws {
        // 1. 仅存在旧键时，导出归一成当前键；旧停靠/收缩偏好没有新对应项，不导出。
        defaults.set("shelf,discover,importBooks", forKey: HomeDockLegacyPreferences.orderKey)
        defaults.set(1, forKey: HomeDockLegacyPreferences.displayModeKey)
        defaults.set(0, forKey: HomeDockLegacyPreferences.positionKey)
        defaults.set(false, forKey: HomeDockLegacyPreferences.autoShrinkKey)

        let exported = ConfigTransferService.collectCurrent(from: defaults)
        let exportedByKey = Dictionary(uniqueKeysWithValues: exported.map { ($0.key, $0) })
        XCTAssertEqual(Set(exportedByKey.keys), [
            HomeDockConfiguration.dockConfigStorageKey, HomeDockSettings.showsTextKey
        ])
        let exportedConfig = HomeDockConfiguration.decoded(
            from: exportedByKey[HomeDockConfiguration.dockConfigStorageKey]?.value
        )
        XCTAssertEqual(exportedConfig.visibleItems(showsStats: true), [.shelf, .discover])
        XCTAssertFalse(exportedConfig.isEnabled(.importBooks))
        XCTAssertEqual(exportedByKey[HomeDockSettings.showsTextKey]?.kind, .bool)
        XCTAssertEqual(exportedByKey[HomeDockSettings.showsTextKey]?.value, "false")

        // 2. 旧配置导入：旧键转成新键写入，撤销同时恢复新键与旧键原值。
        let targetSuite = "config.transfer.legacy.homedock.\(UUID().uuidString)"
        let targetDefaults = try XCTUnwrap(UserDefaults(suiteName: targetSuite))
        defer { targetDefaults.removePersistentDomain(forName: targetSuite) }
        let originalConfig = try XCTUnwrap(HomeDockConfiguration(entries: [
            .init(id: .shelf, isEnabled: true),
            .init(id: .discover, isEnabled: true),
            .init(id: .stats, isEnabled: false),
            .init(id: .search, isEnabled: true),
            .init(id: .importBooks, isEnabled: false)
        ]).encodedJSONString())
        targetDefaults.set(originalConfig, forKey: HomeDockConfiguration.dockConfigStorageKey)
        targetDefaults.set(true, forKey: HomeDockSettings.showsTextKey)
        targetDefaults.set("shelf,discover", forKey: HomeDockLegacyPreferences.orderKey)
        targetDefaults.set(0, forKey: HomeDockLegacyPreferences.displayModeKey)

        let legacyPackage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: HomeDockLegacyPreferences.orderKey, kind: .string, value: "shelf,discover,importBooks"),
            ConfigTransferEntry(key: HomeDockLegacyPreferences.displayModeKey, kind: .int, value: "1"),
            ConfigTransferEntry(key: HomeDockLegacyPreferences.positionKey, kind: .int, value: "0"),
            ConfigTransferEntry(key: HomeDockLegacyPreferences.autoShrinkKey, kind: .bool, value: "false")
        ])
        let preview = try ConfigTransferService.preview(legacyPackage, against: targetDefaults, fileName: "legacy.mtskconfig")
        XCTAssertEqual(Set(preview.differences.map(\.key)), [
            HomeDockConfiguration.dockConfigStorageKey, HomeDockSettings.showsTextKey
        ])
        XCTAssertEqual(preview.ignoredKeys, [
            HomeDockLegacyPreferences.autoShrinkKey, HomeDockLegacyPreferences.positionKey
        ].sorted())

        let importResult = try ConfigTransferService.apply(legacyPackage, to: targetDefaults)
        let importedConfig = HomeDockConfiguration.decoded(
            from: targetDefaults.string(forKey: HomeDockConfiguration.dockConfigStorageKey)
        )
        XCTAssertEqual(importedConfig.visibleItems(showsStats: true), [.shelf, .discover])
        XCTAssertFalse(importedConfig.isEnabled(.importBooks))
        XCTAssertEqual(targetDefaults.object(forKey: HomeDockSettings.showsTextKey) as? Bool, false)
        XCTAssertNil(targetDefaults.object(forKey: HomeDockLegacyPreferences.orderKey))
        XCTAssertNil(targetDefaults.object(forKey: HomeDockLegacyPreferences.displayModeKey))
        XCTAssertNil(targetDefaults.object(forKey: HomeDockLegacyPreferences.positionKey))
        XCTAssertNil(targetDefaults.object(forKey: HomeDockLegacyPreferences.autoShrinkKey))

        ConfigTransferService.revert(undoSnapshot: importResult.undoSnapshot, in: targetDefaults)
        XCTAssertEqual(targetDefaults.string(forKey: HomeDockConfiguration.dockConfigStorageKey), originalConfig)
        XCTAssertEqual(targetDefaults.object(forKey: HomeDockSettings.showsTextKey) as? Bool, true)
        XCTAssertEqual(targetDefaults.string(forKey: HomeDockLegacyPreferences.orderKey), "shelf,discover")
        XCTAssertEqual(targetDefaults.object(forKey: HomeDockLegacyPreferences.displayModeKey) as? Int, 0)

        // 3. 新旧键同包时以当前键为准；非法旧值必须拒绝整包。
        let currentConfigJSON = try XCTUnwrap(HomeDockConfiguration(entries: [
            .init(id: .shelf, isEnabled: true),
            .init(id: .discover, isEnabled: true),
            .init(id: .stats, isEnabled: false),
            .init(id: .search, isEnabled: true),
            .init(id: .importBooks, isEnabled: true)
        ]).encodedJSONString())
        let precedencePackage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: HomeDockLegacyPreferences.orderKey, kind: .string, value: "shelf,discover"),
            ConfigTransferEntry(key: HomeDockConfiguration.dockConfigStorageKey, kind: .string, value: currentConfigJSON)
        ])
        let validated = try ConfigTransferService.validate(precedencePackage)
        XCTAssertEqual(validated.entries.map(\.item.key), [HomeDockConfiguration.dockConfigStorageKey])
        XCTAssertEqual(validated.entries.map(\.value), [.string(currentConfigJSON)])

        let invalidOrder = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: HomeDockLegacyPreferences.orderKey, kind: .string, value: "shelf,discover,bogus")
        ])
        XCTAssertThrowsError(try ConfigTransferService.validate(invalidOrder))
        let invalidDisplayMode = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: HomeDockLegacyPreferences.displayModeKey, kind: .int, value: "2")
        ])
        XCTAssertThrowsError(try ConfigTransferService.validate(invalidDisplayMode))

        // 4. 恢复默认时连同旧键一起清理。
        let removed = ConfigTransferService.resetToDefaults(in: defaults)
        XCTAssertEqual(removed, HomeDockLegacyPreferences.allKeys.count + AppInstallDefaults.currentValues.count)
        for key in HomeDockLegacyPreferences.allKeys {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
    }

    // MARK: 导出

    func testCollectCurrentOnlyIncludesConfiguredKeys() {
        defaults.set(true, forKey: "bs_autoAddOnRead")
        defaults.set(22.0, forKey: "tr_fontSize")

        let entries = ConfigTransferService.collectCurrent(from: defaults)
        let keys = Set(entries.map(\.key))

        XCTAssertEqual(keys, ["bs_autoAddOnRead", "tr_fontSize"],
                       "只应导出用户真正设置过的键")
    }

    func testCollectCurrentSkipsKeysWithMismatchedType() {
        // 文献里登记为 double，却被写成字符串——不该被当作合法配置带出去。
        defaults.set("not-a-number", forKey: "tr_fontSize")
        let entries = ConfigTransferService.collectCurrent(from: defaults)
        XCTAssertTrue(entries.isEmpty)
    }

    func testCollectCurrentKeepsIntZeroAndOneAsInt() {
        // UserDefaults 里 Bool 和整数都是 NSNumber，不能把 0/1 误判成 Bool，
        // 否则 fanjianZi、tr_turnPageType 这类枚举开关会永远导不出去。
        defaults.set(0, forKey: "fanjianZi")
        defaults.set(1, forKey: "tr_turnPageType")

        let entries = ConfigTransferService.collectCurrent(from: defaults)
        let byKey = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0) })

        XCTAssertEqual(byKey["fanjianZi"]?.kind, .int)
        XCTAssertEqual(byKey["fanjianZi"]?.value, "0")
        XCTAssertEqual(byKey["tr_turnPageType"]?.kind, .int)
        XCTAssertEqual(byKey["tr_turnPageType"]?.value, "1")
    }

    func testCollectCurrentSkipsUnregisteredKeys() {
        defaults.set(true, forKey: "some.random.key")
        let entries = ConfigTransferService.collectCurrent(from: defaults)
        XCTAssertTrue(entries.isEmpty, "未登记的键不得进入导出文件")
    }

    func testMakePackageThrowsWhenNothingConfigured() {
        XCTAssertThrowsError(try ConfigTransferService.makePackage(from: defaults)) { error in
            XCTAssertEqual(error as? ConfigTransferError, .nothingToImport)
        }
    }

    // MARK: 编解码

    func testPackageRoundTripsThroughJSON() throws {
        defaults.set(true, forKey: "bs_autoAddOnRead")
        defaults.set(22.0, forKey: "tr_fontSize")
        defaults.set("reader.swipeGesture.up", forKey: "reader.swipeGesture.up")
        defaults.set(3, forKey: "reader.prefetch.forwardCount")

        let package = try ConfigTransferService.makePackage(from: defaults)
        let data = try package.encodedData()
        let decoded = try ConfigTransferPackage.decode(from: data)

        XCTAssertEqual(decoded.format, ConfigTransferPackage.formatIdentifier)
        XCTAssertEqual(decoded.version, ConfigTransferPackage.currentVersion)
        XCTAssertEqual(decoded.entries, package.entries)
    }

    func testDecodeRejectsOversizedFile() {
        let huge = Data(repeating: 0x20, count: ConfigTransferPackage.maximumBytes + 1)
        XCTAssertThrowsError(try ConfigTransferPackage.decode(from: huge)) { error in
            guard case .fileTooLarge = error as? ConfigTransferError else {
                return XCTFail("应报文件过大，实际：\(error)")
            }
        }
    }

    func testDecodeRejectsForeignFormat() throws {
        let package = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: "bs_autoAddOnRead", value: .bool(true))
        ])
        let original = try XCTUnwrap(String(data: try package.encodedData(), encoding: .utf8))
        let tampered = original.replacingOccurrences(
            of: ConfigTransferPackage.formatIdentifier,
            with: "other.app"
        )
        XCTAssertNotEqual(original, tampered, "篡改应确实改变了内容")

        XCTAssertThrowsError(
            try ConfigTransferPackage.decode(from: Data(tampered.utf8))
        ) { error in
            guard case .malformed = error as? ConfigTransferError else {
                return XCTFail("应报格式不符，实际：\(error)")
            }
        }
    }

    func testDecodeRejectsNewerVersion() throws {
        let package = ConfigTransferPackage(
            entries: [ConfigTransferEntry(switchKey: "bs_autoAddOnRead", value: .bool(true))],
            version: ConfigTransferPackage.currentVersion + 1
        )
        XCTAssertThrowsError(try ConfigTransferPackage.decode(from: try package.encodedData())) { error in
            guard case .unsupportedVersion = error as? ConfigTransferError else {
                return XCTFail("应报版本不支持，实际：\(error)")
            }
        }
    }

    // MARK: 预览

    func testPreviewCategorisesChanges() throws {
        defaults.set(true, forKey: "bs_autoAddOnRead")
        let package = ConfigTransferPackage(entries: [
            // 本机 false、文件 true → 修改
            ConfigTransferEntry(switchKey: "bs_autoAddOnRead", value: .bool(false)),
            // 本机没有 → 新增
            ConfigTransferEntry(switchKey: "bs_showUpdateBadge", value: .bool(true))
        ])

        let preview = try ConfigTransferService.preview(package, against: defaults, fileName: "x.mtskconfig")

        XCTAssertEqual(preview.changedCount, 1)
        XCTAssertEqual(preview.addedCount, 1)
        XCTAssertEqual(preview.unchangedCount, 0)
    }

    func testPreviewIgnoresUnregisteredKeys() throws {
        let package = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: "bs_autoAddOnRead", value: .bool(true)),
            ConfigTransferEntry(switchKey: "totally.unknown.key", value: .string("x"))
        ])

        let preview = try ConfigTransferService.preview(package, against: defaults, fileName: "x.mtskconfig")

        XCTAssertEqual(preview.ignoredKeys, ["totally.unknown.key"])
        XCTAssertEqual(preview.differences.map(\.key), ["bs_autoAddOnRead"])
    }

    func testPreviewRejectsOutOfRangeValue() {
        let package = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: "tr_fontSize", value: .double(9_999))
        ])
        XCTAssertThrowsError(try ConfigTransferService.preview(package, against: defaults, fileName: "x")) { error in
            guard case .invalidValue(let key, _) = error as? ConfigTransferError else {
                return XCTFail("应报取值无效，实际：\(error)")
            }
            XCTAssertEqual(key, "tr_fontSize")
        }
    }

    func testPreviewRejectsTypeConfusion() {
        // 登记为 bool 的键，文件里写 int。
        let package = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: "bs_autoAddOnRead", kind: .bool, value: "42")
        ])
        XCTAssertThrowsError(try ConfigTransferService.preview(package, against: defaults, fileName: "x"))
    }

    // MARK: 设备绑定的背景索引

    func testCustomThemeIndexIsNotExported() throws {
        // 选到导入的自定义阅读主题时，索引是 ReaderAppearanceLibrary 按本机主题库
        // 顺序分配的负数（首个是 -1）。换设备后同一索引可能没有主题或指向别的图片，
        // 所以不写进文件；同一次导出里的普通设置照常带上。
        defaults.set(-1, forKey: "reader.theme.index")
        defaults.set(22.0, forKey: "tr_fontSize")

        let keys = Set(ConfigTransferService.collectCurrent(from: defaults).map(\.key))

        XCTAssertFalse(keys.contains("reader.theme.index"), "自定义主题索引是设备绑定的，不该导出")
        XCTAssertTrue(keys.contains("tr_fontSize"))
    }

    func testBuiltInThemeIndexIsExported() {
        // 内置主题各设备编号一致，应当照常导出。
        defaults.set(3, forKey: "reader.theme.index")
        let entries = ConfigTransferService.collectCurrent(from: defaults)
        XCTAssertTrue(entries.contains { $0.key == "reader.theme.index" })
    }

    func testPreviewSkipsCustomThemeIndexButKeepsFontSize() throws {
        // 旧版本导出的文件里可能带着本机的负数索引。导入时应只跳过这一项，
        // 其余设置（这里是最典型的字号）仍然能恢复，而不是整份文件被拒。
        defaults.set(16.0, forKey: "tr_fontSize")
        let package = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: "reader.theme.index", value: .int(-1)),
            ConfigTransferEntry(switchKey: "tr_fontSize", value: .double(22.0))
        ])

        let preview = try ConfigTransferService.preview(package, against: defaults, fileName: "x.mtskconfig")

        XCTAssertEqual(preview.differences.map(\.key), ["tr_fontSize"])
        XCTAssertEqual(preview.differences.first?.change, .changed)
        XCTAssertEqual(preview.ignoredKeys, ["reader.theme.index"])
        XCTAssertNil(defaults.object(forKey: "reader.theme.index"), "预览不应写入任何东西")
    }

    func testCustomThemeIndexRoundTripPreview() throws {
        // 「选中自定义主题 + 修改字号 → 导出 → 导入预览」整条链路。
        defaults.set(-2, forKey: "reader.theme.index")
        defaults.set(22.0, forKey: "tr_fontSize")
        let data = try ConfigTransferService.makePackage(from: defaults).encodedData()

        defaults.set(3, forKey: "reader.theme.index")
        defaults.set(16.0, forKey: "tr_fontSize")
        let package = try ConfigTransferPackage.decode(from: data)
        let preview = try ConfigTransferService.preview(package, against: defaults, fileName: "roundtrip.mtskconfig")

        XCTAssertEqual(preview.differences.map(\.key), ["tr_fontSize"])
        XCTAssertNil(preview.ignoredKeys.first, "导出时已剔除，导入预览不应再出现忽略项")
    }

    // MARK: 导入

    func testApplyWritesOnlySelectedKeys() throws {
        defaults.set(false, forKey: "bs_autoAddOnRead")
        defaults.set(false, forKey: "bs_showUpdateBadge")

        let package = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: "bs_autoAddOnRead", value: .bool(true)),
            ConfigTransferEntry(switchKey: "bs_showUpdateBadge", value: .bool(true))
        ])

        let result = try ConfigTransferService.apply(
            package,
            to: defaults,
            selectedKeys: ["bs_autoAddOnRead"]
        )

        XCTAssertEqual(result.writtenCount, 1)
        XCTAssertTrue(defaults.bool(forKey: "bs_autoAddOnRead"))
        XCTAssertFalse(defaults.bool(forKey: "bs_showUpdateBadge"), "未勾选的键必须保持原值")
    }

    func testApplySkipsIdenticalValues() throws {
        defaults.set(true, forKey: "bs_autoAddOnRead")
        let package = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: "bs_autoAddOnRead", value: .bool(true))
        ])

        let result = try ConfigTransferService.apply(package, to: defaults)

        XCTAssertEqual(result.writtenCount, 0)
        XCTAssertEqual(result.skippedCount, 1)
    }

    func testApplyNeverWritesUnregisteredKeys() throws {
        let package = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: "bs_autoAddOnRead", value: .bool(true)),
            ConfigTransferEntry(switchKey: "danger.arbitrary.key", value: .string("pwned"))
        ])

        _ = try ConfigTransferService.apply(package, to: defaults)

        XCTAssertNil(defaults.object(forKey: "danger.arbitrary.key"),
                     "白名单之外的键绝不能写进 UserDefaults")
    }

    func testApplyPostsNotification() throws {
        let package = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: "bs_autoAddOnRead", value: .bool(true))
        ])
        let expectation = expectation(forNotification: .appConfigurationDidImport, object: nil)
        _ = try ConfigTransferService.apply(package, to: defaults)
        wait(for: [expectation], timeout: 1)
    }

    func testApplyDoesNotPostNotificationWhenNothingChanges() throws {
        defaults.set(true, forKey: "bs_autoAddOnRead")
        let package = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: "bs_autoAddOnRead", value: .bool(true))
        ])
        let counter = NotificationFlag()
        let observer = NotificationCenter.default.addObserver(
            forName: .appConfigurationDidImport, object: nil, queue: nil
        ) { _ in counter.value = true }
        defer { NotificationCenter.default.removeObserver(observer) }

        _ = try ConfigTransferService.apply(package, to: defaults)

        XCTAssertFalse(counter.value, "没有实际改动就不该广播，避免触发无谓的后台重排")
    }

    // MARK: 撤销

    func testRevertRestoresPreviousValuesAndRemovesAddedKeys() throws {
        defaults.set(false, forKey: "bs_autoAddOnRead")
        let package = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: "bs_autoAddOnRead", value: .bool(true)),
            ConfigTransferEntry(switchKey: "bs_showUpdateBadge", value: .bool(true))
        ])

        let result = try ConfigTransferService.apply(package, to: defaults)
        XCTAssertTrue(defaults.bool(forKey: "bs_autoAddOnRead"))
        XCTAssertTrue(defaults.bool(forKey: "bs_showUpdateBadge"))

        ConfigTransferService.revert(undoSnapshot: result.undoSnapshot, in: defaults)

        XCTAssertFalse(defaults.bool(forKey: "bs_autoAddOnRead"))
        XCTAssertNil(defaults.object(forKey: "bs_showUpdateBadge"),
                     "导入前不存在的键，撤销后应被移除而不是留下 true")
    }

    // MARK: 恢复默认

    func testResetToDefaultsRemovesCatalogKeysAndPreservesOtherData() {
        defaults.set(true, forKey: "bs_autoAddOnRead")
        defaults.set(22.0, forKey: "tr_fontSize")
        defaults.set("https://example.com/dav", forKey: "webdav.endpoint")
        defaults.set("private-token", forKey: "tr_speechHTTPAuthToken")
        defaults.set("unrelated", forKey: "some.random.key")
        defaults.set(true, forKey: "reader.bookAppearance.test-book")

        let removed = ConfigTransferService.resetToDefaults(in: defaults)

        XCTAssertEqual(removed, 3 + AppInstallDefaults.currentValues.count)
        XCTAssertNil(defaults.object(forKey: "bs_autoAddOnRead"))
        XCTAssertNil(defaults.object(forKey: "tr_fontSize"))
        XCTAssertNil(defaults.object(forKey: "webdav.endpoint"))
        XCTAssertEqual(defaults.string(forKey: "tr_speechHTTPAuthToken"), "private-token",
                       "登录凭据不属于默认配置，恢复时不能清除")
        XCTAssertEqual(defaults.string(forKey: "some.random.key"), "unrelated")
        XCTAssertTrue(defaults.bool(forKey: "reader.bookAppearance.test-book"),
                      "按书的阅读外观属于书籍数据，恢复默认配置不能删除")
    }

    func testResetToDefaultsPostsNotification() {
        defaults.set(true, forKey: "bs_autoAddOnRead")
        let expectation = expectation(forNotification: .appConfigurationDidReset, object: nil)

        _ = ConfigTransferService.resetToDefaults(in: defaults)

        wait(for: [expectation], timeout: 1)
    }

    func testResetToDefaultsDoesNotNotifyWhenNothingIsConfigured() {
        _ = AppInstallDefaults.applyIfNeeded(defaults: defaults, legacyInstallExists: false)
        let counter = NotificationFlag()
        let observer = NotificationCenter.default.addObserver(
            forName: .appConfigurationDidReset, object: nil, queue: nil
        ) { _ in counter.value = true }
        defer { NotificationCenter.default.removeObserver(observer) }

        let removed = ConfigTransferService.resetToDefaults(in: defaults)

        XCTAssertEqual(removed, 0)
        XCTAssertFalse(counter.value, "没有自定义配置时不应触发后台任务重排")
    }

    func testCurrentInstallResetRestoresNewDefaultsAndConfigImportCanOverrideThem() throws {
        _ = AppInstallDefaults.applyIfNeeded(defaults: defaults, legacyInstallExists: false)
        let exportedKeys = Set(ConfigTransferService.collectCurrent(from: defaults).map(\.key))
        XCTAssertTrue(Set(AppInstallDefaults.currentValues.keys).isSubset(of: exportedKeys))
        let package = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: "bs_tapCoverOpensDetail", kind: .bool, value: "false"),
            ConfigTransferEntry(key: ReaderStatusBarVisibility.defaultsKey, kind: .int, value: "0"),
            ConfigTransferEntry(key: ReaderSwipeDirection.up.storageKey, kind: .string, value: "none"),
            ConfigTransferEntry(key: "tr_showFProgress", kind: .bool, value: "false")
        ])

        let imported = try ConfigTransferService.apply(package, to: defaults)

        XCTAssertFalse(defaults.bool(forKey: "bs_tapCoverOpensDetail"))
        XCTAssertEqual(defaults.integer(forKey: ReaderStatusBarVisibility.defaultsKey), ReaderStatusBarVisibility.hidden.rawValue)
        XCTAssertEqual(defaults.string(forKey: ReaderSwipeDirection.up.storageKey), "none")
        XCTAssertFalse(defaults.bool(forKey: "tr_showFProgress"))
        XCTAssertTrue(defaults.bool(forKey: "cr_showFProgress"))

        ConfigTransferService.revert(undoSnapshot: imported.undoSnapshot, in: defaults)
        XCTAssertTrue(defaults.bool(forKey: "bs_tapCoverOpensDetail"))
        XCTAssertEqual(defaults.integer(forKey: ReaderStatusBarVisibility.defaultsKey), ReaderStatusBarVisibility.menu.rawValue)

        _ = try ConfigTransferService.apply(package, to: defaults)
        XCTAssertFalse(defaults.bool(forKey: "bs_tapCoverOpensDetail"))
        _ = ConfigTransferService.resetToDefaults(in: defaults)

        XCTAssertTrue(defaults.bool(forKey: "bs_tapCoverOpensDetail"))
        XCTAssertEqual(defaults.integer(forKey: ReaderStatusBarVisibility.defaultsKey), ReaderStatusBarVisibility.menu.rawValue)
        XCTAssertEqual(defaults.string(forKey: ReaderSwipeDirection.up.storageKey), ReaderSwipeGestureAction.exitReader.rawValue)
        XCTAssertEqual(defaults.string(forKey: ReaderSwipeDirection.down.storageKey), ReaderSwipeGestureAction.toggleBookmark.rawValue)
        XCTAssertTrue(defaults.bool(forKey: "tr_showFProgress"))
    }

    func testLegacyInstallResetAppliesCurrentDefaultsWithoutChangingProfile() {
        _ = AppInstallDefaults.applyIfNeeded(defaults: defaults, legacyInstallExists: true)
        defaults.set(false, forKey: "bs_tapCoverOpensDetail")
        defaults.set(ReaderStatusBarVisibility.hidden.rawValue, forKey: ReaderStatusBarVisibility.defaultsKey)

        _ = ConfigTransferService.resetToDefaults(in: defaults)

        XCTAssertTrue(defaults.bool(forKey: "bs_tapCoverOpensDetail"))
        XCTAssertEqual(defaults.integer(forKey: ReaderStatusBarVisibility.defaultsKey), ReaderStatusBarVisibility.menu.rawValue)
        XCTAssertEqual(defaults.string(forKey: ReaderSwipeDirection.down.storageKey), ReaderSwipeGestureAction.toggleBookmark.rawValue)
        XCTAssertEqual(AppInstallDefaults.profile(in: defaults), .legacy)
    }

    // MARK: 完整性

    // MARK: 文件往返兼容

    func testDecodeAcceptsFractionalSecondTimestamp() throws {
        // 不同 iOS 版本导出的日期串可能带毫秒；解码必须两种都认，
        // 否则本 App 自己导出的文件会报"无法解析"。
        let json = """
        {"format":"mtsk.config-transfer","version":1,"exportedAt":"2026-12-15T09:01:51.123Z","appVersion":"1.0 (1)","entries":[{"key":"bs_autoAddOnRead","kind":"bool","value":"true"}]}
        """
        let package = try ConfigTransferPackage.decode(from: Data(json.utf8))
        XCTAssertEqual(package.entries.count, 1)
    }

    func testDecodeAcceptsPlainISOTimestamp() throws {
        let json = """
        {"format":"mtsk.config-transfer","version":1,"exportedAt":"2026-12-15T09:01:51Z","appVersion":"1.0 (1)","entries":[{"key":"bs_autoAddOnRead","kind":"bool","value":"true"}]}
        """
        let package = try ConfigTransferPackage.decode(from: Data(json.utf8))
        XCTAssertEqual(package.entries.count, 1)
    }

    func testExportedDataCanBeDecodedBack() throws {
        defaults.set(true, forKey: "bs_autoAddOnRead")
        defaults.set(22.0, forKey: "tr_fontSize")
        let package = try ConfigTransferService.makePackage(from: defaults)
        let data = try package.encodedData()

        let decoded = try ConfigTransferPackage.decode(from: data)
        XCTAssertEqual(decoded.entries.count, package.entries.count)
        XCTAssertEqual(decoded.entries, package.entries)
    }

    func testConfigFileExtensionIsRecognizedForOpenIn() {
        // 从「文件」App 用本 App 打开配置文件时必须被识别，否则会走"不支持的文件"提示。
        let url = URL(fileURLWithPath: "/tmp/mtsk-config-1.\(ConfigTransferPackage.fileExtension)")
        XCTAssertTrue(ExternalFileImportKind.canAcceptFileURL(url))
        XCTAssertEqual(ExternalFileImportKind(fileURL: url), .configuration)
    }

    func testDataBackedSwitchesRoundTrip() throws {
        // 这两个键在 App 里其实存的是 Data（JSON 编码的小型设置对象）：
        // - reader.listening.defaultsForNewBooks：`@AppStorage Data?`
        // - reader.dialogueHighlightDefault：`defaults.data(forKey:)`
        // 以前登记成 .string 时，collectCurrent 会因类型不符把它们悄悄丢掉，永远导不出去。
        let quickStart = Data("{\"mode\":\"single\"}".utf8)
        let highlight = Data("{\"enabled\":true}".utf8)
        defaults.set(quickStart, forKey: "reader.listening.defaultsForNewBooks")
        defaults.set(highlight, forKey: "reader.dialogueHighlightDefault")

        let package = try ConfigTransferService.makePackage(from: defaults)
        let byKey = Dictionary(uniqueKeysWithValues: package.entries.map { ($0.key, $0) })
        XCTAssertEqual(byKey["reader.listening.defaultsForNewBooks"]?.kind, .data)
        XCTAssertEqual(byKey["reader.dialogueHighlightDefault"]?.kind, .data)

        let data = try package.encodedData()
        let decoded = try ConfigTransferPackage.decode(from: data)
        let targetSuite = "config.transfer.data.target.\(UUID().uuidString)"
        let target = UserDefaults(suiteName: targetSuite)!
        target.removePersistentDomain(forName: targetSuite)
        defer { target.removePersistentDomain(forName: targetSuite) }
        _ = try ConfigTransferService.apply(decoded, to: target)

        XCTAssertEqual(target.data(forKey: "reader.listening.defaultsForNewBooks"), quickStart)
        XCTAssertEqual(target.data(forKey: "reader.dialogueHighlightDefault"), highlight)
    }

    func testInvalidBase64DataValueIsRejected() {
        // 文件里写了坏 Base64 时整包拒绝，而不是写进半截数据。
        let package = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: "reader.dialogueHighlightDefault", kind: .data, value: "!!!not-base64!!!")
        ])
        XCTAssertThrowsError(try ConfigTransferService.apply(package, to: defaults)) { error in
            XCTAssertEqual(error as? ConfigTransferError,
                           .invalidValue(key: "reader.dialogueHighlightDefault", title: "对话高亮默认样式"))
        }
        XCTAssertNil(defaults.object(forKey: "reader.dialogueHighlightDefault"))
    }

    func testCatalogHasNoDuplicateKeys() {
        XCTAssertTrue(ConfigTransferCatalog.duplicateKeys.isEmpty,
                      "重复登记的键：\(ConfigTransferCatalog.duplicateKeys)")
    }

    func testCatalogExcludesCredentialKeys() {
        XCTAssertNil(ConfigTransferCatalog.switchesByKey["tr_speechHTTPAuthToken"],
                     "鉴权 token 属于凭据，绝不能进配置文件")
    }

    func testNoKeyIsBothDeclaredAndExcluded() {
        let declared = Set(ConfigTransferCatalog.switches.map(\.key))
        let overlap = declared.intersection(ConfigTransferCatalog.excludedKeys)
        XCTAssertTrue(overlap.isEmpty, "同时出现在登记与排除清单：\(overlap)")
    }

    func testEveryGroupHasAtLeastOneSwitch() {
        for group in ConfigTransferGroup.allCases {
            XCTAssertFalse(
                ConfigTransferCatalog.switches(in: group).isEmpty,
                "分组「\(group.title)」没有任何开关"
            )
        }
    }

    func testFollowsSystemReduceMotionTransfersRevertsAndResets() throws {
        let key = ReaderPreferencesStore.followsSystemReduceMotionKey
        XCTAssertTrue(ConfigTransferService.collectCurrent(from: defaults).isEmpty)

        defaults.set(false, forKey: key)
        let package = try ConfigTransferService.makePackage(from: defaults)
        let decoded = try ConfigTransferPackage.decode(from: try package.encodedData())
        XCTAssertEqual(decoded.entries, [ConfigTransferEntry(key: key, kind: .bool, value: "false")])

        let targetSuite = "config.transfer.reduceMotion.\(UUID().uuidString)"
        let target = try XCTUnwrap(UserDefaults(suiteName: targetSuite))
        defer { target.removePersistentDomain(forName: targetSuite) }

        let result = try ConfigTransferService.apply(decoded, to: target)
        XCTAssertEqual(target.object(forKey: key) as? Bool, false)

        ConfigTransferService.revert(undoSnapshot: result.undoSnapshot, in: target)
        XCTAssertNil(target.object(forKey: key))

        let removed = ConfigTransferService.resetToDefaults(in: defaults)
        XCTAssertEqual(removed, 1 + AppInstallDefaults.currentValues.count)
        XCTAssertNil(defaults.object(forKey: key))
    }

    @MainActor
    func testConfigTransferSyncsLiveReaderPreferencesStoreOnImportRevertAndReset() throws {
        let animKey = "reader.page.turn.animation"
        let followKey = ReaderPreferencesStore.followsSystemReduceMotionKey
        let targetSuite = "config.transfer.live.\(UUID().uuidString)"
        let otherSuite = "config.transfer.other.\(UUID().uuidString)"
        let target = try XCTUnwrap(UserDefaults(suiteName: targetSuite))
        let other = try XCTUnwrap(UserDefaults(suiteName: otherSuite))
        target.removePersistentDomain(forName: targetSuite)
        other.removePersistentDomain(forName: otherSuite)
        defer {
            target.removePersistentDomain(forName: targetSuite)
            other.removePersistentDomain(forName: otherSuite)
        }

        let liveStore = ReaderPreferencesStore(defaults: target, premiumGate: nil)
        XCTAssertTrue(liveStore.pageTurnAnimationEnabled)
        XCTAssertTrue(liveStore.followsSystemReduceMotion)

        let disablePackage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: animKey, kind: .bool, value: "false"),
            ConfigTransferEntry(key: followKey, kind: .bool, value: "false")
        ])
        let importResult = try ConfigTransferService.apply(disablePackage, to: target)
        XCTAssertFalse(liveStore.pageTurnAnimationEnabled)
        XCTAssertFalse(liveStore.followsSystemReduceMotion)

        // 导入其他 UserDefaults 不得干扰当前存活实例
        let enablePackage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: animKey, kind: .bool, value: "true"),
            ConfigTransferEntry(key: followKey, kind: .bool, value: "true")
        ])
        _ = try ConfigTransferService.apply(enablePackage, to: other)
        XCTAssertFalse(liveStore.pageTurnAnimationEnabled)
        XCTAssertFalse(liveStore.followsSystemReduceMotion)

        // 撤销导入后应回到默认值，且不得反向把默认值写回 UserDefaults
        ConfigTransferService.revert(undoSnapshot: importResult.undoSnapshot, in: target)
        XCTAssertTrue(liveStore.pageTurnAnimationEnabled)
        XCTAssertTrue(liveStore.followsSystemReduceMotion)
        XCTAssertNil(target.object(forKey: animKey))
        XCTAssertNil(target.object(forKey: followKey))

        // 再次导入并恢复默认
        _ = try ConfigTransferService.apply(disablePackage, to: target)
        XCTAssertFalse(liveStore.pageTurnAnimationEnabled)
        XCTAssertFalse(liveStore.followsSystemReduceMotion)

        _ = ConfigTransferService.resetToDefaults(in: target)
        XCTAssertTrue(liveStore.pageTurnAnimationEnabled)
        XCTAssertTrue(liveStore.followsSystemReduceMotion)
        XCTAssertNil(target.object(forKey: animKey))
        XCTAssertNil(target.object(forKey: followKey))
    }

    @MainActor
    func testResetAllSettingsPreservesMigratableLegacyWebDAVPasswordForOriginalAccountOnly() throws {
        let suite = "config.transfer.reset.webdav.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let endpoint = "https://dav.example.invalid/backup/"
        let username = "original@example.invalid"
        let legacyPassword = "legacy-app-password"
        defaults.set(endpoint, forKey: "webdav.endpoint")
        defaults.set(username, forKey: "webdav.username")
        defaults.set(false, forKey: "reader.swipeGesture.showHint")
        defaults.synchronize()

        let scope = try XCTUnwrap(WebDAVCredentialScope(endpoint: endpoint, username: username))
        let legacyKey = try XCTUnwrap(
            WebDAVCredentialVault.legacyAccountKeys(
                for: endpoint,
                canonicalDirectoryURL: scope.canonicalDirectoryURL
            ).first
        )
        let backend = MockWebDAVCredentialBackend()
        XCTAssertTrue(backend.write(legacyPassword, accountKey: legacyKey))
        let vault = WebDAVCredentialVault(backend: backend)

        _ = ConfigTransferService.resetAllSettingsToInstallDefaults(in: defaults, domainName: suite)

        XCTAssertNil(defaults.object(forKey: "webdav.endpoint"))
        XCTAssertNil(defaults.object(forKey: "webdav.username"))
        XCTAssertNil(defaults.object(forKey: "reader.swipeGesture.showHint"))
        let expectedScope = WebDAVCredentialVault.scopedAccountKey(for: scope)
        XCTAssertEqual(defaults.string(forKey: WebDAVCredentialStore.legacyScopeKey), expectedScope)

        // 重置后先用空地址、空用户名初始化 WebDAV 配置，不得把保留的旧范围覆盖为空。
        XCTAssertFalse(WebDAVCredentialStore.canMigrateLegacyPassword(for: "", username: "", defaults: defaults))
        XCTAssertEqual(defaults.string(forKey: WebDAVCredentialStore.legacyScopeKey), expectedScope)
        XCTAssertEqual(vault.password(for: "", username: "", allowLegacyFallback: false), "")

        // 恢复原账号后仍能迁移旧版密码，并写入新的分账号作用域键。
        defaults.set(endpoint, forKey: "webdav.endpoint")
        defaults.set(username, forKey: "webdav.username")
        XCTAssertTrue(WebDAVCredentialStore.canMigrateLegacyPassword(for: endpoint, username: username, defaults: defaults))
        XCTAssertEqual(
            vault.password(for: endpoint, username: username, allowLegacyFallback: true, migrateLegacyIfFound: true),
            legacyPassword
        )
        XCTAssertNil(backend.read(accountKey: legacyKey))
        XCTAssertEqual(vault.password(for: endpoint, username: username, allowLegacyFallback: false), legacyPassword)

        // 其他账号 / 其他地址不能取得该密码或旧版回退资格。
        let otherUsername = "other@example.invalid"
        let otherEndpoint = "https://other.example.invalid/backup/"
        XCTAssertFalse(WebDAVCredentialStore.canMigrateLegacyPassword(for: endpoint, username: otherUsername, defaults: defaults))
        XCTAssertEqual(
            vault.password(
                for: endpoint,
                username: otherUsername,
                allowLegacyFallback: WebDAVCredentialStore.canMigrateLegacyPassword(
                    for: endpoint, username: otherUsername, defaults: defaults
                )
            ),
            ""
        )
        XCTAssertFalse(WebDAVCredentialStore.canMigrateLegacyPassword(for: otherEndpoint, username: username, defaults: defaults))
        XCTAssertEqual(
            vault.password(
                for: otherEndpoint,
                username: username,
                allowLegacyFallback: WebDAVCredentialStore.canMigrateLegacyPassword(
                    for: otherEndpoint, username: username, defaults: defaults
                )
            ),
            ""
        )
    }

    func testAlignmentJustifiedAndExtendedTurnPageTypesRoundTrip() throws {
        // 两端对齐 (3)、微光翻页 (5)、水波纹翻页 (6) 均为 App 合法取值，必须可导出并恢复。
        defaults.set(3, forKey: "reader.alignment")
        defaults.set(5, forKey: "tr_turnPageType")
        let exportedData = try ConfigTransferService.makePackage(from: defaults).encodedData()

        let targetSuite = "config.transfer.bounds.\(UUID().uuidString)"
        let targetDefaults = try XCTUnwrap(UserDefaults(suiteName: targetSuite))
        defer { targetDefaults.removePersistentDomain(forName: targetSuite) }

        let decoded = try ConfigTransferPackage.decode(from: exportedData)
        let preview = try ConfigTransferService.preview(decoded, against: targetDefaults, fileName: "bounds.mtskconfig")
        XCTAssertEqual(preview.addedCount, 2)
        _ = try ConfigTransferService.apply(decoded, to: targetDefaults)
        XCTAssertEqual(targetDefaults.integer(forKey: "reader.alignment"), 3)
        XCTAssertEqual(targetDefaults.integer(forKey: "tr_turnPageType"), 5)

        // 水波纹翻页 (6) 同样应通过校验。
        let waterRipplePackage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: "tr_turnPageType", value: .int(6))
        ])
        let validatedRipple = try ConfigTransferService.validate(waterRipplePackage)
        XCTAssertEqual(validatedRipple.entries.first?.value, .int(6))

        // 真正越界的取值仍应被拒绝。
        let invalidAlignment = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: "reader.alignment", value: .int(4))
        ])
        XCTAssertThrowsError(try ConfigTransferService.validate(invalidAlignment)) { error in
            XCTAssertEqual(error as? ConfigTransferError, .invalidValue(key: "reader.alignment", title: "文本对齐"))
        }

        let invalidTurnPage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: "tr_turnPageType", value: .int(7))
        ])
        XCTAssertThrowsError(try ConfigTransferService.validate(invalidTurnPage)) { error in
            XCTAssertEqual(error as? ConfigTransferError, .invalidValue(key: "tr_turnPageType", title: "翻页方式"))
        }
    }

    func testWebDAVTargetChangeForcesAutoSyncOffAndRevertsOriginalSnapshot() throws {
        let combinations: [(localAutoSync: Bool?, incomingAutoSync: Bool?)] = [
            (true, true),
            (true, false),
            (false, true),
            (false, false),
            (true, nil),
            (nil, true)
        ]

        for combo in combinations {
            let suite = "config.transfer.webdav.n01.\(UUID().uuidString)"
            let targetDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { targetDefaults.removePersistentDomain(forName: suite) }

            targetDefaults.set("https://dav-old.example.com/dav/", forKey: "webdav.endpoint")
            targetDefaults.set("alice", forKey: "webdav.username")
            targetDefaults.set(1_720_000_000.0, forKey: "webdav.lastAutoSyncAt")
            if let local = combo.localAutoSync {
                targetDefaults.set(local, forKey: "webdav.autoSync")
            }

            var entries: [ConfigTransferEntry] = [
                ConfigTransferEntry(switchKey: "webdav.endpoint", value: .string("https://dav-new.example.com/dav/")),
                ConfigTransferEntry(switchKey: "webdav.username", value: .string("bob"))
            ]
            if let incoming = combo.incomingAutoSync {
                entries.append(ConfigTransferEntry(switchKey: "webdav.autoSync", value: .bool(incoming)))
            }
            let package = ConfigTransferPackage(entries: entries)

            let result = try ConfigTransferService.apply(package, to: targetDefaults)
            XCTAssertEqual(targetDefaults.string(forKey: "webdav.endpoint"), "https://dav-new.example.com/dav/")
            XCTAssertEqual(targetDefaults.string(forKey: "webdav.username"), "bob")
            XCTAssertFalse(targetDefaults.bool(forKey: "webdav.autoSync"))
            XCTAssertNil(targetDefaults.object(forKey: "webdav.lastAutoSyncAt"))

            ConfigTransferService.revert(undoSnapshot: result.undoSnapshot, in: targetDefaults)
            XCTAssertEqual(targetDefaults.string(forKey: "webdav.endpoint"), "https://dav-old.example.com/dav/")
            XCTAssertEqual(targetDefaults.string(forKey: "webdav.username"), "alice")
            XCTAssertEqual(targetDefaults.object(forKey: "webdav.lastAutoSyncAt") as? Double, 1_720_000_000.0)
            if let local = combo.localAutoSync {
                XCTAssertEqual(targetDefaults.object(forKey: "webdav.autoSync") as? Bool, local)
            } else {
                XCTAssertNil(targetDefaults.object(forKey: "webdav.autoSync"))
            }
        }
    }

    func testWebDAVTargetChangeWithoutAutoSyncFieldPausesBeforeWritingEndpoint() throws {
        let suite = "config.transfer.webdav.order.\(UUID().uuidString)"
        let targetDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { targetDefaults.removePersistentDomain(forName: suite) }

        targetDefaults.set("https://dav-old.example.com/dav/", forKey: "webdav.endpoint")
        targetDefaults.set("alice", forKey: "webdav.username")
        targetDefaults.set(true, forKey: "webdav.autoSync")
        targetDefaults.set(1_720_000_000.0, forKey: "webdav.lastAutoSyncAt")

        let package = ConfigTransferPackage(entries: [
            ConfigTransferEntry(switchKey: "webdav.endpoint", value: .string("https://dav-new.example.com/dav/")),
            ConfigTransferEntry(switchKey: "webdav.username", value: .string("bob"))
        ])
        let result = try ConfigTransferService.apply(package, to: targetDefaults)
        XCTAssertFalse(targetDefaults.bool(forKey: "webdav.autoSync"))
        XCTAssertNil(targetDefaults.object(forKey: "webdav.lastAutoSyncAt"))
        XCTAssertEqual(targetDefaults.string(forKey: "webdav.endpoint"), "https://dav-new.example.com/dav/")
        XCTAssertEqual(targetDefaults.string(forKey: "webdav.username"), "bob")

        ConfigTransferService.revert(undoSnapshot: result.undoSnapshot, in: targetDefaults)
        XCTAssertEqual(targetDefaults.string(forKey: "webdav.endpoint"), "https://dav-old.example.com/dav/")
        XCTAssertEqual(targetDefaults.string(forKey: "webdav.username"), "alice")
        XCTAssertTrue(targetDefaults.bool(forKey: "webdav.autoSync"))
        XCTAssertEqual(targetDefaults.object(forKey: "webdav.lastAutoSyncAt") as? Double, 1_720_000_000.0)
    }
}

// MARK: - 测试辅助

/// 通知观察闭包需要 `@Sendable`，用一个引用类型承载标志位。
private final class NotificationFlag: @unchecked Sendable {
    var value = false
}

/// 独立于钥匙串的内存凭据后端，用于验证旧版 WebDAV 密码迁移与范围隔离。
private final class MockWebDAVCredentialBackend: WebDAVSecretBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    func read(accountKey: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[accountKey]
    }

    @discardableResult
    func write(_ password: String, accountKey: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if password.isEmpty {
            storage.removeValue(forKey: accountKey)
        } else {
            storage[accountKey] = password
        }
        return true
    }

    func delete(accountKey: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: accountKey)
    }
}
