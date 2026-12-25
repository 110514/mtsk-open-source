//
//  LocalBackupCoordinator.swift
//  mtsk
//
//  本地选择性备份与恢复协调器：
//  - 统计 22 项真实数量、体积与读取失败状态；
//  - 按需采集已勾选模块写入 `.mtskarchive` 单文件容器（读取失败立即终止，不生成残缺成功包）；
//  - 调用 `LocalBackupRestorePlanBuilder` 统一适配与预览三种备份格式；
//  - 调用 `LocalBackupModuleWriter` 执行单路径写入与部分失败报告。
//  纯 Foundation + CryptoKit，不依赖 SwiftUI / UIKit / DependencyContainer / LibArchiveKit。
//

import Foundation
import CryptoKit
import CoreFoundation

// MARK: - 数据与报告模型

struct LocalBackupExportInventory: Sendable {
    let descriptors: [LocalBackupItemDescriptor]
    let failedReasons: [String]

    init(descriptors: [LocalBackupItemDescriptor], failedReasons: [String] = []) {
        self.descriptors = descriptors
        self.failedReasons = failedReasons
    }

    var selectableIDs: Set<LocalBackupItemID> {
        Set(descriptors.filter(\.isSelectable).map(\.id))
    }

    var hasLoadFailures: Bool {
        !failedReasons.isEmpty
    }

    func descriptor(for id: LocalBackupItemID) -> LocalBackupItemDescriptor {
        descriptors.first(where: { $0.id == id })
            ?? LocalBackupItemDescriptor(id: id, isSelectable: false, unavailableReason: String(localized: "当前无可用数据"))
    }
}

enum LocalBackupSourceFormat: Equatable, Sendable {
    case archive
    case legacyBackup(category: BackupContentCategory?)
    case legacyLocalBooksZip

    var displayName: String {
        switch self {
        case .archive:
            return String(localized: "组合备份文件")
        case .legacyBackup(let category):
            if let category {
                return String(localized: "旧版\(category.title)备份")
            }
            return String(localized: "旧版完整备份")
        case .legacyLocalBooksZip:
            return String(localized: "旧版本地书库 ZIP")
        }
    }
}

enum LocalBackupSearchHistoryRestoreMode: Equatable, Sendable {
    case none
    case replace(count: Int)
    case clear
    case merge(count: Int)
}

/// 已通过完整性校验的恢复快照；关闭恢复流程后必须调用 `cleanup()` 释放临时目录。
final class PreparedLocalBackupRestore: Identifiable, @unchecked Sendable {
    let id = UUID()
    let fileName: String
    let exportedAt: Date
    let sourceFormat: LocalBackupSourceFormat
    let descriptors: [LocalBackupItemDescriptor]
    let normalized: NormalizedLocalBackupData
    let archive: ValidatedLocalBackupArchive?
    let legacyLocalBooksStagingURL: URL?
    private let stagingDirectoryToCleanup: URL?
    private let lock = NSLock()
    private var didCleanUp = false

    var searchHistoryMode: LocalBackupSearchHistoryRestoreMode {
        normalized.searchHistoryMode
    }

    var availableIDs: Set<LocalBackupItemID> {
        Set(descriptors.filter(\.isSelectable).map(\.id))
    }

    init(
        fileName: String,
        exportedAt: Date,
        sourceFormat: LocalBackupSourceFormat,
        descriptors: [LocalBackupItemDescriptor],
        normalized: NormalizedLocalBackupData,
        archive: ValidatedLocalBackupArchive? = nil,
        legacyLocalBooksStagingURL: URL? = nil,
        stagingDirectoryToCleanup: URL? = nil
    ) {
        self.fileName = fileName
        self.exportedAt = exportedAt
        self.sourceFormat = sourceFormat
        self.descriptors = descriptors
        self.normalized = normalized
        self.archive = archive
        self.legacyLocalBooksStagingURL = legacyLocalBooksStagingURL
        self.stagingDirectoryToCleanup = stagingDirectoryToCleanup
    }

    func cleanup() {
        lock.lock()
        let shouldClean = !didCleanUp
        didCleanUp = true
        lock.unlock()
        guard shouldClean else { return }
        archive?.cleanup()
        if let legacyLocalBooksStagingURL {
            try? FileManager.default.removeItem(at: legacyLocalBooksStagingURL)
        }
        if let stagingDirectoryToCleanup {
            try? FileManager.default.removeItem(at: stagingDirectoryToCleanup)
        }
    }

    deinit {
        cleanup()
    }
}

struct LocalBackupRestoreImpactItem: Identifiable, Equatable, Sendable {
    let id = UUID()
    let title: String
    let detail: String
    let isWarning: Bool

    init(title: String, detail: String, isWarning: Bool = false) {
        self.title = title
        self.detail = detail
        self.isWarning = isWarning
    }
}

struct LocalBackupRestoreImpactPreview: Equatable, Sendable {
    let selectedNames: [String]
    let impacts: [LocalBackupRestoreImpactItem]
}

struct LocalBackupRestoreReport: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case completed
        case partial
        case skipped
        case failed
    }

    var outcome: Outcome = .completed
    var writtenItemCount: Int = 0
    var skippedItemCount: Int = 0
    var summaryLines: [String] = []
    var warnings: [String] = []
    var missingFontNames: [String] = []
    var conflictingFontNames: [String] = []
    var conflictingReadingModeSourceIDs: [String] = []
    var skippedMissingBookItems: Int = 0
    var skippedMissingSubscriptionArticles: Int = 0
    var failedItems: [String] = []

    mutating func finalizeOutcome() {
        let hasIssues = !failedItems.isEmpty
            || !missingFontNames.isEmpty
            || !conflictingFontNames.isEmpty
            || !conflictingReadingModeSourceIDs.isEmpty
            || skippedMissingBookItems > 0
            || skippedMissingSubscriptionArticles > 0
        if !failedItems.isEmpty && writtenItemCount == 0 {
            outcome = .failed
        } else if hasIssues {
            outcome = writtenItemCount > 0 ? .partial : .skipped
        } else if writtenItemCount == 0 {
            outcome = .skipped
        } else {
            outcome = .completed
        }
    }

    var headline: String {
        switch outcome {
        case .completed: return String(localized: "恢复完成")
        case .partial: return String(localized: "部分完成")
        case .skipped: return String(localized: "无需更新或已跳过")
        case .failed: return String(localized: "恢复未完成")
        }
    }

    var formattedMessage: String {
        var parts: [String] = []
        if !summaryLines.isEmpty {
            parts.append(summaryLines.joined(separator: "\n"))
        }
        if !warnings.isEmpty {
            parts.append(warnings.joined(separator: "\n"))
        }
        if !failedItems.isEmpty {
            parts.append(String(localized: "失败项：\(failedItems.joined(separator: "、"))"))
        }
        return parts.isEmpty ? headline : parts.joined(separator: "\n\n")
    }
}

