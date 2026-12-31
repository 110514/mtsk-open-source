//
//  LocalBackupModuleWriter.swift
//  mtsk
//
//  统一的本地备份模块写入器：`.mtskarchive`、旧版 `.mtskbackup`/`.json` 与旧 `LocalBookArchive` `.zip`
//  经 `LocalBackupRestorePlanBuilder` 规范化后全部走这里，确保同一个字段只有一条最终写入路径。
//  纯 Foundation，不依赖 SwiftUI / UIKit / DependencyContainer / LibArchiveKit。
//

import Foundation
import CryptoKit

@MainActor
struct LocalBackupModuleWriter {
    let sourceRepository: any SourceRepositoryProtocol
    let progressRepository: any ProgressRepositoryProtocol
    let bookDataStore: BackupBookDataStore?
    let saveSearchHistoryUseCase: SaveSearchHistoryUseCase
    let localLibrary: LocalBookLibrary?
    let userDefaults: UserDefaults
    let appearanceLibrary: ReaderAppearanceLibrary?
    var rssStoreFactory: @MainActor (UserDefaults) -> RSSSubscriptionStore = { RSSSubscriptionStore(userDefaults: $0) }
    var deviceClass: ReaderLayoutPreset.DeviceClass? = nil
    var verticalSafeArea: BackupVerticalSafeArea? = nil
    var customCoversRootURL: URL = BookCustomCoverFiles.root
    var readingModeOverrideStore: BookReadingModeOverrideStore? = nil

    private struct RestoreExecutionState {
        var report = LocalBackupRestoreReport()
        var didChangeBookshelf = false
        var didChangeSettings = false
        var didChangeGlobalAppearance = false
        var didChangeLayoutPresets = false
        var restoredLocalBookIDs = Set<String>()
        /// 任务内惰性在线索引：全量恢复至多全表读取 1 次，纯设置恢复 0 次；仅在写入成功后回写缓存。
        var onlineEntriesByID: [String: ReadingProgressEntry]? = nil
        var onlineBookIDs: Set<String>? = nil
        var localKnownBookIDs: Set<String>? = nil
    }

    private struct PendingAnnotationFieldState: Codable, Equatable {
        var pendingHighlightAt: Date?
        var pendingNoteAt: Date?
        var expectedStyleRaw: String?
        var expectedColorRaw: String?
        /// 仅存笔记原文的 SHA-256 摘要，避免在 UserDefaults 中额外留存笔记明文。
        var expectedNoteTextHash: String?

        var isEmpty: Bool {
            pendingHighlightAt == nil && pendingNoteAt == nil
        }

        static func noteDigest(_ text: String?) -> String? {
            guard let text else { return nil }
            let data = Data(text.utf8)
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }

