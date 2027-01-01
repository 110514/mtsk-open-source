//
//  BackupSettingModels.swift
//  mtsk
//
//  备份设置记录、统一设置注册表（单一事实来源 + 独立渠道作用域）、校验限制与偏好编解码。
//  纯 Foundation，不依赖 UI 框架、MeViewModel 或 Presentation 层。
//

import CoreGraphics
import Foundation

/// 纯 CoreGraphics 垂直安全区描述，避免 `Application/Backup` 引入 `UIKit`（遵守 M05 模块边界）。
struct BackupVerticalSafeArea: Equatable, Sendable {
    let top: CGFloat
    let bottom: CGFloat

    static let zero = BackupVerticalSafeArea(top: 0, bottom: 0)
}

enum BackupSettingKind: String, Codable, Sendable {
    case string
    case bool
    case int
    case double
    case stringArray
    /// 以 Base64 文本存放的小型偏好对象（与 `ConfigTransferValueKind.data` 对齐）。
    case data
}

struct BackupSettingRecord: Codable, Hashable, Sendable {
    let key: String
    let kind: BackupSettingKind
    let value: String
}

/// 各备份/迁移渠道的独立作用域，严禁合并后自动扩大云端采集范围。
struct SettingChannelScope: OptionSet, Sendable {
    let rawValue: Int
    /// 整机 / iCloud / WebDAV 备份
    static let fullBackup = SettingChannelScope(rawValue: 1 << 0)
    /// 本地 `.mtskarchive` 选择性备份
    static let localSelective = SettingChannelScope(rawValue: 1 << 1)
    /// `.mtskconfig` 配置迁移（辅助校验标识，具体白名单仍由 `ConfigTransferCatalog` 维护）
    static let configTransfer = SettingChannelScope(rawValue: 1 << 2)

    static let backupBoth: SettingChannelScope = [.fullBackup, .localSelective]
}

enum SettingValueRule: Sendable {
    case any
    case intRange(ClosedRange<Int>)
    case doubleRange(ClosedRange<Double>)
    case allowedStrings(Set<String>)
    case urlOrEmpty

    func accepts(int value: Int) -> Bool {
        if case .intRange(let range) = self { return range.contains(value) }
        return true
    }

    func accepts(double value: Double) -> Bool {
        if case .doubleRange(let range) = self { return range.contains(value) }
        return true
    }

    func accepts(string value: String) -> Bool {
        switch self {
        case .allowedStrings(let allowed): return allowed.contains(value)
        case .urlOrEmpty: return value.isEmpty || URL(string: value) != nil
        default: return true
        }
    }

    func accepts(stringArray values: [String]) -> Bool {
        if case .allowedStrings(let allowed) = self {
            return !values.isEmpty && values.allSatisfy(allowed.contains)
        }
        return true
    }
}

struct AppSettingDescriptor: Sendable {
    let key: String
    let kind: BackupSettingKind
    let channels: SettingChannelScope
    let localOwner: LocalBackupItemID?
    let rule: SettingValueRule

    init(
        _ key: String,
        _ kind: BackupSettingKind,
        _ channels: SettingChannelScope = .backupBoth,
        owner: LocalBackupItemID? = nil,
        rule: SettingValueRule = .any
    ) {
        self.key = key
        self.kind = kind
        self.channels = channels
        self.localOwner = owner
        self.rule = rule
    }
}

/// 全部可备份设置键的单一定义表；各渠道仍按 `channels` 保留独立白名单。
enum AppSettingRegistry {
    private static let discoverModes: Set<String> = ["followTheme", "list", "curated"]
    private static let resumeCardModes: Set<String> = ["followTheme", "show", "hide"]
    private static let appearanceModes: Set<String> = ["system", "day", "night"]
    private static let comicSpreadModes: Set<String> = ["single", "auto", "dual"]
    private static let comicUpscaleModes: Set<String> = ["off", "fast", "fine"]
    // 模型目录是唯一来源：加一个模型只需在 ComicUpscaleModelSpec 里加一条。
    private static let comicUpscaleModels = ComicUpscaleModelSpec.identifiers
    private static let localBackupItemRawValues: Set<String> = Set(LocalBackupItemID.allCases.map(\.rawValue))

