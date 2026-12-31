import Foundation

/// 用户确认后的本机全量重置。完成后由界面退出 App，下一次冷启动会创建全新数据库和默认配置。
@MainActor
enum AppDataReset {
    static let appGroupIdentifier = "group.com.mantou.mtsk"

    enum ResetError: LocalizedError {
        case invalidHomeDirectory
        case keychainCredentials
        case keychainWebDAV

        var errorDescription: String? {
            switch self {
            case .invalidHomeDirectory:
                return String(localized: "无法确认应用数据目录。")
            case .keychainCredentials:
                return String(localized: "无法清除本机保存的登录凭据。")
            case .keychainWebDAV:
                return String(localized: "无法清除本机保存的 WebDAV 密码。")
            }
        }
    }

    /// 清除用户数据、导入内容、数据库和凭据，保留购买权益及官方试听额度。
    static func perform(
        using container: DependencyContainer,
        fileManager: FileManager = .default,
        homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        groupContainerURL: URL? = nil
    ) async throws {
        ReadAloudSessionStore.shared.discardForAppReset()
        AudioBookSessionStore.shared.stop(savingProgress: false)
        await container.database.closeForAppReset()

        container.cookieManager.clearAllCookies()
        HTTPCookieStorage.shared.removeCookies(since: .distantPast)
        URLCache.shared.removeAllCachedResponses()
        guard KeychainCredentialStore.shared.removeAll(
            except: [SensitiveCredentialAccount.officialListeningQuota.rawValue]
        ) else { throw ResetError.keychainCredentials }
        guard KeychainWebDAVSecretBackend.removeAll() else { throw ResetError.keychainWebDAV }

        clearPreferences()
        SourceExecutionSignalsStore.shared.clearAll()
        SourceTaxonomyStore.shared.clearAll()
        SourceManualOrderConfirmationStore.shared.clear()
        WebDAVBackgroundSyncScheduler.shared.scheduleFromCurrentSettings()
        BookshelfBackgroundRefreshScheduler.shared.scheduleFromCurrentSettings()
        let sharedGroupURL = groupContainerURL
            ?? fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
        try eraseLocalFiles(
            homeDirectory: homeDirectory,
            groupContainerURL: sharedGroupURL,
            fileManager: fileManager
        )
    }

    /// 删除沙盒内的 Documents、Library、tmp 全部内容以及 Widget/App Group 共享文件。
    static func eraseLocalFiles(
        homeDirectory: URL,
        groupContainerURL: URL?,
        fileManager: FileManager = .default
    ) throws {
        let home = homeDirectory.standardizedFileURL.resolvingSymlinksInPath()
        guard !home.path.isEmpty, home.path != "/" else { throw ResetError.invalidHomeDirectory }
        // 购买权益缓存与安装标识绑定；保留标识，离线冷启动也能继续识别已购 Pro。
        let supportDirectory = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        let installationFile = supportDirectory.appendingPathComponent(
            LifetimeEntitlementCache.installationIdentifierFileName
        )
        let installationIdentity = try? Data(contentsOf: installationFile)
        if fileManager.fileExists(atPath: home.path) {
            for item in try fileManager.contentsOfDirectory(at: home, includingPropertiesForKeys: nil) {
                try fileManager.removeItem(at: item)
            }
        }
        for name in ["Documents", "Library", "tmp"] {
            try fileManager.createDirectory(
                at: home.appendingPathComponent(name, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        if let installationIdentity {
            try fileManager.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
            try installationIdentity.write(to: installationFile, options: .atomic)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var url = installationFile
            try? url.setResourceValues(values)
        }
        if let groupContainerURL, fileManager.fileExists(atPath: groupContainerURL.path) {
            for item in try fileManager.contentsOfDirectory(at: groupContainerURL, includingPropertiesForKeys: nil) {
                try fileManager.removeItem(at: item)
            }
        }
    }

    private static func clearPreferences(
        defaults: UserDefaults = .standard,
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? ""
    ) {
        if !bundleIdentifier.isEmpty {
            for key in (defaults.persistentDomain(forName: bundleIdentifier) ?? [:]).keys {
                defaults.removeObject(forKey: key)
            }
            defaults.removePersistentDomain(forName: bundleIdentifier)
        }
        for key in defaults.dictionaryRepresentation().keys {
            defaults.removeObject(forKey: key)
        }
        defaults.synchronize()
        if let cacheDefaults = UserDefaults(suiteName: "xbs.jscache") {
            cacheDefaults.removePersistentDomain(forName: "xbs.jscache")
            cacheDefaults.synchronize()
        }
    }
}
