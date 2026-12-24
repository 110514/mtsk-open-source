//
//  LocalBackupRestorePlan.swift
//  mtsk
//
//  将 `.mtskarchive`、旧 V1/V2 `.mtskbackup`/`.json`（含三分类）和旧 `LocalBookArchive` `.zip`
//  统一规范化为 `NormalizedLocalBackupData`，使预览、可选列表与实际写入共用同一套事实依据。
//  纯 Foundation，不依赖 SwiftUI / UIKit / DependencyContainer / LibArchiveKit。
//

import Foundation

/// 三种备份来源经格式适配后的统一只读载荷。
struct NormalizedLocalBackupData: Sendable {
    var payload: LocalBackupArchivePayload
    var searchHistoryMode: LocalBackupSearchHistoryRestoreMode = .none
    var legacyBookmarksArray: [String]?
    var isLegacyFormat = false
    var sourcesValidated = false
    var rssSubscriptionCount: Int?
    var rssArticleCount: Int?

    /// 可选资产解析：`.mtskarchive` 从解压目录取文件；旧版 ZIP 从暂存目录取原文件或封面。
    func resolveAssetURL(
        archivePath: String,
        archive: ValidatedLocalBackupArchive?,
        legacyZipStagingRoot: URL?
    ) -> URL? {
        if let archive {
            return archive.assetURL(for: archivePath)
        }
        if let legacyZipStagingRoot,
           LocalBackupArchiveWriter.isSafeArchivePath(archivePath) {
            let candidate = legacyZipStagingRoot.appendingPathComponent(archivePath).standardizedFileURL
            let base = legacyZipStagingRoot.standardizedFileURL.path
            if candidate.path.hasPrefix(base + "/"),
               FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }
}

enum LocalBackupRestorePlanBuilder {
    /// 普通设置模块单一映射表（同时驱动旧包适配、校验、导出清单与恢复写入）。
    struct OrdinarySettingModuleSpec {
        let id: LocalBackupItemID
        let keyPath: WritableKeyPath<LocalBackupArchivePayload, [BackupSettingRecord]?>
        var label: String { id.title }
        let emptyReason: String

        var allowedKeys: Set<String> { LocalBackupSettingPartition.settingKeys(for: id) }
    }

    static let ordinarySettingModules: [OrdinarySettingModuleSpec] = [
        .init(id: .pageTurnAndGestures, keyPath: \.pageTurnAndGesturesSettings, emptyReason: String(localized: "当前未调整翻页与手势")),
        .init(id: .comicAndAppearanceSettings, keyPath: \.comicAndAppearanceSettings, emptyReason: String(localized: "当前未调整外观与漫画设置")),
        .init(id: .bookshelfAndHomeSettings, keyPath: \.bookshelfAndHomeSettings, emptyReason: String(localized: "当前未调整书架与首页设置")),
        .init(id: .searchSettings, keyPath: \.searchSettings, emptyReason: String(localized: "当前未调整搜索设置")),
        .init(id: .speechSettings, keyPath: \.speechSettings, emptyReason: String(localized: "当前未调整听书设置"))
    ]

    /// 判断阅读进度条目是否包含真实章节、偏移或有效定位（排除 SQLite 为占位行补齐的全零 `ReaderLocator`）。
    static func hasMeaningfulReadingProgress(_ entry: ReadingProgressEntry) -> Bool {
        if !entry.chapterURL.isEmpty || !entry.chapterTitle.isEmpty || entry.offset > 0 {
            return true
        }
        guard let locator = entry.locator else { return false }
        return !locator.chapterURL.isEmpty
            || !locator.chapterID.isEmpty
            || !locator.chapterTitle.isEmpty
            || locator.chapterIndex > 0
            || locator.paragraphIndex > 0
            || locator.textOffset > 0
            || locator.scrollOffset > 0
            || locator.pageIndex > 0
            || locator.progressPercent > 0
    }

    // MARK: - 格式适配器