// MARK: - 协调器

@MainActor
final class LocalBackupCoordinator {
    private let sourceRepository: any SourceRepositoryProtocol
    private let progressRepository: any ProgressRepositoryProtocol
    private let bookDataStore: BackupBookDataStore?
    private let fetchSearchHistoryUseCase: FetchSearchHistoryUseCase
    private let saveSearchHistoryUseCase: SaveSearchHistoryUseCase
    private let localLibrary: LocalBookLibrary?
    private let userDefaults: UserDefaults
    private let appearanceLibrary: ReaderAppearanceLibrary?
    private let premiumGate: PremiumGate?
    private let appLogger: AppLogger?
    private let rssStoreFactory: @MainActor (UserDefaults) -> RSSSubscriptionStore
    private let deviceClass: ReaderLayoutPreset.DeviceClass?
    private let verticalSafeArea: BackupVerticalSafeArea?
    private let customCoversRootURL: URL
    private let readingModeOverrideStore: BookReadingModeOverrideStore?

    init(
        sourceRepository: any SourceRepositoryProtocol,
        progressRepository: any ProgressRepositoryProtocol,
        bookDataStore: BackupBookDataStore?,
        fetchSearchHistoryUseCase: FetchSearchHistoryUseCase,
        saveSearchHistoryUseCase: SaveSearchHistoryUseCase,
        localLibrary: LocalBookLibrary?,
        userDefaults: UserDefaults = .standard,
        appearanceLibrary: ReaderAppearanceLibrary? = nil,
        premiumGate: PremiumGate? = nil,
        appLogger: AppLogger? = nil,
        rssStoreFactory: @escaping @MainActor (UserDefaults) -> RSSSubscriptionStore = { RSSSubscriptionStore(userDefaults: $0) },
        deviceClass: ReaderLayoutPreset.DeviceClass? = nil,
        verticalSafeArea: BackupVerticalSafeArea? = nil,
        customCoversRootURL: URL = BookCustomCoverFiles.root,
        readingModeOverrideStore: BookReadingModeOverrideStore? = nil
    ) {
        self.sourceRepository = sourceRepository
        self.progressRepository = progressRepository
        self.bookDataStore = bookDataStore
        self.fetchSearchHistoryUseCase = fetchSearchHistoryUseCase
        self.saveSearchHistoryUseCase = saveSearchHistoryUseCase
        self.localLibrary = localLibrary
        self.userDefaults = userDefaults
        self.appearanceLibrary = appearanceLibrary ?? (userDefaults === UserDefaults.standard ? .shared : nil)
        self.premiumGate = premiumGate
        self.appLogger = appLogger
        self.rssStoreFactory = rssStoreFactory
        self.deviceClass = deviceClass
        self.verticalSafeArea = verticalSafeArea
        self.customCoversRootURL = customCoversRootURL
        self.readingModeOverrideStore = readingModeOverrideStore
    }

    // MARK: - 1. 导出清单统计（区分真实空集与读取失败；可按需仅统计指定模块以减少后台 IO）