    static let all: [AppSettingDescriptor] = [
        // 当前排版（currentLayout）
        .init("tr_fontName", .string, owner: .currentLayout),
        .init("tr_fontSize", .double, owner: .currentLayout, rule: .doubleRange(8.0...72.0)),
        .init("reader.line.spacing", .double, owner: .currentLayout, rule: .doubleRange(0.0...48.0)),
        .init("reader.layout.presetID", .string, owner: .currentLayout),
        .init("reader.layout.topMargin", .double, owner: .currentLayout),
        .init("reader.layout.bottomMargin", .double, owner: .currentLayout),
        .init("reader.layout.marginsAreExtraSpace.v1", .bool, owner: .currentLayout),
        .init("reader.layout.widgetVerticalMarginsAreRelative.v1", .bool, owner: .currentLayout),
        .init("reader.layout.widgetLeft", .double, owner: .currentLayout),
        .init("reader.layout.widgetRight", .double, owner: .currentLayout),
        .init("reader.layout.widgetBottom", .double, owner: .currentLayout),
        .init("reader.layout.widgetTitleLeft", .double, owner: .currentLayout),
        .init("reader.layout.widgetTitleTop", .double, owner: .currentLayout),
        .init("reader.layout.headerHorizontalFollowsBody", .bool, owner: .currentLayout),
        .init("reader.layout.footerHorizontalFollowsBody", .bool, owner: .currentLayout),
        .init("reader.padding.horizontal", .double, owner: .currentLayout),
        .init("reader.padding.vertical", .double, owner: .currentLayout),
        .init("reader.typography.headIndentCharacters", .double, owner: .currentLayout, rule: .doubleRange(0.0...8.0)),
        .init("reader.typography.fontWeight", .double, owner: .currentLayout),
        .init("reader.typography.wordSpacing", .double, owner: .currentLayout),
        .init("reader.typography.paragraphSpacing", .double, owner: .currentLayout, rule: .doubleRange(0.0...96.0)),
        .init("reader.typography.titleWordSpacing", .double, owner: .currentLayout),
        .init("reader.typography.titleLineSpacing", .double, owner: .currentLayout),
        .init("reader.typography.titleTopSpacing", .double, owner: .currentLayout),
        .init("reader.typography.titleBottomSpacing", .double, owner: .currentLayout),
        .init("reader.typography.titleParagraphSpacing", .double, owner: .currentLayout),
        .init("reader.typography.titleFontWeight", .double, owner: .currentLayout),
        .init("reader.typography.titleFontSizeOffset", .double, owner: .currentLayout),
        .init("reader.typography.titleAlignment", .int, owner: .currentLayout, rule: .intRange(0...2)),
        .init("reader.alignment", .int, owner: .currentLayout, rule: .intRange(0...3)),
        .init("reader.typeset.style", .int, owner: .currentLayout, rule: .intRange(0...8)),
        .init("reader.header.fontSize", .double, owner: .currentLayout, rule: .doubleRange(8.0...24.0)),
        .init("reader.header.fontWeight", .double, owner: .currentLayout),
        .init("reader.footer.fontSize", .double, owner: .currentLayout, rule: .doubleRange(8.0...24.0)),
        .init("reader.footer.fontWeight", .double, owner: .currentLayout),
        .init("tr_showTime", .bool, owner: .currentLayout),
        .init("tr_showBatView", .bool, owner: .currentLayout),
        .init("tr_showBatLabel", .bool, owner: .currentLayout),
        .init("tr_showCpTitle", .bool, owner: .currentLayout),
        .init("tr_showProgress", .bool, owner: .currentLayout),
        .init("tr_showFProgress", .bool, owner: .currentLayout),
        .init("fanjianZi", .int, owner: .currentLayout, rule: .intRange(0...4)),
        .init("tr_iPadDoubleCol", .bool, owner: .currentLayout),
        .init("changLiang", .bool, owner: .currentLayout),
        .init("tr_autoHomeIndicator", .bool, owner: .currentLayout),
        .init("r_statusBarStatus", .int, owner: .currentLayout),
        .init("r_statusBarVisibility", .int, owner: .currentLayout),
        .init("tr_useLongPress", .bool, owner: .currentLayout),
        .init("reader.selectionMenu.configuration.v1", .string, owner: .currentLayout),
        .init("reader.toolsMenu.configuration.v1", .string, owner: .currentLayout),
        .init("reader.bottomMenu.configuration.v1", .string, owner: .currentLayout),
        .init("comic.menu.configuration.v1", .string, owner: .currentLayout),

        // 排版方案（layoutPresets）
        .init("reader.layout.presetLibrary.v1", .string, owner: .layoutPresets),

        // 阅读配色（readingColors）
        .init("reader.theme.index", .int, owner: .readingColors, rule: .intRange(-10_000...64)),
        .init("reader.appearance.mode", .string, owner: .readingColors, rule: .allowedStrings(appearanceModes)),
        .init("reader.appearance.dayTheme", .int, owner: .readingColors, rule: .intRange(-10_000...64)),
        .init("reader.appearance.nightTheme", .int, owner: .readingColors, rule: .intRange(-10_000...64)),
        .init("reader.appearance.dayThemeCustomID", .string, owner: .readingColors),
        .init("reader.appearance.nightThemeCustomID", .string, owner: .readingColors),
        .init("reader.wallpaper.index", .int, owner: .readingColors, rule: .intRange(-10_000...64)),
        .init("reader.wallpaper.customID", .string, owner: .readingColors),
        .init("reader.wallpaper.day.index", .int, owner: .readingColors, rule: .intRange(-10_000...64)),
        .init("reader.wallpaper.day.customID", .string, owner: .readingColors),
        .init("reader.wallpaper.night.index", .int, owner: .readingColors, rule: .intRange(-10_000...64)),
        .init("reader.wallpaper.night.customID", .string, owner: .readingColors),
        .init("reader.wallpaper.version", .int, owner: .readingColors, rule: .intRange(1...2)),
        .init("tr_autoDarkModel", .bool, owner: .readingColors),
        .init("reader.brightness.followsSystem", .bool, owner: .readingColors),
        .init("reader.brightness.manualValue", .double, owner: .readingColors, rule: .doubleRange(0.0...1.0)),
        .init("reader.dialogueHighlightDefault", .data, owner: .readingColors),

        // 翻页和手势（pageTurnAndGestures）
        .init("reader.page.turn.animation", .bool, owner: .pageTurnAndGestures),
        .init("reader.page.turn.followSystemReduceMotion", .bool, owner: .pageTurnAndGestures),
        .init("tr_turnPageType", .int, .localSelective, owner: .pageTurnAndGestures, rule: .intRange(0...6)),
        .init("cr_popGestureType", .int, owner: .pageTurnAndGestures),
        .init("r_popGestureType", .int, owner: .pageTurnAndGestures),
        .init("reader.swipeGesture.up", .string, owner: .pageTurnAndGestures),
        .init("reader.swipeGesture.down", .string, owner: .pageTurnAndGestures),
        .init("reader.swipeGesture.left", .string, owner: .pageTurnAndGestures),
        .init("reader.swipeGesture.right", .string, owner: .pageTurnAndGestures),
        .init("reader.swipeGesture.showHint", .bool, owner: .pageTurnAndGestures),
        .init("reader.tapZones", .string, owner: .pageTurnAndGestures),
        .init("reader.prefetch.forwardCount", .int, owner: .pageTurnAndGestures, rule: .intRange(0...20)),
        .init("reader.tutorial.never.show", .bool, owner: .pageTurnAndGestures),

        // 外观与漫画设置（comicAndAppearanceSettings）
        .init("app.skin", .string, owner: .comicAndAppearanceSettings),
        .init("drawer.menu.configuration.v1", .string, owner: .comicAndAppearanceSettings),
        .init("app.appearance", .string, owner: .comicAndAppearanceSettings, rule: .allowedStrings(appearanceModes)),
        .init("app.haptics.enabled", .bool, owner: .comicAndAppearanceSettings),
        .init("cr_pageType", .string, owner: .comicAndAppearanceSettings),
        .init("comic.spreadMode", .string, owner: .comicAndAppearanceSettings, rule: .allowedStrings(comicSpreadModes)),
        .init("comic.spread.alignChapterFirstPage", .bool, owner: .comicAndAppearanceSettings),
        .init("comic.upscale.mode", .string, owner: .comicAndAppearanceSettings, rule: .allowedStrings(comicUpscaleModes)),
        .init("comic.upscale.model", .string, owner: .comicAndAppearanceSettings, rule: .allowedStrings(comicUpscaleModels)),
        .init("comic.pageTurn.reverseDirection", .bool, owner: .comicAndAppearanceSettings),
        .init("comic.background", .string, owner: .comicAndAppearanceSettings),
        .init("comic_prefetchingEnabled", .bool, owner: .comicAndAppearanceSettings),
        .init("comic.swipeGesture.up", .string, owner: .comicAndAppearanceSettings),
        .init("comic.swipeGesture.down", .string, owner: .comicAndAppearanceSettings),
        .init("comic.swipeGesture.left", .string, owner: .comicAndAppearanceSettings),
        .init("comic.swipeGesture.right", .string, owner: .comicAndAppearanceSettings),
        .init("comic.chapter.fontSize", .double, owner: .comicAndAppearanceSettings, rule: .doubleRange(8.0...72.0)),
        .init("comic.chapter.fontWeight", .double, owner: .comicAndAppearanceSettings),
        .init("cr_showCpTitle", .bool, owner: .comicAndAppearanceSettings),
        .init("cr_showPProgress", .bool, owner: .comicAndAppearanceSettings),
        .init("cr_showFProgress", .bool, owner: .comicAndAppearanceSettings),
        .init("cr_fastS", .bool, owner: .comicAndAppearanceSettings),
        .init("cr_showS", .bool, owner: .comicAndAppearanceSettings),
        .init("cr_showSI", .bool, owner: .comicAndAppearanceSettings),

        // 书架和首页设置（bookshelfAndHomeSettings）
        .init("bs_sortType", .string, owner: .bookshelfAndHomeSettings),
        .init("bs_shelfRowCustomization", .string, owner: .bookshelfAndHomeSettings),
        .init("bs_shelfCoverCustomization", .string, owner: .bookshelfAndHomeSettings),
        .init("bs_updateType", .string, owner: .bookshelfAndHomeSettings),
        .init("bs_showUpdateBadge", .bool, owner: .bookshelfAndHomeSettings),
        .init("bs_notifyOnUpdate", .bool, owner: .bookshelfAndHomeSettings),
        .init("bookshelf.display.mode", .string, owner: .bookshelfAndHomeSettings),
        .init("bookshelf.resumeCardMode", .string, owner: .bookshelfAndHomeSettings, rule: .allowedStrings(resumeCardModes)),
        .init("bookshelf.active.shelf", .string, owner: .bookshelfAndHomeSettings),
        .init("bookshelf.batchExportFormat", .string, owner: .bookshelfAndHomeSettings),
        .init("ui.homeImportMenu.configuration.v1", .string, owner: .bookshelfAndHomeSettings),
        .init("discover.displayMode", .string, owner: .bookshelfAndHomeSettings, rule: .allowedStrings(discoverModes)),
        .init("dengxia.discover.listGrid", .bool, owner: .bookshelfAndHomeSettings),
        .init("bookshelf.filter.finishedOnly", .bool, owner: .bookshelfAndHomeSettings),
        .init("bs_shiDu", .bool, owner: .bookshelfAndHomeSettings),
        .init("autoRead", .bool, owner: .bookshelfAndHomeSettings),
        .init("bs_autoAddOnRead", .bool, .localSelective, owner: .bookshelfAndHomeSettings),
        .init("bs_tapCoverOpensDetail", .bool, .localSelective, owner: .bookshelfAndHomeSettings),
        .init("bookshelf.openAnimation", .bool, .localSelective, owner: .bookshelfAndHomeSettings),
        .init("sourceCheck.showBanner", .bool, .localSelective, owner: .bookshelfAndHomeSettings),
        .init("sourceSwitch.relaxAuthorMatch", .bool, owner: .bookshelfAndHomeSettings),
        .init("autoCloud", .bool, owner: .bookshelfAndHomeSettings),
        .init("incCloud", .bool, owner: .bookshelfAndHomeSettings),
        .init("icloud.backup.includeLocalBooks", .bool, owner: .bookshelfAndHomeSettings),
        .init("icloud.backup.selectedItems.v1", .stringArray, .localSelective, owner: .bookshelfAndHomeSettings, rule: .allowedStrings(localBackupItemRawValues)),
        .init("icloud.backup.intervalHours", .int, owner: .bookshelfAndHomeSettings, rule: .intRange(1...168)),

        // 搜索设置（searchSettings）
        .init("search_showHis", .bool, owner: .searchSettings),
        .init("search_showRel", .bool, owner: .searchSettings),
        .init("search_showFilterTip", .bool, owner: .searchSettings),
        .init("search_filterSourceT", .string, owner: .searchSettings),
        .init("search_filterResultT", .string, owner: .searchSettings),
        .init("search.prioritizeUsedSources", .bool, .localSelective, owner: .searchSettings),
        .init("search.autoVariantFallback", .bool, .localSelective, owner: .searchSettings),

        // 听书设置（speechSettings；鉴权模板仅存在于 fullBackup，严禁进入 localSelective）
        .init("tr_speakType", .int, owner: .speechSettings),
        .init("tr_speechRate", .double, owner: .speechSettings, rule: .doubleRange(0.0...2.0)),
        .init("tr_speechPitch", .double, owner: .speechSettings, rule: .doubleRange(0.25...4.0)),
        .init("tr_speechVoiceIdentifier", .string, owner: .speechSettings),
        .init("tr_speechEngine", .int, owner: .speechSettings, rule: .intRange(0...8)),
        .init("tr_speechHTTPEndpoint", .string, owner: .speechSettings),
        .init("tr_speechHTTPMethod", .string, owner: .speechSettings),
        .init("tr_speechHTTPContentType", .string, owner: .speechSettings),
        .init("tr_speechHTTPAuthTemplate", .string, .fullBackup),
        .init("tr_speechHTTPVoice", .string, owner: .speechSettings),
        .init("tr_speechHTTPVoiceListURL", .string, owner: .speechSettings),
        .init("tr_speechHTTPVoiceListCache", .string, owner: .speechSettings),
        .init("tr_speechHTTPBodyTemplate", .string, owner: .speechSettings),
        .init("reader.listening.startPositionPreference", .string, owner: .speechSettings),
        .init("reader.listening.defaultsForNewBooks", .data, owner: .speechSettings),
        .init("com.mtsk.readaloud.pill_compact", .bool, owner: .speechSettings),
        .init("com.mtsk.readaloud.pill_edge", .string, owner: .speechSettings),
        .init("com.mtsk.readaloud.pill_fraction", .double, owner: .speechSettings),
        .init("com.mtsk.audiobook.display_mode", .string, owner: .speechSettings),

        // WebDAV 连接设置（autoSync 与 lastAutoSyncAt 仅存在于 fullBackup，严禁进入 localSelective）
        .init("webdav.endpoint", .string, owner: .webDAVSettings, rule: .urlOrEmpty),
        .init("webdav.username", .string, owner: .webDAVSettings),
        .init("webdav.autoSync", .bool, .fullBackup),
        .init("webdav.autoSyncIntervalHours", .int, owner: .webDAVSettings, rule: .intRange(1...168)),
        .init("webdav.lastAutoSyncAt", .double, .fullBackup),
        .init("webdav.restoreStrategy", .string, owner: .webDAVSettings),

        // 专用结构键（不在普通设置组中直接导出）
        .init("reader.globalAppearance", .string, .fullBackup),
        .init("bookshelf.customGroups", .string, owner: .bookshelfGroups),
        .init("mtsk.bookReadingModeOverride.v1", .string, owner: .bookshelf),
        .init("reader.bookmarks", .stringArray, owner: .bookmarks),
        .init(BackupSettingFormatLimits.rssSubscriptionsKey, .string, .fullBackup),
        .init(BackupSettingFormatLimits.rssArticlesKey, .string, .fullBackup)
    ]