    static func adaptArchive(_ archive: ValidatedLocalBackupArchive) -> NormalizedLocalBackupData {
        var payload = archive.payload
        let mode: LocalBackupSearchHistoryRestoreMode
        if let rawHistory = payload.searchHistory {
            if rawHistory.isEmpty {
                mode = .clear
            } else {
                let cleaned = rawHistory
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if cleaned.isEmpty {
                    // 非空但全空白的搜索词视为无有效内容，避免误清空本机搜索历史。
                    payload.searchHistory = nil
                    mode = .none
                } else {
                    payload.searchHistory = cleaned
                    mode = .replace(count: cleaned.count)
                }
            }
        } else {
            mode = .none
        }
        return NormalizedLocalBackupData(
            payload: payload,
            searchHistoryMode: mode,
            legacyBookmarksArray: nil,
            isLegacyFormat: false
        )
    }

    static func adaptLegacyPackage(_ package: BackupPackage) -> NormalizedLocalBackupData {
        var payload = LocalBackupArchivePayload()
        let shelfEntries = package.readingProgress.filter(\.isInBookshelf)
        let historyEntries = package.readingProgress.filter { !$0.isInBookshelf }
        let settingsByKey = Dictionary(package.settings.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let globalSetting = settingsByKey[LocalBackupSettingPartition.globalAppearanceKey]?.value
        let globalSplit = globalSetting.map(LocalBackupSettingPartition.splitGlobalAppearanceJSON)

        if !package.sources.isEmpty {
            payload.sources = package.sources
        }

        if !shelfEntries.isEmpty || !(package.bookData?.bookExtras.isEmpty ?? true)
            || settingsByKey[LocalBackupSettingPartition.bookReadingModeOverrideKey] != nil {
            let onlineBooks = shelfEntries.map(BackupShelfBookRecord.init)
            let shelfBookIDs = Set(shelfEntries.map(\.bookID))
            let scopedExtras = shelfEntries.isEmpty
                ? (package.bookData?.bookExtras ?? [])
                : (package.bookData?.bookExtras ?? []).filter { shelfBookIDs.contains($0.bookID) }
            payload.bookshelf = BackupBookshelfPayload(
                onlineBooks: onlineBooks,
                onlineExtras: scopedExtras.map { BackupShelfBookExtraRecord($0, cover: $0.customCover) },
                readingModeOverrideJSON: settingsByKey[LocalBackupSettingPartition.bookReadingModeOverrideKey]?.value,
                localMetadata: []
            )
        }

        let groupAssignments = (package.bookData?.bookExtras ?? []).compactMap { extra -> BackupBookGroupAssignment? in
            guard let groupID = extra.groupID?.trimmingCharacters(in: .whitespacesAndNewlines), !groupID.isEmpty else {
                return nil
            }
            return BackupBookGroupAssignment(scope: .online, bookID: extra.bookID, groupID: groupID)
        }
        let customGroupsJSON = settingsByKey[LocalBackupSettingPartition.bookshelfCustomGroupsKey]?.value
        if customGroupsJSON != nil || !groupAssignments.isEmpty {
            payload.bookshelfGroups = BackupBookshelfGroupsPayload(
                customGroupsJSON: customGroupsJSON,
                assignments: groupAssignments
            )
        }

        // 旧包进度和历史分离：只有真正带章节/偏移/定位的条目才归入进度。
        let onlineProgress = package.readingProgress.compactMap(BackupOnlineProgressRecord.init)
        let comicProgress = package.bookData?.comicProgress ?? []
        if !onlineProgress.isEmpty || !comicProgress.isEmpty {
            payload.readingProgress = BackupReadingProgressPayload(
                online: onlineProgress,
                comic: comicProgress,
                local: []
            )
        }

        // 阅读历史仅保留展示信息与时间，不夹带章节/偏移/定位。
        if !historyEntries.isEmpty {
            payload.readingHistory = historyEntries.map(BackupShelfBookRecord.init)
        }

        let allBookmarks = (package.bookData?.bookmarks ?? []) + (package.localBookBookmarks ?? [])
        let legacyBookmarksArray: [String]? = settingsByKey[LocalBackupSettingPartition.legacyBookmarksKey].flatMap { record in
            guard let data = record.value.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode([String].self, from: data)
        }
        if !allBookmarks.isEmpty || legacyBookmarksArray != nil {
            payload.bookmarks = allBookmarks
        }

        let allAnnotations = (package.bookData?.annotations ?? []) + (package.localBookAnnotations ?? [])
        if !allAnnotations.isEmpty {
            payload.highlights = allAnnotations.map(makeHighlightRecord(from:))
            let notes = allAnnotations.compactMap(makeNoteRecord(from:))
            if !notes.isEmpty {
                payload.notes = notes
            }
        }

        // 按分类决定旧包搜索历史语义：仅书源/仅书架的占位空数组绝不能暴露或清空搜索历史。
        let searchHistoryMode: LocalBackupSearchHistoryRestoreMode
        switch package.category {
        case .sources, .bookshelf:
            searchHistoryMode = .none
        case .readingHistory:
            if package.includesSearchHistory && !package.searchHistory.isEmpty {
                payload.searchHistory = package.searchHistory
                searchHistoryMode = .merge(count: package.searchHistory.count)
            } else {
                searchHistoryMode = .none
            }
        case .none:
            if package.includesSearchHistory {
                payload.searchHistory = package.searchHistory
                searchHistoryMode = package.searchHistory.isEmpty ? .clear : .replace(count: package.searchHistory.count)
            } else {
                searchHistoryMode = .none
            }
        }

        let currentLayoutSettings = package.settings.filter { LocalBackupSettingPartition.currentLayoutKeys.contains($0.key) }
        if !currentLayoutSettings.isEmpty || globalSplit?.dayLayoutJSON != nil || globalSplit?.nightLayoutJSON != nil {
            let fontName = currentLayoutSettings.first(where: { $0.key == "tr_fontName" })?.value
            payload.currentLayout = BackupCurrentLayoutPayload(
                settings: currentLayoutSettings,
                fontDisplayName: fontName?.isEmpty == false ? fontName : nil,
                globalDayLayoutJSON: globalSplit?.dayLayoutJSON,
                globalNightLayoutJSON: globalSplit?.nightLayoutJSON
            )
        }

        let presetSettings = package.settings.filter { LocalBackupSettingPartition.layoutPresetsKeys.contains($0.key) }
        if !presetSettings.isEmpty {
            payload.layoutPresetsSettings = presetSettings
        }

        let colorSettings = package.settings.filter { LocalBackupSettingPartition.readingColorKeys.contains($0.key) }
        if !colorSettings.isEmpty || globalSplit?.colors != nil {
            payload.readingColors = BackupReadingColorsPayload(
                settings: colorSettings,
                globalAppearanceColors: globalSplit?.colors
            )
        }

        if let subsJSON = settingsByKey[BackupSettingFormatLimits.rssSubscriptionsKey]?.value {
            payload.rssSubscriptions = BackupRSSSubscriptionsPayload(subscriptionsJSON: subsJSON)
        }
        if let articlesJSON = settingsByKey[BackupSettingFormatLimits.rssArticlesKey]?.value {
            payload.rssArticles = BackupRSSArticlesPayload(articlesJSON: articlesJSON)
        }

        for spec in ordinarySettingModules {
            let allowed = spec.allowedKeys
            let matched = package.settings.filter {
                allowed.contains($0.key)
                    && !LocalBackupSettingPartition.excludedSensitiveOrTransientKeys.contains($0.key)
            }
            if !matched.isEmpty {
                payload[keyPath: spec.keyPath] = matched
            }
        }

        if settingsByKey["webdav.endpoint"] != nil
            || settingsByKey["webdav.username"] != nil
            || settingsByKey["webdav.autoSyncIntervalHours"] != nil
            || settingsByKey["webdav.restoreStrategy"] != nil {
            payload.webDAVConnection = BackupWebDAVConnectionRecord(
                endpoint: settingsByKey["webdav.endpoint"]?.value,
                username: settingsByKey["webdav.username"]?.value,
                autoSyncIntervalHours: settingsByKey["webdav.autoSyncIntervalHours"].flatMap { Int($0.value) },
                restoreStrategy: settingsByKey["webdav.restoreStrategy"]?.value
            )
        }

        return NormalizedLocalBackupData(
            payload: payload,
            searchHistoryMode: searchHistoryMode,
            legacyBookmarksArray: legacyBookmarksArray,
            isLegacyFormat: true
        )
    }

    static func adaptLegacyLocalBooksZip(manifest: LocalBookArchiveManifest) -> NormalizedLocalBackupData {
        var payload = LocalBackupArchivePayload()
        guard !manifest.books.isEmpty else {
            return NormalizedLocalBackupData(
                payload: payload,
                searchHistoryMode: .none,
                legacyBookmarksArray: nil,
                isLegacyFormat: true
            )
        }

        var originals: [BackupLocalOriginalRecord] = []
        var localMetadata: [BackupLocalBookShelfMetadataRecord] = []
        var groupAssignments: [BackupBookGroupAssignment] = []
        var localProgress: [BackupLocalProgressRecord] = []

        for book in manifest.books {
            let originalPath = "books/\(book.id)/\(LocalBookArchive.originalName(book))"
            originals.append(BackupLocalOriginalRecord(
                id: book.id,
                title: book.title,
                author: book.author,
                formatRaw: book.format.rawValue,
                importedAt: book.importedAt,
                archivePath: originalPath,
                bytes: 0,
                sha256: ""
            ))
            let coverArchivePath = book.customCoverPath.flatMap { path -> String? in
                let name = URL(fileURLWithPath: path).lastPathComponent
                return name.isEmpty ? nil : "books/\(book.id)/cover/\(name)"
            }
            localMetadata.append(BackupLocalBookShelfMetadataRecord(book, coverPath: coverArchivePath))
            if let groupID = book.groupID?.trimmingCharacters(in: .whitespacesAndNewlines), !groupID.isEmpty {
                groupAssignments.append(BackupBookGroupAssignment(scope: .local, bookID: book.id, groupID: groupID))
            }
            if let progress = BackupLocalProgressRecord(book) { localProgress.append(progress) }
        }

        payload.localBookOriginals = originals
        payload.bookshelf = BackupBookshelfPayload(
            onlineBooks: [],
            onlineExtras: [],
            readingModeOverrideJSON: nil,
            localMetadata: localMetadata
        )
        if !groupAssignments.isEmpty {
            payload.bookshelfGroups = BackupBookshelfGroupsPayload(
                customGroupsJSON: nil,
                assignments: groupAssignments
            )
        }
        if !localProgress.isEmpty {
            payload.readingProgress = BackupReadingProgressPayload(
                online: [],
                comic: [],
                local: localProgress
            )
        }

        return NormalizedLocalBackupData(
            payload: payload,
            searchHistoryMode: .none,
            legacyBookmarksArray: nil,
            isLegacyFormat: true
        )
    }

    /// 在进入恢复预览前完成一次规范化校验，并返回已规范化的载荷与预计算计数（避免下游重复校验和重复解码 RSS）。
    static func validateAndNormalize(_ input: NormalizedLocalBackupData) throws -> NormalizedLocalBackupData {
        var result = input
        let rejectUnknown = !input.isLegacyFormat

        if let sources = result.payload.sources, !sources.isEmpty {
            result.payload.sources = try BackupPackage.validatedSources(sources, environment: .current)
            result.sourcesValidated = true
        }

        func validateRecords(_ records: [BackupSettingRecord], allowed: Set<String>) throws -> [BackupSettingRecord] {
            let validated = try LocalBackupSettingPartition.validateSettingRecords(
                records,
                allowedKeys: allowed,
                rejectUnknownKeys: rejectUnknown
            )
            for record in validated {
                if record.key == ReaderLayoutPresetStore.storageKey,
                   !ReaderLayoutPresetStore.validateSerializedLibrary(record.value) {
                    throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的个人排版方案库数据无效。"))
                }
                if record.key == ReaderTapZoneConfiguration.key,
                   !ReaderTapZoneConfiguration.isValidRawValue(record.value) {
                    throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的点击区域配置无效。"))
                }
                if record.key == BookshelfRowCustomizationStore.storageKey,
                   !BookshelfRowCustomizationStore.isValidImportRecord(record.value) {
                    throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的书架自定义配置无效。"))
                }
            }
            return validated
        }

        if var layout = result.payload.currentLayout {
            layout.settings = try validateRecords(layout.settings, allowed: LocalBackupSettingPartition.currentLayoutKeys)
            result.payload.currentLayout = layout
        }
        if let presets = result.payload.layoutPresetsSettings {
            result.payload.layoutPresetsSettings = try validateRecords(presets, allowed: LocalBackupSettingPartition.layoutPresetsKeys)
        }
        if var colors = result.payload.readingColors {
            colors.settings = try validateRecords(colors.settings, allowed: LocalBackupSettingPartition.readingColorKeys)
            result.payload.readingColors = colors
        }
        for spec in ordinarySettingModules {
            if let records = result.payload[keyPath: spec.keyPath] {
                result.payload[keyPath: spec.keyPath] = try validateRecords(records, allowed: spec.allowedKeys)
            }
        }

        if let onlineExtras = result.payload.bookshelf?.onlineExtras {
            for extra in onlineExtras {
                guard let coverPath = extra.customCoverArchivePath else { continue }
                guard coverPath.hasPrefix("covers/online/"),
                      LocalBackupArchiveWriter.isSafeArchivePath(coverPath) else {
                    throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的在线书封面路径无效：\(coverPath)"))
                }
            }
        }
        if let overrideJSON = result.payload.bookshelf?.readingModeOverrideJSON,
           !overrideJSON.isEmpty,
           !BookReadingModeOverrideStore.isValidBackupJSON(overrideJSON) {
            throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的书源阅读模式配置无效。"))
        }
        if let dav = result.payload.webDAVConnection {
            if let endpoint = dav.endpoint {
                let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, URL(string: trimmed) == nil {
                    throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的 WebDAV 地址无效。"))
                }
            }
            if let interval = dav.autoSyncIntervalHours, !(1...168).contains(interval) {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的 WebDAV 同步间隔超出有效范围。"))
            }
        }
        let rssDecoder = JSONDecoder()
        rssDecoder.dateDecodingStrategy = .iso8601
        if let subs = result.payload.rssSubscriptions {
            guard let data = subs.subscriptionsJSON.data(using: .utf8),
                  let decoded = try? rssDecoder.decode([RSSSubscription].self, from: data) else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的 RSS 订阅数据已损坏。"))
            }
            result.rssSubscriptionCount = decoded.count
        }
        if let articles = result.payload.rssArticles {
            guard let data = articles.articlesJSON.data(using: .utf8),
                  let decoded = try? rssDecoder.decode([RSSArticleRecord].self, from: data) else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的 RSS 文章数据已损坏。"))
            }
            result.rssArticleCount = decoded.count
        }
        return result
    }