    func restore(
        prepared: PreparedLocalBackupRestore,
        selectedItems: Set<LocalBackupItemID>
    ) async -> LocalBackupRestoreReport {
        let normalized = prepared.normalized
        let payload = normalized.payload
        let validSelection = selectedItems.intersection(prepared.availableIDs)
        var state = RestoreExecutionState()

        func resolveAsset(_ path: String) -> URL? {
            normalized.resolveAssetURL(
                archivePath: path,
                archive: prepared.archive,
                legacyZipStagingRoot: prepared.legacyLocalBooksStagingURL
            )
        }

        // 1. 自定义字体（先恢复字体，再处理排版）
        if validSelection.contains(.customFonts), let fontRecords = payload.customFonts {
            await runModule(label: String(localized: "自定义字体"), state: &state) { state in
                try await restoreFonts(fontRecords, resolveAsset: resolveAsset, into: &state.report)
            }
        }

        // 2. 本地书籍原件（仅导入原文件，保留可信书名，不自动带入进度/分组）
        if validSelection.contains(.localBookOriginals), let originals = payload.localBookOriginals {
            await runModule(label: String(localized: "本地书籍原件"), state: &state) { state in
                let outcome = try await restoreLocalBookOriginals(originals, resolveAsset: resolveAsset, into: &state.report)
                state.restoredLocalBookIDs.formUnion(outcome.knownIDs)
                if outcome.didImport { state.didChangeBookshelf = true }
            }
        }

        // 3. 书源
        if validSelection.contains(.sources), let sources = payload.sources {
            await runModule(label: String(localized: "书源"), state: &state) { state in
                try await restoreSources(sources, manualOrder: payload.sourceManualOrder, alreadyValidated: normalized.sourcesValidated, into: &state.report)
            }
        }

        // 4. 书架（不改阅读位置、分组、书签和笔记）
        if validSelection.contains(.bookshelf), let shelf = payload.bookshelf {
            await runModule(label: String(localized: "书架"), state: &state) { state in
                try await restoreBookshelf(shelf, resolveAsset: resolveAsset, state: &state)
            }
        }

        // 5. 阅读历史（严格不改写章节、偏移、定位或书架状态）
        if validSelection.contains(.readingHistory), let history = payload.readingHistory {
            await runModule(label: String(localized: "阅读历史"), state: &state) { state in
                try await restoreReadingHistory(history, state: &state)
            }
        }

        // 6. 书架分组（同时处理在线与本地，不改封面和进度）
        if validSelection.contains(.bookshelfGroups), let groupsPayload = payload.bookshelfGroups {
            await runModule(label: String(localized: "书架分组"), state: &state) { state in
                try await restoreBookshelfGroups(groupsPayload, state: &state)
            }
        }

        // 7. 阅读进度（保留已有在架状态，不自动入架）
        if validSelection.contains(.readingProgress), let progressPayload = payload.readingProgress {
            await runModule(label: String(localized: "阅读进度"), state: &state) { state in
                try await restoreReadingProgress(progressPayload, state: &state)
            }
        }

        // 8. 书签与划线/笔记分别独立执行，书签数据库异常不得中断无依赖的划线/笔记恢复。
        if validSelection.contains(.bookmarks) {
            await runModule(label: String(localized: "书签"), state: &state) { state in
                let bookmarks = payload.bookmarks ?? []
                let knownBookIDs: Set<String> = bookmarks.isEmpty ? [] : try await currentKnownBookIDs(state: &state)
                try await restoreBookmarks(
                    bookmarks,
                    legacyBookmarksArray: normalized.legacyBookmarksArray,
                    knownBookIDs: knownBookIDs,
                    into: &state.report
                )
            }
        }
        if validSelection.contains(.highlights) || validSelection.contains(.notes) {
            await runModule(label: String(localized: "划线与笔记"), state: &state) { state in
                let knownBookIDs = try await currentKnownBookIDs(state: &state)
                try await restoreHighlightsAndNotes(
                    highlights: validSelection.contains(.highlights) ? payload.highlights : nil,
                    notes: validSelection.contains(.notes) ? payload.notes : nil,
                    knownBookIDs: knownBookIDs,
                    into: &state.report
                )
            }
        }

        // 9. 当前排版
        if validSelection.contains(.currentLayout), let layoutPayload = payload.currentLayout {
            await runModule(label: String(localized: "当前排版"), state: &state) { state in
                let changed = try applyCurrentLayout(layoutPayload, into: &state.report)
                if changed {
                    state.didChangeSettings = true
                    state.report.writtenItemCount += 1
                    if layoutPayload.globalDayLayoutJSON != nil || layoutPayload.globalNightLayoutJSON != nil {
                        state.didChangeGlobalAppearance = true
                    }
                }
            }
        }

        // 10. 我的排版方案（只恢复方案库，不切换当前排版）
        if validSelection.contains(.layoutPresets), let presetSettings = payload.layoutPresetsSettings {
            await runModule(label: String(localized: "我的排版方案"), state: &state) { state in
                _ = try BackupSettingsTransfer.apply(
                    presetSettings,
                    userDefaults: userDefaults,
                    appearanceLibrary: appearanceLibrary,
                    emitNotifications: false
                )
                state.didChangeLayoutPresets = true
                state.didChangeSettings = true
                state.report.writtenItemCount += 1
                state.report.summaryLines.append(String(localized: "我的排版方案：已恢复（未切换当前排版）"))
            }
        }

        // 11. 阅读配色（绝不使用备份中未选中的排版作为回退）
        if validSelection.contains(.readingColors), let colorsPayload = payload.readingColors {
            await runModule(label: String(localized: "阅读配色"), state: &state) { state in
                let changed = try applyReadingColors(colorsPayload, into: &state.report)
                if changed {
                    state.didChangeSettings = true
                    state.report.writtenItemCount += 1
                    if colorsPayload.globalAppearanceColors != nil {
                        state.didChangeGlobalAppearance = true
                    }
                }
            }
        }

        // 12. 搜索历史（严格遵循规范化语义，拒绝无效越界写入）
        if validSelection.contains(.searchHistory) {
            await runModule(label: String(localized: "搜索历史"), state: &state) { state in
                restoreSearchHistory(
                    items: payload.searchHistory,
                    mode: normalized.searchHistoryMode,
                    into: &state.report
                )
            }
        }

        // 13. RSS 订阅与订阅文章
        if validSelection.contains(.rssSubscriptions) || validSelection.contains(.rssArticles) {
            await runModule(label: String(localized: "RSS"), state: &state) { state in
                try restoreRSS(
                    subscriptionsJSON: validSelection.contains(.rssSubscriptions) ? payload.rssSubscriptions?.subscriptionsJSON : nil,
                    articlesJSON: validSelection.contains(.rssArticles) ? payload.rssArticles?.articlesJSON : nil,
                    into: &state.report
                )
            }
        }

        // 14. 独立设置组（统一走 `BackupSettingsTransfer.apply`，由末尾一次性发出通知）
        for spec in LocalBackupRestorePlanBuilder.ordinarySettingModules {
            guard validSelection.contains(spec.id),
                  let validatedItems = payload[keyPath: spec.keyPath] else { continue }
            await runModule(label: spec.label, state: &state) { state in
                _ = try BackupSettingsTransfer.apply(
                    validatedItems,
                    userDefaults: userDefaults,
                    appearanceLibrary: appearanceLibrary,
                    emitNotifications: false
                )
                if spec.id == .speechSettings {
                    state.report.summaryLines.append(String(localized: "听书设置：已恢复（未包含鉴权与密码）"))
                } else {
                    state.report.summaryLines.append(String(localized: "\(spec.label)：已恢复"))
                }
                state.report.writtenItemCount += 1
                state.didChangeSettings = true
            }
        }

        // 15. WebDAV 连接设置（缺失字段保留现值；目标实质变更时强制暂停自动上传并使远端状态失效）
        if validSelection.contains(.webDAVSettings), let dav = payload.webDAVConnection {
            await runModule(label: String(localized: "WebDAV 连接设置"), state: &state) { state in
                let change = WebDAVConnectionChangeGuard.applyConnectionChange(
                    endpoint: dav.endpoint,
                    username: dav.username,
                    intervalHours: dav.autoSyncIntervalHours,
                    restoreStrategy: dav.restoreStrategy,
                    in: userDefaults
                )
                state.didChangeSettings = true
                state.report.writtenItemCount += 1
                if change.didPauseAutoSync {
                    state.report.warnings.append(String(localized: "检测到 WebDAV 服务器或账号变化，已暂停自动备份，请重新验证密码后再手动开启。"))
                    state.report.summaryLines.append(String(localized: "WebDAV 连接设置：已更新并暂停自动备份"))
                } else if change.targetChanged {
                    state.report.summaryLines.append(String(localized: "WebDAV 连接设置：服务器或账号已变更，已清理旧远端状态"))
                } else {
                    state.report.summaryLines.append(String(localized: "WebDAV 连接设置：已更新（不含密码，未自动开启同步）"))
                }
            }
        }

        if !state.report.missingFontNames.isEmpty {
            let unique = Array(Set(state.report.missingFontNames)).sorted()
            state.report.warnings.append(String(localized: "本机缺少以下字体，已保留当前正文字体：\(unique.joined(separator: "、"))"))
        }
        if state.didChangeBookshelf {
            NotificationCenter.default.post(name: .bookshelfDidChange, object: nil)
        }
        if state.didChangeSettings {
            if state.didChangeGlobalAppearance {
                ReaderPreferencesStore.notifyGlobalAppearanceReloaded(in: userDefaults)
            }
            if state.didChangeLayoutPresets {
                ReaderLayoutPresetStore.notifyReloaded(in: userDefaults)
            }
            ReaderPreferencesStore.notifyStandardLayoutReloaded(in: userDefaults)
            NotificationCenter.default.post(
                name: .appConfigurationDidImport,
                object: nil,
                userInfo: [ConfigTransferService.defaultsUserInfoKey: userDefaults]
            )
        }
        state.report.finalizeOutcome()
        return state.report
    }

    // MARK: - 模块写入实现

    private func runModule(
        label: String,
        state: inout RestoreExecutionState,
        operation: (inout RestoreExecutionState) async throws -> Void
    ) async {
        do {
            try await operation(&state)
        } catch {
            state.report.failedItems.append(String(localized: "\(label)：\(error.localizedDescription)"))
        }
    }

    private func restoreFonts(
        _ fontRecords: [BackupFontRecord],
        resolveAsset: (String) -> URL?,
        into report: inout LocalBackupRestoreReport
    ) async throws {
        if let appearanceLibrary {
            var imported = 0
            var reused = 0
            for record in fontRecords {
                guard let fileURL = resolveAsset(record.archivePath) else {
                    report.failedItems.append(String(localized: "字体「\(record.title)」文件缺失"))
                    continue
                }
                do {
                    let outcome = try await appearanceLibrary.importFontForBackup(
                        from: fileURL,
                        expectedPostScriptName: record.postScriptName,
                        expectedSHA256: record.sha256
                    )
                    switch outcome {
                    case .imported:
                        imported += 1
                    case .reusedExisting:
                        reused += 1
                    case .conflictPreservedLocal(_, let title):
                        report.conflictingFontNames.append(title)
                    }
                } catch {
                    report.failedItems.append(String(localized: "字体「\(record.title)」：\(error.localizedDescription)"))
                }
            }
            report.writtenItemCount += imported
            report.skippedItemCount += reused
            var line = String(localized: "自定义字体：导入 \(imported) 个")
            if reused > 0 { line += String(localized: "，复用 \(reused) 个") }
            if !report.conflictingFontNames.isEmpty {
                line += String(localized: "，冲突保留本机 \(report.conflictingFontNames.count) 个")
                report.warnings.append(String(localized: "以下字体同名但内容不同，已保留本机版本：\(report.conflictingFontNames.joined(separator: "、"))"))
            }
            report.summaryLines.append(line)
        } else {
            report.failedItems.append(String(localized: "自定义字体（字体库不可用）"))
        }
    }

