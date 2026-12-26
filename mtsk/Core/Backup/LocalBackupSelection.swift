//
//  LocalBackupSelection.swift
//  mtsk
//
//  本地导出与本地恢复共用的 22 项选择清单；设置键归属与规则统一派生自 `AppSettingRegistry`。
//  纯 Foundation，不依赖 UI 框架、AppTheme 或 MeViewModel。
//

import Foundation

/// 备份内容弹窗中的五个逻辑分组。
enum LocalBackupGroup: String, CaseIterable, Identifiable, Codable, Sendable {
    case bookshelfAndReading
    case fontsAndTypography
    case sourcesSearchAndRSS
    case settings
    case localFiles

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bookshelfAndReading: return String(localized: "书架和阅读记录")
        case .fontsAndTypography: return String(localized: "字体和排版")
        case .sourcesSearchAndRSS: return String(localized: "书源、搜索和订阅")
        case .settings: return String(localized: "设置")
        case .localFiles: return String(localized: "本地文件")
        }
    }

    var items: [LocalBackupItemID] {
        LocalBackupItemID.allCases.filter { $0.group == self }
    }
}

/// 本地备份与恢复的 22 个独立可选项。
enum LocalBackupItemID: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case bookshelf, bookshelfGroups, readingProgress, readingHistory, bookmarks, highlights, notes
    case customFonts, currentLayout, layoutPresets, readingColors
    case sources, searchHistory, rssSubscriptions, rssArticles
    case pageTurnAndGestures, comicAndAppearanceSettings, bookshelfAndHomeSettings, searchSettings, speechSettings, webDAVSettings
    case localBookOriginals

    var id: String { rawValue }

    private var metadata: (group: LocalBackupGroup, title: String, subtitle: String, defaultSelected: Bool) {
        switch self {
        case .bookshelf: return (.bookshelfAndReading, String(localized: "书架"), String(localized: "在架书籍、自定义封面、简介和标签"), true)
        case .bookshelfGroups: return (.bookshelfAndReading, String(localized: "书架分组"), String(localized: "分组名称、顺序和书籍归属"), true)
        case .readingProgress: return (.bookshelfAndReading, String(localized: "阅读进度"), String(localized: "小说章节、漫画页码和本地书位置"), true)
        case .readingHistory: return (.bookshelfAndReading, String(localized: "阅读历史"), String(localized: "读过但未加入书架的书和阅读时间"), true)
        case .bookmarks: return (.bookshelfAndReading, String(localized: "书签"), String(localized: "在线和本地书签"), true)
        case .highlights: return (.bookshelfAndReading, String(localized: "划线"), String(localized: "标记的原文、位置、颜色和样式"), true)
        case .notes: return (.bookshelfAndReading, String(localized: "笔记"), String(localized: "写下的文字和对应的原文位置"), true)
        case .customFonts: return (.fontsAndTypography, String(localized: "自定义字体"), String(localized: "导入的 TTF、OTF、TTC 字体文件"), true)
        case .currentLayout: return (.fontsAndTypography, String(localized: "当前排版"), String(localized: "正文字体、字号、行距、段距、页眉和页脚"), true)
        case .layoutPresets: return (.fontsAndTypography, String(localized: "我的排版方案"), String(localized: "你保存的个人方案和顺序"), true)
        case .readingColors: return (.fontsAndTypography, String(localized: "阅读配色"), String(localized: "日间和夜间的正文颜色、背景颜色"), true)
        case .sources: return (.sourcesSearchAndRSS, String(localized: "书源"), String(localized: "书源定义，不含登录凭据"), true)
        case .searchHistory: return (.sourcesSearchAndRSS, String(localized: "搜索历史"), String(localized: "已保存的搜索词"), true)
        case .rssSubscriptions: return (.sourcesSearchAndRSS, String(localized: "RSS 订阅"), String(localized: "订阅列表"), true)
        case .rssArticles: return (.sourcesSearchAndRSS, String(localized: "订阅文章"), String(localized: "已保存的文章内容"), true)
        case .pageTurnAndGestures: return (.settings, String(localized: "翻页和手势"), String(localized: "翻页动画、点击区域、滑动操作和预加载"), true)
        case .comicAndAppearanceSettings: return (.settings, String(localized: "外观与漫画设置"), String(localized: "应用皮肤、夜阑外观、触感反馈和漫画阅读偏好"), true)
        case .bookshelfAndHomeSettings: return (.settings, String(localized: "书架和首页设置"), String(localized: "排序、书架样式、续读卡和发现页显示"), true)
        case .searchSettings: return (.settings, String(localized: "搜索设置"), String(localized: "搜索提示和筛选条件"), true)
        case .speechSettings: return (.settings, String(localized: "听书设置"), String(localized: "语速、音调和音色，不含鉴权与密码"), true)
        case .webDAVSettings: return (.settings, String(localized: "WebDAV 连接设置"), String(localized: "服务器地址、用户名和备份间隔，不含密码"), false)
        case .localBookOriginals: return (.localFiles, String(localized: "本地书籍原件"), String(localized: "导入的 EPUB、PDF 和 TXT 原文件"), false)
        }
    }

    var group: LocalBackupGroup { metadata.group }
    var title: String { metadata.title }
    var subtitle: String { metadata.subtitle }
    var defaultExportSelected: Bool { metadata.defaultSelected }

    static var defaultExportSelection: Set<LocalBackupItemID> {
        Set(allCases.filter(\.defaultExportSelected))
    }
}