    func loadExportInventory(for targetItems: Set<LocalBackupItemID>? = nil) async throws -> LocalBackupExportInventory {
        let scope = targetItems ?? Set(LocalBackupItemID.allCases)
        var failedReasons: [String] = []

        func loadResult<T>(_ label: String, _ work: () async throws -> T) async -> Result<T, Error> {
            do {
                return .success(try await work())
            } catch {
                failedReasons.append(String(localized: "\(label)：\(error.localizedDescription)"))
                return .failure(error)
            }
        }

        let needsSources = scope.contains(.sources)
        let sourcesResult: Result<[SourceSummary], Error> = needsSources
            ? await loadResult(String(localized: "书源")) { try await sourceRepository.fetchSummaries() }
            : .success([])

        let needsProgress = scope.contains(.bookshelf) || scope.contains(.readingProgress) || scope.contains(.readingHistory)
        let progressResult: Result<[ReadingProgressEntry], Error> = needsProgress
            ? await loadResult(String(localized: "书架与进度")) {
                let limit = max(50_000, try await progressRepository.count())
                return try await progressRepository.fetchAll(limit: limit)
            }
            : .success([])

        let storeUnavailable = ReaderError.storageFailure(String(localized: "数据库不可用"))
        let comicsResult: Result<[ComicReaderLocator], Error> = if !scope.contains(.readingProgress) {
            .success([])
        } else if let repo = bookDataStore?.comicProgress {
            await loadResult(String(localized: "漫画进度")) { try await repo.fetchAll() }
        } else {
            .failure(storeUnavailable)
        }
        let bookmarksResult: Result<[BookmarkEntry], Error> = if !scope.contains(.bookmarks) {
            .success([])
        } else if let repo = bookDataStore?.bookmarks {
            await loadResult(String(localized: "书签")) { try await repo.fetchAll() }
        } else {
            .failure(storeUnavailable)
        }
        let annotationsResult: Result<[BookAnnotationEntry], Error> = if !scope.contains(.highlights) && !scope.contains(.notes) {
            .success([])
        } else if let repo = bookDataStore?.annotations {
            await loadResult(String(localized: "划线与笔记")) { try await repo.fetchAll() }
        } else {
            .failure(storeUnavailable)
        }
        let extrasResult: Result<[BookExtraEntry], Error> = if !scope.contains(.bookshelf) && !scope.contains(.bookshelfGroups) {
            .success([])
        } else if let repo = bookDataStore?.bookExtras {
            await loadResult(String(localized: "书籍扩展资料")) { try await repo.fetchAll() }
        } else {
            .failure(storeUnavailable)
        }
        let needsLocalBooks = scope.contains(.bookshelf) || scope.contains(.bookshelfGroups)
            || scope.contains(.readingProgress) || scope.contains(.localBookOriginals)
        let localBooksResult: Result<[LocalBook], Error> = if needsLocalBooks, let localLibrary {
            await loadResult(String(localized: "本地书库")) { try await localLibrary.snapshotForBackup() }
        } else {
            .success([])
        }

        let rssStore = (scope.contains(.rssSubscriptions) || scope.contains(.rssArticles)) ? rssStoreFactory(userDefaults) : nil
        let rssSubsResult: Result<[RSSSubscription], RSSSubscriptionStoreError> = rssStore?.loadSubscriptionsResult() ?? .success([])
        if scope.contains(.rssSubscriptions), case .failure(let error) = rssSubsResult {
            failedReasons.append(String(localized: "RSS 订阅：\(error.localizedDescription)"))
        }
        let rssArticlesResult: Result<[RSSArticleRecord], RSSSubscriptionStoreError> = rssStore?.loadArticlesResult() ?? .success([])
        if scope.contains(.rssArticles), case .failure(let error) = rssArticlesResult {
            failedReasons.append(String(localized: "订阅文章：\(error.localizedDescription)"))
        }

        let searchCount = scope.contains(.searchHistory) ? fetchSearchHistoryUseCase.execute().count : 0
        let groups = scope.contains(.bookshelfGroups)
            ? BookshelfCustomGroups.decode(userDefaults.string(forKey: LocalBackupSettingPartition.bookshelfCustomGroupsKey) ?? "")
            : []
        let rawPresetObject = scope.contains(.layoutPresets) ? userDefaults.object(forKey: ReaderLayoutPresetStore.storageKey) : nil
        let presetState = scope.contains(.layoutPresets)
            ? ReaderLayoutPresetStore.migrateStoredLibraryIfNeeded(in: userDefaults, migrationSafeArea: nil)
            : nil
        let globalSplit = (scope.contains(.currentLayout) || scope.contains(.readingColors))
            ? hasGlobalAppearanceSplit()
            : (colors: nil, dayLayoutJSON: nil, nightLayoutJSON: nil)

        var validFontCount = 0
        var missingFontCount = 0
        var fontTotalBytes: Int64 = 0
        if scope.contains(.customFonts), let appearanceLibrary {
            for font in appearanceLibrary.fonts {
                if let info = appearanceLibrary.importedFontFileInfo(font) {
                    validFontCount += 1
                    fontTotalBytes += info.bytes
                } else {
                    missingFontCount += 1
                }
            }
        }

        var descriptors: [LocalBackupItemDescriptor] = []

        // 每个选项只读取自己的依赖，读取失败与有效空列表分别展示。
        func describe(_ id: LocalBackupItemID, _ make: () throws -> LocalBackupItemDescriptor) {
            guard scope.contains(id) else { return }
            do {
                descriptors.append(try make())
            } catch {
                descriptors.append(.init(id: id, isSelectable: false,
                    unavailableReason: String(localized: "读取失败：\(error.localizedDescription)"),
                    isErrorUnavailable: true))
            }
        }

        func countItem(_ id: LocalBackupItemID, _ unit: String, _ emptyReason: String, count: () throws -> Int) {
            describe(id) {
                let value = try count()
                return .init(id: id, countText: value > 0 ? "\(value) \(unit)" : nil,
                             isSelectable: value > 0, unavailableReason: value > 0 ? nil : emptyReason)
            }
        }

        describe(.bookshelf) {
            let progress = try progressResult.get()
            let extras = try extrasResult.get()
            let localBooks = try localBooksResult.get()
            var missingLocalCoverCount = 0
            if let localLibrary {
                for book in localBooks {
                    guard let cover = book.customCoverPath else { continue }
                    let bookDir = localLibrary.rootURL.appendingPathComponent(book.id, isDirectory: true)
                    guard let coverURL = try? LocalBookFiles.resource(cover, in: bookDir),
                          FileManager.default.fileExists(atPath: coverURL.path) else {
                        missingLocalCoverCount += 1
                        continue
                    }
                }
            }
            let shelfBookIDs = Set(progress.filter(\.isInBookshelf).map(\.bookID))
            let shelfExtras = extras.filter { shelfBookIDs.contains($0.bookID) }
            var missingOnlineCoverCount = 0
            var seenOnlineCoverPaths = Set<String>()
            var onlineCoverBytes: Int64 = 0
            for extra in shelfExtras {
                guard let cover = trimmedNonEmptyString(extra.customCover),
                      BookCustomCoverFiles.remoteAddress(cover) == nil else { continue }
                guard let coverURL = BookCustomCoverFiles.url(for: cover, in: customCoversRootURL),
                      let size = Self.regularFileBytes(at: coverURL),
                      size <= 20 * 1024 * 1024 else {
                    missingOnlineCoverCount += 1
                    continue
                }
                if seenOnlineCoverPaths.insert(coverURL.path).inserted {
                    onlineCoverBytes += size
                }
            }
            if missingLocalCoverCount > 0 {
                return .init(id: .bookshelf, isSelectable: false,
                    unavailableReason: String(localized: "有 \(missingLocalCoverCount) 本本地书自定义封面缺失，无法完整导出"),
                    isErrorUnavailable: true)
            }
            if missingOnlineCoverCount > 0 {
                return .init(id: .bookshelf, isSelectable: false,
                    unavailableReason: String(localized: "有 \(missingOnlineCoverCount) 本在线书自定义封面缺失或超出上限，无法完整导出"),
                    isErrorUnavailable: true)
            }
            let totalCount = shelfBookIDs.count + localBooks.count
            return .init(id: .bookshelf, countText: totalCount > 0 ? String(localized: "\(totalCount) 本") : nil,
                         estimatedBytes: onlineCoverBytes, hasExactByteSize: onlineCoverBytes > 0,
                         isSelectable: totalCount > 0, unavailableReason: totalCount > 0 ? nil : String(localized: "书架暂无书籍"))
        }

        describe(.bookshelfGroups) {
            let extras = try extrasResult.get()
            let localBooks = try localBooksResult.get()
            let available = !groups.isEmpty || extras.contains { trimmedNonEmptyString($0.groupID) != nil }
                || localBooks.contains { trimmedNonEmptyString($0.groupID) != nil }
            return .init(id: .bookshelfGroups, countText: groups.isEmpty ? nil : String(localized: "\(groups.count) 组"),
                         isSelectable: available, unavailableReason: available ? nil : String(localized: "暂无自定义分组"))
        }
        countItem(.readingProgress, String(localized: "条"), String(localized: "暂无阅读进度")) {
            let online = try progressResult.get().lazy.filter(LocalBackupRestorePlanBuilder.hasMeaningfulReadingProgress).count
            let comic = try comicsResult.get().count
            let local = try localBooksResult.get().lazy.compactMap(BackupLocalProgressRecord.init).count
            return online + comic + local
        }
        countItem(.readingHistory, String(localized: "条"), String(localized: "暂无未入架的阅读历史")) {
            try progressResult.get().lazy.filter { !$0.isInBookshelf }.count
        }
        countItem(.bookmarks, String(localized: "条"), String(localized: "暂无书签")) {
            try bookmarksResult.get().count
        }
        countItem(.highlights, String(localized: "处"), String(localized: "暂无划线")) {
            try annotationsResult.get().count
        }
        countItem(.notes, String(localized: "条"), String(localized: "暂无笔记")) {
            try annotationsResult.get().lazy.filter(\.hasNote).count
        }

        // 自定义字体
        if scope.contains(.customFonts) {
            let fontAvailable = validFontCount > 0 && missingFontCount == 0
            let fontReason: String? = missingFontCount > 0
                ? String(localized: "有 \(missingFontCount) 个字体文件缺失，无法完整导出")
                : (validFontCount == 0 ? String(localized: "未导入自定义字体") : nil)
            descriptors.append(LocalBackupItemDescriptor(
                id: .customFonts,
                countText: validFontCount > 0 ? String(localized: "\(validFontCount) 个") : nil,
                detailText: validFontCount > 0 ? String(localized: "字体文件，共 \(Self.formatBytes(fontTotalBytes))") : nil,
                estimatedBytes: fontTotalBytes,
                hasExactByteSize: fontAvailable,
                isSelectable: fontAvailable,
                unavailableReason: fontReason,
                isErrorUnavailable: missingFontCount > 0
            ))
        }

        // 当前排版 / 我的排版方案 / 阅读配色
        if scope.contains(.currentLayout) {
            let hasLayout = hasAnySettingKey(in: LocalBackupSettingPartition.currentLayoutKeys)
                || globalSplit.dayLayoutJSON != nil || globalSplit.nightLayoutJSON != nil
            descriptors.append(LocalBackupItemDescriptor(
                id: .currentLayout,
                isSelectable: hasLayout,
                unavailableReason: hasLayout ? nil : String(localized: "当前未调整默认排版")
            ))
        }
        if scope.contains(.layoutPresets) {
            if let presetState {
                let presetCount = presetState.customPresets.count
                descriptors.append(LocalBackupItemDescriptor(
                    id: .layoutPresets,
                    countText: presetCount > 0 ? String(localized: "\(presetCount) 套") : nil,
                    isSelectable: true
                ))
            } else if rawPresetObject != nil {
                descriptors.append(LocalBackupItemDescriptor(
                    id: .layoutPresets,
                    isSelectable: false,
                    unavailableReason: String(localized: "个人排版方案数据无法解析"),
                    isErrorUnavailable: true
                ))
            } else {
                descriptors.append(LocalBackupItemDescriptor(
                    id: .layoutPresets,
                    isSelectable: false,
                    unavailableReason: String(localized: "暂无保存的个人排版方案")
                ))
            }
        }
        if scope.contains(.readingColors) {
            let hasColors = hasAnySettingKey(in: LocalBackupSettingPartition.readingColorKeys) || globalSplit.colors != nil
            descriptors.append(LocalBackupItemDescriptor(
                id: .readingColors,
                isSelectable: hasColors,
                unavailableReason: hasColors ? nil : String(localized: "当前未自定义阅读配色")
            ))
        }

        countItem(.sources, String(localized: "个"), String(localized: "暂无书源")) {
            try sourcesResult.get().count
        }
        countItem(.searchHistory, String(localized: "条"), String(localized: "暂无搜索历史")) { searchCount }
        countItem(.rssSubscriptions, String(localized: "个"), String(localized: "暂无 RSS 订阅")) {
            try rssSubsResult.get().count
        }
        countItem(.rssArticles, String(localized: "篇"), String(localized: "暂无已保存文章")) {
            try rssArticlesResult.get().count
        }

        // 其余设置项（由 `LocalBackupRestorePlanBuilder.ordinarySettingModules` 统一驱动）
        for spec in LocalBackupRestorePlanBuilder.ordinarySettingModules where scope.contains(spec.id) {
            let exists = hasAnySettingKey(in: spec.allowedKeys)
            descriptors.append(LocalBackupItemDescriptor(
                id: spec.id,
                isSelectable: exists,
                unavailableReason: exists ? nil : spec.emptyReason
            ))
        }

        if scope.contains(.webDAVSettings) {
            let davEndpoint = userDefaults.string(forKey: "webdav.endpoint")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hasWebDAV = !davEndpoint.isEmpty
            descriptors.append(LocalBackupItemDescriptor(
                id: .webDAVSettings,
                isSelectable: hasWebDAV,
                unavailableReason: hasWebDAV ? nil : String(localized: "尚未配置 WebDAV 服务器")
            ))
        }

        describe(.localBookOriginals) {
            let localBooks = try localBooksResult.get()
            var validLocalBooks = 0
            var missingLocalBooks = 0
            var totalBytes: Int64 = 0
            if let localLibrary {
                for book in localBooks {
                    let originalURL = localLibrary.rootURL
                        .appendingPathComponent(book.id, isDirectory: true)
                        .appendingPathComponent(LocalBookArchive.originalName(book))
                    if let size = Self.regularFileBytes(at: originalURL) {
                        validLocalBooks += 1
                        totalBytes += size
                    } else {
                        missingLocalBooks += 1
                    }
                }
            }
            let selectable = validLocalBooks > 0 && missingLocalBooks == 0
            let reason: String? = missingLocalBooks > 0
                ? String(localized: "有 \(missingLocalBooks) 本本地书原文件缺失，无法完整打包")
                : (validLocalBooks == 0 ? String(localized: "未导入本地书籍原件") : nil)
            return .init(
                id: .localBookOriginals,
                countText: validLocalBooks > 0 ? String(localized: "\(validLocalBooks) 本") : nil,
                detailText: validLocalBooks > 0 ? String(localized: "EPUB、PDF 和 TXT，共 \(Self.formatBytes(totalBytes))") : nil,
                estimatedBytes: totalBytes,
                hasExactByteSize: selectable,
                isSelectable: selectable,
                unavailableReason: reason,
                isErrorUnavailable: missingLocalBooks > 0
            )
        }

        return LocalBackupExportInventory(descriptors: descriptors, failedReasons: failedReasons)
    }