    private func restoreLocalBookOriginals(
        _ originals: [BackupLocalOriginalRecord],
        resolveAsset: (String) -> URL?,
        into report: inout LocalBackupRestoreReport
    ) async throws -> (knownIDs: Set<String>, didImport: Bool) {
        if let localLibrary {
            var importedCount = 0
            var skippedCount = 0
            var knownIDs = Set<String>()
            for record in originals {
                guard record.id.count == 64,
                      record.id.allSatisfy({ "0123456789abcdef".contains($0) }),
                      let format = LocalBook.Format(rawValue: record.formatRaw),
                      let fileURL = resolveAsset(record.archivePath) else {
                    report.failedItems.append(String(localized: "本地书《\(record.title)》原文件缺失或标识无效"))
                    continue
                }
                do {
                    let outcome = try await localLibrary.importOriginalForBackupRestore(
                        from: fileURL,
                        expectedBookID: record.id,
                        format: format,
                        fallbackTitle: record.title
                    )
                    switch outcome {
                    case .imported(let book):
                        importedCount += 1
                        knownIDs.insert(book.id)
                    case .alreadyExists(let book):
                        skippedCount += 1
                        knownIDs.insert(book.id)
                    case .hashMismatch:
                        report.failedItems.append(String(localized: "本地书《\(record.title)》校验不匹配"))
                    }
                } catch {
                    report.failedItems.append(String(localized: "本地书《\(record.title)》：\(error.localizedDescription)"))
                }
            }
            report.writtenItemCount += importedCount
            report.skippedItemCount += skippedCount
            var line = String(localized: "本地书籍原件：导入 \(importedCount) 本")
            if skippedCount > 0 { line += String(localized: "，保留已有 \(skippedCount) 本") }
            if importedCount > 0 || skippedCount > 0 {
                report.summaryLines.append(line)
            }
            return (knownIDs, importedCount > 0)
        } else {
            report.failedItems.append(String(localized: "本地书籍原件（本地书库不可用）"))
            return ([], false)
        }
    }

    private func restoreSources(
        _ sources: [StoredSource],
        manualOrder: [String]?,
        alreadyValidated: Bool,
        into report: inout LocalBackupRestoreReport
    ) async throws {
        let validated = alreadyValidated
            ? sources
            : try BackupPackage.validatedSources(sources, environment: .current)
        let localSources = try await sourceRepository.fetchAll()
        let localByAlias = Dictionary(localSources.map { ($0.alias, $0) }, uniquingKeysWith: { _, latest in latest })
        var count = 0
        var skipped = 0
        defer {
            report.writtenItemCount += count
            report.skippedItemCount += skipped
            if count > 0 || skipped > 0 {
                var line = String(localized: "书源：合并 \(count) 个")
                if skipped > 0 { line += String(localized: "，保留较新 \(skipped) 个") }
                report.summaryLines.append(line)
            }
        }
        var insertedAliases: [String] = []
        for source in validated {
            if let local = localByAlias[source.alias], local.updatedAt > source.updatedAt {
                skipped += 1
                continue
            }
            if try await sourceRepository.upsert(source) {
                insertedAliases.append(source.alias)
            }
            count += 1
        }
        // 只有备份明确带手动排序元数据（真正手动排序过）才在空库恢复时
        // 按元数据顺序重编号。旧备份/未排序备份无标记：走原有语义，
        // custom_order 保持 0、管理页按 weight DESC 展示——备份数组序是
        // fetchAll 的 weight ASC，无条件固化会把未排序列表反序锁死。
        // 合并进已有书库时不碰本地顺序，新源由 upsert 追加到末尾。
        if localSources.isEmpty, let manualOrder, !manualOrder.isEmpty {
            let inserted = Set(insertedAliases)
            var ordered = manualOrder.filter { inserted.contains($0) }
            ordered.append(contentsOf: insertedAliases.filter { !ordered.contains($0) })
            if ordered.count > 1 {
                let orders = SourceManualOrderPolicy.renumberedOrders(flattenedAliases: ordered)
                try? await sourceRepository.updateCustomOrders(orders)
                SourceManualOrderConfirmationStore(defaults: userDefaults).markConfirmed(aliases: ordered)
            }
        }
        if count == 0 && skipped == 0 {
            report.summaryLines.append(String(localized: "书源：合并 0 个"))
        }
    }

    private func preserve(_ existing: String?, fallback: String) -> String {
        guard let existing, !existing.isEmpty else { return fallback }
        return existing
    }

    /// 书架和历史共用展示字段，已有章节和定位只能由进度模块更新。
    private func mergeBook(
        _ record: BackupShelfBookRecord,
        addToShelf: Bool,
        state: inout RestoreExecutionState
    ) async throws -> Bool {
        let existing = state.onlineEntriesByID?[record.bookID]
        var updatedAt = existing?.updatedAt ?? (addToShelf ? Date(timeIntervalSince1970: 0) : record.updatedAt)
        if !addToShelf, let existing {
            let needsDisplayFill = (existing.bookTitle.isEmpty && !record.bookTitle.isEmpty)
                || (existing.author.isEmpty && !record.author.isEmpty)
                || (existing.coverURL.isEmpty && !record.coverURL.isEmpty)
            let canAdvanceTime = !existing.isInBookshelf && record.updatedAt > existing.updatedAt
                && !LocalBackupRestorePlanBuilder.hasMeaningfulReadingProgress(existing)
            guard needsDisplayFill || canAdvanceTime else { return false }
            if canAdvanceTime { updatedAt = record.updatedAt }
        }
        let createdAt = existing?.createdAt ?? record.createdAt
        let entry = ReadingProgressEntry(
            bookID: record.bookID,
            bookTitle: preserve(existing?.bookTitle, fallback: record.bookTitle),
            author: preserve(existing?.author, fallback: record.author),
            coverURL: preserve(existing?.coverURL, fallback: record.coverURL),
            coverLocalPath: existing?.coverLocalPath ?? "",
            chapterURL: existing?.chapterURL ?? "",
            chapterTitle: existing?.chapterTitle ?? "",
            offset: existing?.offset ?? 0,
            createdAt: addToShelf ? createdAt : min(createdAt, record.createdAt),
            updatedAt: updatedAt,
            locator: existing?.locator,
            isInBookshelf: addToShelf || existing?.isInBookshelf == true
        )
        try await saveOnlineEntry(entry, state: &state)
        return true
    }