/// 导出/恢复选择页中单个开关项的展示描述。
struct LocalBackupItemDescriptor: Identifiable, Equatable, Sendable {
    let id: LocalBackupItemID
    let countText: String?
    let detailText: String?
    let estimatedBytes: Int64
    let hasExactByteSize: Bool
    let isSelectable: Bool
    let unavailableReason: String?
    /// `true` 表示读取失败或资产缺失导致不可导出（而非单纯当前无数据）。
    let isErrorUnavailable: Bool

    init(
        id: LocalBackupItemID,
        countText: String? = nil,
        detailText: String? = nil,
        estimatedBytes: Int64 = 0,
        hasExactByteSize: Bool = false,
        isSelectable: Bool = true,
        unavailableReason: String? = nil,
        isErrorUnavailable: Bool = false
    ) {
        self.id = id
        self.countText = countText
        self.detailText = detailText
        self.estimatedBytes = max(0, estimatedBytes)
        self.hasExactByteSize = hasExactByteSize
        self.isSelectable = isSelectable
        self.unavailableReason = unavailableReason
        self.isErrorUnavailable = isErrorUnavailable
    }

    var effectiveDetail: String {
        if let unavailableReason, !unavailableReason.isEmpty { return unavailableReason }
        return detailText ?? id.subtitle
    }
}

/// 本地选择性备份的设置键分区与校验（直接派生自 `AppSettingRegistry`）。
enum LocalBackupSettingPartition {
    /// 严禁进入本地选择性备份载荷的键（敏感凭据、运行态与本机内部恢复状态）。
    static let excludedSensitiveOrTransientKeys: Set<String> = [
        "tr_speechHTTPAuthTemplate", "tr_speechHTTPAuthToken",
        "webdav.autoSync", "webdav.lastAutoSyncAt", "icloud.backup.automatic",
        "webdav.sync.history", "webdav.retry.queue", "webdav.legacyCredentialScope.v1",
        "mtsk.cookie.store", "mtsk.backup.lastExportAt",
        "mtsk.backup.noteOnlyAnnotationIDs.v1", annotationFieldPendingKey
    ]

    /// 已下线的历史设置键：恢复旧版 `.mtskarchive` 备份时安全忽略，不触发未知键报错，也不写回本地。
    static let retiredIgnoredKeys: Set<String> = [
        "home.showReadingStatsTab"
    ]

    static let annotationFieldPendingKey = "mtsk.backup.annotationFieldPending.v1"
    static let globalAppearanceKey = "reader.globalAppearance"
    static let legacyBookmarksKey = "reader.bookmarks"
    static let bookshelfCustomGroupsKey = "bookshelf.customGroups"
    static let bookReadingModeOverrideKey = "mtsk.bookReadingModeOverride.v1"

    static var currentLayoutKeys: Set<String> { AppSettingRegistry.localKeys(for: .currentLayout) }
    static var layoutPresetsKeys: Set<String> { AppSettingRegistry.localKeys(for: .layoutPresets) }
    static var readingColorKeys: Set<String> { AppSettingRegistry.localKeys(for: .readingColors) }
    static var pageTurnAndGestureKeys: Set<String> { AppSettingRegistry.localKeys(for: .pageTurnAndGestures) }
    static var comicAndAppearanceSettingKeys: Set<String> { AppSettingRegistry.localKeys(for: .comicAndAppearanceSettings) }
    static var bookshelfAndHomeSettingKeys: Set<String> { AppSettingRegistry.localKeys(for: .bookshelfAndHomeSettings) }
    static var searchSettingKeys: Set<String> { AppSettingRegistry.localKeys(for: .searchSettings) }
    static var speechSettingKeys: Set<String> { AppSettingRegistry.localKeys(for: .speechSettings) }
    static var webDAVSettingKeys: Set<String> { AppSettingRegistry.localKeys(for: .webDAVSettings) }