    // MARK: - 描述与影响预览（唯一规则源）

    static func buildDescriptors(for data: NormalizedLocalBackupData) -> [LocalBackupItemDescriptor] {
        let payload = data.payload
        var list: [LocalBackupItemDescriptor] = []

        if let shelf = payload.bookshelf {
            let count = shelf.onlineBooks.count + shelf.localMetadata.count
            list.append(LocalBackupItemDescriptor(id: .bookshelf, countText: String(localized: "\(count) 本")))
        }
        if let groups = payload.bookshelfGroups {
            let groupCount = groups.customGroupsJSON.map { BookshelfCustomGroups.decode($0).count } ?? 0
            let text = groupCount > 0
                ? String(localized: "\(groupCount) 组")
                : (groups.assignments.isEmpty ? nil : String(localized: "\(groups.assignments.count) 本"))
            list.append(LocalBackupItemDescriptor(id: .bookshelfGroups, countText: text))
        }
        if let progress = payload.readingProgress {
            let count = progress.online.count + progress.comic.count + progress.local.count
            list.append(LocalBackupItemDescriptor(id: .readingProgress, countText: String(localized: "\(count) 条")))
        }
        if let history = payload.readingHistory {
            list.append(LocalBackupItemDescriptor(id: .readingHistory, countText: String(localized: "\(history.count) 条")))
        }
        if let bookmarks = payload.bookmarks {
            let total = bookmarks.count + (data.legacyBookmarksArray?.count ?? 0)
            list.append(LocalBackupItemDescriptor(id: .bookmarks, countText: String(localized: "\(total) 条")))
        }
        if let highlights = payload.highlights {
            list.append(LocalBackupItemDescriptor(id: .highlights, countText: String(localized: "\(highlights.count) 处")))
        }
        if let notes = payload.notes {
            list.append(LocalBackupItemDescriptor(id: .notes, countText: String(localized: "\(notes.count) 条")))
        }
        if let fonts = payload.customFonts {
            let bytes = fonts.reduce(Int64(0)) { $0 + $1.bytes }
            list.append(LocalBackupItemDescriptor(
                id: .customFonts,
                countText: String(localized: "\(fonts.count) 个"),
                detailText: String(localized: "字体文件，共 \(LocalBackupCoordinator.formatBytes(bytes))"),
                estimatedBytes: bytes,
                hasExactByteSize: bytes > 0
            ))
        }
        if payload.currentLayout != nil {
            list.append(LocalBackupItemDescriptor(id: .currentLayout))
        }
        if payload.layoutPresetsSettings != nil {
            list.append(LocalBackupItemDescriptor(id: .layoutPresets))
        }
        if payload.readingColors != nil {
            list.append(LocalBackupItemDescriptor(id: .readingColors))
        }
        if let sources = payload.sources {
            list.append(LocalBackupItemDescriptor(id: .sources, countText: String(localized: "\(sources.count) 个")))
        }
        switch data.searchHistoryMode {
        case .none:
            break
        case .clear:
            list.append(LocalBackupItemDescriptor(
                id: .searchHistory,
                countText: String(localized: "空列表"),
                detailText: String(localized: "勾选恢复将清空本机搜索历史")
            ))
        case .replace(let count):
            list.append(LocalBackupItemDescriptor(
                id: .searchHistory,
                countText: String(localized: "\(count) 条"),
                detailText: String(localized: "勾选恢复将替换本机搜索历史")
            ))
        case .merge(let count):
            list.append(LocalBackupItemDescriptor(
                id: .searchHistory,
                countText: String(localized: "\(count) 条"),
                detailText: String(localized: "勾选恢复将合并搜索词")
            ))
        }
        if let subs = payload.rssSubscriptions {
            let count = data.rssSubscriptionCount ?? decodeCount([RSSSubscription].self, from: subs.subscriptionsJSON)
            list.append(LocalBackupItemDescriptor(id: .rssSubscriptions, countText: count.map { String(localized: "\($0) 个") }))
        }
        if let articles = payload.rssArticles {
            let count = data.rssArticleCount ?? decodeCount([RSSArticleRecord].self, from: articles.articlesJSON)
            list.append(LocalBackupItemDescriptor(id: .rssArticles, countText: count.map { String(localized: "\($0) 篇") }))
        }
        for spec in ordinarySettingModules where payload[keyPath: spec.keyPath] != nil {
            list.append(LocalBackupItemDescriptor(id: spec.id))
        }
        if payload.webDAVConnection != nil { list.append(LocalBackupItemDescriptor(id: .webDAVSettings)) }
        if let originals = payload.localBookOriginals {
            let bytes = originals.reduce(Int64(0)) { $0 + $1.bytes }
            let detail = bytes > 0
                ? String(localized: "EPUB、PDF 和 TXT，共 \(LocalBackupCoordinator.formatBytes(bytes))")
                : String(localized: "EPUB、PDF 和 TXT 原件")
            list.append(LocalBackupItemDescriptor(
                id: .localBookOriginals,
                countText: String(localized: "\(originals.count) 本"),
                detailText: detail,
                estimatedBytes: bytes,
                hasExactByteSize: bytes > 0
            ))
        }
        return list
    }