    static let byKey: [String: AppSettingDescriptor] = Dictionary(
        uniqueKeysWithValues: all.map { ($0.key, $0) }
    )

    static let fullBackupKinds: [String: BackupSettingKind] = all.reduce(into: [:]) { map, desc in
        if desc.channels.contains(.fullBackup) { map[desc.key] = desc.kind }
    }

    static func localKeys(for item: LocalBackupItemID) -> Set<String> {
        Set(all.compactMap { desc in
            desc.channels.contains(.localSelective) && desc.localOwner == item ? desc.key : nil
        })
    }

    static func localOwner(for key: String) -> LocalBackupItemID? {
        guard let desc = byKey[key], desc.channels.contains(.localSelective) else { return nil }
        return desc.localOwner
    }

    static func localKind(for key: String) -> BackupSettingKind? {
        guard let desc = byKey[key], desc.channels.contains(.localSelective) else { return nil }
        return desc.kind
    }

    static func rule(for key: String) -> SettingValueRule {
        byKey[key]?.rule ?? .any
    }
}

/// 统一的 `UserDefaults` 偏好读写与编码辅助（正确区分 CFBoolean 与普通 NSNumber）。
enum BackupPreferenceCodec {
    static func readRecord(key: String, kind: BackupSettingKind, from defaults: UserDefaults) -> BackupSettingRecord? {
        guard let object = defaults.object(forKey: key),
              let encoded = encode(object: object, as: kind) else { return nil }
        return BackupSettingRecord(key: key, kind: kind, value: encoded)
    }