    private func restoreBookshelf(
        _ shelf: BackupBookshelfPayload,
        resolveAsset: (String) -> URL?,
        state: inout RestoreExecutionState
    ) async throws {
        if !shelf.onlineBooks.isEmpty { try await loadOnlineEntries(state: &state) }
        var restoredOnlineIDs = Set<String>()
        var localUpdated = 0
        defer {
            state.report.writtenItemCount += restoredOnlineIDs.count + localUpdated
            if !restoredOnlineIDs.isEmpty || localUpdated > 0 {
                state.didChangeBookshelf = true
                var line = String(localized: "书架：处理在线书籍 \(restoredOnlineIDs.count) 本")
                if localUpdated > 0 { line += String(localized: "，更新本地书资料 \(localUpdated) 本") }
                state.report.summaryLines.append(line)
            }
        }

        for book in shelf.onlineBooks {
            _ = try await mergeBook(book, addToShelf: true, state: &state)
            restoredOnlineIDs.insert(book.bookID)
        }

        if !shelf.onlineExtras.isEmpty {
            if let extrasRepo = bookDataStore?.bookExtras {
                let fm = FileManager.default
                let changesCovers = shelf.onlineExtras.contains { $0.customCoverArchivePath != nil || $0.customCover != nil }
                let previous = changesCovers ? (try? await extrasRepo.fetchAll()) : nil
                var previousCovers: [String: String] = [:]
                for entry in previous ?? [] { previousCovers[entry.bookID] = entry.customCover }
                var replacedCovers = Set<String>()

                for extra in shelf.onlineExtras {
                    var createdCoverURL: URL?
                    do {
                        if let path = extra.customCoverArchivePath {
                            guard let source = resolveAsset(path) else {
                                throw LocalBackupArchiveError.missingAsset(String(localized: "在线书自定义封面附件缺失"))
                            }
                            let root = customCoversRootURL
                            createdCoverURL = try await Task.detached(priority: .userInitiated) {
                                let raw = try ICloudBackupPackage.readBounded(source, maximumBytes: 20 * 1024 * 1024)
                                let data = try BookCoverImage.prepare(raw)
                                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                                let target = root.appendingPathComponent(UUID().uuidString + ".jpg")
                                try data.write(to: target, options: .atomic)
                                return target
                            }.value
                        }
                        let replacement = createdCoverURL?.lastPathComponent ?? BookCustomCoverFiles.remoteAddress(extra.customCover)
                        try await extrasRepo.update(bookID: extra.bookID) { current in
                            if let replacement { current.customCover = replacement }
                            current.customIntro = extra.customIntro
                            current.stopUpdate = extra.stopUpdate
                            current.totalChapterNum = extra.totalChapterNum
                            current.lastCheckTime = extra.lastCheckTime
                            current.customTag = extra.customTag
                            current.extraJSON = extra.extraJSON
                        }
                        if replacement != nil, let old = previousCovers[extra.bookID] {
                            replacedCovers.insert(old)
                        }
                        if createdCoverURL != nil {
                            state.report.writtenItemCount += 1
                            state.didChangeBookshelf = true
                        }
                    } catch {
                        if let createdCoverURL { try? fm.removeItem(at: createdCoverURL) }
                        state.report.failedItems.append(String(localized: "在线书（\(extra.bookID)）扩展资料恢复失败：\(error.localizedDescription)"))
                    }
                }
                // 只清理本批替换且已无引用的文件。查询失败时保留文件。
                if !replacedCovers.isEmpty, let current = try? await extrasRepo.fetchAll() {
                    replacedCovers.subtract(current.compactMap(\.customCover))
                    for name in replacedCovers {
                        if let url = BookCustomCoverFiles.url(for: name, in: customCoversRootURL) {
                            try? fm.removeItem(at: url)
                        }
                    }
                }
            } else {
                state.report.failedItems.append(String(localized: "书籍扩展资料（数据库不可用）"))
            }
        }

        if let overrideJSON = shelf.readingModeOverrideJSON {
            let store = readingModeOverrideStore
                ?? (userDefaults === UserDefaults.standard ? .shared : BookReadingModeOverrideStore(defaults: userDefaults))
            if let result = store.mergeBackupJSON(overrideJSON) {
                if result.didChange {
                    state.didChangeSettings = true
                    state.report.writtenItemCount += result.mergedCount
                }
                if !result.conflicts.isEmpty {
                    let conflictIDs = result.conflicts.map(\.sourceID)
                    state.report.conflictingReadingModeSourceIDs.append(contentsOf: conflictIDs)
                    state.report.skippedItemCount += conflictIDs.count
                    state.report.warnings.append(String(localized: "书源阅读模式有 \(conflictIDs.count) 个书源冲突，已保留本机设置：\(conflictIDs.joined(separator: "、"))"))
                }
                if result.didChange || !result.conflicts.isEmpty {
                    var line = String(localized: "书源阅读模式：合并 \(result.mergedCount) 项")
                    if !result.conflicts.isEmpty {
                        line += String(localized: "，冲突保留本机 \(result.conflicts.count) 个书源")
                    }
                    state.report.summaryLines.append(line)
                }
            } else {
                state.report.failedItems.append(String(localized: "书源阅读模式配置无效，已保留本机设置"))
            }
        }

        if let localLibrary, !shelf.localMetadata.isEmpty {
            try await localLibrary.reloadForBackup()
            for meta in shelf.localMetadata {
                var coverData: Data?
                if let coverPath = meta.customCoverArchivePath {
                    guard let coverURL = resolveAsset(coverPath) else {
                        state.report.failedItems.append(String(localized: "本地书《\(meta.title)》自定义封面缺失"))
                        continue
                    }
                    do {
                        coverData = try ICloudBackupPackage.readBounded(coverURL, maximumBytes: 20 * 1024 * 1024)
                    } catch {
                        state.report.failedItems.append(String(localized: "本地书《\(meta.title)》自定义封面读取失败：\(error.localizedDescription)"))
                        continue
                    }
                }
                do {
                    let applied = try await localLibrary.applyRestoredShelfMetadata(
                        id: meta.id,
                        title: meta.title,
                        author: meta.author,
                        tags: meta.tags,
                        introduction: meta.introduction,
                        txtChapterPattern: meta.txtChapterPattern,
                        txtChapterTitleReplacement: meta.txtChapterTitleReplacement,
                        txtEncodingName: meta.txtEncodingName,
                        txtCatalogVersion: meta.txtCatalogVersion,
                        fanjianMode: meta.fanjianMode,
                        coverData: coverData
                    )
                    if applied { localUpdated += 1 }
                } catch {
                    state.report.failedItems.append(String(localized: "本地书《\(meta.title)》资料恢复失败：\(error.localizedDescription)"))
                }
            }
        }

        if restoredOnlineIDs.isEmpty && localUpdated == 0 {
            state.report.summaryLines.append(String(localized: "书架：处理在线书籍 0 本"))
        }
    }