    static func makeImpactPreview(
        for prepared: PreparedLocalBackupRestore,
        selectedItems: Set<LocalBackupItemID>,
        userDefaults: UserDefaults
    ) -> LocalBackupRestoreImpactPreview {
        let valid = selectedItems.intersection(prepared.availableIDs)
        let ordered = LocalBackupItemID.allCases.filter { valid.contains($0) }
        var impacts: [LocalBackupRestoreImpactItem] = []

        if valid.contains(.searchHistory) {
            switch prepared.searchHistoryMode {
            case .clear:
                impacts.append(LocalBackupRestoreImpactItem(
                    title: String(localized: "搜索历史"),
                    detail: String(localized: "备份中包含空的搜索历史列表，确认恢复将清空本机现有搜索词。"),
                    isWarning: true
                ))
            case .replace(let count):
                impacts.append(LocalBackupRestoreImpactItem(
                    title: String(localized: "搜索历史"),
                    detail: String(localized: "将用备份中的 \(count) 条搜索词替换本机现有搜索历史。")
                ))
            case .merge(let count):
                impacts.append(LocalBackupRestoreImpactItem(
                    title: String(localized: "搜索历史"),
                    detail: String(localized: "将把备份中的 \(count) 条搜索词合并到本机搜索历史。")
                ))
            case .none:
                break
            }
        }

        if valid.contains(.customFonts) {
            impacts.append(LocalBackupRestoreImpactItem(
                title: String(localized: "自定义字体"),
                detail: String(localized: "将先校验并导入字体文件；若与本机同名但内容不同，会保留本机版本并提示。")
            ))
        }

        if valid.contains(.currentLayout), !valid.contains(.customFonts) {
            impacts.append(LocalBackupRestoreImpactItem(
                title: String(localized: "当前排版"),
                detail: String(localized: "未勾选自定义字体。若本机缺少备份所指字体，会保留当前正文字体，其余排版照常恢复。")
            ))
        }

        if valid.contains(.readingColors) {
            impacts.append(LocalBackupRestoreImpactItem(
                title: String(localized: "阅读配色"),
                detail: String(localized: "仅更新阅读日夜颜色，不会改变未勾选的排版参数或 App 界面主题。")
            ))
        }

        if valid.contains(.bookshelf),
           let overrideJSON = prepared.normalized.payload.bookshelf?.readingModeOverrideJSON,
           let preview = BookReadingModeOverrideStore.previewMergeBackupJSON(overrideJSON, in: userDefaults),
           preview.hasIncomingEntries {
            var detail = String(localized: "会涉及书源阅读模式偏好：预计合并 \(preview.mergedCount) 项，未涉及书源与旧版单书键保持不变。")
            if !preview.conflicts.isEmpty {
                detail += String(localized: "另有 \(preview.conflicts.count) 个书源存在冲突，将保留本机设置。")
            }
            impacts.append(LocalBackupRestoreImpactItem(
                title: String(localized: "书源阅读模式"),
                detail: detail,
                isWarning: !preview.conflicts.isEmpty
            ))
        }

        if valid.contains(.readingHistory), !valid.contains(.readingProgress) {
            impacts.append(LocalBackupRestoreImpactItem(
                title: String(localized: "阅读历史"),
                detail: String(localized: "仅恢复阅读记录与时间，不会覆盖本机已有书籍的章节、偏移或书架状态。")
            ))
        }

        if valid.contains(.notes), !valid.contains(.highlights) {
            impacts.append(LocalBackupRestoreImpactItem(
                title: String(localized: "笔记"),
                detail: String(localized: "仅恢复笔记文字；已有划线保留原颜色与样式。新建笔记会附带默认下划线定位标记。")
            ))
        }

        if valid.contains(.highlights), !valid.contains(.notes) {
            impacts.append(LocalBackupRestoreImpactItem(
                title: String(localized: "划线"),
                detail: String(localized: "仅恢复划线样式与颜色，本机已有的笔记文字保持不变。")
            ))
        }

        if valid.contains(.webDAVSettings),
           let dav = prepared.normalized.payload.webDAVConnection {
            let plan = WebDAVConnectionChangeGuard.evaluate(
                endpoint: dav.endpoint,
                username: dav.username,
                in: userDefaults
            )
            let autoSyncOn = userDefaults.bool(forKey: "webdav.autoSync")
            if plan.targetChanged && autoSyncOn {
                impacts.append(LocalBackupRestoreImpactItem(
                    title: String(localized: "WebDAV 连接设置"),
                    detail: String(localized: "服务器或账号将发生变更。为避免误传数据，恢复后将暂停自动备份，请重新验证密码后再手动开启。"),
                    isWarning: true
                ))
            } else {
                impacts.append(LocalBackupRestoreImpactItem(
                    title: String(localized: "WebDAV 连接设置"),
                    detail: String(localized: "仅更新服务器地址、用户名与间隔，不含密码，也不会自动开启同步。"),
                    isWarning: plan.targetChanged
                ))
            }
        }

        if valid.contains(.bookmarks) || valid.contains(.highlights) || valid.contains(.notes) {
            impacts.append(LocalBackupRestoreImpactItem(
                title: String(localized: "书签与标注"),
                detail: String(localized: "仅恢复到本机已有或本次一并恢复的书籍；找不到对应书的记录会跳过并在结果中说明。")
            ))
        }

        if valid.contains(.localBookOriginals) {
            impacts.append(LocalBackupRestoreImpactItem(
                title: String(localized: "本地书籍原件"),
                detail: String(localized: "已存在相同原文件的书籍会跳过保留，不会覆盖本机进度或分组。")
            ))
        }

        if valid.contains(.rssArticles), !valid.contains(.rssSubscriptions) {
            impacts.append(LocalBackupRestoreImpactItem(
                title: String(localized: "订阅文章"),
                detail: String(localized: "仅恢复本机已存在对应订阅的文章，不会自动添加订阅。")
            ))
        }

        return LocalBackupRestoreImpactPreview(
            selectedNames: ordered.map(\.title),
            impacts: impacts
        )
    }

