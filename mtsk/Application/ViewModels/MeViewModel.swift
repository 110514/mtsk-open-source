//
//  MeViewModel.swift
//  mtsk
//
//  Created by Codex on 2026/3/20.
//

import Foundation
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif

struct BackupExportArtifact: Sendable {
    let data: Data
    let suggestedFilename: String
    /// Whether the exported snapshot contains no sources, bookshelf progress, or local book notes.
    /// Computed before JSON encoding so iCloud automatic backup skips empty snapshots without re-decoding.
    let isEmptyForAutomaticICloudBackup: Bool

    init(
        data: Data,
        suggestedFilename: String,
        isEmptyForAutomaticICloudBackup: Bool = false
    ) {
        self.data = data
        self.suggestedFilename = suggestedFilename
        self.isEmptyForAutomaticICloudBackup = isEmptyForAutomaticICloudBackup
    }
}

enum BackupContentCategory: String, Codable, CaseIterable, Identifiable, Hashable {
    case sources
    case bookshelf
    case readingHistory

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sources: return String(localized: "站点")
        case .bookshelf: return String(localized: "书架")
        case .readingHistory: return String(localized: "阅读足迹")
        }
    }

    var fileNameComponent: String {
        switch self {
        case .sources: return "sources"
        case .bookshelf: return "bookshelf"
        case .readingHistory: return "reading-history"
        }
    }
}

struct BackupPackage: Codable, Sendable {
    let version: Int
    let exportedAt: Date
    let category: BackupContentCategory?
    let sources: [StoredSource]
    let readingProgress: [ReadingProgressEntry]
    let searchHistory: [String]
    let settings: [BackupSettingRecord]
    /// 漫画进度、书签、扩展资料；旧备份没有这一节。
    let bookData: BackupBookData?
    /// Local books have no online bookshelf progress row; backups carry their annotations and bookmarks separately.
    let localBookAnnotations: [BookAnnotationEntry]?
    let localBookBookmarks: [BookmarkEntry]?
    /// Whether `searchHistory` was explicitly present in the decoded JSON (vs omitted in sparse backups).
    let includesSearchHistory: Bool

    var hasRestorableContent: Bool {
        !sources.isEmpty
            || !readingProgress.isEmpty
            || (includesSearchHistory && !searchHistory.isEmpty)
            || !settings.isEmpty
            || !(bookData?.isEmpty ?? true)
            || !(localBookAnnotations?.isEmpty ?? true)
            || !(localBookBookmarks?.isEmpty ?? true)
    }

    init(
        version: Int,
        exportedAt: Date,
        category: BackupContentCategory? = nil,
        sources: [StoredSource],
        readingProgress: [ReadingProgressEntry],
        searchHistory: [String],
        settings: [BackupSettingRecord],
        bookData: BackupBookData? = nil,
        localBookAnnotations: [BookAnnotationEntry]? = nil,
        localBookBookmarks: [BookmarkEntry]? = nil,
        includesSearchHistory: Bool = true
    ) {
        self.version = version
        self.exportedAt = exportedAt
        self.category = category
        self.sources = sources
        self.readingProgress = readingProgress
        self.searchHistory = searchHistory
        self.settings = settings
        self.bookData = bookData
        self.localBookAnnotations = localBookAnnotations
        self.localBookBookmarks = localBookBookmarks
        self.includesSearchHistory = includesSearchHistory
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case exportedAt
        case category
        case sources
        case readingProgress
        case searchHistory
        case settings
        case bookData
        case localBookAnnotations
        case localBookBookmarks
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        exportedAt = try container.decode(Date.self, forKey: .exportedAt)
        category = try container.decodeIfPresent(BackupContentCategory.self, forKey: .category)
        sources = try container.decodeIfPresent([StoredSource].self, forKey: .sources) ?? []
        readingProgress = try container.decodeIfPresent([ReadingProgressEntry].self, forKey: .readingProgress) ?? []
        if container.contains(.searchHistory),
           let decodedSearchHistory = try container.decodeIfPresent([String].self, forKey: .searchHistory) {
            searchHistory = decodedSearchHistory
            includesSearchHistory = true
        } else {
            searchHistory = []
            includesSearchHistory = false
        }
        settings = try container.decodeIfPresent([BackupSettingRecord].self, forKey: .settings) ?? []
        bookData = try container.decodeIfPresent(BackupBookData.self, forKey: .bookData)
        localBookAnnotations = try container.decodeIfPresent([BookAnnotationEntry].self, forKey: .localBookAnnotations)
        localBookBookmarks = try container.decodeIfPresent([BookmarkEntry].self, forKey: .localBookBookmarks)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(exportedAt, forKey: .exportedAt)
        try container.encodeIfPresent(category, forKey: .category)
        try container.encode(sources, forKey: .sources)
        try container.encode(readingProgress, forKey: .readingProgress)
        if includesSearchHistory {
            try container.encode(searchHistory, forKey: .searchHistory)
        }
        try container.encode(settings, forKey: .settings)
        try container.encodeIfPresent(bookData, forKey: .bookData)
        try container.encodeIfPresent(localBookAnnotations, forKey: .localBookAnnotations)
        try container.encodeIfPresent(localBookBookmarks, forKey: .localBookBookmarks)
    }

    /// Bounded, UTF-8-safe top-level key inspection to distinguish backup JSON files from book sources or theme JSONs.
    static func looksLikeBackupJSON(at url: URL) -> Bool {
        ExternalJSONStructureInspector.inspect(at: url)?.looksLikeBackup == true
    }

    static func strippingUTF8BOM(_ data: Data) -> Data {
        if data.count >= 3, data[data.startIndex] == 0xEF, data[data.startIndex + 1] == 0xBB, data[data.startIndex + 2] == 0xBF {
            return data.dropFirst(3)
        }
        return data
    }

    static func exportableProgressEntries(_ entries: [ReadingProgressEntry]) -> [ReadingProgressEntry] {
        sanitizedProgressEntries(entries.filter(\.isInBookshelf))
    }

    static func exportableReadingHistoryEntries(_ entries: [ReadingProgressEntry]) -> [ReadingProgressEntry] {
        sanitizedProgressEntries(entries.filter { !$0.isInBookshelf })
    }

    private static func sanitizedProgressEntries(_ entries: [ReadingProgressEntry]) -> [ReadingProgressEntry] {
        entries.map { entry in
            ReadingProgressEntry(
                bookID: entry.bookID,
                bookTitle: entry.bookTitle,
                author: entry.author,
                coverURL: entry.coverURL,
                coverLocalPath: "",
                chapterURL: entry.chapterURL,
                chapterTitle: entry.chapterTitle,
                offset: entry.offset,
                createdAt: entry.createdAt,
                updatedAt: entry.updatedAt,
                locator: entry.locator,
                isInBookshelf: entry.isInBookshelf
            )
        }
    }

    static func validatedSources(
        _ sources: [StoredSource],
        environment: AppEnvironment
    ) throws -> [StoredSource] {
        guard sources.count <= BackupConstants.maxSourceCount else {
            throw ReaderError.invalidSource(String(localized: "备份包含过多书源（上限 \(BackupConstants.maxSourceCount)）"))
        }
        let validator = SourceValidator(environment: environment)
        let normalizer = SourceNormalizer()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var deduplicatedByAlias: [String: (index: Int, source: StoredSource)] = [:]
        deduplicatedByAlias.reserveCapacity(sources.count)

        for (index, storedSource) in sources.enumerated() {
            let alias = storedSource.alias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !alias.isEmpty else {
                throw ReaderError.invalidSource(String(localized: "备份中存在缺少标识的书源"))
            }
            if let existing = deduplicatedByAlias[alias] {
                if storedSource.updatedAt >= existing.source.updatedAt {
                    deduplicatedByAlias[alias] = (existing.index, storedSource)
                }
            } else {
                deduplicatedByAlias[alias] = (index, storedSource)
            }
        }

        let uniqueSources = deduplicatedByAlias.values
            .sorted { $0.index < $1.index }
            .map(\.source)

        return try uniqueSources.map { storedSource in
            let alias = storedSource.alias.trimmingCharacters(in: .whitespacesAndNewlines)
            // 按备份当时保存过的字段核对 rawJSON，匹配后保留原生香色规则；模型有改动时重新编码。
            let preservedRaw = Self.preservedRawSource(storedSource)
            let source = preservedRaw?.source ?? storedSource.source
            let canonicalData = try preservedRaw == nil ? encoder.encode(storedSource.source) : Data()
            let sourceObject = preservedRaw?.object
                ?? (try? JSONSerialization.jsonObject(with: canonicalData)) as? [String: Any] ?? [:]
            // 与导入同一套复核：导入时放行的香色源（如 weight > 9999）恢复时也放行。
            let report = XBSImportCompatibility.reviewed(
                validator.validate(alias: alias, source: source), sourceObject: sourceObject, source: source
            )
            guard report.passed else {
                throw ReaderError.invalidSource(
                    String(localized: "备份书源 \(alias) 未通过校验：\(report.errors.joined(separator: "；"))")
                )
            }
            return StoredSource(
                alias: alias,
                rawJSON: preservedRaw?.rawJSON ?? String(decoding: canonicalData, as: UTF8.self),
                importedAt: storedSource.importedAt,
                updatedAt: storedSource.updatedAt,
                source: source,
                normalized: normalizer.normalize(alias: alias, source: source)
            )
        }
    }

    /// rawJSON 按仓库读取时的同一顺序解码（`SQLiteSourceRepository.decodeStoredSource`），
    /// 解出的书源（启用状态以模型为准，仓库也是用 enable 列覆盖）必须与备份模型相等。
    private static func preservedRawSource(_ stored: StoredSource) -> (rawJSON: String, object: [String: Any], source: BookSource)? {
        let rawData = Data(stored.rawJSON.utf8)
        guard let object = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else { return nil }
        let decoded = (try? JSONDecoder().decode(BookSource.self, from: rawData))
            ?? (try? LegadoSourceAdapter.decodeBookSource(fromRawJSON: stored.rawJSON))
        let enabled = stored.source.enable != 0
        guard let source = decoded?.withEnabled(enabled) else { return nil }
        if source != stored.source {
            // 旧备份没有序列化命名函数等字段。其余所有字段仍须相等，否则采用用户的模型改动。
            let previous = JSONDecoder()
            previous.userInfo[SourceAction.previousBackupProjection] = true
            guard source.legadoSource == nil,
                  let older = try? previous.decode(BookSource.self, from: rawData),
                  older.withEnabled(enabled) == stored.source else { return nil }
        }
        return (stored.rawJSON, object, source)
    }

    static func validatedProgressEntries(_ entries: [ReadingProgressEntry]) throws -> [ReadingProgressEntry] {
        guard entries.count <= BackupConstants.maxProgressCount else {
            throw ReaderError.storageFailure(String(localized: "备份包含过多阅读记录（上限 \(BackupConstants.maxProgressCount)）"))
        }
        var seenBookIDs = Set<String>()
        return try entries.map { entry in
            let bookID = entry.bookID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard bookID == entry.bookID,
                  !bookID.isEmpty,
                  seenBookIDs.insert(bookID).inserted else {
                throw ReaderError.storageFailure(String(localized: "备份包含空白或重复的书籍标识"))
            }
            guard entry.offset.isFinite else {
                throw ReaderError.storageFailure(String(localized: "备份包含无效阅读进度：\(bookID)"))
            }
            if let locator = entry.locator {
                guard locator.bookID == entry.bookID,
                      locator.scrollOffset.isFinite,
                      locator.progressPercent.isFinite,
                      locator.fontSize.isFinite,
                      locator.lineHeight.isFinite,
                      locator.screenSize.width.isFinite,
                      locator.screenSize.height.isFinite else {
                    throw ReaderError.storageFailure(String(localized: "备份包含无效阅读定位：\(bookID)"))
                }
            }
            return entry
        }
    }

    func validated(
        environment: AppEnvironment,
        settingLimits: BackupSettingValidationLimits = .production
    ) throws -> BackupPackage {
        guard (1...BackupConstants.version).contains(version) else {
            throw ReaderError.storageFailure(String(localized: "备份文件版本不受支持。"))
        }
        guard exportedAt.timeIntervalSinceReferenceDate.isFinite else {
            throw ReaderError.storageFailure(String(localized: "备份文件时间无效。"))
        }
        guard searchHistory.count <= BackupConstants.maxSearchHistoryCount else {
            throw ReaderError.storageFailure(String(localized: "备份包含过多搜索历史。"))
        }
        guard settings.count <= BackupConstants.maxSettingCount else {
            throw ReaderError.storageFailure(String(localized: "备份包含过多设置项。"))
        }

        let hadRawSearchHistoryEntries = !searchHistory.isEmpty
        let validatedHistory = try searchHistory.compactMap { keyword -> String? in
            let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            guard trimmed.utf8.count <= BackupConstants.maxSearchKeywordBytes else {
                throw ReaderError.storageFailure(String(localized: "备份包含无效搜索历史。"))
            }
            return trimmed
        }
        // 仅当原文件显式提供空数组 `[]` 或清洗后仍有有效搜索词时才覆盖本机搜索历史；
        // 若旧备份的 `searchHistory` 非空但清洗空白后无有效条目，则视为未包含有效历史，保留本机历史不误清。
        let effectiveIncludesSearchHistory = includesSearchHistory
            && (!hadRawSearchHistoryEntries || !validatedHistory.isEmpty)
        let validatedSettings = try Self.validatedSettings(settings, limits: settingLimits)

        let validatedSources = try Self.validatedSources(sources, environment: environment)
        let validatedProgress = try Self.validatedProgressEntries(readingProgress)
        let validatedBookData = try bookData?.validated(bookIDs: Set(validatedProgress.map(\.bookID)))
        let localNotes = localBookAnnotations ?? []
        guard localNotes.count <= BackupBookData.maxRecordCount,
              localNotes.allSatisfy({ LocalBookReadAloudSource.isLocalBookID($0.bookID) }),
              category == nil || localNotes.isEmpty else {
            throw ReaderError.storageFailure("备份包含无效的本地书籍笔记。")
        }
        let validatedLocalNotes = try BackupBookData(annotations: localNotes)
            .validated(bookIDs: Set(localNotes.map(\.bookID))).annotations
        let localBookmarks = localBookBookmarks ?? []
        guard localBookmarks.count <= BackupBookData.maxRecordCount,
              localBookmarks.allSatisfy({ LocalBookReadAloudSource.isLocalBookID($0.bookID) }),
              category == nil || localBookmarks.isEmpty else {
            throw ReaderError.storageFailure("备份包含无效的本地书籍书签。")
        }
        let validatedLocalBookmarks = try BackupBookData(bookmarks: localBookmarks)
            .validated(bookIDs: Set(localBookmarks.map(\.bookID))).bookmarks
        switch category {
        case .sources where !validatedProgress.isEmpty || !searchHistory.isEmpty || !settings.isEmpty || !(bookData?.isEmpty ?? true):
            throw ReaderError.storageFailure(String(localized: "站点备份包含其他分类的数据。"))
        case .bookshelf where !validatedSources.isEmpty || !validatedProgress.allSatisfy(\.isInBookshelf) || !searchHistory.isEmpty || !settings.isEmpty:
            throw ReaderError.storageFailure(String(localized: "书架备份包含其他分类的数据。"))
        case .readingHistory where !validatedSources.isEmpty || !validatedProgress.allSatisfy({ !$0.isInBookshelf }) || !settings.isEmpty:
            throw ReaderError.storageFailure(String(localized: "阅读足迹备份包含其他分类的数据。"))
        default:
            break
        }

        let validatedPackage = BackupPackage(
            version: version,
            exportedAt: exportedAt,
            category: category,
            sources: validatedSources,
            readingProgress: validatedProgress,
            searchHistory: validatedHistory,
            settings: validatedSettings,
            bookData: validatedBookData,
            localBookAnnotations: validatedLocalNotes.isEmpty ? nil : validatedLocalNotes,
            localBookBookmarks: validatedLocalBookmarks.isEmpty ? nil : validatedLocalBookmarks,
            includesSearchHistory: effectiveIncludesSearchHistory
        )
        guard validatedPackage.hasRestorableContent else {
            throw ReaderError.storageFailure(String(localized: "备份文件中没有可恢复的数据。"))
        }
        return validatedPackage
    }