    private func restoreReadingHistory(
        _ history: [BackupReadingHistoryRecord],
        state: inout RestoreExecutionState
    ) async throws {
        if !history.isEmpty { try await loadOnlineEntries(state: &state) }
        var updatedCount = 0
        defer {
            state.report.writtenItemCount += updatedCount
            if updatedCount > 0 {
                state.didChangeBookshelf = true
            }
            state.report.summaryLines.append(String(localized: "阅读历史：合并 \(updatedCount) 条"))
        }

        for record in history {
            if try await mergeBook(record, addToShelf: false, state: &state) { updatedCount += 1 }
        }
    }

    private func restoreBookshelfGroups(
        _ groupsPayload: BackupBookshelfGroupsPayload,
        state: inout RestoreExecutionState
    ) async throws {
        var groupCount = 0
        var assigned = 0
        var skippedMissing = 0
        defer {
            state.report.writtenItemCount += groupCount + assigned
            if groupCount > 0 || assigned > 0 {
                state.didChangeBookshelf = true
            }
            state.report.skippedMissingBookItems += skippedMissing
            var line = String(localized: "书架分组：合并 \(groupCount) 组，归属 \(assigned) 本")
            if skippedMissing > 0 { line += String(localized: "，缺书跳过 \(skippedMissing) 本") }
            state.report.summaryLines.append(line)
        }
        if let incomingJSON = groupsPayload.customGroupsJSON, !incomingJSON.isEmpty {
            let incomingGroups = BookshelfCustomGroups.decode(incomingJSON)
            let existingRaw = userDefaults.string(forKey: LocalBackupSettingPartition.bookshelfCustomGroupsKey) ?? ""
            var merged = BookshelfCustomGroups.decode(existingRaw)
            var seenIDs = Set(merged.map(\.id))
            for group in incomingGroups where seenIDs.insert(group.id).inserted {
                merged.append(group)
            }
            if let encoded = try? JSONEncoder().encode(merged),
               let text = String(data: encoded, encoding: .utf8) {
                userDefaults.set(text, forKey: LocalBackupSettingPartition.bookshelfCustomGroupsKey)
                state.didChangeSettings = true
            }
            groupCount = incomingGroups.count
        }
        let onlineAssignments = groupsPayload.assignments.filter { $0.scope == .online }
        let localAssignments = groupsPayload.assignments.filter { $0.scope == .local }
        if !onlineAssignments.isEmpty {
            if let extrasRepo = bookDataStore?.bookExtras {
                let existingOnlineIDs = try await loadOnlineBookIDs(state: &state)
                for assignment in onlineAssignments {
                    guard existingOnlineIDs.contains(assignment.bookID) else {
                        skippedMissing += 1
                        continue
                    }
                    try await extrasRepo.setGroupID(assignment.groupID, bookID: assignment.bookID)
                    assigned += 1
                }
            } else {
                state.report.failedItems.append(String(localized: "在线书架分组（数据库不可用）"))
            }
        }
        if !localAssignments.isEmpty {
            if let localLibrary {
                let batch = try await localLibrary.applyRestoredGroupsBatch(localAssignments)
                assigned += batch.applied
                skippedMissing += batch.missingBooks
            } else {
                skippedMissing += localAssignments.count
            }
        }
    }

    private func restoreReadingProgress(
        _ progressPayload: BackupReadingProgressPayload,
        state: inout RestoreExecutionState
    ) async throws {
        if !progressPayload.online.isEmpty { try await loadOnlineEntries(state: &state) }
        var onlineCount = 0
        var comicCount = 0
        var localCount = 0
        var missingLocalCount = 0
        defer {
            state.report.writtenItemCount += onlineCount + comicCount + localCount
            state.report.skippedMissingBookItems += missingLocalCount
            if onlineCount > 0 || comicCount > 0 || localCount > 0 {
                state.didChangeBookshelf = true
            }
            var line = String(localized: "阅读进度：更新在线 \(onlineCount) 条")
            if comicCount > 0 { line += String(localized: "，漫画 \(comicCount) 条") }
            if localCount > 0 { line += String(localized: "，本地 \(localCount) 本") }
            if missingLocalCount > 0 {
                line += String(localized: "，缺书跳过 \(missingLocalCount) 本")
                state.report.warnings.append(String(localized: "有 \(missingLocalCount) 本本地书籍不在当前书库中，其阅读进度未写入；请先导入同一本原书后再重试恢复。"))
            }
            state.report.summaryLines.append(line)
        }

        for record in progressPayload.online {
            let existing = state.onlineEntriesByID?[record.bookID]
            let hasExistingProgress = existing.map(LocalBackupRestorePlanBuilder.hasMeaningfulReadingProgress) ?? false
            // 无既有进度（如仅先恢复了书架或历史占位）时可直接补齐进度；已有进度时仅接收更新版本。
            if let existing, hasExistingProgress, existing.updatedAt >= record.updatedAt {
                state.report.skippedItemCount += 1
                continue
            }
            let entry = ReadingProgressEntry(
                bookID: record.bookID,
                bookTitle: preserve(existing?.bookTitle, fallback: record.bookTitle),
                author: preserve(existing?.author, fallback: record.author),
                coverURL: preserve(existing?.coverURL, fallback: record.coverURL),
                coverLocalPath: existing?.coverLocalPath ?? "",
                chapterURL: record.chapterURL,
                chapterTitle: record.chapterTitle,
                offset: record.offset,
                createdAt: existing?.createdAt ?? record.createdAt,
                updatedAt: record.updatedAt,
                locator: record.locator,
                isInBookshelf: existing?.isInBookshelf ?? false
            )
            try await saveOnlineEntry(entry, state: &state)
            onlineCount += 1
        }

        if !progressPayload.comic.isEmpty {
            if let comicRepo = bookDataStore?.comicProgress {
                for locator in progressPayload.comic {
                    let saved = try await comicRepo.saveAtomic(locator: locator, generalProgress: nil)
                    if saved { comicCount += 1 }
                }
            } else {
                state.report.failedItems.append(String(localized: "漫画阅读进度（数据库不可用）"))
            }
        }

        if !progressPayload.local.isEmpty {
            if let localLibrary {
                let batch = try await localLibrary.applyRestoredProgressBatch(progressPayload.local)
                localCount += batch.applied
                state.report.skippedItemCount += batch.skipped
                missingLocalCount += batch.missingBooks
            } else {
                missingLocalCount += progressPayload.local.count
            }
        }
    }