    // MARK: - 2. 选择性导出为单个 .mtskarchive（严禁吞掉已选模块的读取错误）

    enum ICloudArchiveExportResult: Sendable {
        case skippedUnchanged
        case exported(archiveURL: URL, stagingDirectory: URL, fingerprint: String)
    }

    func exportBackup(selectedItems: Set<LocalBackupItemID>) async throws -> URL {
        let result = try await runSelectiveExport(
            selectedItems: selectedItems,
            requiredFeature: .backupExport,
            priority: .userInitiated,
            skipIfFingerprintMatches: nil,
            makeDestination: { _ in
                let formatter = DateFormatter()
                formatter.dateFormat = BackupSettingFormatLimits.dateFormat
                formatter.locale = Locale(identifier: "en_US_POSIX")
                return (
                    stagingPrefix: "mtsk-export-",
                    fileName: "mtsk-backup-\(formatter.string(from: Date())).\(LocalBackupArchiveFormat.fileExtension)"
                )
            },
            logLabel: "local backup"
        )
        guard case .exported(let archiveURL, _, _) = result else {
            throw LocalBackupArchiveError.emptySelection
        }
        return archiveURL
    }

    /// 供 iCloud 选择性备份复用的 `.mtskarchive` 导出：先算确定性指纹，未变化时直接跳过磁盘打包。
    func exportICloudArchive(
        selectedItems: Set<LocalBackupItemID>,
        skipIfFingerprintMatches previousFingerprint: String? = nil
    ) async throws -> ICloudArchiveExportResult {
        try await runSelectiveExport(
            selectedItems: selectedItems,
            requiredFeature: .iCloudBackup,
            priority: .utility,
            skipIfFingerprintMatches: previousFingerprint,
            makeDestination: { orderedItems in
                let kind = orderedItems.contains(.localBookOriginals) ? "books" : "data"
                return (
                    stagingPrefix: "icloud-backup-",
                    fileName: "mtsk-archive-\(kind)-\(UUID().uuidString).\(LocalBackupArchiveFormat.fileExtension)"
                )
            },
            logLabel: "icloud selective backup"
        )
    }