    static func validatedSettings(
        _ settings: [BackupSettingRecord],
        limits: BackupSettingValidationLimits = .production
    ) throws -> [BackupSettingRecord] {
        guard limits.maxGenericValueBytes >= 0,
              limits.maxRSSArticlesValueBytes >= 0,
              limits.maxTotalValueBytes >= 0,
              limits.maxStringArrayCount >= 0 else {
            throw ReaderError.storageFailure(String(localized: "备份设置校验额度无效。"))
        }

        var totalValueBytes = 0
        let presentKeys = Set(settings.map(\.key))
        return try settings.compactMap { setting in
            let normalizedSetting: BackupSettingRecord
            if let legacy = AppSettingLegacyNormalizer.mapping(forLegacyKey: setting.key) {
                guard !presentKeys.contains(legacy.canonicalKey) else { return nil }
                guard setting.kind == legacy.legacyKind,
                      let mapped = legacy.mapValue(setting.value) else {
                    throw ReaderError.storageFailure(String(localized: "备份包含未授权或无效的设置项：\(setting.key)"))
                }
                normalizedSetting = BackupSettingRecord(
                    key: legacy.canonicalKey,
                    kind: .string,
                    value: mapped
                )
            } else {
                // 未知设置键（如来自其他版本或已下线的开关）安全跳过，不写入 UserDefaults，避免整包恢复失败。
                guard let expectedKind = BackupConstants.settingKinds[setting.key] else {
                    return nil
                }
                if setting.kind == expectedKind {
                    normalizedSetting = setting
                } else if expectedKind == .double, setting.kind == .int, Double(setting.value)?.isFinite == true {
                    normalizedSetting = BackupSettingRecord(key: setting.key, kind: .double, value: setting.value)
                } else {
                    throw ReaderError.storageFailure(String(localized: "备份包含未授权或无效的设置项：\(setting.key)"))
                }
            }
            let valueBytes = normalizedSetting.value.utf8.count
            let perValueLimit = normalizedSetting.key == BackupConstants.rssArticlesKey
                ? limits.maxRSSArticlesValueBytes
                : limits.maxGenericValueBytes
            guard valueBytes <= perValueLimit,
                  valueBytes <= limits.maxTotalValueBytes,
                  totalValueBytes <= limits.maxTotalValueBytes - valueBytes,
                  Self.isValidSettingValue(normalizedSetting, maxStringArrayCount: limits.maxStringArrayCount) else {
                throw ReaderError.storageFailure(String(localized: "备份包含未授权或无效的设置项：\(setting.key)"))
            }
            totalValueBytes += valueBytes
            return normalizedSetting
        }
    }

    private static func isValidSettingValue(
        _ setting: BackupSettingRecord,
        maxStringArrayCount: Int
    ) -> Bool {
        switch setting.kind {
        case .string:
            if setting.key == ReaderPreferencesStore.globalAppearanceStorageKey {
                guard let data = setting.value.data(using: .utf8),
                      (try? JSONDecoder().decode(ReaderBookAppearanceProfile.self, from: data)) != nil else {
                    return false
                }
            }
            if setting.key == BackupConstants.rssSubscriptionsKey {
                guard let data = setting.value.data(using: .utf8),
                      (try? JSONDecoder.rssBackupDecoder.decode([RSSSubscription].self, from: data)) != nil else {
                    return false
                }
            }
            if setting.key == BackupConstants.rssArticlesKey {
                guard let data = setting.value.data(using: .utf8),
                      (try? JSONDecoder.rssBackupDecoder.decode([RSSArticleRecord].self, from: data)) != nil else {
                    return false
                }
            }
            if setting.key == ReaderLayoutPresetStore.storageKey {
                return ReaderLayoutPresetStore.validateSerializedLibrary(setting.value)
            }
            if setting.key == ReaderTapZoneConfiguration.key {
                return ReaderTapZoneConfiguration.isValidRawValue(setting.value)
            }
            if setting.key == BookReadingModeOverrideStore.storageKey {
                return BookReadingModeOverrideStore.isValidBackupJSON(setting.value)
            }
            if setting.key == BookshelfRowCustomizationStore.storageKey
                || setting.key == BookshelfRowCustomizationStore.coverStorageKey {
                return BookshelfRowCustomizationStore.isValidImportRecord(setting.value)
            }
            if setting.key == "discover.displayMode" {
                return ["followTheme", "list", "curated"].contains(setting.value)
            }
            if setting.key == "bookshelf.resumeCardMode" {
                return ["followTheme", "show", "hide"].contains(setting.value)
            }
            if setting.key == AppSettingLegacyNormalizer.canonicalAppAppearanceKey {
                return AppSettingLegacyNormalizer.appearanceModeValue(from: setting.value) != nil
            }
            return true
        case .bool:
            return setting.value == "true" || setting.value == "false"
        case .int:
            return Int(setting.value) != nil
        case .double:
            return Double(setting.value)?.isFinite == true
        case .stringArray:
            guard let data = setting.value.data(using: .utf8),
                  let values = try? JSONDecoder().decode([String].self, from: data) else {
                return false
            }
            return values.count <= maxStringArrayCount
        case .data:
            return Data(base64Encoded: setting.value) != nil
        }
    }
}

struct BackupImportSummary: Identifiable, Equatable, Sendable {
    let id: UUID
    let version: Int
    let exportedAt: Date
    let category: BackupContentCategory?
    let sourceCount: Int
    let readingProgressCount: Int
    let settingsCount: Int
    let bookDataRecordCount: Int
    let localBookAnnotationCount: Int
    let localBookBookmarkCount: Int
    let includesSearchHistory: Bool
    let searchHistoryCount: Int

    init(package: BackupPackage, id: UUID = UUID()) {
        self.id = id
        self.version = package.version
        self.exportedAt = package.exportedAt
        self.category = package.category
        self.sourceCount = package.sources.count
        self.readingProgressCount = package.readingProgress.count
        self.settingsCount = package.settings.count
        if let bookData = package.bookData {
            self.bookDataRecordCount = bookData.comicProgress.count
                + bookData.bookmarks.count
                + bookData.bookExtras.count
                + bookData.annotations.count
        } else {
            self.bookDataRecordCount = 0
        }
        self.localBookAnnotationCount = package.localBookAnnotations?.count ?? 0
        self.localBookBookmarkCount = package.localBookBookmarks?.count ?? 0
        self.includesSearchHistory = package.includesSearchHistory
        self.searchHistoryCount = package.searchHistory.count
    }

    var title: String {
        if let category {
            return String(localized: "恢复\(category.title)备份")
        }
        return String(localized: "恢复完整备份")
    }

    var scopeDescription: String {
        var lines: [String] = []
        if sourceCount > 0 {
            lines.append(String(localized: "书源：\(sourceCount) 个（保留较新）"))
        }
        if readingProgressCount > 0 {
            let label = category == .readingHistory
                ? String(localized: "阅读足迹")
                : String(localized: "书架与进度")
            lines.append(String(localized: "\(label)：\(readingProgressCount) 条（保留较新）"))
        }
        if bookDataRecordCount > 0 {
            lines.append(String(localized: "书籍资料与书签：\(bookDataRecordCount) 条"))
        }
        if localBookAnnotationCount > 0 {
            lines.append(String(localized: "本地书籍笔记：\(localBookAnnotationCount) 条"))
        }
        if localBookBookmarkCount > 0 {
            lines.append(String(localized: "本地书籍书签：\(localBookBookmarkCount) 条"))
        }
        if settingsCount > 0 {
            lines.append(String(localized: "应用与阅读设置：\(settingsCount) 项（将覆盖对应项）"))
        }
        if category == nil {
            if includesSearchHistory {
                if searchHistoryCount > 0 {
                    lines.append(String(localized: "搜索历史：\(searchHistoryCount) 条（将替换本机搜索历史）"))
                } else {
                    lines.append(String(localized: "搜索历史：空列表（将清空本机搜索历史）"))
                }
            } else {
                lines.append(String(localized: "搜索历史：未包含（保持本机不变）"))
            }
        } else if category == .readingHistory, includesSearchHistory, searchHistoryCount > 0 {
            lines.append(String(localized: "搜索历史：\(searchHistoryCount) 条（将合并）"))
        }
        return lines.joined(separator: "\n")
    }
}

typealias BackupConstants = BackupSettingFormatLimits

enum MeDestination: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case readerSettings
    case searchSettings
    case bookshelfSettings
    case shelfCustomization
    case comicReaderSettings
    case rssSubscriptions
    case sourceDebugger
    case cacheManagement
    case cloudBackup
    case about
    /// 阅读统计 PR2。
    case readingStats

    var id: String { rawValue }

    var title: String {
        switch self {
        case .readerSettings:
            return String(localized: "文本阅读界面设置")
        case .searchSettings:
            return String(localized: "书本搜索界面设置")
        case .bookshelfSettings:
            return String(localized: "书架界面设置")
        case .shelfCustomization:
            return String(localized: "书架自定义")
        case .comicReaderSettings:
            return String(localized: "漫画阅读界面设置")
        case .rssSubscriptions:
            return String(localized: "RSS 订阅")
        case .sourceDebugger:
            return String(localized: "书源调试器")
        case .cacheManagement:
            return String(localized: "缓存管理")
        case .cloudBackup:
            return String(localized: "备份与同步")
        case .about:
            return String(localized: "关于我们")
        case .readingStats:
            return String(localized: "阅读统计")
        }
    }

    var subtitle: String {
        switch self {
        case .readerSettings:
            return String(localized: "字体、排版、朗读与阅读时状态栏")
        case .searchSettings:
            return String(localized: "搜索历史、热词与过滤方式")
        case .bookshelfSettings:
            return String(localized: "排序、更新策略与启动续读")
        case .shelfCustomization:
            return String(localized: "列表行字段、位置、字体与样式")
        case .comicReaderSettings:
            return String(localized: "预留漫画阅读器设置入口")
        case .rssSubscriptions:
            return String(localized: "RSS/ATOM/RDF 订阅读取与预览")
        case .sourceDebugger:
            return String(localized: "按搜索、详情、目录、正文四步回放书源")
        case .cacheManagement:
            return String(localized: "正文缓存、封面缓存与搜索历史")
        case .cloudBackup:
            return String(localized: "本地备份、iCloud 与 WebDAV")
        case .about:
            return String(localized: "应用说明、数据目录与版本信息")
        case .readingStats:
            return String(localized: "今日/本周时长、连续阅读天数与常读排行")
        }
    }

    var symbolName: String {
        switch self {
        case .readerSettings:
            return "textformat.size"
        case .searchSettings:
            return "magnifyingglass"
        case .bookshelfSettings:
            return "books.vertical"
        case .shelfCustomization:
            return "textformat.size"
        case .comicReaderSettings:
            return "photo.on.rectangle"
        case .rssSubscriptions:
            return "dot.radiowaves.left.and.right"
        case .sourceDebugger:
            return "ladybug"
        case .cacheManagement:
            return "externaldrive.badge.timemachine"
        case .cloudBackup:
            return "icloud"
        case .about:
            return "info.circle"
        case .readingStats:
            return "chart.bar"
        }
    }
}

/// 设置页二级页面（iOS 16.x 根栈 path 驱动时经根路由值注册推入；混用隐藏 NavigationLink 会布局环 / 卡死）。
enum MeExtraRoute: String, Hashable, Codable, Sendable {
    case themeManager, appIconSettings, homeDockSettings, bookshelfBatchExport, ttsConfig, readerInteraction, voicePackManager, configTransfer
}

/// 「缓存管理」里两块图片缓存的统计与清理（漫画页图、正文 imageDecode 结果）。
struct ImageCacheMaintenance: Sendable {
    let comicPipeline: ComicImagePipeline?
    let decodedImages: LegadoDecodedImageStore

    func bytes() async -> (comic: Int64, content: Int64) {
        let comic = await comicPipeline?.diskCacheBytes() ?? 0
        let content = await decodedImages.totalBytes()
        return (Int64(comic), Int64(content))
    }

    func clearComicImages() async {
        await comicPipeline?.removeAllCachedImages()
    }

    func clearContentImages() async {
        await decodedImages.removeAll()
    }
}

struct CacheSummary: Equatable {
    let chapterCacheCount: Int
    let coverCacheCount: Int
    let coverCacheBytes: Int64
    let searchHistoryCount: Int
    var comicImageBytes: Int64 = 0
    var contentImageBytes: Int64 = 0
    var chapterCacheBytes: Int64 = 0
    var speechCacheBytes: Int64 = 0

    static let empty = CacheSummary(
        chapterCacheCount: 0,
        coverCacheCount: 0,
        coverCacheBytes: 0,
        searchHistoryCount: 0
    )