    static func collectRecords(for keys: Set<String>, from defaults: UserDefaults) -> [BackupSettingRecord] {
        keys.sorted().compactMap { key in
            guard let kind = AppSettingRegistry.localKind(for: key) else { return nil }
            return readRecord(key: key, kind: kind, from: defaults)
        }
    }

    static func encode(object: Any, as kind: BackupSettingKind) -> String? {
        switch kind {
        case .string:
            return object as? String
        case .bool:
            guard let number = object as? NSNumber,
                  CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue ? "true" : "false"
        case .int:
            guard let number = object as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let type = String(validatingUTF8: number.objCType),
                  ["c", "i", "s", "l", "q", "C", "I", "S", "L", "Q"].contains(type) else { return nil }
            return String(number.intValue)
        case .double:
            guard let number = object as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let value = number.doubleValue
            return value.isFinite ? String(value) : nil
        case .stringArray:
            guard let array = object as? [String],
                  let data = try? JSONEncoder().encode(array) else { return nil }
            return String(data: data, encoding: .utf8)
        case .data:
            guard let data = object as? Data else { return nil }
            return data.base64EncodedString()
        }
    }

    static func write(_ record: BackupSettingRecord, to defaults: UserDefaults) {
        switch record.kind {
        case .string:
            defaults.set(record.value, forKey: record.key)
        case .bool:
            defaults.set(record.value == "true", forKey: record.key)
        case .int:
            if let value = Int(record.value) { defaults.set(value, forKey: record.key) }
        case .double:
            if let value = Double(record.value), value.isFinite { defaults.set(value, forKey: record.key) }
        case .stringArray:
            if let data = record.value.data(using: .utf8),
               let value = try? JSONDecoder().decode([String].self, from: data) {
                defaults.set(value, forKey: record.key)
            }
        case .data:
            if let data = Data(base64Encoded: record.value) { defaults.set(data, forKey: record.key) }
        }
    }
}

