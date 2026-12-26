//
//  mtskApp.swift
//  mtsk
//
//  Created by mantou on 2026/3/19.
//

import SwiftUI
import UIKit

@main
struct mtskApp: App {
    @StateObject private var container: DependencyContainer

    @MainActor
    init() {
        let processInfo = ProcessInfo.processInfo
        #if DEBUG
        let isUITesting = processInfo.arguments.contains("-ui-testing")
        #else
        let isUITesting = false
        #endif
        let requestedTestDatabase = processInfo.environment["MTSK_UI_TEST_DATABASE"]
        let launchArgumentDatabase = Self.launchArgumentValue(
            named: "-ui-test-database",
            arguments: processInfo.arguments
        )
        let requestedTestDatabaseFilename = (requestedTestDatabase ?? launchArgumentDatabase)
            .map { URL(fileURLWithPath: $0).lastPathComponent }
        let testDatabaseFilename: String
        // 以前只认三个前缀，其余测试名（reader-close-、drawer-…）被静默换成共享默认库，
        // 前一个测试的书、书源、进度会混进下一个。现在任何 .sqlite 名都用，只排除正式库。
        if let requestedTestDatabaseFilename,
           requestedTestDatabaseFilename.hasSuffix(".sqlite"),
           requestedTestDatabaseFilename != "mtsk.sqlite" {
            testDatabaseFilename = requestedTestDatabaseFilename
        } else if processInfo.arguments.contains("-ui-test-reading-fixture") {
            testDatabaseFilename = "mtsk-reading-flow-default.sqlite"
        } else if processInfo.arguments.contains("-ui-test-comic-fixture") {
            testDatabaseFilename = "mtsk-comic-flow-default.sqlite"
        } else {
            testDatabaseFilename = "mtsk-ui-tests.sqlite"
        }
        #if DEBUG
        if isUITesting {
            // 每个测试自带一个新库：库还不存在就是这个测试的第一次启动，先清掉上一个测试留下的设置
            // （书架分组、皮肤、深色、排版、教程标记……）。启动参数传的设置仍然生效；
            // 同一测试里重启 App 时库已存在，不清，「重启后还在」类测试不受影响。
            if requestedTestDatabaseFilename != nil, !Self.testDatabaseExists(testDatabaseFilename),
               let bundleID = Bundle.main.bundleIdentifier {
                // 逐个键删除：只调 removePersistentDomain 时本进程读到的是空的，但磁盘上的旧值还在，
                // 同一测试 terminate/launch 重启后会读回上个测试的设置（实测：上个测试选中的「养肥区」）。
                let defaults = UserDefaults.standard
                for key in (defaults.persistentDomain(forName: bundleID) ?? [:]).keys {
                    defaults.removeObject(forKey: key)
                }
                defaults.removePersistentDomain(forName: bundleID)
                defaults.synchronize()
            }
            if processInfo.arguments.contains("-ui-test-reader-pop-always") {
                UserDefaults.standard.set(ReaderSwipeGestureAction.exitReader.rawValue, forKey: ReaderSwipeDirection.right.storageKey)
            }
            // 启动冒烟测试要确定性地走到全新书架界面（底部 Dock）那条渲染路径。
            if processInfo.arguments.contains("-ui-test-home-dock") {
                UserDefaults.standard.set(HomeDockMode.on.rawValue, forKey: HomeDockSettings.modeKey)
            }
            C15ReadingFlowFixture.applyReaderLayoutOverrides()
        }
        #endif
        ReaderPopGestureMode.migrateComicPopGestureIfNeeded()
        DiscoverDisplayModePreference.migrateLegacyIfNeeded()
        HomeDockLegacyPreferences.migrateIfNeeded()
        DrawerMenuConfiguration.migrateDefaultToolsIfNeeded()
        if !isUITesting, processInfo.environment["XCTestConfigurationFilePath"] == nil {
            AppInstallDefaults.applyIfNeeded(
                defaults: .standard,
                legacyInstallExists: Self.testDatabaseExists("mtsk.sqlite")
            )
        }
        let enableWidgets = (!isUITesting && processInfo.environment["XCTestConfigurationFilePath"] == nil)
            || processInfo.arguments.contains("-ui-test-widgets")
        let widgets = enableWidgets ? ReadingWidgetPublisher() : nil
        let container = DependencyContainer(
            databaseFilename: isUITesting ? testDatabaseFilename : "mtsk.sqlite",
            readingWidgets: widgets,
            onReadingDataChange: {
                CloudKitReadingSyncEngine.shared.scheduleSync()
                // 阅读器可能在 didEnterBackground 通知之后才完成最后一次落库。
                if UIApplication.shared.applicationState == .background {
                    Self.flushReadingSyncIfNeeded()
                }
            }
        )
        PerfTrace.markOnce("coldStart.containerReady")
        _container = StateObject(wrappedValue: container)
        // 启动诊断：白屏排查用。把新界面/主题/系统版本等关键状态写进 app.log，
        // 出问题时读日志就能确认走到哪一步，不用靠猜。
        container.logger.logRuntime(
            "launch state: os=\(ProcessInfo.processInfo.operatingSystemVersionString)"
            + " homeDockMode=\(UserDefaults.standard.integer(forKey: HomeDockSettings.modeKey))"
            + " homeDockSupported=\(HomeDockSettings.systemSupportsNewUI)"
            + " skin=\(UserDefaults.standard.string(forKey: "app.skin") ?? "default")",
            category: "launch",
            level: .info
        )
        if let widgets {
            container.localBookLibrary.onReadingChange = { [weak widgets] in widgets?.refresh() }
            widgets.configure(container, fileURL: ReadingWidgetSnapshot.fileURL)
            if #available(iOS 16.1, *) { ListeningActivityController.shared.start() }
        }
        if !isUITesting {
            WebDAVBackgroundSyncScheduler.shared.register(container: container)
            ICloudBackupScheduler.shared.register(controller: container.iCloudBackupController)
            BookshelfUpdateNotificationService.shared.installDelegate()
            BookshelfBackgroundRefreshScheduler.shared.register(container: container)
            MainThreadStallMonitor.shared.start(logger: container.logger)
            CrashDiagnosticsCollector.shared.start(logger: container.logger)
            Self.scheduleImageCacheMaintenance(container: container)
        }
        // 主题 store 比日志器先建好（启动时就要决定主题）；接上后把启动阶段的记录写出去。
        container.skinStore.attachLogger(container.logger)
        // Test hosts use explicit stores/fakes; never inject an unresolved live gate
        // into isolated font/theme tests. UI-test apps still exercise the real gate.
        if processInfo.environment["XCTestConfigurationFilePath"] == nil {
            let premiumGate = container.premiumGate
            container.skinStore.premiumGate = premiumGate
            PremiumGate.current = premiumGate
            PremiumDowngradeActions.register(
                on: premiumGate,
                skinStore: container.skinStore,
                onStopLANReading: { [weak container] in container?.stopLANReadingIfNeeded() }
            )
            premiumGate.start()
            container.entitlementStore.start()
        }
        container.configureReadAloudSession(.shared)
        // 阅读统计 PR2：配一次仓库，之后阅读器/播放器随时可以调 ReadingSessionTracker.shared。
        ReadingSessionTracker.shared.configure(repository: container.readingStatsRepository)
        if !isUITesting, processInfo.environment["XCTestConfigurationFilePath"] == nil {
            CloudKitReadingSyncEngine.shared.configure(database: container.database, gate: container.premiumGate)
        }
        AudioBookSessionStore.shared.artworkLoader = container.playbackArtworkLoader
        CarPlaySceneDelegate.container = container
        // 容器初始化时已经把皮肤写进 AppSkin.current，这里才能按皮肤设置 UIKit 外观。
        #if canImport(UIKit)
        InkPaperAppearance.apply()
        #endif
    }