    var totalCacheCount: Int {
        chapterCacheCount + coverCacheCount
    }
}

struct LibrarySummary: Equatable {
    let sourceCount: Int
    let bookshelfCount: Int
    let readingHistoryCount: Int

    static let empty = LibrarySummary(sourceCount: 0, bookshelfCount: 0, readingHistoryCount: 0)
}

enum BackupRestoreMergeStrategy: String, CaseIterable, Identifiable {
    case keepNewer
    case remoteWins
    case localWins

    var id: String { rawValue }

    var title: String {
        switch self {
        case .keepNewer:
            return String(localized: "保留较新")
        case .remoteWins:
            return String(localized: "云端覆盖")
        case .localWins:
            return String(localized: "本地优先")
        }
    }
}

enum WebDAVRestoreRecordDecision: String, CaseIterable, Identifiable {
    case useGlobal
    case useRemote
    case keepLocal
    case skip

    var id: String { rawValue }

    var title: String {
        switch self {
        case .useGlobal: return String(localized: "跟随全局")
        case .useRemote: return String(localized: "用云端")
        case .keepLocal: return String(localized: "保留本地")
        case .skip: return String(localized: "跳过")
        }
    }
}

struct WebDAVRestorePreview: Equatable {
    let file: WebDAVBackupRemoteFile
    let sourceCount: Int
    let remoteProgressCount: Int
    let localNewerCount: Int
    let remoteNewerCount: Int
    let onlyRemoteCount: Int
    let sameOrOlderRemoteCount: Int
    let conflictDetails: [WebDAVRestoreConflictDetail]

    var conflictSummary: String {
        String(localized: "书源 \(sourceCount) 个，书架 \(remoteProgressCount) 条；云端较新 \(remoteNewerCount)，本地较新 \(localNewerCount)，云端新增 \(onlyRemoteCount)。")
    }
}

struct WebDAVRestoreConflictDetail: Equatable, Identifiable {
    enum RecordKind: String, Equatable {
        case source
        case bookshelf
        case readingHistory

        var title: String {
            switch self {
            case .source: return String(localized: "书源")
            case .bookshelf: return String(localized: "书架")
            case .readingHistory: return String(localized: "阅读足迹")
            }
        }
    }

    static func recordKey(kind: RecordKind, recordID: String) -> String {
        "\(kind.rawValue)::\(recordID)"
    }

    enum Kind: String, Equatable {
        case localNewer
        case remoteNewer
        case onlyRemote
        case same

        var title: String {
            switch self {
            case .localNewer: return String(localized: "本地较新")
            case .remoteNewer: return String(localized: "云端较新")
            case .onlyRemote: return String(localized: "云端新增")
            case .same: return String(localized: "相同或旧")
            }
        }
    }

    let id: String
    let recordID: String
    let recordKind: RecordKind
    let title: String
    let author: String
    let localUpdatedAt: Date?
    let remoteUpdatedAt: Date
    let kind: Kind

    init(
        recordID: String,
        recordKind: RecordKind,
        title: String,
        author: String = "",
        localUpdatedAt: Date?,
        remoteUpdatedAt: Date,
        kind: Kind
    ) {
        self.id = Self.recordKey(kind: recordKind, recordID: recordID)
        self.recordID = recordID
        self.recordKind = recordKind
        self.title = title
        self.author = author
        self.localUpdatedAt = localUpdatedAt
        self.remoteUpdatedAt = remoteUpdatedAt
        self.kind = kind
    }
}

struct WebDAVRestorePreviewSession: Identifiable, Equatable {
    let id: UUID
    let file: WebDAVBackupRemoteFile
    let credentialScopeKey: String
    let payloadSHA256: String
    let validatedPackage: BackupPackage
    let preview: WebDAVRestorePreview
    var strategy: BackupRestoreMergeStrategy
    var recordDecisions: [String: WebDAVRestoreRecordDecision]

    init(
        id: UUID = UUID(),
        file: WebDAVBackupRemoteFile,
        credentialScopeKey: String,
        payloadSHA256: String,
        validatedPackage: BackupPackage,
        preview: WebDAVRestorePreview,
        strategy: BackupRestoreMergeStrategy,
        recordDecisions: [String: WebDAVRestoreRecordDecision] = [:]
    ) {
        self.id = id
        self.file = file
        self.credentialScopeKey = credentialScopeKey
        self.payloadSHA256 = payloadSHA256
        self.validatedPackage = validatedPackage
        self.preview = preview
        self.strategy = strategy
        self.recordDecisions = recordDecisions
    }

    static func == (lhs: WebDAVRestorePreviewSession, rhs: WebDAVRestorePreviewSession) -> Bool {
        lhs.id == rhs.id
            && lhs.file == rhs.file
            && lhs.credentialScopeKey == rhs.credentialScopeKey
            && lhs.payloadSHA256 == rhs.payloadSHA256
            && lhs.preview == rhs.preview
            && lhs.strategy == rhs.strategy
            && lhs.recordDecisions == rhs.recordDecisions
    }
}

enum WebDAVRetryKind: String, Codable, CaseIterable {
    case upload
    case list
    case preview
    case restore
    case delete

    var title: String {
        switch self {
        case .upload: return String(localized: "上传备份")
        case .list: return String(localized: "读取列表")
        case .preview: return String(localized: "预览备份")
        case .restore: return String(localized: "恢复备份")
        case .delete: return String(localized: "删除远端")
        }
    }
}

struct WebDAVRetryItem: Codable, Hashable, Identifiable {
    let id: String
    let kind: WebDAVRetryKind
    let file: WebDAVBackupRemoteFile?
    let message: String
    let createdAt: Date

    init(kind: WebDAVRetryKind, file: WebDAVBackupRemoteFile? = nil, message: String) {
        self.id = UUID().uuidString
        self.kind = kind
        self.file = file
        self.message = message
        self.createdAt = Date()
    }
}

struct WebDAVSyncHistoryEntry: Codable, Hashable, Identifiable {
    let id: String
    let date: Date
    let operation: WebDAVRetryKind
    let success: Bool
    let message: String
    let fileName: String?

    init(operation: WebDAVRetryKind, success: Bool, message: String, fileName: String? = nil) {
        self.id = UUID().uuidString
        self.date = Date()
        self.operation = operation
        self.success = success
        self.message = message
        self.fileName = fileName
    }
}

struct BookshelfBatchExportItem: Hashable, Identifiable {
    let id: String
    let title: String
    let author: String
    let chapterTitle: String
    let updatedAt: Date
}

struct BookshelfBatchExportFailure: Hashable, Identifiable {
    let id: String
    let title: String
    let message: String
}

struct BookshelfBatchExportProgress: Equatable {
    let current: Int
    let total: Int
    let title: String
    let isCancelling: Bool

    static let idle = BookshelfBatchExportProgress(current: 0, total: 0, title: "", isCancelling: false)

    var fraction: Double {
        guard total > 0 else { return 0 }
        return Double(current) / Double(total)
    }
}

@MainActor
final class MeViewModel: ObservableObject {
    @Published private(set) var cacheSummary: CacheSummary = .empty
    @Published private(set) var librarySummary: LibrarySummary = .empty
    @Published private(set) var lastBackupAt: Date?
    @Published private(set) var isLoading = false
    @Published private(set) var isClearing = false
    @Published private(set) var isSyncingBackup = false
    @Published private(set) var isRefreshingWebDAV = false
    @Published private(set) var isCommittingWebDAVRestore = false
    @Published private(set) var webDAVRemoteFiles: [WebDAVBackupRemoteFile] = []
    @Published private(set) var webDAVHasVerifiedConnection = false
    @Published private(set) var webDAVRestoreSession: WebDAVRestorePreviewSession?
    @Published private(set) var webDAVSyncHistory: [WebDAVSyncHistoryEntry] = []
    @Published private(set) var webDAVRetryQueue: [WebDAVRetryItem] = []
    private var webDAVListGeneration: UInt64 = 0
    private var webDAVPreviewGeneration: UInt64 = 0
    private var webDAVVerifiedScopeKey: String?
    private var isRefreshingWebDAVList = false
    private var isPreviewingWebDAV = false

    @Published private(set) var bookshelfExportItems: [BookshelfBatchExportItem] = []
    @Published private(set) var selectedBookshelfExportIDs: Set<String> = []
    @Published private(set) var bookshelfBatchExportProgress: BookshelfBatchExportProgress = .idle
    @Published private(set) var bookshelfBatchExportFailures: [BookshelfBatchExportFailure] = []
    @Published var actionMessage: String?

    let primaryDestinations: [MeDestination] = [
        .readerSettings,
        .searchSettings,
        .bookshelfSettings,
        .comicReaderSettings,
        .rssSubscriptions,
        .sourceDebugger
    ]

    let secondaryDestinations: [MeDestination] = [
        .cacheManagement,
        .cloudBackup,
        .about
    ]

    private let sourceRepository: SQLiteSourceRepository
    private let cacheRepository: SQLiteCacheRepository
    private let progressRepository: SQLiteProgressRepository
    private let coverStore: CoverStore
    private let fetchSearchHistoryUseCase: FetchSearchHistoryUseCase
    private let saveSearchHistoryUseCase: SaveSearchHistoryUseCase
    private let fetchBookDetailUseCase: FetchBookDetailUseCase
    private let fetchChapterListUseCase: FetchChapterListUseCase
    private let fetchChapterContentUseCase: FetchChapterContentUseCase
    private let userDefaults: UserDefaults
    /// Set by factories with container access; backup/restore outcomes land
    /// in diagnostic exports when present.
    private let appLogger: AppLogger?
    private let bookDataStore: BackupBookDataStore?
    private let imageCaches: ImageCacheMaintenance?
    private let speechCache: TTSAudioCache
    private let premiumGate: PremiumGate?
    private let appearanceLibrary: ReaderAppearanceLibrary?
    private let webDAVOperations: WebDAVOperations
    private let now: () -> Date
    private var shouldCancelBookshelfBatchExport = false
    private var bookshelfExportBookTask: Task<ReaderExportDocument, Error>?
    private var webDAVTargetObservers: [NSObjectProtocol] = []

    deinit {
        webDAVTargetObservers.forEach(NotificationCenter.default.removeObserver)
    }