    // MARK: - 转换辅助

    static func makeHighlightRecord(from entry: BookAnnotationEntry) -> BackupHighlightRecord {
        BackupHighlightRecord(
            id: entry.id,
            bookID: entry.bookID,
            sourceID: entry.sourceID,
            chapterID: entry.chapterID,
            chapterURL: entry.chapterURL,
            chapterTitle: entry.chapterTitle,
            chapterIndex: entry.chapterIndex,
            utf16Location: entry.utf16Location,
            utf16Length: entry.utf16Length,
            quoteText: entry.quoteText,
            prefixContext: entry.prefixContext,
            suffixContext: entry.suffixContext,
            style: entry.style,
            color: entry.color,
            createdAt: entry.createdAt,
            updatedAt: entry.updatedAt
        )
    }

    static func makeNoteRecord(from entry: BookAnnotationEntry) -> BackupNoteRecord? {
        guard let note = entry.trimmedNote else { return nil }
        return BackupNoteRecord(
            id: entry.id,
            bookID: entry.bookID,
            sourceID: entry.sourceID,
            chapterID: entry.chapterID,
            chapterURL: entry.chapterURL,
            chapterTitle: entry.chapterTitle,
            chapterIndex: entry.chapterIndex,
            utf16Location: entry.utf16Location,
            utf16Length: entry.utf16Length,
            quoteText: entry.quoteText,
            prefixContext: entry.prefixContext,
            suffixContext: entry.suffixContext,
            noteText: note,
            createdAt: entry.createdAt,
            updatedAt: entry.updatedAt
        )
    }