    private func runSelectiveExport(
        selectedItems: Set<LocalBackupItemID>,
        requiredFeature: PremiumFeature,
        priority: TaskPriority,
        skipIfFingerprintMatches previousFingerprint: String?,
        makeDestination: @escaping @Sendable ([LocalBackupItemID]) -> (stagingPrefix: String, fileName: String),
        logLabel: String
    ) async throws -> ICloudArchiveExportResult {
        try await PremiumBackupAccess.require(requiredFeature, using: premiumGate)
        let collected = try await collectExportData(selectedItems: selectedItems)

        let work = Task.detached(priority: priority) { () throws -> ICloudArchiveExportResult in
            try Task.checkCancellation()
            let prepared = try LocalBackupArchiveWriter.prepare(
                payload: collected.payload,
                includedItems: collected.orderedItems,
                assets: collected.assets
            )
            try Task.checkCancellation()
            let fingerprint = LocalBackupArchiveWriter.selectiveFingerprint(
                includedItems: collected.orderedItems,
                files: prepared.files
            )
            if let previousFingerprint, previousFingerprint == fingerprint {
                return .skippedUnchanged
            }

            let target = makeDestination(collected.orderedItems)
            let stagingDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(target.stagingPrefix)\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
            let destinationURL = stagingDirectory.appendingPathComponent(target.fileName)
            do {
                let writtenURL = try LocalBackupArchiveWriter.write(prepared: prepared, to: destinationURL)
                try Task.checkCancellation()
                return .exported(archiveURL: writtenURL, stagingDirectory: stagingDirectory, fingerprint: fingerprint)
            } catch {
                try? FileManager.default.removeItem(at: stagingDirectory)
                throw error
            }
        }
        let result = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
        if case .exported(_, let stagingDirectory, _) = result {
            do {
                try await PremiumBackupAccess.require(requiredFeature, using: premiumGate)
            } catch {
                try? FileManager.default.removeItem(at: stagingDirectory)
                throw error
            }
            appLogger?.log("\(logLabel) export ok: items=\(collected.orderedItems.count) assets=\(collected.assets.count)", category: .backup)
        }
        return result
    }

