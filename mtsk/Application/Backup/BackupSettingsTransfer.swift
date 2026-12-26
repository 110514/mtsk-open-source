//
//  BackupSettingsTransfer.swift
//  mtsk
//
//  多入口（整机/iCloud/WebDAV 备份与本地选择性恢复）共用的设置收集与写入逻辑。
//  纯 Foundation，不依赖 SwiftUI / UIKit / MeViewModel。
//

import CoreGraphics
import Foundation

enum BackupSettingsTransfer {
    /// 按指定设置键字典收集偏好记录（默认使用整机/云端备份的 `BackupSettingFormatLimits.settingKinds`）。
    @MainActor
    static func collect(
        userDefaults: UserDefaults,
        keys: [String: BackupSettingKind] = BackupSettingFormatLimits.settingKinds,
        appearanceLibrary: ReaderAppearanceLibrary? = nil,
        migrationSafeArea: BackupVerticalSafeArea? = nil,
        includeRSS: Bool = true
    ) throws -> [BackupSettingRecord] {
        let resolvedAppearanceLibrary = appearanceLibrary ?? (userDefaults === UserDefaults.standard ? .shared : nil)
        if userDefaults.object(forKey: ReaderPreferencesStore.widgetTitleTopKey) != nil
            || userDefaults.object(forKey: ReaderPreferencesStore.widgetBottomKey) != nil {
            ReaderPreferencesStore.migrateWidgetVerticalMarginsToRelative(
                defaults: userDefaults,
                verticalSafeArea: migrationSafeArea
            )
        }
        ReaderLongPressSelectionPreference.migrateLegacyTrialKeyIfNeeded(defaults: userDefaults)

        var settings: [BackupSettingRecord] = keys.compactMap { entry in
            let key = entry.key
            let kind = entry.value
            guard key != "r_popGestureType",
                  key != "reader.typography.titleParagraphSpacing",
                  key != BackupSettingFormatLimits.rssSubscriptionsKey,
                  key != BackupSettingFormatLimits.rssArticlesKey else {
                return nil
            }
            guard let object = userDefaults.object(forKey: key) else { return nil }

            if kind == .string, let value = object as? String {
                if key == ReaderPreferencesStore.globalAppearanceStorageKey,
                   let result = ReaderPreferencesStore.decodeAppearanceProfileWithMigrationInfo(
                       defaults: userDefaults,
                       key: key,
                       verticalSafeArea: migrationSafeArea
                   ) {
                    let stamped = ReaderPreferencesStore.stampingCustomThemeIDs(
                        on: result.profile,
                        using: resolvedAppearanceLibrary
                    )
                    let shouldReencode = stamped != result.profile
                        || (result.didBackfillLegacyFields && !result.hasDeferredVerticalWidgetMigration)
                    if shouldReencode,
                       let encoded = try? JSONEncoder().encode(stamped),
                       let json = String(data: encoded, encoding: .utf8) {
                        return BackupSettingRecord(key: key, kind: kind, value: json)
                    }
                }
                if key == ReaderLayoutPresetStore.storageKey,
                   (migrationSafeArea != nil || ReaderViewportLayout.currentWindowVerticalSafeAreaIfAvailable() != nil),
                   let migrated = ReaderLayoutPresetStore.migrateStoredLibraryIfNeeded(
                       in: userDefaults,
                       verticalSafeArea: migrationSafeArea
                   ),
                   let json = ReaderLayoutPresetStore.encodeSerializedLibrary(migrated) {
                    return BackupSettingRecord(key: key, kind: kind, value: json)
                }
                if key == ReaderTapZoneConfiguration.key,
                   !ReaderTapZoneConfiguration.isValidRawValue(value) {
                    return BackupSettingRecord(
                        key: key,
                        kind: kind,
                        value: ReaderTapZoneConfiguration(rawValue: value).rawValue
                    )
                }
                return BackupSettingRecord(key: key, kind: kind, value: value)
            }
            return BackupPreferenceCodec.readRecord(key: key, kind: kind, from: userDefaults)
        }

        if keys["reader.typography.titleBottomSpacing"] != nil,
           userDefaults.object(forKey: "reader.typography.titleBottomSpacing") == nil,
           let legacyTitleObject = userDefaults.object(forKey: "reader.typography.titleParagraphSpacing"),
           let legacyValue = (legacyTitleObject as? Double) ?? (legacyTitleObject as? NSNumber)?.doubleValue {
            settings.append(BackupSettingRecord(
                key: "reader.typography.titleBottomSpacing",
                kind: .double,
                value: String(ReaderTypographyLimits.clamped(legacyValue, to: ReaderTypographyLimits.titleSpacingInput))
            ))
        }

        if includeRSS {
            let rssStore = RSSSubscriptionStore(userDefaults: userDefaults)
            let subscriptions = try rssStore.loadSubscriptionsResult().get()
            let articles = try rssStore.loadArticlesResult().get()
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            settings.append(BackupSettingRecord(
                key: BackupSettingFormatLimits.rssSubscriptionsKey,
                kind: .string,
                value: String(decoding: try encoder.encode(subscriptions), as: UTF8.self)
            ))
            settings.append(BackupSettingRecord(
                key: BackupSettingFormatLimits.rssArticlesKey,
                kind: .string,
                value: String(decoding: try encoder.encode(articles), as: UTF8.self)
            ))
        }
        return settings.sorted { $0.key < $1.key }
    }