    static func itemID(forSettingKey key: String) -> LocalBackupItemID? {
        guard !excludedSensitiveOrTransientKeys.contains(key), key != globalAppearanceKey else { return nil }
        return AppSettingRegistry.localOwner(for: key)
    }

    static func settingKeys(for item: LocalBackupItemID) -> Set<String> {
        AppSettingRegistry.localKeys(for: item)
    }

    static var allSelectableSettingKeys: Set<String> {
        Set(LocalBackupItemID.allCases.flatMap { settingKeys(for: $0) })
    }

    static func settingKind(for key: String) -> BackupSettingKind? {
        guard !excludedSensitiveOrTransientKeys.contains(key) else { return nil }
        return AppSettingRegistry.localKind(for: key)
    }

    /// 校验设置记录列表：强制执行模块白名单、排除敏感键、处理旧发现模式别名、校验类型/范围与字节上限。
    static func validateSettingRecords(
        _ records: [BackupSettingRecord],
        allowedKeys: Set<String>,
        rejectUnknownKeys: Bool,
        limits: BackupSettingValidationLimits = .production
    ) throws -> [BackupSettingRecord] {
        guard records.count <= BackupSettingFormatLimits.maxSettingCount else {
            throw ReaderError.storageFailure(String(localized: "备份包含过多设置项。"))
        }
        let presentKeys = Set(records.map(\.key))
        var seen = Set<String>()
        var totalValueBytes = 0
        var result: [BackupSettingRecord] = []

        for item in records {
            let raw: BackupSettingRecord
            if let legacy = AppSettingLegacyNormalizer.mapping(forLegacyKey: item.key) {
                guard allowedKeys.contains(legacy.canonicalKey) else {
                    if rejectUnknownKeys {
                        throw ReaderError.storageFailure(String(localized: "备份包含超出模块范围的设置项：\(item.key)"))
                    }
                    continue
                }
                if presentKeys.contains(legacy.canonicalKey) { continue }
                guard item.kind == legacy.legacyKind,
                      let mapped = legacy.mapValue(item.value) else {
                    throw ReaderError.storageFailure(String(localized: "备份设置项取值无效：\(item.key)"))
                }
                raw = BackupSettingRecord(key: legacy.canonicalKey, kind: .string, value: mapped)
            } else {
                raw = item
            }

            if retiredIgnoredKeys.contains(raw.key) {
                continue
            }
            if excludedSensitiveOrTransientKeys.contains(raw.key) {
                if rejectUnknownKeys {
                    throw ReaderError.storageFailure(String(localized: "备份包含不允许恢复的设置项：\(raw.key)"))
                }
                continue
            }
            guard allowedKeys.contains(raw.key) else {
                if rejectUnknownKeys {
                    throw ReaderError.storageFailure(String(localized: "备份包含超出模块范围的设置项：\(raw.key)"))
                }
                continue
            }
            guard seen.insert(raw.key).inserted else {
                throw ReaderError.storageFailure(String(localized: "备份包含重复的设置项：\(raw.key)"))
            }
            guard let expectedKind = settingKind(for: raw.key) else {
                if rejectUnknownKeys {
                    throw ReaderError.storageFailure(String(localized: "备份包含未知设置项：\(raw.key)"))
                }
                continue
            }
            let normalized: BackupSettingRecord
            if raw.kind == expectedKind {
                normalized = raw
            } else if expectedKind == .double, raw.kind == .int, Double(raw.value)?.isFinite == true {
                normalized = BackupSettingRecord(key: raw.key, kind: .double, value: raw.value)
            } else {
                throw ReaderError.storageFailure(String(localized: "备份设置项类型无效：\(raw.key)"))
            }
            let valueBytes = normalized.value.utf8.count
            let perValueLimit = normalized.key == BackupSettingFormatLimits.rssArticlesKey
                ? limits.maxRSSArticlesValueBytes
                : limits.maxGenericValueBytes
            guard valueBytes <= perValueLimit,
                  valueBytes <= limits.maxTotalValueBytes,
                  totalValueBytes <= limits.maxTotalValueBytes - valueBytes,
                  isValidSettingValue(normalized, maxStringArrayCount: limits.maxStringArrayCount) else {
                throw ReaderError.storageFailure(String(localized: "备份设置项取值无效：\(normalized.key)"))
            }
            totalValueBytes += valueBytes
            result.append(normalized)
        }
        return result
    }