    private func restoreBookmarks(
        _ items: [BookmarkEntry],
        legacyBookmarksArray: [String]?,
        knownBookIDs: Set<String>,
        into report: inout LocalBackupRestoreReport
    ) async throws {
        if !items.isEmpty {
            guard let bookDataStore else {
                report.failedItems.append(String(localized: "书签（书签仓库不可用）"))
                return
            }
            let outcome = try await bookDataStore.restoreBookmarks(
                items,
                accepted: knownBookIDs,
                overwrite: { _ in false }
            )
            report.writtenItemCount += outcome.restoredCount
            report.skippedMissingBookItems += outcome.skippedMissingBookCount
            var line = String(localized: "书签：恢复 \(outcome.restoredCount) 条")
            if outcome.skippedMissingBookCount > 0 {
                line += String(localized: "，缺书跳过 \(outcome.skippedMissingBookCount) 条")
            }
            report.summaryLines.append(line)
        }
        if let legacyBookmarksArray {
            var merged = userDefaults.stringArray(forKey: LocalBackupSettingPartition.legacyBookmarksKey) ?? []
            var seen = Set(merged)
            var added = 0
            for bookmark in legacyBookmarksArray where seen.insert(bookmark).inserted {
                merged.append(bookmark)
                added += 1
            }
            userDefaults.set(merged, forKey: LocalBackupSettingPartition.legacyBookmarksKey)
            report.writtenItemCount += added
            if items.isEmpty || added > 0 {
                report.summaryLines.append(String(localized: "书签：合并旧版书签 \(added) 条"))
            }
        }
    }