    /// 统一写入已校验的设置记录（含旧键兼容、阅读模式合并、WebDAV 目标变更守卫、布局迁移与通知）。
    /// - Parameter emitNotifications: 批量选择性恢复多组设置时传 `false`，由调用方在末尾统一发一次通知。
    @MainActor
    @discardableResult
    static func apply(
        _ settings: [BackupSettingRecord],
        userDefaults: UserDefaults,
        speechProfileStore: TTSProfileStore? = nil,
        appearanceLibrary: ReaderAppearanceLibrary? = nil,
        migrationSafeArea: BackupVerticalSafeArea? = nil,
        emitNotifications: Bool = true
    ) throws -> BackupGlobalAppearanceRestoreFallback {
        let rssSubscriptions = try decodeRSSBackupValue(
            [RSSSubscription].self,
            key: BackupSettingFormatLimits.rssSubscriptionsKey,
            settings: settings
        )
        let rssArticles = try decodeRSSBackupValue(
            [RSSArticleRecord].self,
            key: BackupSettingFormatLimits.rssArticlesKey,
            settings: settings
        )
        let ordinarySettings = settings.filter {
            $0.key != BackupSettingFormatLimits.rssSubscriptionsKey
                && $0.key != BackupSettingFormatLimits.rssArticlesKey
        }
        let incomingKeys = Set(ordinarySettings.map(\.key))
        for mapping in AppSettingLegacyNormalizer.mappings where incomingKeys.contains(mapping.canonicalKey) {
            userDefaults.removeObject(forKey: mapping.legacyKey)
        }

        // WebDAV 连接变更统一走 `WebDAVConnectionChangeGuard`，保证凭据作用域保留、暂停自动备份与清理调度时间顺序唯一。
        let incomingEndpoint = ordinarySettings.last(where: { $0.key == "webdav.endpoint" })?.value
        let incomingUsername = ordinarySettings.last(where: { $0.key == "webdav.username" })?.value
        let incomingInterval = ordinarySettings.last(where: { $0.key == "webdav.autoSyncIntervalHours" }).flatMap { Int($0.value) }
        let incomingRestoreStrategy = ordinarySettings.last(where: { $0.key == "webdav.restoreStrategy" })?.value
        let incomingAutoSync = ordinarySettings.last(where: { $0.key == "webdav.autoSync" }).map { $0.value == "true" }
        let hasWebDAVKeys = incomingEndpoint != nil || incomingUsername != nil || incomingInterval != nil
            || incomingRestoreStrategy != nil || incomingAutoSync != nil
        var webDAVChangeResult: WebDAVConnectionChangeGuard.ConnectionChangeResult?
        if hasWebDAVKeys {
            webDAVChangeResult = WebDAVConnectionChangeGuard.applyConnectionChange(
                endpoint: incomingEndpoint,
                username: incomingUsername,
                intervalHours: incomingInterval,
                restoreStrategy: incomingRestoreStrategy,
                incomingAutoSync: incomingAutoSync,
                writeFalseAutoSyncWhenUnset: true,
                in: userDefaults,
                scheduleWhenStandard: false
            )
            if let lastAutoSync = ordinarySettings.last(where: { $0.key == "webdav.lastAutoSyncAt" }),
               webDAVChangeResult?.targetChanged != true {
                BackupPreferenceCodec.write(lastAutoSync, to: userDefaults)
            }
        }

        let speechKeys = Set(ordinarySettings.lazy.map(\.key).filter { $0.hasPrefix("tr_speech") })
        let speechProfiles = speechKeys.isEmpty ? nil
            : (speechProfileStore ?? (userDefaults === UserDefaults.standard ? .shared : nil))
        let resolvedAppearanceLibrary = appearanceLibrary ?? (userDefaults === UserDefaults.standard ? .shared : nil)
        var globalAppearanceFallback = BackupGlobalAppearanceRestoreFallback()

        let comicKey = ReaderPopGestureMode.comicPopGestureKey
        if !ordinarySettings.contains(where: { $0.key == comicKey }),
           let legacy = ordinarySettings.first(where: { $0.key == "r_popGestureType" }),
           let mode = Int(legacy.value) {
            userDefaults.set(mode, forKey: comicKey)
        }
        let titleTopKey = "reader.typography.titleTopSpacing"
        let titleBottomKey = "reader.typography.titleBottomSpacing"
        if !ordinarySettings.contains(where: { $0.key == titleBottomKey }),
           let legacy = ordinarySettings.first(where: { $0.key == "reader.typography.titleParagraphSpacing" }),
           let spacing = Double(legacy.value) {
            userDefaults.set(
                ReaderTypographyLimits.clamped(spacing, to: ReaderTypographyLimits.titleSpacingInput),
                forKey: titleBottomKey
            )
            if !ordinarySettings.contains(where: { $0.key == titleTopKey }) {
                userDefaults.set(ReaderTypographyLimits.defaultTitleTopSpacing, forKey: titleTopKey)
            }
        }

        let resolvedRestoreSafeArea = ordinarySettings.isEmpty
            ? nil
            : (migrationSafeArea ?? ReaderViewportLayout.currentWindowVerticalSafeArea())
        let backupHasRelativeVerticalMargins = ordinarySettings.last(where: {
            $0.key == ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey
        })?.value == "true"
        let backupHasVerticalWidgetKeys = ordinarySettings.contains(where: {
            $0.key == ReaderPreferencesStore.widgetTitleTopKey
                || $0.key == ReaderPreferencesStore.widgetBottomKey
        })
        let localWasRelativeBeforeRestore = userDefaults.bool(
            forKey: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey
        )
        if let resolvedRestoreSafeArea, backupHasVerticalWidgetKeys || backupHasRelativeVerticalMargins {
            ReaderPreferencesStore.migrateWidgetVerticalMarginsToRelative(
                defaults: userDefaults,
                verticalSafeArea: resolvedRestoreSafeArea
            )
        }

        let webDAVHandledKeys: Set<String> = [
            "webdav.endpoint", "webdav.username", "webdav.autoSync",
            "webdav.autoSyncIntervalHours", "webdav.lastAutoSyncAt", "webdav.restoreStrategy"
        ]
        var hasGlobalAppearanceSetting = false
        for item in ordinarySettings where item.key != "r_popGestureType"
            && item.key != "reader.typography.titleParagraphSpacing"
            && !webDAVHandledKeys.contains(item.key) {
            if item.key == ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey {
                if item.value == "true" {
                    userDefaults.set(true, forKey: item.key)
                } else if !localWasRelativeBeforeRestore && !backupHasVerticalWidgetKeys {
                    userDefaults.set(false, forKey: item.key)
                }
                continue
            }
            if item.key == BookReadingModeOverrideStore.storageKey {
                let store = userDefaults === UserDefaults.standard
                    ? BookReadingModeOverrideStore.shared
                    : BookReadingModeOverrideStore(defaults: userDefaults)
                _ = store.mergeBackupJSON(item.value)
                continue
            }
            if item.kind == .double,
               let value = Double(item.value), value.isFinite,
               !backupHasRelativeVerticalMargins,
               let safeArea = resolvedRestoreSafeArea,
               let migrated = ReaderPreferencesStore.migratedLegacyVerticalWidgetMarginValue(
                   forKey: item.key,
                   rawValue: value,
                   verticalSafeArea: safeArea
               ) {
                userDefaults.set(migrated, forKey: item.key)
            } else {
                BackupPreferenceCodec.write(item, to: userDefaults)
            }
            if item.key == ReaderPreferencesStore.globalAppearanceStorageKey {
                hasGlobalAppearanceSetting = true
            }
        }
        // 漫画翻页方式与方向联合恢复：旧版备份只有 cr_pageType（四种旧模式）而没有反转方向键。
        // 按 incomingKeys 区分：本次带 cr_pageType 时由旧值同时物化规范模式与方向（旧包不会继承目标设备遗留方向）；
        // 仅恢复其它漫画设置时不触碰方向；只带反转方向键的新格式局部恢复仍由上面的循环照常写入该键。
        if incomingKeys.contains(ComicReaderSettings.Key.pageTurn) {
            let rawMode = ordinarySettings.last(where: { $0.key == ComicReaderSettings.Key.pageTurn })?.value
            let explicitReversed: Bool? = incomingKeys.contains(ComicReaderSettings.Key.reversePageTurnDirection)
                ? ordinarySettings.last(where: { $0.key == ComicReaderSettings.Key.reversePageTurnDirection }).map { $0.value == "true" }
                : nil
            let preference = ComicPageTurnPreference(storedMode: rawMode, storedReversed: explicitReversed)
            userDefaults.set(preference.mode.rawValue, forKey: ComicReaderSettings.Key.pageTurn)
            userDefaults.set(preference.reversesDirection, forKey: ComicReaderSettings.Key.reversePageTurnDirection)
        }
        if backupHasVerticalWidgetKeys {
            userDefaults.set(true, forKey: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey)
        }

        // 默认作用域的配色主题槽 / 壁纸槽：自定义负索引按 UUID 重新匹配本机导入主题的索引，
        // 找不到时回退默认值；避免把其他设备的负索引误用成本机另一款自定义主题。
        let standardFallback = ReaderPreferencesStore.reconcileStandardAppearanceForRestore(
            in: userDefaults,
            using: resolvedAppearanceLibrary,
            incomingKeys: incomingKeys
        )
        globalAppearanceFallback.standardDayFellBack = standardFallback.dayFellBack
        globalAppearanceFallback.standardNightFellBack = standardFallback.nightFellBack
        globalAppearanceFallback.standardWallpaperFellBack = standardFallback.wallpaperFellBack

        if let resolvedRestoreSafeArea {
            if hasGlobalAppearanceSetting {
                if let result = ReaderPreferencesStore.decodeAppearanceProfileWithMigrationInfo(
                    defaults: userDefaults,
                    key: ReaderPreferencesStore.globalAppearanceStorageKey,
                    verticalSafeArea: resolvedRestoreSafeArea
                ) {
                    let reconciled = ReaderPreferencesStore.reconcileGlobalAppearanceForRestore(
                        result.profile,
                        using: resolvedAppearanceLibrary
                    )
                    var reconciledFallback = reconciled.fallback
                    reconciledFallback.standardDayFellBack = globalAppearanceFallback.standardDayFellBack
                    reconciledFallback.standardNightFellBack = globalAppearanceFallback.standardNightFellBack
                    reconciledFallback.standardWallpaperFellBack = globalAppearanceFallback.standardWallpaperFellBack
                    globalAppearanceFallback = reconciledFallback
                    let shouldPersist = reconciled.profile != result.profile
                        || (result.didBackfillLegacyFields && !result.hasDeferredVerticalWidgetMigration)
                    if shouldPersist,
                       let encoded = try? JSONEncoder().encode(reconciled.profile),
                       let json = String(data: encoded, encoding: .utf8) {
                        userDefaults.set(json, forKey: ReaderPreferencesStore.globalAppearanceStorageKey)
                    }
                }
                if emitNotifications {
                    ReaderPreferencesStore.notifyGlobalAppearanceReloaded(in: userDefaults)
                }
            }
            if emitNotifications {
                ReaderPreferencesStore.notifyStandardLayoutReloaded(in: userDefaults)
                if ordinarySettings.contains(where: { $0.key == ReaderLayoutPresetStore.storageKey }) {
                    _ = ReaderLayoutPresetStore.migrateStoredLibraryIfNeeded(
                        in: userDefaults,
                        verticalSafeArea: resolvedRestoreSafeArea
                    )
                    ReaderLayoutPresetStore.notifyReloaded(in: userDefaults)
                }
            } else if ordinarySettings.contains(where: { $0.key == ReaderLayoutPresetStore.storageKey }) {
                _ = ReaderLayoutPresetStore.migrateStoredLibraryIfNeeded(
                    in: userDefaults,
                    verticalSafeArea: resolvedRestoreSafeArea
                )
            }
        }
        if rssSubscriptions != nil || rssArticles != nil {
            let rssStore = RSSSubscriptionStore(userDefaults: userDefaults)
            let subscriptions = try rssSubscriptions ?? rssStore.loadSubscriptionsResult().get()
            let articles = try rssArticles ?? rssStore.loadArticlesResult().get()
            guard rssStore.replaceAll(subscriptions: subscriptions, articles: articles) else {
                throw ReaderError.storageFailure(String(localized: "RSS 备份恢复失败，原有 RSS 快照已保留。"))
            }
        }
        if ordinarySettings.contains(where: { $0.key == ReaderLongPressSelectionPreference.storageKey }) {
            userDefaults.removeObject(forKey: ReaderLongPressSelectionPreference.legacyTrialStorageKey)
        }
        let hasSelectedItemsSetting = incomingKeys.contains(ICloudBackupController.selectedItemsKey)
        if !hasSelectedItemsSetting,
           let legacyIncludeBooks = ordinarySettings.last(where: { $0.key == ICloudBackupController.includeBooksKey }) {
            ICloudBackupController.applyLegacyIncludeLocalBooks(legacyIncludeBooks.value == "true", in: userDefaults)
        } else if hasSelectedItemsSetting, !incomingKeys.contains(ICloudBackupController.includeBooksKey) {
            ICloudBackupController.syncLegacyIncludeLocalBooksFromSelectedItems(in: userDefaults)
        }
        speechProfiles?.restoreLegacySpeechSettings(keys: speechKeys)
        if let webDAVChangeResult,
           userDefaults === UserDefaults.standard,
           webDAVChangeResult.targetChanged || webDAVChangeResult.didChangeSchedule {
            WebDAVBackgroundSyncScheduler.shared.scheduleFromCurrentSettings()
        }
        return globalAppearanceFallback
    }

    private static func decodeRSSBackupValue<T: Decodable>(
        _ type: T.Type,
        key: String,
        settings: [BackupSettingRecord]
    ) throws -> T? {
        guard let value = settings.first(where: { $0.key == key })?.value else { return nil }
        guard let data = value.data(using: .utf8) else {
            throw ReaderError.storageFailure(String(localized: "RSS 备份内容编码无效。"))
        }
        return try JSONDecoder.rssBackupDecoder.decode(type, from: data)
    }
}

extension JSONDecoder {
    static var rssBackupDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