    static func isValidSettingValue(
        _ setting: BackupSettingRecord,
        maxStringArrayCount: Int = BackupSettingFormatLimits.maxStringArrayCount
    ) -> Bool {
        let rule = AppSettingRegistry.rule(for: setting.key)
        switch setting.kind {
        case .bool:
            return setting.value == "true" || setting.value == "false"
        case .int:
            guard let number = Int(setting.value) else { return false }
            return rule.accepts(int: number)
        case .double:
            guard let number = Double(setting.value), number.isFinite else { return false }
            return rule.accepts(double: number)
        case .string:
            return rule.accepts(string: setting.value)
        case .stringArray:
            guard let data = setting.value.data(using: .utf8),
                  let values = try? JSONDecoder().decode([String].self, from: data) else { return false }
            return values.count <= maxStringArrayCount && rule.accepts(stringArray: values)
        case .data:
            return Data(base64Encoded: setting.value) != nil
        }
    }

    /// 从 `reader.globalAppearance` JSON 文本中拆分颜色/模式与统一排版（兼容旧包仅含单侧 `day.layout` 或 `night.layout`）。
    static func splitGlobalAppearanceJSON(
        _ json: String
    ) -> (colors: BackupGlobalAppearanceColorRecord?, dayLayoutJSON: String?, nightLayoutJSON: String?) {
        guard let root = decodeJSONDictionary(json),
              let day = root["day"] as? [String: Any],
              let night = root["night"] as? [String: Any] else {
            return (nil, nil, nil)
        }
        let colors = BackupGlobalAppearanceColorRecord(
            enabled: root["enabled"] as? Bool ?? false,
            modeRaw: root["mode"] as? String ?? "system",
            dayThemeIndex: (day["themeIndex"] as? NSNumber)?.intValue ?? 12,
            dayCustomThemeID: day["customThemeID"] as? String,
            nightThemeIndex: (night["themeIndex"] as? NSNumber)?.intValue ?? 11,
            nightCustomThemeID: night["customThemeID"] as? String,
            wallpaperIndex: (root["wallpaperIndex"] as? NSNumber)?.intValue,
            wallpaperCustomID: root["wallpaperCustomID"] as? String,
            wallpaperVersion: (root["wallpaperVersion"] as? NSNumber)?.intValue
        )
        let canonical = encodeJSONDictionary(day["layout"]) ?? encodeJSONDictionary(night["layout"])
        return (colors, canonical, canonical)
    }

    /// 将颜色/模式或日夜排版选择性合并回现有 `reader.globalAppearance` JSON 字典。
    static func mergingGlobalAppearanceJSON(
        existingJSON: String?,
        colors: BackupGlobalAppearanceColorRecord?,
        dayLayoutJSON: String?,
        nightLayoutJSON: String?,
        localFallbackDayLayoutJSON: String? = nil,
        localFallbackNightLayoutJSON: String? = nil
    ) -> String? {
        var root = decodeJSONDictionary(existingJSON) ?? [
            "enabled": colors?.enabled ?? false,
            "mode": colors?.modeRaw ?? "system",
            "day": ["themeIndex": 12],
            "night": ["themeIndex": 11]
        ]
        var day = (root["day"] as? [String: Any]) ?? ["themeIndex": 12]
        var night = (root["night"] as? [String: Any]) ?? ["themeIndex": 11]

        if let colors {
            root["enabled"] = colors.enabled
            root["mode"] = colors.modeRaw
            day["themeIndex"] = colors.dayThemeIndex
            day["customThemeID"] = colors.dayCustomThemeID.flatMap { $0.isEmpty ? nil : $0 }
            night["themeIndex"] = colors.nightThemeIndex
            night["customThemeID"] = colors.nightCustomThemeID.flatMap { $0.isEmpty ? nil : $0 }
            if let wallpaperVersion = colors.wallpaperVersion {
                root["wallpaperVersion"] = wallpaperVersion
                if let wallpaperIndex = colors.wallpaperIndex {
                    root["wallpaperIndex"] = wallpaperIndex
                } else {
                    root.removeValue(forKey: "wallpaperIndex")
                }
                if let customID = colors.wallpaperCustomID, !customID.isEmpty {
                    root["wallpaperCustomID"] = customID
                } else {
                    root.removeValue(forKey: "wallpaperCustomID")
                }
            }
        }
        if let dayLayout = decodeJSONDictionary(dayLayoutJSON) {
            day["layout"] = dayLayout
        } else if day["layout"] == nil, let fallback = decodeJSONDictionary(localFallbackDayLayoutJSON) {
            day["layout"] = fallback
        }
        if let nightLayout = decodeJSONDictionary(nightLayoutJSON) {
            night["layout"] = nightLayout
        } else if night["layout"] == nil, let fallback = decodeJSONDictionary(localFallbackNightLayoutJSON) {
            night["layout"] = fallback
        }
        guard day["layout"] != nil, night["layout"] != nil else { return nil }
        root["day"] = day
        root["night"] = night
        return encodeJSONDictionary(root)
    }

    private static func encodeJSONDictionary(_ value: Any?) -> String? {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decodeJSONDictionary(_ json: String?) -> [String: Any]? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