    init(
        sourceRepository: SQLiteSourceRepository,
        cacheRepository: SQLiteCacheRepository,
        progressRepository: SQLiteProgressRepository,
        coverStore: CoverStore,
        fetchSearchHistoryUseCase: FetchSearchHistoryUseCase,
        saveSearchHistoryUseCase: SaveSearchHistoryUseCase,
        fetchBookDetailUseCase: FetchBookDetailUseCase,
        fetchChapterListUseCase: FetchChapterListUseCase,
        fetchChapterContentUseCase: FetchChapterContentUseCase,
        userDefaults: UserDefaults = .standard,
        appLogger: AppLogger? = nil,
        bookDataStore: BackupBookDataStore? = nil,
        imageCaches: ImageCacheMaintenance? = nil,
        premiumGate: PremiumGate? = nil,
        speechCache: TTSAudioCache = .shared,
        appearanceLibrary: ReaderAppearanceLibrary? = nil,
        webDAVOperations: WebDAVOperations = .live,
        now: @escaping () -> Date = Date.init
    ) {
        self.sourceRepository = sourceRepository
        self.cacheRepository = cacheRepository
        self.progressRepository = progressRepository
        self.coverStore = coverStore
        self.fetchSearchHistoryUseCase = fetchSearchHistoryUseCase
        self.saveSearchHistoryUseCase = saveSearchHistoryUseCase
        self.fetchBookDetailUseCase = fetchBookDetailUseCase
        self.fetchChapterListUseCase = fetchChapterListUseCase
        self.fetchChapterContentUseCase = fetchChapterContentUseCase
        self.userDefaults = userDefaults
        self.appLogger = appLogger
        self.bookDataStore = bookDataStore
        self.imageCaches = imageCaches
        self.premiumGate = premiumGate
        self.speechCache = speechCache
        self.appearanceLibrary = appearanceLibrary
        self.webDAVOperations = webDAVOperations
        self.now = now
        let targetObserver = NotificationCenter.default.addObserver(
            forName: .webDAVConnectionTargetDidChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let changedDefaults = note.userInfo?["defaults"] as? UserDefaults
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard changedDefaults == nil || changedDefaults === self.userDefaults else { return }
                let ep = self.userDefaults.string(forKey: "webdav.endpoint") ?? ""
                let user = self.userDefaults.string(forKey: "webdav.username") ?? ""
                if !self.isVerifiedScopeMatching(endpoint: ep, username: user) {
                    self.clearWebDAVRemoteState()
                }
            }
        }
        let importObserver = NotificationCenter.default.addObserver(
            forName: .appConfigurationDidImport,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let changedDefaults = note.userInfo?[ConfigTransferService.defaultsUserInfoKey] as? UserDefaults
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard changedDefaults == nil || changedDefaults === self.userDefaults else { return }
                let ep = self.userDefaults.string(forKey: "webdav.endpoint") ?? ""
                let user = self.userDefaults.string(forKey: "webdav.username") ?? ""
                if !self.isVerifiedScopeMatching(endpoint: ep, username: user) {
                    self.clearWebDAVRemoteState()
                }
            }
        }
        let resetObserver = NotificationCenter.default.addObserver(
            forName: .appConfigurationDidReset,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let changedDefaults = note.userInfo?[ConfigTransferService.defaultsUserInfoKey] as? UserDefaults
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard changedDefaults == nil || changedDefaults === self.userDefaults else { return }
                self.clearWebDAVRemoteState()
            }
        }
        webDAVTargetObservers = [targetObserver, importObserver, resetObserver]
    }

    func loadSummary() async {
        isLoading = true
        defer { isLoading = false }

        async let sourceList = sourceRepository.fetchSummaries()
        async let bookshelfCount = progressRepository.countBookshelf()
        async let allProgressEntries = progressRepository.fetchAll(limit: 10_000)
        async let chapterCacheCount = cacheRepository.count()
        async let chapterCacheBytes = cacheRepository.contentBytes()
        async let coverCacheCount = coverStore.cacheFileCount()
        async let coverCacheBytes = coverStore.cacheSizeInBytes()
        async let imageCacheBytes = imageCaches?.bytes() ?? (comic: 0, content: 0)
        async let speechCacheBytes = speechCache.currentDiskUsageBytes()

        do {
            let searchHistoryCount = fetchSearchHistoryUseCase.execute().count
            let sources = try await sourceList
            let bookshelfCountValue = try await bookshelfCount
            let allProgressEntriesValue = try await allProgressEntries
            let chapterCacheCountValue = try await chapterCacheCount
            let chapterCacheBytesValue = (try? await chapterCacheBytes) ?? 0
            let coverCacheCountValue = await coverCacheCount
            let coverCacheBytesValue = await coverCacheBytes
            let imageCacheBytesValue = await imageCacheBytes
            lastBackupAt = userDefaults.object(forKey: BackupConstants.lastBackupAtKey) as? Date
            loadWebDAVSyncState()

            librarySummary = LibrarySummary(
                sourceCount: sources.count,
                bookshelfCount: bookshelfCountValue,
                readingHistoryCount: allProgressEntriesValue.filter { !$0.isInBookshelf }.count
            )
            cacheSummary = CacheSummary(
                chapterCacheCount: chapterCacheCountValue,
                coverCacheCount: coverCacheCountValue,
                coverCacheBytes: coverCacheBytesValue,
                searchHistoryCount: searchHistoryCount,
                comicImageBytes: imageCacheBytesValue.comic,
                contentImageBytes: imageCacheBytesValue.content,
                chapterCacheBytes: chapterCacheBytesValue,
                speechCacheBytes: await speechCacheBytes
            )
        } catch {
            actionMessage = String(localized: "统计信息刷新失败：\(error.localizedDescription)")
        }
    }

    func clearChapterCache() async {
        await runClearingTask(successMessage: String(localized: "已清理正文缓存")) { [self] in
            try await self.cacheRepository.clear()
            // 缓存正文引用这些解码图片，随正文一起清。
            await self.imageCaches?.clearContentImages()
        }
    }

    func clearComicImageCache() async {
        await runClearingTask(successMessage: String(localized: "已清理漫画图片缓存")) { [self] in
            await self.imageCaches?.clearComicImages()
        }
    }

    func clearCoverCache() async {
        await runClearingTask(successMessage: String(localized: "已清理封面缓存")) { [self] in
            try await self.coverStore.clearCache()
        }
    }

    func clearSpeechCache() async {
        await runClearingTask(successMessage: String(localized: "已清理朗读音频缓存")) { [self] in
            self.speechCache.clearAll(preservingPlayback: true)
        }
    }

    func clearSearchHistory() async {
        isClearing = true
        saveSearchHistoryUseCase.clear()
        cacheSummary = CacheSummary(
            chapterCacheCount: cacheSummary.chapterCacheCount,
            coverCacheCount: cacheSummary.coverCacheCount,
            coverCacheBytes: cacheSummary.coverCacheBytes,
            searchHistoryCount: 0,
            comicImageBytes: cacheSummary.comicImageBytes,
            contentImageBytes: cacheSummary.contentImageBytes,
            chapterCacheBytes: cacheSummary.chapterCacheBytes,
            speechCacheBytes: cacheSummary.speechCacheBytes
        )
        isClearing = false
        actionMessage = String(localized: "已清理搜索历史")
    }

    func clearAllCache() async {
        await runClearingTask(successMessage: String(localized: "缓存已全部清理")) { [self] in
            try await self.cacheRepository.clear()
            try await self.coverStore.clearCache()
            await self.imageCaches?.clearContentImages()
            await self.imageCaches?.clearComicImages()
            self.speechCache.clearAll(preservingPlayback: true)
            self.saveSearchHistoryUseCase.clear()
        }
    }

    func exportBackupData(
        category: BackupContentCategory? = nil, localBooks: [LocalBook] = [], forICloud: Bool = false
    ) async throws -> BackupExportArtifact {
        try await PremiumBackupAccess.requireExport(using: premiumGate)
        guard !isSyncingBackup else {
            throw ReaderError.storageFailure(String(localized: "备份任务正在处理中，请稍后再试。"))
        }
        isSyncingBackup = true
        defer { isSyncingBackup = false }

        let allSources = try await sourceRepository.fetchAll()
        let rawProgressEntries = try await progressRepository.fetchAll(limit: 10_000)
        let sources = category == nil || category == .sources ? allSources : []
        let progressEntries: [ReadingProgressEntry]
        switch category {
        case .some(.bookshelf):
            progressEntries = BackupPackage.exportableProgressEntries(rawProgressEntries)
        case .some(.readingHistory):
            progressEntries = BackupPackage.exportableReadingHistoryEntries(rawProgressEntries)
        case .some(.sources):
            // 站点备份只含书源：带上书架记录既泄露阅读记录，也过不了自己的恢复校验。
            progressEntries = []
        case .none:
            progressEntries = BackupPackage.exportableProgressEntries(rawProgressEntries)
        }
        let searchHistory = category == nil || category == .readingHistory
            ? fetchSearchHistoryUseCase.execute().map(\.keyword)
            : []
        let settings = category == nil
            ? try Self.collectBackupSettings(userDefaults: userDefaults, appearanceLibrary: appearanceLibrary)
            : []
        // 只有全量和书架备份带书籍资料；阅读足迹与站点备份不带。
        let bookData: BackupBookData?
        if let bookDataStore, category == nil || category == .bookshelf {
            let exported = try await bookDataStore.export(bookIDs: progressEntries.map(\.bookID))
            bookData = exported.isEmpty ? nil : exported
        } else {
            bookData = nil
        }

        let localNotes: [BookAnnotationEntry]
        let localBookmarks: [BookmarkEntry]
        if category == nil, let bookDataStore {
            let ids = localBooks.filter { $0.pendingArchiveRestore != true }.map { LocalBookReadAloudSource.bookID(for: $0) }
            let localExported = try await bookDataStore.export(bookIDs: ids)
            localNotes = localExported.annotations
            localBookmarks = localExported.bookmarks
        } else {
            localNotes = []
            localBookmarks = []
        }

        let package = BackupPackage(
            version: BackupConstants.version,
            exportedAt: Date(),
            category: category,
            sources: sources,
            readingProgress: progressEntries,
            searchHistory: searchHistory,
            settings: settings,
            bookData: bookData,
            localBookAnnotations: localNotes.isEmpty ? nil : localNotes,
            localBookBookmarks: localBookmarks.isEmpty ? nil : localBookmarks
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = forICloud ? [.sortedKeys] : [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        let formatter = DateFormatter()
        formatter.dateFormat = BackupConstants.dateFormat
        formatter.locale = Locale(identifier: "en_US_POSIX")

        let encodedData = try encoder.encode(package)
        let maximumBytes = forICloud ? ICloudBackupPackage.maximumDataBytes : BackupConstants.maxDataBytes
        guard encodedData.count <= maximumBytes else {
            let limit = maximumBytes / (1024 * 1024)
            throw ReaderError.storageFailure(String(localized: "备份数据超过 \(limit) MB。"))
        }

        let categoryPrefix = category.map { "-\($0.fileNameComponent)" } ?? ""
        try await PremiumBackupAccess.requireExport(using: premiumGate)
        return BackupExportArtifact(
            data: encodedData,
            suggestedFilename: "mtsk\(categoryPrefix)-backup-\(formatter.string(from: package.exportedAt)).mtskbackup",
            isEmptyForAutomaticICloudBackup: sources.isEmpty && progressEntries.isEmpty && localNotes.isEmpty && localBookmarks.isEmpty
        )
    }

    func markBackupExported() {
        let now = Date()
        userDefaults.set(now, forKey: BackupConstants.lastBackupAtKey)
        lastBackupAt = now
        actionMessage = String(localized: "备份文件已导出，可保存到 iCloud Drive 或本地文件夹。")
    }

    func exportBookshelfIndexData() async throws -> BackupExportArtifact {
        try await PremiumBackupAccess.requireExport(using: premiumGate)
        let entries = try await progressRepository.fetchBookshelf(limit: 10_000)
            .sorted { $0.updatedAt > $1.updatedAt }
        var lines = [String(localized: "书架导出"), String(localized: "生成时间：\(Date().formatted(date: .abbreviated, time: .shortened))"), ""]
        for (index, entry) in entries.enumerated() {
            lines.append("\(index + 1). \(entry.bookTitle)")
            let author = entry.author.trimmingCharacters(in: .whitespacesAndNewlines)
            if !author.isEmpty {
                lines.append(String(localized: "作者：\(author)"))
            }
            lines.append(String(localized: "当前章节：\(entry.chapterTitle)"))
            lines.append(String(localized: "章节地址：\(entry.chapterURL)"))
            lines.append(String(localized: "书籍ID：\(entry.bookID)"))
            lines.append(String(localized: "更新时间：\(entry.updatedAt.formatted(date: .abbreviated, time: .shortened))"))
            lines.append("")
        }
        let formatter = DateFormatter()
        formatter.dateFormat = BackupConstants.dateFormat
        formatter.locale = Locale(identifier: "en_US_POSIX")
        try await PremiumBackupAccess.requireExport(using: premiumGate)
        return BackupExportArtifact(
            data: Data(lines.joined(separator: "\n").utf8),
            suggestedFilename: "mtsk-bookshelf-\(formatter.string(from: Date())).txt"
        )
    }

    func loadBookshelfExportItems() async {
        do {
            let entries = try await progressRepository.fetchBookshelf(limit: 10_000)
                .sorted { $0.updatedAt > $1.updatedAt }
            bookshelfExportItems = entries.map {
                BookshelfBatchExportItem(
                    id: $0.bookID,
                    title: $0.bookTitle,
                    author: $0.author,
                    chapterTitle: $0.chapterTitle,
                    updatedAt: $0.updatedAt
                )
            }
            selectedBookshelfExportIDs = Set(bookshelfExportItems.map(\.id))
        } catch {
            actionMessage = String(localized: "读取书架导出列表失败：\(error.localizedDescription)")
        }
    }

    func setBookshelfExportSelection(bookID: String, selected: Bool) {
        if selected {
            selectedBookshelfExportIDs.insert(bookID)
        } else {
            selectedBookshelfExportIDs.remove(bookID)
        }
    }

    func selectAllBookshelfExportItems() {
        selectedBookshelfExportIDs = Set(bookshelfExportItems.map(\.id))
    }

    func clearBookshelfExportSelection() {
        selectedBookshelfExportIDs.removeAll()
    }

    func selectFailedBookshelfExportItems() {
        selectedBookshelfExportIDs = Set(bookshelfBatchExportFailures.map(\.id))
    }

    func cancelBookshelfBatchExport() {
        shouldCancelBookshelfBatchExport = true
        bookshelfExportBookTask?.cancel()
        bookshelfBatchExportProgress = BookshelfBatchExportProgress(
            current: bookshelfBatchExportProgress.current,
            total: bookshelfBatchExportProgress.total,
            title: bookshelfBatchExportProgress.title,
            isCancelling: true
        )
    }

    func exportBookshelfArchiveData(format: ReaderExportFormat) async throws -> BackupExportArtifact {
        try await PremiumBackupAccess.requireExport(using: premiumGate)
        guard !isSyncingBackup else {
            throw ReaderError.storageFailure(String(localized: "导出任务正在处理中，请稍后再试。"))
        }
        isSyncingBackup = true
        shouldCancelBookshelfBatchExport = false
        bookshelfBatchExportFailures = []
        defer {
            bookshelfExportBookTask?.cancel()
            bookshelfExportBookTask = nil
            isSyncingBackup = false
            shouldCancelBookshelfBatchExport = false
            bookshelfBatchExportProgress = .idle
        }

        let allEntries = try await progressRepository.fetchBookshelf(limit: 10_000)
            .sorted { $0.updatedAt > $1.updatedAt }
        let selectedIDs = selectedBookshelfExportIDs
        let entries = selectedIDs.isEmpty ? allEntries : allEntries.filter { selectedIDs.contains($0.bookID) }
        guard !entries.isEmpty else {
            throw ReaderError.storageFailure(String(localized: "请至少选择一本书。"))
        }
        var exportedBooks: [BookExportArchiveEntry] = []
        var failures: [BookshelfBatchExportFailure] = []
        for (index, entry) in entries.enumerated() {
            if shouldCancelBookshelfBatchExport {
                break
            }
            bookshelfBatchExportProgress = BookshelfBatchExportProgress(
                current: index,
                total: entries.count,
                title: entry.bookTitle,
                isCancelling: false
            )
            let bookTask = Task { try await self.exportBook(entry: entry, format: format) }
            bookshelfExportBookTask = bookTask
            defer { bookshelfExportBookTask = nil }
            do {
                let document = try await withTaskCancellationHandler {
                    try await bookTask.value
                } onCancel: {
                    bookTask.cancel()
                }
                exportedBooks.append(
                    BookExportArchiveEntry(
                        filename: document.suggestedFilename,
                        data: document.data
                    )
                )
            } catch is CancellationError {
                if Task.isCancelled { throw CancellationError() }
                break
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if shouldCancelBookshelfBatchExport { break }
                failures.append(
                    BookshelfBatchExportFailure(
                        id: entry.bookID,
                        title: entry.bookTitle,
                        message: error.localizedDescription
                    )
                )
            }
        }
        bookshelfBatchExportFailures = failures
        try Task.checkCancellation()
        guard !exportedBooks.isEmpty else {
            if shouldCancelBookshelfBatchExport {
                throw CancellationError()
            }
            throw ReaderError.storageFailure(String(localized: "没有成功导出的书籍。"))
        }
        bookshelfBatchExportProgress = BookshelfBatchExportProgress(
            current: entries.count,
            total: entries.count,
            title: "",
            isCancelling: shouldCancelBookshelfBatchExport
        )
        let formatter = DateFormatter()
        formatter.dateFormat = BackupConstants.dateFormat
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let artifact = BookExportService.makeArchive(
            entries: exportedBooks,
            suggestedFilename: "mtsk-bookshelf-\(format.fileExtension)-\(formatter.string(from: Date())).zip"
        )
        let cancelSuffix = shouldCancelBookshelfBatchExport ? String(localized: "，已取消未完成的导出") : ""
        actionMessage = failures.isEmpty
            ? String(localized: "批量导出完成：成功 \(exportedBooks.count) 本\(cancelSuffix)。")
            : String(localized: "批量导出完成：成功 \(exportedBooks.count) 本，失败 \(failures.count) 本\(cancelSuffix)。")
        try await PremiumBackupAccess.requireExport(using: premiumGate)
        return BackupExportArtifact(data: artifact.data, suggestedFilename: artifact.suggestedFilename)
    }

    private func logBackup(_ message: String, level: LogLevel = .info) {
        appLogger?.log(message, category: .backup, level: level)
    }

    /// Endpoint host only — never username/password.
    private static func backupHost(of configuration: WebDAVBackupConfiguration) -> String {
        URL(string: configuration.endpoint)?.host ?? "unknown-host"
    }

    struct WebDAVOperations {
        var upload: (Data, String, WebDAVBackupConfiguration) async throws -> WebDAVBackupUploadResult
        var listBackups: (WebDAVBackupConfiguration) async throws -> [WebDAVBackupRemoteFile]
        var delete: (WebDAVBackupRemoteFile, WebDAVBackupConfiguration) async throws -> Void
        var download: (WebDAVBackupRemoteFile, WebDAVBackupConfiguration) async throws -> Data = { file, configuration in
            try await WebDAVBackupClient().download(file: file, configuration: configuration)
        }

        static var live: WebDAVOperations {
            WebDAVOperations(
                upload: { data, filename, configuration in
                    try await WebDAVBackupClient().upload(
                        data: data,
                        suggestedFilename: filename,
                        configuration: configuration
                    )
                },
                listBackups: { configuration in
                    try await WebDAVBackupClient().listBackups(configuration: configuration)
                },
                delete: { file, configuration in
                    try await WebDAVBackupClient().delete(file: file, configuration: configuration)
                },
                download: { file, configuration in
                    try await WebDAVBackupClient().download(file: file, configuration: configuration)
                }
            )
        }
    }

    enum WebDAVAutoSyncOutcome: Equatable, Sendable {
        case uploaded
        case skipped
        case failed

        var backgroundTaskSucceeded: Bool {
            self != .failed
        }
    }

    @discardableResult
    func uploadBackupToWebDAV(configuration: WebDAVBackupConfiguration) async -> Bool {
        await uploadBackupToWebDAV(configuration: configuration, onUploadSucceeded: nil)
    }

    private func uploadBackupToWebDAV(
        configuration: WebDAVBackupConfiguration,
        onUploadSucceeded: (() -> Void)?
    ) async -> Bool {
        guard !isSyncingBackup else { return false }

        do {
            let artifact = try await exportBackupData()
            let result = try await webDAVOperations.upload(
                artifact.data,
                artifact.suggestedFilename,
                configuration
            )
            markBackupExported()
            onUploadSucceeded?()
            actionMessage = String(localized: "WebDAV 上传完成：\(result.finalURL.lastPathComponent)")
            let pruned = await pruneOldWebDAVBackups(configuration: configuration, keeping: result.finalURL)
            if pruned > 0 {
                actionMessage = (actionMessage ?? "") + String(localized: "，已清理 \(pruned) 份旧备份")
            }
            recordWebDAVHistory(operation: .upload, success: true, message: actionMessage ?? String(localized: "上传完成"), fileName: result.finalURL.lastPathComponent)
            logBackup("backup upload ok: host=\(Self.backupHost(of: configuration)) file=\(result.finalURL.lastPathComponent) size=\(artifact.data.count) status=\(result.statusCode)")
            return true
        } catch {
            actionMessage = String(localized: "WebDAV 上传失败：\(error.localizedDescription)")
            recordWebDAVHistory(operation: .upload, success: false, message: actionMessage ?? error.localizedDescription, retry: WebDAVRetryItem(kind: .upload, message: error.localizedDescription))
            logBackup("backup upload failed: host=\(Self.backupHost(of: configuration)) error=\(error.localizedDescription)", level: .error)
            return false
        }
    }

    /// 本机为空时是否跳过自动上传：云端已有备份（或列不出来、无法判断）就跳过；
    /// 云端确实一份都没有时照常上传，第一次配置的空设备也能建立起备份。
    static func shouldSkipAutoUploadOfEmptyData(remoteFiles: [WebDAVBackupRemoteFile]?) -> Bool {
        guard let remoteFiles else { return true }
        // 与云端列表同一套识别：.mtskbackup、.json 和 backup*/mtsk-backup* 都算已有备份。
        return remoteFiles.contains(where: \.isLikelyBackup)
    }

    private func isLocalBackupDataEmpty() async -> Bool {
        do {
            let sourceCount = try await sourceRepository.fetchSummaries().count
            let progressCount = try await progressRepository.count()
            return sourceCount == 0 && progressCount == 0
        } catch {
            // 读不出本地数据时同样不该自动覆盖云端。
            return true
        }
    }

    static func isAutoUploadedBackupName(_ name: String) -> Bool {
        let lowered = name.lowercased()
        guard lowered.hasPrefix("mtsk-backup-"), lowered.hasSuffix(".mtskbackup") else { return false }
        let stamp = lowered.dropFirst("mtsk-backup-".count).dropLast(".mtskbackup".count)
        return stamp.count == BackupConstants.dateFormat.count && stamp.allSatisfy { $0.isNumber || $0 == "-" || $0 == "_" }
    }

    /// Keeps only the newest `retainCount` app-generated backups. Foreign files
    /// (plain `.json`, other names) are never touched. Failures are non-fatal.
    private func pruneOldWebDAVBackups(configuration: WebDAVBackupConfiguration, keeping latest: URL) async -> Int {
        guard !Task.isCancelled else { return 0 }
        let stored = userDefaults.integer(forKey: BackupConstants.webDAVRetainCountKey)
        let retain = stored > 0 ? stored : BackupConstants.defaultWebDAVRetainCount
        guard let files = try? await webDAVOperations.listBackups(configuration) else { return 0 }
        guard !Task.isCancelled else { return 0 }
        // 只认 App 自动上传的全量备份名（`mtsk-backup-<时间>.mtskbackup`）：同目录里用户自己留的、
        // 或分类导出的 `.mtskbackup` 不算「旧备份」，不会被清掉。
        let owned = files.filter { Self.isAutoUploadedBackupName($0.name) }
        guard owned.count > retain else { return 0 }
        // Without server timestamps the age order is unknowable; skip rather than risk deleting the newest.
        guard owned.allSatisfy({ $0.modifiedAt != nil }) else { return 0 }
        let sorted = owned.sorted { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
        let stale = sorted.dropFirst(retain).filter { $0.url != latest }
        var removed = 0
        for file in stale {
            guard !Task.isCancelled else { break }
            do {
                try await webDAVOperations.delete(file, configuration)
                removed += 1
            } catch {
                if Task.isCancelled { break }
                logBackup("backup prune failed: file=\(file.name) error=\(error.localizedDescription)", level: .error)
            }
        }
        if removed > 0 {
            webDAVRemoteFiles.removeAll { remote in stale.contains { $0.id == remote.id } }
        }
        return removed
    }

    private func exportBook(entry: ReadingProgressEntry, format: ReaderExportFormat) async throws -> ReaderExportDocument {
        let sourceID = entry.locator?.sourceID.nonEmpty ?? entry.bookID.components(separatedBy: "::").first ?? ""
        let detailURL = detailURL(for: entry)
        guard !sourceID.isEmpty, !detailURL.isEmpty else {
            throw ReaderError.storageFailure(String(localized: "缺少书籍来源或详情地址。"))
        }
        let (detail, _) = try await fetchBookDetailUseCase.execute(
            sourceID: sourceID,
            detailURL: detailURL,
            book: [
                "name": entry.bookTitle,
                "author": entry.author,
                "bookUrl": detailURL
            ]
        )
        let chapterListURL = detail.chapterListUrl?.nonEmpty ?? detail.url?.nonEmpty ?? detailURL
        let context = BookExportPreparation.bookContext(
            title: detail.displayTitle, author: detail.author ?? entry.author,
            bookURL: detail.url?.nonEmpty ?? detailURL, tocURL: chapterListURL,
            coverURL: detail.cover ?? entry.coverURL
        )
        try BookExportPreparation.checkCancellation { shouldCancelBookshelfBatchExport }
        let (chapters, _) = try await fetchChapterListUseCase.execute(
            sourceID: sourceID,
            chapterListURL: chapterListURL,
            forceRefresh: false,
            bookContext: context
        )
        let requests = BookExportPreparation.requests(chapters: chapters) { _ in context }
        let exportChapters = try await BookExportPreparation.loadChapters(
            requests: requests, isCancelled: { self.shouldCancelBookshelfBatchExport }
        ) { request in
            try await self.fetchChapterContentUseCase.execute(
                sourceID: request.chapter.sourceID,
                chapterURL: request.chapter.url,
                nextChapterURL: request.nextChapterURL,
                chapterTitle: request.chapter.title,
                bookContext: request.bookContext,
                chapterVariables: request.chapter.ruleVariables,
                prepareDisplayRichText: false
            ).0
        }
        let cover = await fetchCoverData(urlString: detail.cover ?? entry.coverURL)
        try BookExportPreparation.checkCancellation { shouldCancelBookshelfBatchExport }
        return BookExportService.makeDocument(
            format: format,
            bookTitle: detail.displayTitle,
            author: detail.author ?? entry.author,
            chapters: exportChapters,
            coverData: cover?.data,
            coverMediaType: cover?.mimeType
        )
    }

    private func detailURL(for entry: ReadingProgressEntry) -> String {
        if let detail = entry.locator?.bookID.components(separatedBy: "::").dropFirst().joined(separator: "::").nonEmpty {
            return detail
        }
        let parts = entry.bookID.components(separatedBy: "::")
        if parts.count >= 2 {
            return parts.dropFirst().joined(separator: "::")
        }
        return entry.chapterURL
    }

    private func fetchCoverData(urlString: String?) async -> (data: Data, mimeType: String)? {
        guard let raw = urlString?.nonEmpty,
              let url = URL(string: raw) else { return nil }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard !data.isEmpty, let response = response as? HTTPURLResponse,
                  (200...299).contains(response.statusCode) else { return nil }
            return (data, response.mimeType ?? "image/jpeg")
        } catch {
            return nil
        }
    }

    static func credentialScopeKey(for configuration: WebDAVBackupConfiguration) -> String {
        WebDAVConnectionChangeGuard.normalizedScopeKey(
            endpoint: configuration.endpoint,
            username: configuration.username
        )
    }

    private func updateWebDAVRefreshingFlag() {
        isRefreshingWebDAV = isRefreshingWebDAVList || isPreviewingWebDAV
    }

    private static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func progressRecordKind(
        for entry: ReadingProgressEntry,
        packageCategory: BackupContentCategory?
    ) -> WebDAVRestoreConflictDetail.RecordKind {
        if packageCategory == .readingHistory {
            return .readingHistory
        }
        if packageCategory == nil && !entry.isInBookshelf {
            return .readingHistory
        }
        return .bookshelf
    }

    func isVerifiedScopeMatching(endpoint: String, username: String) -> Bool {
        guard webDAVHasVerifiedConnection, let verified = webDAVVerifiedScopeKey else { return false }
        return verified == WebDAVConnectionChangeGuard.normalizedScopeKey(endpoint: endpoint, username: username)
    }

    struct WebDAVVerifiedDraftResult: Sendable {
        let configuration: WebDAVBackupConfiguration
        let scopeKey: String
        let files: [WebDAVBackupRemoteFile]
    }

    /// 独立验证草稿连接，绝不污染当前正式连接的远端列表、验证标志、历史记录或重试队列。
    func verifyWebDAVDraft(configuration: WebDAVBackupConfiguration) async -> Result<WebDAVVerifiedDraftResult, Error> {
        do {
            let files = try await webDAVOperations.listBackups(configuration)
            try Task.checkCancellation()
            return .success(WebDAVVerifiedDraftResult(
                configuration: configuration,
                scopeKey: Self.credentialScopeKey(for: configuration),
                files: files
            ))
        } catch {
            return .failure(error)
        }
    }

    /// 原子发布已通过验证的新 WebDAV 连接列表与作用域状态。
    func publishVerifiedWebDAVConnection(_ result: WebDAVVerifiedDraftResult) {
        webDAVListGeneration &+= 1
        webDAVPreviewGeneration &+= 1
        webDAVRemoteFiles = result.files
        webDAVHasVerifiedConnection = true
        webDAVVerifiedScopeKey = result.scopeKey
        webDAVRestoreSession = nil
        isRefreshingWebDAVList = false
        isPreviewingWebDAV = false
        updateWebDAVRefreshingFlag()
        actionMessage = result.files.isEmpty
            ? String(localized: "WebDAV 目录里没有备份文件。")
            : String(localized: "已读取 \(result.files.count) 个云端备份。")
        recordWebDAVHistory(
            operation: .list,
            success: true,
            message: actionMessage ?? String(localized: "列表读取完成")
        )
        logBackup("backup draft verified: host=\(Self.backupHost(of: result.configuration)) count=\(result.files.count)")
    }

    func clearWebDAVRemoteState() {
        webDAVListGeneration &+= 1
        webDAVPreviewGeneration &+= 1
        webDAVHasVerifiedConnection = false
        webDAVVerifiedScopeKey = nil
        webDAVRemoteFiles = []
        webDAVRestoreSession = nil
        isRefreshingWebDAVList = false
        isPreviewingWebDAV = false
        updateWebDAVRefreshingFlag()
    }

    @discardableResult
    func refreshWebDAVBackups(configuration: WebDAVBackupConfiguration) async -> Bool {
        webDAVListGeneration &+= 1
        let generation = webDAVListGeneration
        let scopeKey = Self.credentialScopeKey(for: configuration)
        isRefreshingWebDAVList = true
        updateWebDAVRefreshingFlag()
        defer {
            if generation == webDAVListGeneration {
                isRefreshingWebDAVList = false
                updateWebDAVRefreshingFlag()
            }
        }

        do {
            let files = try await webDAVOperations.listBackups(configuration)
            guard generation == webDAVListGeneration, !Task.isCancelled else { return false }
            webDAVRemoteFiles = files
            webDAVHasVerifiedConnection = true
            webDAVVerifiedScopeKey = scopeKey
            actionMessage = files.isEmpty
                ? String(localized: "WebDAV 目录里没有备份文件。")
                : String(localized: "已读取 \(files.count) 个云端备份。")
            recordWebDAVHistory(
                operation: .list,
                success: true,
                message: actionMessage ?? String(localized: "列表读取完成")
            )
            logBackup("backup list ok: host=\(Self.backupHost(of: configuration)) count=\(files.count)")
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard generation == webDAVListGeneration, !Task.isCancelled else { return false }
            // 仅当失败的是当前已验证连接或尚未验证过时才复位验证标志。
            if webDAVVerifiedScopeKey == nil || webDAVVerifiedScopeKey == scopeKey {
                webDAVHasVerifiedConnection = false
                webDAVVerifiedScopeKey = nil
            }
            actionMessage = String(localized: "WebDAV 列表读取失败：\(error.localizedDescription)")
            recordWebDAVHistory(
                operation: .list,
                success: false,
                message: actionMessage ?? error.localizedDescription,
                retry: WebDAVRetryItem(kind: .list, message: error.localizedDescription)
            )
            logBackup("backup list failed: host=\(Self.backupHost(of: configuration)) error=\(error.localizedDescription)", level: .error)
            return false
        }
    }

    func previewWebDAVBackup(
        _ file: WebDAVBackupRemoteFile,
        configuration: WebDAVBackupConfiguration,
        initialStrategy: BackupRestoreMergeStrategy = .keepNewer
    ) async {
        webDAVPreviewGeneration &+= 1
        let generation = webDAVPreviewGeneration
        let scopeKey = Self.credentialScopeKey(for: configuration)

        // 切换文件时立即清空旧预览与逐条决定。
        webDAVRestoreSession = nil
        isPreviewingWebDAV = true
        updateWebDAVRefreshingFlag()
        defer {
            if generation == webDAVPreviewGeneration {
                isPreviewingWebDAV = false
                updateWebDAVRefreshingFlag()
            }
        }

        do {
            let data = try await webDAVOperations.download(file, configuration)
            guard generation == webDAVPreviewGeneration, !Task.isCancelled else { return }
            let package = try Self.decodeValidatedBackupPackage(from: data)
            let digest = Self.sha256Hex(of: data)
            let preview = try await makeRestorePreview(file: file, package: package)
            guard generation == webDAVPreviewGeneration, !Task.isCancelled else { return }
            webDAVRestoreSession = WebDAVRestorePreviewSession(
                file: file,
                credentialScopeKey: scopeKey,
                payloadSHA256: digest,
                validatedPackage: package,
                preview: preview,
                strategy: initialStrategy,
                recordDecisions: [:]
            )
            actionMessage = preview.conflictSummary
            recordWebDAVHistory(operation: .preview, success: true, message: String(localized: "已预览 \(file.name)"), fileName: file.name)
        } catch is CancellationError {
            return
        } catch {
            guard generation == webDAVPreviewGeneration, !Task.isCancelled else { return }
            webDAVRestoreSession = nil
            actionMessage = String(localized: "WebDAV 预览失败：\(error.localizedDescription)")
            recordWebDAVHistory(
                operation: .preview,
                success: false,
                message: actionMessage ?? error.localizedDescription,
                fileName: file.name,
                retry: WebDAVRetryItem(kind: .preview, file: file, message: error.localizedDescription)
            )
        }
    }

    func cancelWebDAVRestorePreview() {
        webDAVPreviewGeneration &+= 1
        webDAVRestoreSession = nil
        isPreviewingWebDAV = false
        updateWebDAVRefreshingFlag()
    }

    func updateWebDAVRestoreStrategy(_ strategy: BackupRestoreMergeStrategy) {
        guard var session = webDAVRestoreSession else { return }
        session.strategy = strategy
        webDAVRestoreSession = session
    }

    @discardableResult
    func confirmWebDAVRestore(
        configuration: WebDAVBackupConfiguration,
        verifyRemoteUnchanged: Bool = true
    ) async -> Bool {
        guard !isSyncingBackup else { return false }
        guard let session = webDAVRestoreSession else {
            actionMessage = String(localized: "请先预览要恢复的备份文件。")
            return false
        }
        let expectedGeneration = webDAVPreviewGeneration
        let expectedScope = Self.credentialScopeKey(for: configuration)
        guard session.credentialScopeKey == expectedScope else {
            cancelWebDAVRestorePreview()
            actionMessage = String(localized: "WebDAV 账户或地址已变更，请重新预览后再恢复。")
            return false
        }

        isSyncingBackup = true
        defer { isSyncingBackup = false }

        func isSessionStillCurrent() -> Bool {
            guard !Task.isCancelled,
                  webDAVPreviewGeneration == expectedGeneration,
                  let current = webDAVRestoreSession,
                  current.id == session.id,
                  current.file == session.file,
                  current.credentialScopeKey == expectedScope,
                  Self.credentialScopeKey(for: configuration) == expectedScope else {
                return false
            }
            return true
        }

        do {
            if verifyRemoteUnchanged {
                let latestData = try await webDAVOperations.download(session.file, configuration)
                // 异步校验结束后必须复核会话身份、取消状态与账号作用域，避免取消/切换后仍写入。
                guard isSessionStillCurrent() else { return false }
                let latestDigest = Self.sha256Hex(of: latestData)
                if latestDigest != session.payloadSHA256 {
                    let updatedPackage = try Self.decodeValidatedBackupPackage(from: latestData)
                    let updatedPreview = try await makeRestorePreview(file: session.file, package: updatedPackage)
                    guard isSessionStillCurrent() else { return false }
                    webDAVRestoreSession = WebDAVRestorePreviewSession(
                        file: session.file,
                        credentialScopeKey: expectedScope,
                        payloadSHA256: latestDigest,
                        validatedPackage: updatedPackage,
                        preview: updatedPreview,
                        strategy: session.strategy,
                        recordDecisions: [:]
                    )
                    actionMessage = String(localized: "远端备份内容已更新，已刷新预览并清空旧冲突选择，请重新确认后再恢复。")
                    recordWebDAVHistory(
                        operation: .preview,
                        success: true,
                        message: String(localized: "远端文件变更，已重新预览 \(session.file.name)"),
                        fileName: session.file.name
                    )
                    return false
                }
            }

            guard isSessionStillCurrent() else { return false }
            let latestStrategy = webDAVRestoreSession?.strategy ?? session.strategy
            let latestDecisions = webDAVRestoreSession?.recordDecisions ?? session.recordDecisions

            isCommittingWebDAVRestore = true
            defer { isCommittingWebDAVRestore = false }
            try await restoreValidatedBackupPackage(
                session.validatedPackage,
                strategy: latestStrategy,
                recordDecisions: latestDecisions
            )
            webDAVRestoreSession = nil
            recordWebDAVHistory(
                operation: .restore,
                success: true,
                message: String(localized: "已恢复 \(session.file.name)，策略：\(latestStrategy.title)"),
                fileName: session.file.name
            )
            logBackup("backup restore ok: file=\(session.file.name) sha256=\(session.payloadSHA256.prefix(12))")
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard isSessionStillCurrent() || isCommittingWebDAVRestore else { return false }
            actionMessage = String(localized: "WebDAV 恢复失败：\(error.localizedDescription)")
            recordWebDAVHistory(
                operation: .restore,
                success: false,
                message: actionMessage ?? error.localizedDescription,
                fileName: session.file.name,
                retry: WebDAVRetryItem(kind: .preview, file: session.file, message: error.localizedDescription)
            )
            logBackup("backup restore failed: file=\(session.file.name) error=\(error.localizedDescription)", level: .error)
            return false
        }
    }

    func setWebDAVRestoreDecision(recordKey: String, decision: WebDAVRestoreRecordDecision) {
        guard var session = webDAVRestoreSession else { return }
        if decision == .useGlobal {
            session.recordDecisions.removeValue(forKey: recordKey)
        } else {
            session.recordDecisions[recordKey] = decision
        }
        webDAVRestoreSession = session
    }

    @discardableResult
    func deleteWebDAVBackup(_ file: WebDAVBackupRemoteFile, configuration: WebDAVBackupConfiguration) async -> Bool {
        guard !isSyncingBackup else { return false }
        isSyncingBackup = true
        defer { isSyncingBackup = false }

        do {
            try await webDAVOperations.delete(file, configuration)
            webDAVRemoteFiles.removeAll { $0.id == file.id }
            actionMessage = String(localized: "已删除远端备份：\(file.name)")
            recordWebDAVHistory(operation: .delete, success: true, message: actionMessage ?? String(localized: "删除完成"), fileName: file.name)
            logBackup("backup delete ok: file=\(file.name)")
            return true
        } catch {
            actionMessage = String(localized: "WebDAV 删除失败：\(error.localizedDescription)")
            recordWebDAVHistory(operation: .delete, success: false, message: actionMessage ?? error.localizedDescription, fileName: file.name, retry: WebDAVRetryItem(kind: .delete, file: file, message: error.localizedDescription))
            logBackup("backup delete failed: file=\(file.name) error=\(error.localizedDescription)", level: .error)
            return false
        }
    }

    @discardableResult
    func retryWebDAVOperation(
        _ item: WebDAVRetryItem,
        configuration: WebDAVBackupConfiguration,
        initialStrategy: BackupRestoreMergeStrategy = .keepNewer
    ) async -> Bool {
        switch item.kind {
        case .upload:
            webDAVRetryQueue.removeAll { $0.id == item.id }
            persistWebDAVRetryQueue()
            return await uploadBackupToWebDAV(configuration: configuration)
        case .list:
            webDAVRetryQueue.removeAll { $0.id == item.id }
            persistWebDAVRetryQueue()
            return await refreshWebDAVBackups(configuration: configuration)
        case .preview, .restore:
            webDAVRetryQueue.removeAll { $0.id == item.id }
            persistWebDAVRetryQueue()
            guard let file = item.file else { return false }
            // 安全约束：重试预览或旧版恢复队列项只执行只读预览，绝不直接写入本机数据。
            await previewWebDAVBackup(file, configuration: configuration, initialStrategy: initialStrategy)
            return webDAVRestoreSession != nil
        case .delete:
            // 安全约束：删除类重试必须经由 `confirmRetryWebDAVDelete` 再次确认。
            actionMessage = String(localized: "删除操作需要再次确认后再执行。")
            return false
        }
    }

    @discardableResult
    func confirmRetryWebDAVDelete(_ item: WebDAVRetryItem, configuration: WebDAVBackupConfiguration) async -> Bool {
        guard item.kind == .delete, let file = item.file else { return false }
        webDAVRetryQueue.removeAll { $0.id == item.id }
        persistWebDAVRetryQueue()
        return await deleteWebDAVBackup(file, configuration: configuration)
    }

    @discardableResult
    func performWebDAVAutoSyncIfNeeded(
        configuration: WebDAVBackupConfiguration,
        enabled: Bool,
        intervalHours: Int
    ) async -> WebDAVAutoSyncOutcome {
        guard enabled, configuration.isUsable else { return .skipped }
        guard !isSyncingBackup else { return .failed }
        do { try await PremiumBackupAccess.requireExport(using: premiumGate) }
        catch {
            actionMessage = String(localized: "WebDAV 自动备份未执行：\(error.localizedDescription)")
            return .failed
        }
        let interval = TimeInterval(max(intervalHours, 1) * 3600)
        let lastTimestamp = userDefaults.double(forKey: "webdav.lastAutoSyncAt")
        if lastTimestamp > 0, now().timeIntervalSince1970 - lastTimestamp < interval {
            return .skipped
        }
        // 新装/重置后的空数据不能自动传上去：它会排在恢复列表第一位，
        // 再按保留份数清理几轮，云端原来的正常备份就被挤掉了。
        if await isLocalBackupDataEmpty() {
            let remoteFiles = try? await webDAVOperations.listBackups(configuration)
            guard !Task.isCancelled else { return .failed }
            if Self.shouldSkipAutoUploadOfEmptyData(remoteFiles: remoteFiles) {
                actionMessage = String(localized: "本机还没有书源和阅读记录，已跳过自动备份，避免覆盖云端已有备份。可先从云端恢复。")
                logBackup("backup auto upload skipped: local data empty, remote listing=\(remoteFiles.map { "\($0.count)" } ?? "unavailable")")
                return .skipped
            }
        }
        guard !Task.isCancelled else { return .failed }
        let uploaded = await uploadBackupToWebDAV(
            configuration: configuration,
            onUploadSucceeded: { [userDefaults, now] in
                userDefaults.set(now().timeIntervalSince1970, forKey: "webdav.lastAutoSyncAt")
            }
        )
        guard uploaded, !Task.isCancelled else {
            return .failed
        }
        return .uploaded
    }

    func validateICloudBackup(_ data: Data) throws {
        _ = try decodeValidatedICloudBackup(from: data)
    }

    func restoreICloudBackup(from data: Data, localBooks: [LocalBook] = []) async throws {
        let package = try decodeValidatedICloudBackup(from: data)
        try await restoreICloudBackup(package: package, localBooks: localBooks)
    }

    func restoreICloudBackup(package: BackupPackage, localBooks: [LocalBook] = []) async throws {
        guard !isSyncingBackup else { throw ICloudBackupError.busy }
        isSyncingBackup = true
        defer { isSyncingBackup = false }
        let restoredBookIDs = try await restoreValidatedBackupPackage(
            package,
            strategy: .keepNewer,
            localBooks: localBooks
        )
        // Notes have their own modification dates. A newer reading position must not suppress
        // online book notes whose progress row was skipped in `restoreValidatedBackupPackage`.
        if let bookDataStore, let onlineNotes = package.bookData?.annotations, !onlineNotes.isEmpty {
            let onlineIDs = Set(package.readingProgress.map(\.bookID))
            let existingIDs = Set(try await progressRepository.fetchAll(limit: 10_000).map(\.bookID))
            let remainingOnlineIDs = onlineIDs.intersection(existingIDs).subtracting(restoredBookIDs)
            if !remainingOnlineIDs.isEmpty {
                _ = try await bookDataStore.restoreAnnotations(
                    onlineNotes,
                    accepted: remainingOnlineIDs,
                    overwrite: { _ in false }
                )
            }
        }
    }

    nonisolated static func inspectBackup(
        from data: Data,
        expectedCategory: BackupContentCategory? = nil
    ) throws -> (package: BackupPackage, summary: BackupImportSummary) {
        let package = try decodeValidatedBackupPackage(from: data)
        if let expectedCategory {
            guard package.category == expectedCategory else {
                throw ReaderError.storageFailure(String(localized: "所选文件不是“\(expectedCategory.title)”分类备份。"))
            }
        }
        return (package, BackupImportSummary(package: package))
    }

    func restoreValidatedBackup(
        _ package: BackupPackage,
        expectedCategory: BackupContentCategory? = nil,
        localBooks: [LocalBook] = []
    ) async {
        guard !isSyncingBackup else { return }
        isSyncingBackup = true
        defer { isSyncingBackup = false }

        do {
            if let expectedCategory {
                guard package.category == expectedCategory else {
                    throw ReaderError.storageFailure(String(localized: "所选文件不是“\(expectedCategory.title)”分类备份。"))
                }
            }
            try await restoreValidatedBackupPackage(package, strategy: .keepNewer, localBooks: localBooks)
        } catch {
            actionMessage = String(localized: "恢复失败：\(error.localizedDescription)")
        }
    }

    func restoreBackup(
        from data: Data,
        expectedCategory: BackupContentCategory? = nil,
        localBooks: [LocalBook] = []
    ) async {
        guard !isSyncingBackup else { return }
        isSyncingBackup = true
        defer { isSyncingBackup = false }

        do {
            let (package, _) = try Self.inspectBackup(from: data, expectedCategory: expectedCategory)
            try await restoreValidatedBackupPackage(package, strategy: .keepNewer, localBooks: localBooks)
        } catch {
            actionMessage = String(localized: "恢复失败：\(error.localizedDescription)")
        }
    }

    func dismissMessage() {
        actionMessage = nil
    }

    private func makeRestorePreview(file: WebDAVBackupRemoteFile, package: BackupPackage) async throws -> WebDAVRestorePreview {
        let localSources = try await sourceRepository.fetchAll()
        let localProgress = try await progressRepository.fetchAll(limit: 10_000)
        let localSourceByAlias = Dictionary(localSources.map { ($0.alias, $0) }, uniquingKeysWith: { _, latest in latest })
        let localByID = Dictionary(localProgress.map { ($0.bookID, $0) }, uniquingKeysWith: { _, latest in latest })
        var localNewer = 0
        var remoteNewer = 0
        var onlyRemote = 0
        var sameOrOlderRemote = 0
        var details: [WebDAVRestoreConflictDetail] = []
        for source in package.sources {
            guard let local = localSourceByAlias[source.alias] else {
                details.append(
                    WebDAVRestoreConflictDetail(
                        recordID: source.alias,
                        recordKind: .source,
                        title: source.source.sourceName,
                        localUpdatedAt: nil,
                        remoteUpdatedAt: source.updatedAt,
                        kind: .onlyRemote
                    )
                )
                continue
            }
            if local.updatedAt > source.updatedAt {
                details.append(
                    WebDAVRestoreConflictDetail(
                        recordID: source.alias,
                        recordKind: .source,
                        title: source.source.sourceName,
                        localUpdatedAt: local.updatedAt,
                        remoteUpdatedAt: source.updatedAt,
                        kind: .localNewer
                    )
                )
            } else if source.updatedAt > local.updatedAt {
                details.append(
                    WebDAVRestoreConflictDetail(
                        recordID: source.alias,
                        recordKind: .source,
                        title: source.source.sourceName,
                        localUpdatedAt: local.updatedAt,
                        remoteUpdatedAt: source.updatedAt,
                        kind: .remoteNewer
                    )
                )
            }
        }
        for entry in package.readingProgress {
            let recordKind = Self.progressRecordKind(for: entry, packageCategory: package.category)
            guard let local = localByID[entry.bookID] else {
                onlyRemote += 1
                details.append(
                    WebDAVRestoreConflictDetail(
                        recordID: entry.bookID,
                        recordKind: recordKind,
                        title: entry.bookTitle,
                        author: entry.author,
                        localUpdatedAt: nil,
                        remoteUpdatedAt: entry.updatedAt,
                        kind: .onlyRemote
                    )
                )
                continue
            }
            if local.updatedAt > entry.updatedAt {
                localNewer += 1
                details.append(
                    WebDAVRestoreConflictDetail(
                        recordID: entry.bookID,
                        recordKind: recordKind,
                        title: entry.bookTitle,
                        author: entry.author,
                        localUpdatedAt: local.updatedAt,
                        remoteUpdatedAt: entry.updatedAt,
                        kind: .localNewer
                    )
                )
            } else if entry.updatedAt > local.updatedAt {
                remoteNewer += 1
                details.append(
                    WebDAVRestoreConflictDetail(
                        recordID: entry.bookID,
                        recordKind: recordKind,
                        title: entry.bookTitle,
                        author: entry.author,
                        localUpdatedAt: local.updatedAt,
                        remoteUpdatedAt: entry.updatedAt,
                        kind: .remoteNewer
                    )
                )
            } else {
                sameOrOlderRemote += 1
            }
        }
        return WebDAVRestorePreview(
            file: file,
            sourceCount: package.sources.count,
            remoteProgressCount: package.readingProgress.count,
            localNewerCount: localNewer,
            remoteNewerCount: remoteNewer,
            onlyRemoteCount: onlyRemote,
            sameOrOlderRemoteCount: sameOrOlderRemote,
            conflictDetails: details.sorted { lhs, rhs in
                if lhs.recordKind != rhs.recordKind {
                    return lhs.recordKind.title.localizedStandardCompare(rhs.recordKind.title) == .orderedAscending
                }
                if lhs.kind != rhs.kind {
                    return lhs.kind.title.localizedStandardCompare(rhs.kind.title) == .orderedAscending
                }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
        )
    }

    private func restoreCategoryPackage(
        _ package: BackupPackage,
        category: BackupContentCategory,
        strategy: BackupRestoreMergeStrategy,
        recordDecisions: [String: WebDAVRestoreRecordDecision]
    ) async throws {
        var restoredCount = 0
        var skippedCount = 0

        switch category {
        case .sources:
            let localSources = try await sourceRepository.fetchAll()
            let localByAlias = Dictionary(localSources.map { ($0.alias, $0) }, uniquingKeysWith: { _, latest in latest })
            for source in package.sources {
                let recordKey = WebDAVRestoreConflictDetail.recordKey(kind: .source, recordID: source.alias)
                if shouldSkipRestore(
                    decision: recordDecisions[recordKey],
                    strategy: strategy,
                    localUpdatedAt: localByAlias[source.alias]?.updatedAt,
                    remoteUpdatedAt: source.updatedAt
                ) {
                    skippedCount += 1
                    continue
                }
                _ = try await sourceRepository.upsert(source)
                restoredCount += 1
            }
        case .bookshelf, .readingHistory:
            var restoredBookIDs = Set<String>()
            let localProgress = try await progressRepository.fetchAll(limit: 10_000)
            let localByID = Dictionary(localProgress.map { ($0.bookID, $0) }, uniquingKeysWith: { _, latest in latest })
            let recordKind: WebDAVRestoreConflictDetail.RecordKind = category == .bookshelf ? .bookshelf : .readingHistory
            for entry in package.readingProgress {
                let recordKey = WebDAVRestoreConflictDetail.recordKey(kind: recordKind, recordID: entry.bookID)
                if shouldSkipRestore(
                    decision: recordDecisions[recordKey],
                    strategy: strategy,
                    localUpdatedAt: localByID[entry.bookID]?.updatedAt,
                    remoteUpdatedAt: entry.updatedAt
                ) {
                    skippedCount += 1
                    continue
                }
                try await saveRestoredProgress(entry, decision: recordDecisions[recordKey], strategy: strategy)
                restoredBookIDs.insert(entry.bookID)
                restoredCount += 1
            }
            if category == .bookshelf {
                try await restoreBookData(
                    package,
                    restoredBookIDs: restoredBookIDs,
                    recordKindForBookID: { _ in .bookshelf },
                    strategy: strategy,
                    recordDecisions: recordDecisions
                )
            }
            if category == .readingHistory, package.includesSearchHistory {
                for keyword in package.searchHistory.reversed() {
                    saveSearchHistoryUseCase.save(keyword: keyword)
                }
            }
        }

        await loadSummary()
        if category != .sources { NotificationCenter.default.post(name: .bookshelfDidChange, object: nil) }
        let restored = category == .readingHistory
            ? String(localized: "已恢复\(category.title)：\(restoredCount) 条记录")
            : String(localized: "已恢复\(category.title)：\(restoredCount) 项")
        let skipped: String
        if skippedCount == 0 {
            skipped = ""
        } else if category == .readingHistory {
            skipped = String(localized: "，按“\(strategy.title)”跳过 \(skippedCount) 条记录")
        } else {
            skipped = String(localized: "，按“\(strategy.title)”跳过 \(skippedCount) 项")
        }
        actionMessage = restored + skipped + String(localized: "。", comment: "Sentence terminator")
    }

    @discardableResult
    private func restoreValidatedBackupPackage(
        _ package: BackupPackage,
        strategy: BackupRestoreMergeStrategy,
        recordDecisions: [String: WebDAVRestoreRecordDecision] = [:],
        localBooks: [LocalBook] = []
    ) async throws -> Set<String> {
        if let category = package.category {
            try await restoreCategoryPackage(
                package,
                category: category,
                strategy: strategy,
                recordDecisions: recordDecisions
            )
            return []
        }

        let localSources = try await sourceRepository.fetchAll()
        let localSourceByAlias = Dictionary(localSources.map { ($0.alias, $0) }, uniquingKeysWith: { _, latest in latest })
        var restoredSourceCount = 0
        var skippedSourceCount = 0
        for source in package.sources {
            let local = localSourceByAlias[source.alias]
            let recordKey = WebDAVRestoreConflictDetail.recordKey(kind: .source, recordID: source.alias)
            if shouldSkipRestore(
                decision: recordDecisions[recordKey],
                strategy: strategy,
                localUpdatedAt: local?.updatedAt,
                remoteUpdatedAt: source.updatedAt
            ) {
                skippedSourceCount += 1
                continue
            }
            _ = try await sourceRepository.upsert(source)
            restoredSourceCount += 1
        }

        let localProgress = try await progressRepository.fetchAll(limit: 10_000)
        let localProgressByID = Dictionary(localProgress.map { ($0.bookID, $0) }, uniquingKeysWith: { _, latest in latest })
        var restoredProgressCount = 0
        var restoredBookIDs = Set<String>()
        var recordKindsByBookID: [String: WebDAVRestoreConflictDetail.RecordKind] = [:]
        var skippedNewerLocalProgressCount = 0
        for entry in package.readingProgress {
            let local = localProgressByID[entry.bookID]
            let recordKind = Self.progressRecordKind(for: entry, packageCategory: package.category)
            recordKindsByBookID[entry.bookID] = recordKind
            let recordKey = WebDAVRestoreConflictDetail.recordKey(kind: recordKind, recordID: entry.bookID)
            if shouldSkipRestore(
                decision: recordDecisions[recordKey],
                strategy: strategy,
                localUpdatedAt: local?.updatedAt,
                remoteUpdatedAt: entry.updatedAt
            ) {
                skippedNewerLocalProgressCount += 1
                continue
            }
            try await saveRestoredProgress(entry, decision: recordDecisions[recordKey], strategy: strategy)
            restoredBookIDs.insert(entry.bookID)
            restoredProgressCount += 1
        }

        try await restoreBookData(
            package,
            restoredBookIDs: restoredBookIDs,
            recordKindForBookID: { recordKindsByBookID[$0] ?? .bookshelf },
            strategy: strategy,
            recordDecisions: recordDecisions
        )

        if package.includesSearchHistory {
            saveSearchHistoryUseCase.clear()
            for keyword in package.searchHistory.reversed() {
                saveSearchHistoryUseCase.save(keyword: keyword)
            }
        }

        var globalAppearanceFallback = BackupGlobalAppearanceRestoreFallback()
        if !package.settings.isEmpty {
            globalAppearanceFallback = try BackupSettingsTransfer.apply(
                package.settings,
                userDefaults: userDefaults,
                appearanceLibrary: appearanceLibrary
            )
        }

        let localNotes = package.localBookAnnotations ?? []
        let localBookmarks = package.localBookBookmarks ?? []
        var localNoteReport = BackupAnnotationRestoreReport()
        var localBookmarkReport = BackupBookmarkRestoreReport()
        let acceptedLocalIDs = Set(
            localBooks
                .filter { $0.pendingArchiveRestore != true }
                .map { LocalBookReadAloudSource.bookID(for: $0) }
        )
        if !localNotes.isEmpty {
            if let bookDataStore {
                localNoteReport = try await bookDataStore.restoreAnnotations(
                    localNotes,
                    accepted: acceptedLocalIDs,
                    overwrite: { _ in strategy == .remoteWins }
                )
            } else {
                localNoteReport = BackupAnnotationRestoreReport(storeUnavailableCount: localNotes.count)
            }
        }
        if !localBookmarks.isEmpty {
            if let bookDataStore {
                localBookmarkReport = try await bookDataStore.restoreBookmarks(
                    localBookmarks,
                    accepted: acceptedLocalIDs,
                    overwrite: { _ in strategy == .remoteWins }
                )
            } else {
                localBookmarkReport = BackupBookmarkRestoreReport(storeUnavailableCount: localBookmarks.count)
            }
        }

        await loadSummary()
        // 首页书架只在收到这个通知时重载；不发的话恢复的书要下拉或重启才出现。
        NotificationCenter.default.post(name: .bookshelfDidChange, object: nil)

        let hasOtherRestorableContent = !package.sources.isEmpty
            || !package.readingProgress.isEmpty
            || (package.includesSearchHistory && !package.searchHistory.isEmpty)
            || !package.settings.isEmpty
            || !(package.bookData?.isEmpty ?? true)

        if (!localNotes.isEmpty || !localBookmarks.isEmpty) && !hasOtherRestorableContent {
            if localBookmarks.isEmpty {
                actionMessage = Self.localOnlyRestoreActionMessage(
                    subject: "本地书籍笔记",
                    itemLabel: "笔记",
                    report: localNoteReport
                )
            } else if localNotes.isEmpty {
                actionMessage = Self.localOnlyRestoreActionMessage(
                    subject: "本地书籍书签",
                    itemLabel: "书签",
                    report: localBookmarkReport
                )
            } else {
                let totalRestored = localNoteReport.restoredCount + localBookmarkReport.restoredCount
                let totalSkippedNewer = localNoteReport.skippedNewerOrSameCount + localBookmarkReport.skippedNewerOrSameCount
                let parts = Self.localMixedRestoreParts(
                    restoredLabel: "本地书籍笔记",
                    itemLabel: "本地笔记",
                    report: localNoteReport
                ) + Self.localMixedRestoreParts(
                    restoredLabel: "本地书籍书签",
                    itemLabel: "本地书签",
                    report: localBookmarkReport
                )
                if totalRestored == 0 && totalSkippedNewer == 0 {
                    actionMessage = String(localized: "未恢复本地书籍数据：") + parts.joined(separator: "，") + String(localized: "。", comment: "Sentence terminator")
                } else if totalRestored == 0 {
                    actionMessage = String(localized: "本地书籍数据无需更新：") + parts.joined(separator: "，") + String(localized: "。", comment: "Sentence terminator")
                } else {
                    actionMessage = String(localized: "恢复完成：") + parts.joined(separator: "，") + String(localized: "。", comment: "Sentence terminator")
                }
            }
            return restoredBookIDs
        }

        var localSummaryParts: [String] = []
        if !localNotes.isEmpty {
            localSummaryParts.append(
                contentsOf: Self.localMixedRestoreParts(
                    restoredLabel: "本地书籍笔记",
                    itemLabel: "本地笔记",
                    report: localNoteReport
                )
            )
        }
        if !localBookmarks.isEmpty {
            localSummaryParts.append(
                contentsOf: Self.localMixedRestoreParts(
                    restoredLabel: "本地书籍书签",
                    itemLabel: "本地书签",
                    report: localBookmarkReport
                )
            )
        }
        let localDataSuffix = localSummaryParts.isEmpty
            ? ""
            : "；" + localSummaryParts.joined(separator: "，")
        let fallbackSuffix = globalAppearanceFallback.noticeMessage.map { "；\($0)" } ?? ""

        if skippedNewerLocalProgressCount > 0 || skippedSourceCount > 0 {
            actionMessage = String(localized: "恢复完成：已合并 \(restoredSourceCount) 个书源、\(restoredProgressCount) 条书架记录，按“\(strategy.title)”策略跳过 \(skippedSourceCount) 个书源、\(skippedNewerLocalProgressCount) 条书架记录") + localDataSuffix + fallbackSuffix + String(localized: "。", comment: "Sentence terminator")
        } else {
            actionMessage = String(localized: "恢复完成：已合并 \(restoredSourceCount) 个书源、\(restoredProgressCount) 条书架记录，策略：\(strategy.title)") + localDataSuffix + fallbackSuffix + String(localized: "。", comment: "Sentence terminator")
        }
        return restoredBookIDs
    }

    private static func localOnlyRestoreActionMessage(
        subject: String,
        itemLabel: String,
        report: BackupAnnotationRestoreReport
    ) -> String {
        if report.storeUnavailableCount > 0 {
            return String(localized: "未恢复\(subject)：当前环境暂不支持写入\(itemLabel)数据，已跳过 \(report.storeUnavailableCount) 条。")
        }
        if report.restoredCount == 0 && report.skippedNewerOrSameCount == 0 {
            return String(localized: "未恢复\(subject)：本机未找到对应的本地书籍，已跳过 \(report.skippedMissingBookCount) 条。")
        }
        if report.restoredCount == 0 {
            var parts: [String] = [
                String(localized: "保留本机较新或相同\(itemLabel) \(report.skippedNewerOrSameCount) 条")
            ]
            if report.skippedMissingBookCount > 0 {
                parts.append(String(localized: "因未找到对应本地书籍跳过 \(report.skippedMissingBookCount) 条"))
            }
            return String(localized: "\(subject)无需更新：") + parts.joined(separator: "，") + String(localized: "。", comment: "Sentence terminator")
        }
        var parts: [String] = [
            String(localized: "已恢复\(subject) \(report.restoredCount) 条")
        ]
        if report.skippedNewerOrSameCount > 0 {
            parts.append(String(localized: "保留较新或相同\(itemLabel) \(report.skippedNewerOrSameCount) 条"))
        }
        if report.skippedMissingBookCount > 0 {
            parts.append(String(localized: "因未找到对应本地书籍跳过 \(report.skippedMissingBookCount) 条"))
        }
        return String(localized: "恢复完成：") + parts.joined(separator: "，") + String(localized: "。", comment: "Sentence terminator")
    }

    private static func localMixedRestoreParts(
        restoredLabel: String,
        itemLabel: String,
        report: BackupAnnotationRestoreReport
    ) -> [String] {
        var parts: [String] = []
        if report.restoredCount > 0 {
            parts.append(String(localized: "已恢复\(restoredLabel) \(report.restoredCount) 条"))
        }
        if report.skippedNewerOrSameCount > 0 {
            parts.append(String(localized: "保留较新或相同\(itemLabel) \(report.skippedNewerOrSameCount) 条"))
        }
        if report.skippedMissingBookCount > 0 {
            parts.append(String(localized: "因未找到对应本地书籍跳过 \(report.skippedMissingBookCount) 条\(itemLabel)"))
        }
        if report.storeUnavailableCount > 0 {
            parts.append(String(localized: "因当前环境无法写入跳过 \(report.storeUnavailableCount) 条\(itemLabel)"))
        }
        return parts
    }

    func decodeValidatedICloudBackup(from data: Data) throws -> BackupPackage {
        try Self.decodeValidatedBackupPackage(
            from: data, maximumBytes: ICloudBackupPackage.maximumDataBytes, settingLimits: .iCloud
        )
    }

    /// Pure decode + business validation for off-main-actor restore work.
    /// Keeps size, JSON, settings, source, and integrity checks identical to the MainActor path.
    nonisolated static func decodeValidatedICloudBackupOffMainActor(from data: Data) throws -> BackupPackage {
        try decodeValidatedBackupPackage(
            from: data, maximumBytes: ICloudBackupPackage.maximumDataBytes, settingLimits: .iCloud
        )
    }

    private nonisolated static func decodeValidatedBackupPackage(
        from data: Data,
        maximumBytes: Int = BackupConstants.maxDataBytes,
        settingLimits: BackupSettingValidationLimits = .production
    ) throws -> BackupPackage {
        guard data.count <= maximumBytes else {
            let limit = maximumBytes / (1024 * 1024)
            throw ReaderError.storageFailure(String(localized: "备份数据超过 \(limit) MB。"))
        }
        let cleaned = BackupPackage.strippingUTF8BOM(data)
        guard !cleaned.isEmpty else {
            throw ReaderError.storageFailure(String(localized: "备份文件为空。"))
        }
        let decoder = JSONDecoder.backupPackageDecoder
        return try decoder.decode(BackupPackage.self, from: cleaned)
            .validated(environment: .current, settingLimits: settingLimits)
    }

    private func restoreBookData(
        _ package: BackupPackage,
        restoredBookIDs: Set<String>,
        recordKindForBookID: (String) -> WebDAVRestoreConflictDetail.RecordKind,
        strategy: BackupRestoreMergeStrategy,
        recordDecisions: [String: WebDAVRestoreRecordDecision]
    ) async throws {
        guard let bookDataStore, let bookData = package.bookData, !bookData.isEmpty else { return }
        try await bookDataStore.restore(bookData, accepted: restoredBookIDs) { bookID in
            let recordKey = WebDAVRestoreConflictDetail.recordKey(kind: recordKindForBookID(bookID), recordID: bookID)
            switch recordDecisions[recordKey] ?? .useGlobal {
            case .useRemote: return true
            case .useGlobal: return strategy == .remoteWins
            case .keepLocal, .skip: return false
            }
        }
    }

    /// 用户选了以备份为准（单条「用远端」或全局「远端优先」）时覆盖写；
    /// 普通 `save` 会被「只接受不更旧的进度」守卫静默丢掉较旧的备份记录，却仍计入「已恢复」。
    private func saveRestoredProgress(
        _ entry: ReadingProgressEntry,
        decision: WebDAVRestoreRecordDecision?,
        strategy: BackupRestoreMergeStrategy
    ) async throws {
        let remoteWins: Bool
        switch decision ?? .useGlobal {
        case .useRemote: remoteWins = true
        case .useGlobal: remoteWins = strategy == .remoteWins
        case .keepLocal, .skip: remoteWins = false
        }
        if remoteWins {
            try await progressRepository.saveReplacingNewer(entry)
        } else {
            try await progressRepository.save(entry)
        }
    }

    private func shouldSkipRestore(
        decision: WebDAVRestoreRecordDecision?,
        strategy: BackupRestoreMergeStrategy,
        localUpdatedAt: Date?,
        remoteUpdatedAt: Date
    ) -> Bool {
        switch decision ?? .useGlobal {
        case .useRemote:
            return false
        case .keepLocal, .skip:
            return true
        case .useGlobal:
            switch strategy {
            case .keepNewer:
                return localUpdatedAt.map { $0 > remoteUpdatedAt } ?? false
            case .remoteWins:
                return false
            case .localWins:
                return localUpdatedAt != nil
            }
        }
    }

    private func runClearingTask(
        successMessage: String,
        work: @escaping () async throws -> Void
    ) async {
        guard !isClearing else { return }
        isClearing = true
        defer { isClearing = false }

        do {
            try await work()
            await loadSummary()
            actionMessage = successMessage
        } catch {
            actionMessage = String(localized: "操作失败：\(error.localizedDescription)")
        }
    }

    private func loadWebDAVSyncState() {
        webDAVSyncHistory = decodeStored([WebDAVSyncHistoryEntry].self, key: BackupConstants.webDAVHistoryKey) ?? []
        webDAVRetryQueue = decodeStored([WebDAVRetryItem].self, key: BackupConstants.webDAVRetryQueueKey) ?? []
    }

    private func recordWebDAVHistory(
        operation: WebDAVRetryKind,
        success: Bool,
        message: String,
        fileName: String? = nil,
        retry: WebDAVRetryItem? = nil
    ) {
        let entry = WebDAVSyncHistoryEntry(
            operation: operation,
            success: success,
            message: message,
            fileName: fileName
        )
        webDAVSyncHistory.insert(entry, at: 0)
        webDAVSyncHistory = Array(webDAVSyncHistory.prefix(50))
        encodeStored(webDAVSyncHistory, key: BackupConstants.webDAVHistoryKey)
        if let retry {
            webDAVRetryQueue.removeAll { existing in
                existing.kind == retry.kind && existing.file?.id == retry.file?.id
            }
            webDAVRetryQueue.insert(retry, at: 0)
            webDAVRetryQueue = Array(webDAVRetryQueue.prefix(20))
            persistWebDAVRetryQueue()
        }
    }

    private func persistWebDAVRetryQueue() {
        encodeStored(webDAVRetryQueue, key: BackupConstants.webDAVRetryQueueKey)
    }

    private func encodeStored<T: Encodable>(_ value: T, key: String) {
        guard let data = try? JSONEncoder.webDAVStateEncoder.encode(value) else { return }
        userDefaults.set(data, forKey: key)
    }

    private func decodeStored<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = userDefaults.data(forKey: key) else { return nil }
        return try? JSONDecoder.webDAVStateDecoder.decode(type, from: data)
    }

    static func collectBackupSettings(
        userDefaults: UserDefaults,
        appearanceLibrary: ReaderAppearanceLibrary? = nil,
        migrationSafeArea: UIEdgeInsets? = nil
    ) throws -> [BackupSettingRecord] {
        try BackupSettingsTransfer.collect(
            userDefaults: userDefaults,
            appearanceLibrary: appearanceLibrary,
            migrationSafeArea: migrationSafeArea.map { BackupVerticalSafeArea(top: $0.top, bottom: $0.bottom) }
        )
    }

    @discardableResult
    static func applyBackupSettings(
        _ settings: [BackupSettingRecord],
        userDefaults: UserDefaults,
        speechProfileStore: TTSProfileStore? = nil,
        appearanceLibrary: ReaderAppearanceLibrary? = nil,
        migrationSafeArea: UIEdgeInsets? = nil
    ) throws -> BackupGlobalAppearanceRestoreFallback {
        try BackupSettingsTransfer.apply(
            settings,
            userDefaults: userDefaults,
            speechProfileStore: speechProfileStore,
            appearanceLibrary: appearanceLibrary,
            migrationSafeArea: migrationSafeArea.map { BackupVerticalSafeArea(top: $0.top, bottom: $0.bottom) }
        )
    }
}

private extension JSONEncoder {
    static var webDAVStateEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

}

private extension JSONDecoder {
    static var backupPackageDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) {
                let fractional = ISO8601DateFormatter()
                fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = fractional.date(from: text) {
                    return date
                }
                let standard = ISO8601DateFormatter()
                standard.formatOptions = [.withInternetDateTime]
                if let date = standard.date(from: text) {
                    return date
                }
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(text)")
            }
            if let timestamp = try? container.decode(Double.self), timestamp.isFinite {
                return Date(timeIntervalSinceReferenceDate: timestamp)
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported date value in backup")
        }
        return decoder
    }

}