    private func collectExportData(
        selectedItems: Set<LocalBackupItemID>
    ) async throws -> (orderedItems: [LocalBackupItemID], payload: LocalBackupArchivePayload, assets: [LocalBackupAssetFile]) {
        guard !selectedItems.isEmpty else {
            throw LocalBackupArchiveError.emptySelection
        }

        let orderedItems = LocalBackupItemID.allCases.filter { selectedItems.contains($0) }
        var payload = LocalBackupArchivePayload()
        var assets: [LocalBackupAssetFile] = []

        let needsProgress = selectedItems.contains(.bookshelf)
            || selectedItems.contains(.readingProgress)
            || selectedItems.contains(.readingHistory)
        let allProgress: [ReadingProgressEntry]
        if needsProgress {
            let limit = max(50_000, try await progressRepository.count())
            allProgress = try await progressRepository.fetchAll(limit: limit)
        } else {
            allProgress = []
        }

        let needsExtras = selectedItems.contains(.bookshelf) || selectedItems.contains(.bookshelfGroups)
        let allExtras: [BookExtraEntry]
        if needsExtras {
            guard let extrasRepo = bookDataStore?.bookExtras else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "书籍扩展资料仓库不可用，无法导出书架或分组。"))
            }
            allExtras = try await extrasRepo.fetchAll()
        } else {
            allExtras = []
        }

        let needsLocalBooks = selectedItems.contains(.bookshelf)
            || selectedItems.contains(.bookshelfGroups)
            || selectedItems.contains(.readingProgress)
            || selectedItems.contains(.localBookOriginals)
        let localBooks: [LocalBook]
        if needsLocalBooks, let localLibrary {
            localBooks = try await localLibrary.snapshotForBackup()
        } else {
            localBooks = []
        }

        if selectedItems.contains(.bookshelf) {
            let shelfProgress = allProgress.filter(\.isInBookshelf)
            let shelfBookIDs = Set(shelfProgress.map(\.bookID))
            let onlineBooks = shelfProgress.map(BackupShelfBookRecord.init)
            var addedOnlineCoverPaths = Set<String>()
            let shelfExtras = allExtras.filter { shelfBookIDs.contains($0.bookID) }
            var onlineExtras: [BackupShelfBookExtraRecord] = []
            onlineExtras.reserveCapacity(shelfExtras.count)
            for extra in shelfExtras {
                let remoteCover = BookCustomCoverFiles.remoteAddress(extra.customCover)
                var coverArchivePath: String?
                if remoteCover == nil, let name = trimmedNonEmptyString(extra.customCover) {
                    guard let coverURL = BookCustomCoverFiles.url(for: name, in: customCoversRootURL),
                          Self.regularFileBytes(at: coverURL) != nil else {
                        throw LocalBackupArchiveError.missingAsset(String(localized: "在线书自定义封面缺失或文件名无效：\(name)"))
                    }
                    let digest = try await Task.detached(priority: .userInitiated) {
                        try ICloudBackupPackage.digest(coverURL, limit: 20 * 1024 * 1024)
                    }.value
                    let archivePath = "covers/online/\(digest.sha256).jpg"
                    if addedOnlineCoverPaths.insert(archivePath).inserted {
                        assets.append(LocalBackupAssetFile(
                            archivePath: archivePath,
                            sourceURL: coverURL,
                            maximumBytes: 20 * 1024 * 1024,
                            precomputedEntry: digest
                        ))
                    }
                    coverArchivePath = archivePath
                }
                onlineExtras.append(BackupShelfBookExtraRecord(extra, cover: remoteCover, coverPath: coverArchivePath))
            }
            var localMetadata: [BackupLocalBookShelfMetadataRecord] = []
            for book in localBooks {
                var coverArchivePath: String?
                if let localLibrary, let cover = book.customCoverPath {
                    let bookDir = localLibrary.rootURL.appendingPathComponent(book.id, isDirectory: true)
                    let coverURL = try LocalBookFiles.resource(cover, in: bookDir)
                    guard FileManager.default.fileExists(atPath: coverURL.path) else {
                        throw LocalBackupArchiveError.missingAsset(String(localized: "本地书《\(book.title)》的自定义封面已缺失，无法完整导出书架。"))
                    }
                    let path = "covers/\(book.id)/\(coverURL.lastPathComponent)"
                    assets.append(LocalBackupAssetFile(
                        archivePath: path,
                        sourceURL: coverURL,
                        maximumBytes: 20 * 1024 * 1024
                    ))
                    coverArchivePath = path
                }
                localMetadata.append(BackupLocalBookShelfMetadataRecord(book, coverPath: coverArchivePath))
            }
            payload.bookshelf = BackupBookshelfPayload(
                onlineBooks: onlineBooks,
                onlineExtras: onlineExtras,
                readingModeOverrideJSON: userDefaults.string(forKey: LocalBackupSettingPartition.bookReadingModeOverrideKey),
                localMetadata: localMetadata
            )
        }

        if selectedItems.contains(.bookshelfGroups) {
            var assignments: [BackupBookGroupAssignment] = []
            for extra in allExtras {
                if let groupID = extra.groupID?.trimmingCharacters(in: .whitespacesAndNewlines), !groupID.isEmpty {
                    assignments.append(BackupBookGroupAssignment(scope: .online, bookID: extra.bookID, groupID: groupID))
                }
            }
            for book in localBooks {
                if let groupID = book.groupID?.trimmingCharacters(in: .whitespacesAndNewlines), !groupID.isEmpty {
                    assignments.append(BackupBookGroupAssignment(scope: .local, bookID: book.id, groupID: groupID))
                }
            }
            payload.bookshelfGroups = BackupBookshelfGroupsPayload(
                customGroupsJSON: userDefaults.string(forKey: LocalBackupSettingPartition.bookshelfCustomGroupsKey),
                assignments: assignments
            )
        }

        if selectedItems.contains(.readingProgress) {
            let online = allProgress.compactMap(BackupOnlineProgressRecord.init)
            guard let comicRepo = bookDataStore?.comicProgress else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "漫画进度仓库不可用，无法导出阅读进度。"))
            }
            let comics = try await comicRepo.fetchAll()
            let local = localBooks.compactMap(BackupLocalProgressRecord.init)
            payload.readingProgress = BackupReadingProgressPayload(online: online, comic: comics, local: local)
        }

        if selectedItems.contains(.readingHistory) {
            payload.readingHistory = allProgress.filter { !$0.isInBookshelf }.map(BackupShelfBookRecord.init)
        }

        if selectedItems.contains(.bookmarks) {
            guard let bookmarksRepo = bookDataStore?.bookmarks else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "书签仓库不可用，无法导出书签。"))
            }
            payload.bookmarks = try await bookmarksRepo.fetchAll()
        }

        if selectedItems.contains(.highlights) || selectedItems.contains(.notes) {
            guard let annotationsRepo = bookDataStore?.annotations else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "标注仓库不可用，无法导出划线或笔记。"))
            }
            let allAnnotations = try await annotationsRepo.fetchAll()
            if selectedItems.contains(.highlights) {
                payload.highlights = allAnnotations.map(LocalBackupRestorePlanBuilder.makeHighlightRecord(from:))
            }
            if selectedItems.contains(.notes) {
                payload.notes = allAnnotations.compactMap(LocalBackupRestorePlanBuilder.makeNoteRecord(from:))
            }
        }

        if selectedItems.contains(.customFonts) {
            guard let appearanceLibrary else {
                throw LocalBackupArchiveError.missingAsset(String(localized: "字体库不可用，无法导出自定义字体。"))
            }
            var fontRecords: [BackupFontRecord] = []
            var seenFileHashes = Set<String>()
            for font in appearanceLibrary.fonts {
                guard let info = appearanceLibrary.importedFontFileInfo(font) else {
                    throw LocalBackupArchiveError.missingAsset(String(localized: "字体文件「\(font.title)」已缺失，无法导出自定义字体。"))
                }
                let digest = try await Task.detached(priority: .userInitiated) {
                    try ICloudBackupPackage.digest(info.url, limit: LocalBackupArchiveFormat.maximumFontFileBytes)
                }.value
                let ext = info.url.pathExtension.isEmpty ? "ttf" : info.url.pathExtension.lowercased()
                let archivePath = "fonts/\(digest.sha256).\(ext)"
                if seenFileHashes.insert(digest.sha256).inserted {
                    assets.append(LocalBackupAssetFile(
                        archivePath: archivePath,
                        sourceURL: info.url,
                        maximumBytes: LocalBackupArchiveFormat.maximumFontFileBytes,
                        precomputedEntry: digest
                    ))
                }
                fontRecords.append(BackupFontRecord(
                    postScriptName: font.postScriptName,
                    title: font.title,
                    fileExtension: ext,
                    archivePath: archivePath,
                    bytes: digest.bytes,
                    sha256: digest.sha256
                ))
            }
            payload.customFonts = fontRecords
        }

        let globalSplit = hasGlobalAppearanceSplit()
        if selectedItems.contains(.currentLayout) {
            let settings = BackupPreferenceCodec.collectRecords(for: LocalBackupSettingPartition.currentLayoutKeys, from: userDefaults)
            let fontName = userDefaults.string(forKey: "tr_fontName")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let displayName = appearanceLibrary?.fonts.first(where: { $0.postScriptName == fontName })?.title
            payload.currentLayout = BackupCurrentLayoutPayload(
                settings: settings,
                fontDisplayName: displayName,
                globalDayLayoutJSON: globalSplit.dayLayoutJSON,
                globalNightLayoutJSON: globalSplit.nightLayoutJSON
            )
        }
        if selectedItems.contains(.layoutPresets) {
            if let presetState = ReaderLayoutPresetStore.migrateStoredLibraryIfNeeded(in: userDefaults, migrationSafeArea: nil),
               let encoded = ReaderLayoutPresetStore.encodeSerializedLibrary(presetState) {
                payload.layoutPresetsSettings = [
                    BackupSettingRecord(
                        key: ReaderLayoutPresetStore.storageKey,
                        kind: .string,
                        value: encoded
                    )
                ]
            } else if userDefaults.object(forKey: ReaderLayoutPresetStore.storageKey) != nil {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "个人排版方案数据无法解析，无法导出。"))
            }
        }
        if selectedItems.contains(.readingColors) {
            payload.readingColors = BackupReadingColorsPayload(
                settings: BackupPreferenceCodec.collectRecords(for: LocalBackupSettingPartition.readingColorKeys, from: userDefaults),
                globalAppearanceColors: globalSplit.colors
            )
        }
        if selectedItems.contains(.sources) {
            payload.sources = try await sourceRepository.fetchAll()
        }
        if selectedItems.contains(.searchHistory) {
            payload.searchHistory = fetchSearchHistoryUseCase.execute().map(\.keyword)
        }

        let rssStore = rssStoreFactory(userDefaults)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if selectedItems.contains(.rssSubscriptions) {
            let subs = try rssStore.loadSubscriptionsResult().get()
            let json = String(data: try encoder.encode(subs), encoding: .utf8) ?? "[]"
            payload.rssSubscriptions = BackupRSSSubscriptionsPayload(subscriptionsJSON: json)
        }
        if selectedItems.contains(.rssArticles) {
            let articles = try rssStore.loadArticlesResult().get()
            let json = String(data: try encoder.encode(articles), encoding: .utf8) ?? "[]"
            payload.rssArticles = BackupRSSArticlesPayload(articlesJSON: json)
        }

        for spec in LocalBackupRestorePlanBuilder.ordinarySettingModules where selectedItems.contains(spec.id) {
            payload[keyPath: spec.keyPath] = BackupPreferenceCodec.collectRecords(for: spec.allowedKeys, from: userDefaults)
        }
        if selectedItems.contains(.webDAVSettings) {
            let endpoint = userDefaults.string(forKey: "webdav.endpoint")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let username = userDefaults.string(forKey: "webdav.username")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let interval = userDefaults.object(forKey: "webdav.autoSyncIntervalHours") as? Int
            let restoreStrategy = userDefaults.string(forKey: "webdav.restoreStrategy")
            payload.webDAVConnection = BackupWebDAVConnectionRecord(
                endpoint: endpoint,
                username: username,
                autoSyncIntervalHours: interval,
                restoreStrategy: restoreStrategy
            )
        }
        if selectedItems.contains(.localBookOriginals) {
            guard let localLibrary else {
                throw LocalBackupArchiveError.missingAsset(String(localized: "本地书库不可用，无法导出本地书籍原件。"))
            }
            guard !localBooks.contains(where: { $0.pendingArchiveRestore == true }) else {
                throw LocalBookArchiveError.invalid("本地书库仍有未完成的恢复，请先重试恢复后再备份。")
            }
            var originals: [BackupLocalOriginalRecord] = []
            for book in localBooks {
                let originalURL = localLibrary.rootURL
                    .appendingPathComponent(book.id, isDirectory: true)
                    .appendingPathComponent(LocalBookArchive.originalName(book))
                guard FileManager.default.fileExists(atPath: originalURL.path) else {
                    throw LocalBackupArchiveError.missingAsset(String(localized: "本地书《\(book.title)》的原文件已缺失，无法完整打包。"))
                }
                let digest = try await Task.detached(priority: .userInitiated) {
                    try ICloudBackupPackage.digest(originalURL, limit: Int64(LocalBook.maximumImportBytes))
                }.value
                let archivePath = "books/\(book.id)/\(LocalBookArchive.originalName(book))"
                assets.append(LocalBackupAssetFile(
                    archivePath: archivePath,
                    sourceURL: originalURL,
                    maximumBytes: Int64(LocalBook.maximumImportBytes),
                    precomputedEntry: digest
                ))
                originals.append(BackupLocalOriginalRecord(
                    id: book.id,
                    title: book.title,
                    author: book.author,
                    formatRaw: book.format.rawValue,
                    importedAt: book.importedAt,
                    archivePath: archivePath,
                    bytes: digest.bytes,
                    sha256: digest.sha256
                ))
            }
            payload.localBookOriginals = originals
        }

        return (orderedItems: orderedItems, payload: payload, assets: assets)
    }

    // MARK: - 3. 统一校验与识别恢复文件

    /// 供已拷贝到本地临时目录的 `.mtskarchive`（如 iCloud 下载件）直接复用同一套校验与恢复计划，避免重复拷贝大文件。
    static func prepareStagedArchiveRestore(
        at archiveURL: URL,
        displayName: String,
        stagingDirectoryToCleanup: URL
    ) async throws -> PreparedLocalBackupRestore {
        let work = Task.detached(priority: .userInitiated) {
            try LocalBackupArchiveReader.readAndValidateArchive(at: archiveURL)
        }
        do {
            let archive = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
            let prepared = try Self.makePreparedArchive(
                archive,
                fileName: displayName,
                stagingDirectoryToCleanup: nil
            )
            // 已全量解压并校验到 archive.extractedRootURL，立即释放原始压缩包暂存目录以防大书库占双倍临时空间。
            try? FileManager.default.removeItem(at: stagingDirectoryToCleanup)
            return prepared
        } catch {
            try? FileManager.default.removeItem(at: stagingDirectoryToCleanup)
            throw error
        }
    }

    private static func makePreparedArchive(
        _ archive: ValidatedLocalBackupArchive,
        fileName: String,
        stagingDirectoryToCleanup: URL?
    ) throws -> PreparedLocalBackupRestore {
        let normalized = try LocalBackupRestorePlanBuilder.validateAndNormalize(
            LocalBackupRestorePlanBuilder.adaptArchive(archive)
        )
        return PreparedLocalBackupRestore(
            fileName: fileName,
            exportedAt: archive.manifest.exportedAt,
            sourceFormat: .archive,
            descriptors: LocalBackupRestorePlanBuilder.buildDescriptors(for: normalized),
            normalized: normalized,
            archive: archive,
            stagingDirectoryToCleanup: stagingDirectoryToCleanup
        )
    }

    func inspectRestoreSource(at pickedURL: URL) async throws -> PreparedLocalBackupRestore {
        let ext = pickedURL.pathExtension.lowercased()
        let fileName = pickedURL.lastPathComponent
        if ext == ConfigTransferPackage.fileExtension {
            throw LocalBackupArchiveError.configurationFileDetected
        }

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mtsk-restore-src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let stagedFile = stagingDir.appendingPathComponent(fileName)

        func prepareArchive(_ archive: ValidatedLocalBackupArchive) throws -> PreparedLocalBackupRestore {
            let prepared = try Self.makePreparedArchive(archive, fileName: fileName, stagingDirectoryToCleanup: nil)
            try? FileManager.default.removeItem(at: stagingDir)
            return prepared
        }

        do {
            let isZip = try await Task.detached(priority: .userInitiated) {
                try BackupFileLoader.copyCoordinatedFile(from: pickedURL, to: stagedFile)
                return LocalBackupArchiveReader.isZipFile(at: stagedFile)
            }.value

            if isZip {
                if ext == LocalBackupArchiveFormat.fileExtension {
                    let archive = try await Task.detached(priority: .userInitiated) {
                        try LocalBackupArchiveReader.readAndValidateArchive(at: stagedFile)
                    }.value
                    return try prepareArchive(archive)
                }

                // 兼容检查旧版 `LocalBookArchive` ZIP（解包一次并随 PreparedLocalBackupRestore 释放）
                let zipStaging = FileManager.default.temporaryDirectory
                    .appendingPathComponent("localbooks-restore-plan-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: zipStaging, withIntermediateDirectories: true)
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try LocalBookArchive.extractForSelectiveRestore(from: stagedFile, to: zipStaging)
                    }.value
                    let manifestURL = zipStaging.appendingPathComponent(LocalBookArchive.manifestName)
                    if FileManager.default.fileExists(atPath: manifestURL.path) {
                        let manifestData = try ICloudBackupPackage.readBounded(manifestURL, maximumBytes: LocalBookArchive.maximumManifestBytes)
                        let decoder = JSONDecoder()
                        decoder.dateDecodingStrategy = .iso8601
                        let manifest = try decoder.decode(LocalBookArchiveManifest.self, from: manifestData)
                        guard (1...LocalBookArchiveManifest.currentVersion).contains(manifest.version),
                              manifest.books.count <= LocalBookArchive.maximumBooks else {
                            throw LocalBackupArchiveError.invalidArchive(String(localized: "本地书库备份文件已损坏或版本不受支持。"))
                        }
                        let normalized = try LocalBackupRestorePlanBuilder.validateAndNormalize(
                            LocalBackupRestorePlanBuilder.adaptLegacyLocalBooksZip(manifest: manifest)
                        )
                        let descriptors = LocalBackupRestorePlanBuilder.buildDescriptors(for: normalized)
                        guard !descriptors.isEmpty else {
                            throw LocalBackupArchiveError.invalidArchive(String(localized: "备份文件中没有可恢复的本地书籍。"))
                        }
                        return PreparedLocalBackupRestore(
                            fileName: fileName,
                            exportedAt: manifest.exportedAt,
                            sourceFormat: .legacyLocalBooksZip,
                            descriptors: descriptors,
                            normalized: normalized,
                            legacyLocalBooksStagingURL: zipStaging,
                            stagingDirectoryToCleanup: stagingDir
                        )
                    }
                    try? FileManager.default.removeItem(at: zipStaging)
                } catch {
                    try? FileManager.default.removeItem(at: zipStaging)
                    throw error
                }

                // 可能是改了扩展名的 `.mtskarchive`
                if let archive = try? await Task.detached(priority: .userInitiated, operation: {
                    try LocalBackupArchiveReader.readAndValidateArchive(at: stagedFile)
                }).value {
                    return try prepareArchive(archive)
                }
                throw LocalBackupArchiveError.invalidArchive(String(localized: "无法识别这个 ZIP 文件。普通压缩包和书架整本导出 ZIP 不能作为恢复备份。"))
            }

            // JSON / `.mtskbackup` 路径（先识别误改后缀的配置文件）
            let data = try await Task.detached(priority: .userInitiated) {
                try BackupFileLoader.readBackupDataSync(from: stagedFile)
            }.value
            if let inspection = ExternalJSONStructureInspector.inspect(data: data),
               inspection.formatValue == ConfigTransferPackage.formatIdentifier {
                try? FileManager.default.removeItem(at: stagingDir)
                throw LocalBackupArchiveError.configurationFileDetected
            }
            let (package, _) = try await Task.detached(priority: .userInitiated) {
                try MeViewModel.inspectBackup(from: data)
            }.value
            let normalized = try LocalBackupRestorePlanBuilder.validateAndNormalize(
                LocalBackupRestorePlanBuilder.adaptLegacyPackage(package)
            )
            let descriptors = LocalBackupRestorePlanBuilder.buildDescriptors(for: normalized)
            guard !descriptors.isEmpty else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份文件中没有可恢复的数据。"))
            }
            return PreparedLocalBackupRestore(
                fileName: fileName,
                exportedAt: package.exportedAt,
                sourceFormat: .legacyBackup(category: package.category),
                descriptors: descriptors,
                normalized: normalized,
                stagingDirectoryToCleanup: stagingDir
            )
        } catch {
            try? FileManager.default.removeItem(at: stagingDir)
            throw error
        }
    }

    // MARK: - 4. 影响预览与统一执行

    func makeImpactPreview(
        for prepared: PreparedLocalBackupRestore,
        selectedItems: Set<LocalBackupItemID>
    ) -> LocalBackupRestoreImpactPreview {
        LocalBackupRestorePlanBuilder.makeImpactPreview(
            for: prepared,
            selectedItems: selectedItems,
            userDefaults: userDefaults
        )
    }

    func executeRestore(
        prepared: PreparedLocalBackupRestore,
        selectedItems: Set<LocalBackupItemID>
    ) async throws -> LocalBackupRestoreReport {
        let validSelection = selectedItems.intersection(prepared.availableIDs)
        guard !validSelection.isEmpty else {
            throw LocalBackupArchiveError.emptySelection
        }
        let writer = LocalBackupModuleWriter(
            sourceRepository: sourceRepository,
            progressRepository: progressRepository,
            bookDataStore: bookDataStore,
            saveSearchHistoryUseCase: saveSearchHistoryUseCase,
            localLibrary: localLibrary,
            userDefaults: userDefaults,
            appearanceLibrary: appearanceLibrary,
            rssStoreFactory: rssStoreFactory,
            deviceClass: deviceClass,
            verticalSafeArea: verticalSafeArea,
            customCoversRootURL: customCoversRootURL,
            readingModeOverrideStore: readingModeOverrideStore
        )
        let report = await writer.restore(prepared: prepared, selectedItems: validSelection)
        appLogger?.log("local backup restore done: outcome=\(report.outcome) failed=\(report.failedItems.count)", category: .backup)
        return report
    }

    // MARK: - 辅助工具

    private func hasAnySettingKey(in keys: Set<String>) -> Bool {
        keys.contains { userDefaults.object(forKey: $0) != nil }
    }

    private func hasGlobalAppearanceSplit() -> (colors: BackupGlobalAppearanceColorRecord?, dayLayoutJSON: String?, nightLayoutJSON: String?) {
        guard let json = userDefaults.string(forKey: LocalBackupSettingPartition.globalAppearanceKey) else {
            return (nil, nil, nil)
        }
        return LocalBackupSettingPartition.splitGlobalAppearanceJSON(json)
    }

    private static func regularFileBytes(at url: URL) -> Int64? {
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
              values[.type] as? FileAttributeType == .typeRegular,
              let size = (values[.size] as? NSNumber)?.int64Value,
              size > 0 else {
            return nil
        }
        return size
    }

    nonisolated static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