/// 跨渠道共用的旧设置键归一（`discover.prefersCurated` → `discover.displayMode`，`yelan.appearance` → `app.appearance`）。
enum AppSettingLegacyNormalizer {
    struct Mapping: Sendable {
        let legacyKey: String
        let canonicalKey: String
        let legacyKind: BackupSettingKind
        let mapValue: @Sendable (String) -> String?
    }

    static let legacyDiscoverCuratedKey = "discover.prefersCurated"
    static let canonicalDiscoverModeKey = "discover.displayMode"
    static let legacyYelanAppearanceKey = "yelan.appearance"
    static let canonicalAppAppearanceKey = "app.appearance"

    static let mappings: [Mapping] = [
        Mapping(
            legacyKey: legacyDiscoverCuratedKey,
            canonicalKey: canonicalDiscoverModeKey,
            legacyKind: .bool,
            mapValue: discoverModeValue(fromLegacyRaw:)
        ),
        Mapping(
            legacyKey: legacyYelanAppearanceKey,
            canonicalKey: canonicalAppAppearanceKey,
            legacyKind: .string,
            mapValue: appearanceModeValue(from:)
        )
    ]

    static func mapping(forLegacyKey key: String) -> Mapping? {
        mappings.first { $0.legacyKey == key }
    }