    /// 旧版本在线看漫画从不裁剪、图片缓存也会进备份：启动稍后补标不备份并裁到上限。
    /// 延后 30 秒再取容器里的 lazy 管线，不拖慢冷启动；走同一个缓存实例，
    /// 这样期间打开的漫画和在跑的离线下载都受保护。
    /// 同时回收正文缓存的孤儿文件：旧版本存绝对路径，App 更新换容器目录后会留下没人引用的旧文件。
    private static func scheduleImageCacheMaintenance(container: DependencyContainer) {
        Task(priority: .background) { @MainActor [weak container] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard let container else { return }
            _ = LegadoDecodedImageStore.shared
            let pipeline = container.comicImagePipeline
            let logger = container.logger
            let removed = await pipeline.pruneDiskToBudget()
            if removed > 0 {
                logger.log("[cache] comic image cache pruned \(removed) bytes at launch", category: "storage")
            }
            if let orphans = try? await container.cacheRepository.sweepOrphanContentFiles(), orphans > 0 {
                logger.log("[cache] removed \(orphans) orphan chapter files at launch", category: "storage")
            }
        }
    }

    // 一次退后台可能有多个窗口通知、进度和笔记落库，共用一次后台执行机会。
    @MainActor private static var flushingReadingSync = false

    @MainActor
    private static func flushReadingSyncIfNeeded() {
        let engine = CloudKitReadingSyncEngine.shared
        guard engine.needsBackgroundFlush, !flushingReadingSync else { return }
        flushingReadingSync = true
        let budget = BackgroundPlaybackKeepAlive()
        budget.begin(name: "mtsk.reading.sync")
        Task { @MainActor in
            defer {
                budget.end()
                flushingReadingSync = false
            }
            repeat {
                await engine.syncNow()
            } while budget.isHolding && engine.hasPendingSave && UIApplication.shared.applicationState == .background
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView(container: container)
                // 新版只有朱砂一个强调色：系统控件（弹窗按钮、选择器、开关）不再散装蓝。
                .tint(AppSkinPalette.active.optional(.appTint))
                .providesWindowMetrics()
                .appContainerEnvironment(container)
                .environmentObject(container.sourceAuthCoordinator)
                .task {
                    guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
                          !ProcessInfo.processInfo.arguments.contains("-ui-testing") else { return }
                    if UIApplication.shared.applicationState == .active {
                        CloudKitReadingSyncEngine.shared.setForeground(true)
                    }
                    _ = await container.iCloudBackupController.automaticBackupIfNeeded()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
                          !ProcessInfo.processInfo.arguments.contains("-ui-testing") else { return }
                    Task { _ = await container.iCloudBackupController.automaticBackupIfNeeded() }
                    CloudKitReadingSyncEngine.shared.setForeground(true)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                    CloudKitReadingSyncEngine.shared.setForeground(false)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
                    container.stopLANReadingIfNeeded()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                    Task { await container.fetchChapterListUseCase.pauseCatalogSessions() }
                    CloudKitReadingSyncEngine.shared.setForeground(false)
                    Self.flushReadingSyncIfNeeded()
                    let cookieManager = container.cookieManager
                    let application = UIApplication.shared
                    var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
                    backgroundTaskID = application.beginBackgroundTask(withName: "CookiePersistenceFlush") {
                        if backgroundTaskID != .invalid {
                            application.endBackgroundTask(backgroundTaskID)
                            backgroundTaskID = .invalid
                        }
                    }
                    DispatchQueue.global(qos: .utility).async {
                        cookieManager.flushPersistence()
                        DispatchQueue.main.async {
                            if backgroundTaskID != .invalid {
                                application.endBackgroundTask(backgroundTaskID)
                                backgroundTaskID = .invalid
                            }
                        }
                    }
                }
        }
    }

    /// 与 `Database` 的库文件位置一致（Application Support/mtsk/<文件名>）。
    private static func testDatabaseExists(_ filename: String) -> Bool {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return false
        }
        let url = base.appendingPathComponent("mtsk", isDirectory: true).appendingPathComponent(filename)
        return FileManager.default.fileExists(atPath: url.path)
    }

    private static func launchArgumentValue(named name: String, arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else {
            return nil
        }
        return arguments[index + 1]
    }
}