    private func restoreHighlightsAndNotes(
        highlights: [BackupHighlightRecord]?,
        notes: [BackupNoteRecord]?,
        knownBookIDs: Set<String>,
        into report: inout LocalBackupRestoreReport
    ) async throws {
        guard let annotationsRepo = bookDataStore?.annotations else {
            report.failedItems.append(String(localized: "划线/笔记（标注仓库不可用）"))
            return
        }
        // 读取失败必须直接抛错，严禁当成空库覆盖本机标注。
        let existingAll = try await annotationsRepo.fetchAll()
        var existingByID = Dictionary(existingAll.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        // 自动回收已被用户删除的标注/书籍残留的待补齐状态。
        var pendingStates = loadPendingAnnotationStates().filter { existingByID[$0.key] != nil }

        let highlightByID = Dictionary((highlights ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let noteByID = Dictionary((notes ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let allIDs = Set(highlightByID.keys).union(noteByID.keys)

        var highlightCount = 0
        var noteCount = 0
        var skippedMissing = 0
        var skippedNewerOrUnchanged = 0
        defer {
            savePendingAnnotationStates(pendingStates)
            report.writtenItemCount += highlightCount + noteCount
            report.skippedItemCount += skippedNewerOrUnchanged
            report.skippedMissingBookItems += skippedMissing
            if highlights != nil {
                report.summaryLines.append(String(localized: "划线：恢复 \(highlightCount) 处"))
            }
            if notes != nil {
                report.summaryLines.append(String(localized: "笔记：恢复 \(noteCount) 条"))
            }
        }

        for id in allIDs {
            let incomingHighlight = highlightByID[id]
            let incomingNote = noteByID[id]
            let targetBookID = incomingHighlight?.bookID ?? incomingNote?.bookID ?? ""
            guard knownBookIDs.contains(targetBookID) else {
                skippedMissing += 1
                continue
            }

            if let existing = existingByID[id] {
                var merged = existing
                var changed = false
                var didApplyHighlight = false
                var didApplyNote = false
                var nextState = pendingStates[id] ?? PendingAnnotationFieldState()
                let existingNoteHash = PendingAnnotationFieldState.noteDigest(existing.noteText)

                if let h = incomingHighlight {
                    let matchesPendingH = nextState.pendingHighlightAt == h.updatedAt
                        && existing.updatedAt == h.updatedAt
                        && existing.style.rawValue == nextState.expectedStyleRaw
                        && existing.color.rawValue == nextState.expectedColorRaw
                    if h.updatedAt > existing.updatedAt || matchesPendingH {
                        let willAdvanceTime = h.updatedAt > existing.updatedAt
                        merged.style = h.style
                        merged.color = h.color
                        merged.updatedAt = max(existing.updatedAt, h.updatedAt)
                        nextState.pendingHighlightAt = nil
                        nextState.expectedStyleRaw = nil
                        nextState.expectedColorRaw = nil
                        // 仅在单独恢复划线且推进时间时记录笔记摘要（不保存明文）。
                        if incomingNote == nil && willAdvanceTime {
                            nextState.pendingNoteAt = h.updatedAt
                            nextState.expectedNoteTextHash = existingNoteHash
                        }
                        changed = true
                        didApplyHighlight = true
                    } else if existing.updatedAt > h.updatedAt
                                || (nextState.pendingHighlightAt == h.updatedAt
                                    && (existing.style.rawValue != nextState.expectedStyleRaw
                                        || existing.color.rawValue != nextState.expectedColorRaw)) {
                        nextState.pendingHighlightAt = nil
                        nextState.expectedStyleRaw = nil
                        nextState.expectedColorRaw = nil
                    }
                }
                if let n = incomingNote {
                    let matchesPendingN = nextState.pendingNoteAt == n.updatedAt
                        && existing.updatedAt == n.updatedAt
                        && existingNoteHash == nextState.expectedNoteTextHash
                    let canBackfillEmptyNote = n.updatedAt == existing.updatedAt && !existing.hasNote && nextState.pendingNoteAt == nil
                    if n.updatedAt > existing.updatedAt || matchesPendingN || canBackfillEmptyNote {
                        let willAdvanceTime = n.updatedAt > existing.updatedAt
                        merged.noteText = n.noteText
                        merged.updatedAt = max(merged.updatedAt, n.updatedAt)
                        nextState.pendingNoteAt = nil
                        nextState.expectedNoteTextHash = nil
                        if incomingHighlight == nil && willAdvanceTime {
                            nextState.pendingHighlightAt = n.updatedAt
                            nextState.expectedStyleRaw = existing.style.rawValue
                            nextState.expectedColorRaw = existing.color.rawValue
                        }
                        changed = true
                        didApplyNote = true
                    } else if existing.updatedAt > n.updatedAt
                                || (nextState.pendingNoteAt == n.updatedAt
                                    && existingNoteHash != nextState.expectedNoteTextHash) {
                        nextState.pendingNoteAt = nil
                        nextState.expectedNoteTextHash = nil
                    }
                }

                if changed {
                    // 严格在数据库写入成功后才更新待补齐状态和计数，避免写入失败后丢状态。
                    try await annotationsRepo.save(merged)
                    existingByID[id] = merged
                    if didApplyHighlight { highlightCount += 1 }
                    if didApplyNote { noteCount += 1 }
                } else {
                    skippedNewerOrUnchanged += 1
                }
                if incomingHighlight != nil && incomingNote != nil {
                    pendingStates.removeValue(forKey: id)
                } else {
                    pendingStates[id] = nextState.isEmpty ? nil : nextState
                }
            } else if let h = incomingHighlight, let n = incomingNote {
                let entry = makeAnnotationEntry(
                    from: h,
                    noteText: n.noteText,
                    createdAt: min(h.createdAt, n.createdAt),
                    updatedAt: max(h.updatedAt, n.updatedAt)
                )
                try await annotationsRepo.save(entry)
                pendingStates.removeValue(forKey: id)
                existingByID[id] = entry
                highlightCount += 1
                noteCount += 1
            } else if let h = incomingHighlight {
                let entry = makeAnnotationEntry(from: h, noteText: nil)
                try await annotationsRepo.save(entry)
                pendingStates[id] = PendingAnnotationFieldState(
                    pendingHighlightAt: nil,
                    pendingNoteAt: h.updatedAt,
                    expectedStyleRaw: nil,
                    expectedColorRaw: nil,
                    expectedNoteTextHash: nil
                )
                existingByID[id] = entry
                highlightCount += 1
            } else if let n = incomingNote {
                let entry = makeAnnotationEntry(from: n)
                try await annotationsRepo.save(entry)
                pendingStates[id] = PendingAnnotationFieldState(
                    pendingHighlightAt: n.updatedAt,
                    pendingNoteAt: nil,
                    expectedStyleRaw: BookHighlightStyle.underline.rawValue,
                    expectedColorRaw: BookHighlightColor.terracotta.rawValue,
                    expectedNoteTextHash: nil
                )
                existingByID[id] = entry
                noteCount += 1
            }
        }
    }

    private func applyCurrentLayout(
        _ layoutPayload: BackupCurrentLayoutPayload,
        into report: inout LocalBackupRestoreReport
    ) throws -> Bool {
        var filtered = layoutPayload.settings
        if let fontIndex = filtered.firstIndex(where: { $0.key == "tr_fontName" }) {
            let requestedFont = filtered[fontIndex].value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !requestedFont.isEmpty && !isFontAvailable(postScriptName: requestedFont) {
                report.missingFontNames.append(layoutPayload.fontDisplayName ?? requestedFont)
                filtered.remove(at: fontIndex)
            }
        }
        if !filtered.isEmpty {
            _ = try BackupSettingsTransfer.apply(
                filtered,
                userDefaults: userDefaults,
                appearanceLibrary: appearanceLibrary,
                emitNotifications: false
            )
        }
        if layoutPayload.globalDayLayoutJSON != nil || layoutPayload.globalNightLayoutJSON != nil {
            let existing = userDefaults.string(forKey: LocalBackupSettingPartition.globalAppearanceKey)
            let canonicalLayoutJSON = layoutPayload.globalDayLayoutJSON ?? layoutPayload.globalNightLayoutJSON
            if let merged = LocalBackupSettingPartition.mergingGlobalAppearanceJSON(
                existingJSON: existing,
                colors: nil,
                dayLayoutJSON: canonicalLayoutJSON,
                nightLayoutJSON: canonicalLayoutJSON
            ) {
                userDefaults.set(merged, forKey: LocalBackupSettingPartition.globalAppearanceKey)
            }
        }
        if let fontName = filtered.first(where: { $0.key == "tr_fontName" })?.value {
            NotificationCenter.default.post(
                name: .readerFontDidChange,
                object: nil,
                userInfo: ["fontName": fontName]
            )
        }
        report.summaryLines.append(String(localized: "当前排版：已恢复"))
        return !filtered.isEmpty || layoutPayload.globalDayLayoutJSON != nil || layoutPayload.globalNightLayoutJSON != nil
    }

    private func applyReadingColors(
        _ colorsPayload: BackupReadingColorsPayload,
        into report: inout LocalBackupRestoreReport
    ) throws -> Bool {
        let validated = colorsPayload.settings
        if !validated.isEmpty {
            _ = try BackupSettingsTransfer.apply(
                validated,
                userDefaults: userDefaults,
                appearanceLibrary: appearanceLibrary,
                emitNotifications: false
            )
        }
        var didWriteGlobal = false
        if let globalColors = colorsPayload.globalAppearanceColors {
            let existing = userDefaults.string(forKey: LocalBackupSettingPartition.globalAppearanceKey)
            // 安全约束：仅用本机当前有效排版补全缺失结构（按真实设备类型），严禁读取未选中的备份排版。
            let localLayoutJSON = existing == nil
                ? ReaderPreferencesStore.currentStandardLayoutJSON(
                    in: userDefaults,
                    deviceClass: deviceClass,
                    verticalSafeArea: verticalSafeArea
                )
                : nil
            if let merged = LocalBackupSettingPartition.mergingGlobalAppearanceJSON(
                existingJSON: existing,
                colors: globalColors,
                dayLayoutJSON: nil,
                nightLayoutJSON: nil,
                localFallbackDayLayoutJSON: localLayoutJSON,
                localFallbackNightLayoutJSON: localLayoutJSON
            ) {
                userDefaults.set(merged, forKey: LocalBackupSettingPartition.globalAppearanceKey)
                if let result = ReaderPreferencesStore.decodeAppearanceProfileWithMigrationInfo(
                    defaults: userDefaults,
                    key: LocalBackupSettingPartition.globalAppearanceKey,
                    verticalSafeArea: verticalSafeArea
                ) {
                    let reconciled = ReaderPreferencesStore.reconcileGlobalAppearanceForRestore(
                        result.profile,
                        using: appearanceLibrary
                    )
                    let shouldPersist = reconciled.profile != result.profile
                        || (result.didBackfillLegacyFields && !result.hasDeferredVerticalWidgetMigration)
                    if shouldPersist,
                       let encoded = try? JSONEncoder().encode(reconciled.profile) {
                        let json = result.hasDeferredVerticalWidgetMigration
                            ? ReaderPreferencesStore.markingLegacyVerticalMarginsVersion(inProfileData: encoded)
                            : String(data: encoded, encoding: .utf8)
                        if let json {
                            userDefaults.set(json, forKey: LocalBackupSettingPartition.globalAppearanceKey)
                        }
                    }
                }
                didWriteGlobal = true
            } else {
                report.warnings.append(String(localized: "本机缺少有效的日夜外观排版基准，已跳过写入全局配色方案。"))
            }
        }
        report.summaryLines.append(String(localized: "阅读配色：已恢复"))
        return !validated.isEmpty || didWriteGlobal
    }

    private func restoreSearchHistory(
        items: [String]?,
        mode: LocalBackupSearchHistoryRestoreMode,
        into report: inout LocalBackupRestoreReport
    ) {
        switch mode {
        case .none:
            report.warnings.append(String(localized: "此备份不含可写入的搜索历史，本机搜索词保持不变。"))
        case .clear:
            saveSearchHistoryUseCase.clear()
            report.writtenItemCount += 1
            report.summaryLines.append(String(localized: "搜索历史：已清空"))
        case .replace(let count):
            let words = items ?? []
            saveSearchHistoryUseCase.clear()
            for keyword in words.reversed() {
                saveSearchHistoryUseCase.save(keyword: keyword)
            }
            report.writtenItemCount += count
            report.summaryLines.append(String(localized: "搜索历史：已替换为 \(count) 条"))
        case .merge:
            let words = items ?? []
            for keyword in words.reversed() {
                saveSearchHistoryUseCase.save(keyword: keyword)
            }
            report.writtenItemCount += words.count
            report.summaryLines.append(String(localized: "搜索历史：已合并 \(words.count) 条"))
        }
    }

    private func restoreRSS(
        subscriptionsJSON: String?,
        articlesJSON: String?,
        into report: inout LocalBackupRestoreReport
    ) throws {
        let store = rssStoreFactory(userDefaults)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // 读取失败必须直接抛错并放弃写入，禁止用空数组参与全量替换。
        let existingSubscriptions = try store.loadSubscriptionsResult().get()
        let existingArticles = try store.loadArticlesResult().get()

        let targetSubscriptions: [RSSSubscription]
        var restoredSubCount = 0
        if let subscriptionsJSON, let data = subscriptionsJSON.data(using: .utf8) {
            let incoming = try decoder.decode([RSSSubscription].self, from: data)
            var mergedByID = Dictionary(existingSubscriptions.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            for sub in incoming {
                mergedByID[sub.id] = sub
                restoredSubCount += 1
            }
            targetSubscriptions = Array(mergedByID.values)
        } else {
            targetSubscriptions = existingSubscriptions
        }

        let validSubIDs = Set(targetSubscriptions.map(\.id))
        let targetArticles: [RSSArticleRecord]
        var restoredArticleCount = 0
        var skippedMissing = 0
        if let articlesJSON, let data = articlesJSON.data(using: .utf8) {
            let incoming = try decoder.decode([RSSArticleRecord].self, from: data)
            var mergedByID = Dictionary(existingArticles.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            for article in incoming {
                guard validSubIDs.contains(article.subscriptionID) else {
                    skippedMissing += 1
                    continue
                }
                mergedByID[article.id] = article
                restoredArticleCount += 1
            }
            targetArticles = Array(mergedByID.values)
        } else {
            targetArticles = existingArticles
        }

        guard store.replaceAll(subscriptions: targetSubscriptions, articles: targetArticles) else {
            throw ReaderError.storageFailure(String(localized: "RSS 备份恢复失败，原有数据已保留。"))
        }
        if subscriptionsJSON != nil {
            report.writtenItemCount += restoredSubCount
            report.summaryLines.append(String(localized: "RSS 订阅：已恢复 \(restoredSubCount) 个"))
        }
        if articlesJSON != nil {
            report.writtenItemCount += restoredArticleCount
            var line = String(localized: "订阅文章：已恢复 \(restoredArticleCount) 篇")
            if skippedMissing > 0 {
                line += String(localized: "，缺订阅跳过 \(skippedMissing) 篇")
            }
            report.summaryLines.append(line)
            report.skippedMissingSubscriptionArticles += skippedMissing
        }
    }

    // MARK: - 任务内惰性索引与辅助工具

    private func loadOnlineEntries(state: inout RestoreExecutionState) async throws {
        guard state.onlineEntriesByID == nil else { return }
        let limit = max(50_000, try await progressRepository.count())
        let all = try await progressRepository.fetchAll(limit: limit)
        state.onlineEntriesByID = Dictionary(all.lazy.map { ($0.bookID, $0) }, uniquingKeysWith: { _, latest in latest })
        state.onlineBookIDs = nil
    }

    private func loadOnlineBookIDs(state: inout RestoreExecutionState) async throws -> Set<String> {
        if let cached = state.onlineBookIDs { return cached }
        let ids: Set<String>
        if let entries = state.onlineEntriesByID {
            ids = Set(entries.keys)
        } else {
            ids = try await progressRepository.fetchAllBookIDs()
        }
        state.onlineBookIDs = ids
        return ids
    }

    private func saveOnlineEntry(_ entry: ReadingProgressEntry, state: inout RestoreExecutionState) async throws {
        try await progressRepository.saveReplacingNewer(entry)
        state.onlineEntriesByID?[entry.bookID] = entry
        state.onlineBookIDs?.insert(entry.bookID)
    }

    private func currentKnownBookIDs(state: inout RestoreExecutionState) async throws -> Set<String> {
        var ids = try await loadOnlineBookIDs(state: &state)
        if state.localKnownBookIDs == nil {
            var localIDs = Set<String>()
            if let localLibrary {
                let localBooks = try await localLibrary.snapshotForBackup()
                for book in localBooks where book.pendingArchiveRestore != true {
                    localIDs.insert(LocalBookReadAloudSource.bookID(for: book))
                }
            }
            state.localKnownBookIDs = localIDs
        }
        if let cachedLocal = state.localKnownBookIDs {
            ids.formUnion(cachedLocal)
        }
        for localID in state.restoredLocalBookIDs {
            ids.insert(LocalBookReadAloudSource.bookIDPrefix + localID)
            ids.insert(localID)
        }
        return ids
    }

    private func makeAnnotationEntry(
        from h: BackupHighlightRecord, noteText: String?, createdAt: Date? = nil, updatedAt: Date? = nil
    ) -> BookAnnotationEntry {
        BookAnnotationEntry(
            id: h.id, bookID: h.bookID, sourceID: h.sourceID, chapterID: h.chapterID,
            chapterURL: h.chapterURL, chapterTitle: h.chapterTitle, chapterIndex: h.chapterIndex,
            utf16Location: h.utf16Location, utf16Length: h.utf16Length, quoteText: h.quoteText,
            prefixContext: h.prefixContext, suffixContext: h.suffixContext,
            style: h.style, color: h.color, noteText: noteText,
            createdAt: createdAt ?? h.createdAt, updatedAt: updatedAt ?? h.updatedAt
        )
    }

    private func makeAnnotationEntry(from n: BackupNoteRecord) -> BookAnnotationEntry {
        BookAnnotationEntry(
            id: n.id, bookID: n.bookID, sourceID: n.sourceID, chapterID: n.chapterID,
            chapterURL: n.chapterURL, chapterTitle: n.chapterTitle, chapterIndex: n.chapterIndex,
            utf16Location: n.utf16Location, utf16Length: n.utf16Length, quoteText: n.quoteText,
            prefixContext: n.prefixContext, suffixContext: n.suffixContext,
            style: .underline, color: .terracotta, noteText: n.noteText,
            createdAt: n.createdAt, updatedAt: n.updatedAt
        )
    }

    private func isFontAvailable(postScriptName: String) -> Bool {
        if let appearanceLibrary,
           appearanceLibrary.fontOptions.contains(where: { $0.fontName == postScriptName }) {
            return true
        }
        return !ReaderFontOption.normalizedFontName(postScriptName).isEmpty
    }

    private func loadPendingAnnotationStates() -> [String: PendingAnnotationFieldState] {
        guard let data = userDefaults.data(forKey: LocalBackupSettingPartition.annotationFieldPendingKey),
              let decoded = try? JSONDecoder().decode([String: PendingAnnotationFieldState].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func savePendingAnnotationStates(_ states: [String: PendingAnnotationFieldState]) {
        if states.isEmpty {
            userDefaults.removeObject(forKey: LocalBackupSettingPartition.annotationFieldPendingKey)
        } else if let data = try? JSONEncoder().encode(states) {
            userDefaults.set(data, forKey: LocalBackupSettingPartition.annotationFieldPendingKey)
        }
    }
}