    static func legacyKey(forCanonicalKey key: String) -> String? {
        mappings.first { $0.canonicalKey == key }?.legacyKey
    }

    /// 规范化旧布尔偏好；无法识别时返回 `nil`。
    static func discoverModeValue(fromLegacyRaw raw: String) -> String? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1", "yes": return "curated"
        case "false", "0", "no": return "list"
        default: return nil
        }
    }

    /// 严格校验外观模式枚举（`system` / `day` / `night`）；不裁剪空白，非法值返回 `nil`。
    static func appearanceModeValue(from raw: String) -> String? {
        switch raw {
        case "system", "day", "night": return raw
        default: return nil
        }
    }
}

enum BackupSettingFormatLimits {
    static let version = 2
    static let maxDataBytes = 50 * 1_024 * 1_024
    static let webDAVRetainCountKey = "webdav.retainCount"
    static let defaultWebDAVRetainCount = 10
    static let maxSourceCount = 20_000
    static let maxProgressCount = 100_000
    static let maxSearchHistoryCount = 5_000
    static let maxSettingCount = 512
    static let maxSearchKeywordBytes = 2_048
    static let maxSettingValueBytes = 8 * 1_024 * 1_024
    static let maxRSSArticlesValueBytes = maxDataBytes
    static let maxTotalSettingValueBytes = maxDataBytes
    static let maxStringArrayCount = 100_000
    static let lastBackupAtKey = "mtsk.backup.lastExportAt"
    static let webDAVHistoryKey = "webdav.sync.history"
    static let webDAVRetryQueueKey = "webdav.retry.queue"
    static let dateFormat = "yyyyMMdd-HHmmss"
    static let rssSubscriptionsKey = "rss.subscriptions"
    static let rssArticlesKey = "rss.articles"