private extension JSONDecoder {
    static var webDAVStateDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Coordinated, security-scoped, bounded reader for backup files selected from iOS Files,
/// iCloud Drive, or third-party File Providers (avoids uncoordinated reads and post-scope mmap faults).
enum BackupFileLoader {
    static func readBackupData(
        from url: URL,
        maximumBytes: Int = BackupConstants.maxDataBytes
    ) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            try readBackupDataSync(from: url, maximumBytes: maximumBytes)
        }.value
    }

    static func readBackupDataSync(
        from url: URL,
        maximumBytes: Int = BackupConstants.maxDataBytes
    ) throws -> Data {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }
        var coordinatorError: NSError?
        var readResult: Result<Data, Error>?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { coordinatedURL in
            readResult = Result {
                try readBoundedFile(at: coordinatedURL, maximumBytes: maximumBytes)
            }
        }
        if let coordinatorError {
            throw coordinatorError
        }
        guard let readResult else {
            throw ReaderError.storageFailure(String(localized: "无法读取所选备份文件。"))
        }
        return try readResult.get()
    }

    static func copyCoordinatedFile(from sourceURL: URL, to destinationURL: URL) throws {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }
        var coordinatorError: NSError?
        var copyResult: Result<Void, Error>?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordinatorError) { coordinatedURL in
            copyResult = Result {
                if FileManager.default.fileExists(atPath: destinationURL.path) {
                    try FileManager.default.removeItem(at: destinationURL)
                }
                try FileManager.default.copyItem(at: coordinatedURL, to: destinationURL)
            }
        }
        if let coordinatorError {
            throw coordinatorError
        }
        guard let copyResult else {
            throw ReaderError.storageFailure(String(localized: "无法读取所选备份文件。"))
        }
        try copyResult.get()
    }

    private static func readBoundedFile(at url: URL, maximumBytes: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while true {
            try Task.checkCancellation()
            let remaining = maximumBytes + 1 - data.count
            let chunk = try handle.read(upToCount: min(256 * 1024, remaining))
            guard let chunk, !chunk.isEmpty else { break }
            data.append(chunk)
            if data.count > maximumBytes {
                let limit = maximumBytes / (1024 * 1024)
                throw ReaderError.storageFailure(String(localized: "备份数据超过 \(limit) MB。"))
            }
        }
        guard !data.isEmpty else {
            throw ReaderError.storageFailure(String(localized: "备份文件为空。"))
        }
        return data
    }
}

private extension String {
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