    private static func decodeCount<T: Decodable>(_ type: [T].Type, from json: String) -> Int? {
        guard let data = json.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(type, from: data))?.count
    }
}

// 新归档与旧包共用字段映射，书架和历史均不携带阅读位置。
extension BackupShelfBookRecord {
    init(_ entry: ReadingProgressEntry) {
        self.init(bookID: entry.bookID, bookTitle: entry.bookTitle, author: entry.author,
                  coverURL: entry.coverURL, createdAt: entry.createdAt, updatedAt: entry.updatedAt)
    }
}

extension BackupShelfBookExtraRecord {
    init(_ entry: BookExtraEntry, cover: String?, coverPath: String? = nil) {
        self.init(bookID: entry.bookID, customCover: cover, customIntro: entry.customIntro,
                  stopUpdate: entry.stopUpdate, totalChapterNum: entry.totalChapterNum,
                  lastCheckTime: entry.lastCheckTime, customTag: entry.customTag,
                  extraJSON: entry.extraJSON, customCoverArchivePath: coverPath)
    }
}

extension BackupOnlineProgressRecord {
    init?(_ entry: ReadingProgressEntry) {
        guard LocalBackupRestorePlanBuilder.hasMeaningfulReadingProgress(entry) else { return nil }
        self.init(bookID: entry.bookID, bookTitle: entry.bookTitle, author: entry.author,
                  coverURL: entry.coverURL, chapterURL: entry.chapterURL, chapterTitle: entry.chapterTitle,
                  offset: entry.offset, createdAt: entry.createdAt, updatedAt: entry.updatedAt, locator: entry.locator)
    }
}

extension BackupLocalProgressRecord {
    init?(_ book: LocalBook) {
        guard book.lastReadAt != nil || book.chapterIndex > 0 || book.progression > 0 else { return nil }
        self.init(bookID: book.id, chapterIndex: book.chapterIndex, progression: book.progression,
                  lastReadAt: book.lastReadAt, lastResourcePath: book.lastResourcePath,
                  textOffset: book.textOffset, comicPageOffset: book.comicPageOffset)
    }
}

extension BackupLocalBookShelfMetadataRecord {
    init(_ book: LocalBook, coverPath: String?) {
        self.init(id: book.id, title: book.title, author: book.author, tags: book.tags,
                  introduction: book.introduction, txtChapterPattern: book.txtChapterPattern,
                  txtChapterTitleReplacement: book.txtChapterTitleReplacement,
                  txtEncodingName: book.txtEncodingName,
                  txtCatalogVersion: book.txtCatalogVersion,
                  fanjianMode: book.fanjianMode, customCoverArchivePath: coverPath)
    }
}