    /// 由 `AppSettingRegistry` 派生的整机/云端备份设置类型清单。
    static let settingKinds: [String: BackupSettingKind] = AppSettingRegistry.fullBackupKinds
}

struct BackupSettingValidationLimits: Equatable, Sendable {
    let maxGenericValueBytes: Int
    let maxRSSArticlesValueBytes: Int
    let maxTotalValueBytes: Int
    let maxStringArrayCount: Int

    static let production = BackupSettingValidationLimits(
        maxGenericValueBytes: BackupSettingFormatLimits.maxSettingValueBytes,
        maxRSSArticlesValueBytes: BackupSettingFormatLimits.maxRSSArticlesValueBytes,
        maxTotalValueBytes: BackupSettingFormatLimits.maxTotalSettingValueBytes,
        maxStringArrayCount: BackupSettingFormatLimits.maxStringArrayCount
    )

    static let iCloud = BackupSettingValidationLimits(
        maxGenericValueBytes: BackupSettingFormatLimits.maxSettingValueBytes,
        maxRSSArticlesValueBytes: ICloudBackupPackage.maximumDataBytes,
        maxTotalValueBytes: ICloudBackupPackage.maximumDataBytes,
        maxStringArrayCount: BackupSettingFormatLimits.maxStringArrayCount
    )
}
