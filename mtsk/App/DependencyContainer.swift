//
//  DependencyContainer.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation
import SwiftUI

@MainActor
final class DependencyContainer: ObservableObject {
    let skinStore = AppSkinStore()
    let environment: AppEnvironment
    let logger: AppLogger
    let database: Database
    let readingWidgets: ReadingWidgetPublisher?
    let coverStore: CoverStore
    lazy var playbackArtworkLoader = RemoteCoverPipeline.playbackArtworkLoader(
        sourceRepository: sourceRepository, coverStore: coverStore, legadoImageDecoder: legadoImageDecoder
    )
    let sourceRepository: SQLiteSourceRepository
    let cacheRepository: SQLiteCacheRepository
    let progressRepository: SQLiteProgressRepository
    let readAloudProgressRepository: SQLiteReadAloudProgressRepository

    func configureReadAloudSession(_ session: ReadAloudSessionStore) {
        session.diagnosticLogger = logger
        session.artworkLoader = playbackArtworkLoader
        session.configureProviderEnvironment(environment)
        session.configureResumePersistence(
            progressRepository: readAloudProgressRepository,
            promoteToBookshelf: { [weak self] context, chapter in
                guard let self, !LocalBookReadAloudSource.isLocalBookID(context.bookID) else { return }
                try? await self.promoteBookToBookshelfUseCase.execute(
                    bookID: context.bookID,
                    bookTitle: context.bookTitle,
                    author: context.author,
                    coverURL: context.coverURL,
                    coverLocalPath: context.coverLocalPath,
                    listenChapterURL: chapter.chapterURL,
                    listenChapterTitle: chapter.title
                )
            },
            syncReadingProgress: { [weak self] entry in
                guard let self else { return }
                if LocalBookReadAloudSource.isLocalBookID(entry.bookID) {
                    await self.syncLocalReadingProgressFromReadAloudUseCase.execute(entry)
                } else {
                    try await self.syncReadingProgressFromReadAloudUseCase.execute(entry)
                }
            }
        )
        // 配置层不再持有会话：装配完成后绑定一次提交回调（弱捕获），并立即应用当前完整快照。
        TTSProfileStore.shared.bindSessionSync { [weak session] snapshot in
            session?.applyProfileSnapshot(snapshot)
        }
    }

    private lazy var syncLocalReadingProgressFromReadAloudUseCase = SyncLocalReadingProgressFromReadAloudUseCase(library: localBookLibrary)

    let comicManifestRepository: SQLiteComicManifestRepository
    let comicReadingProgressRepository: SQLiteComicReadingProgressRepository
    let downloadStateRepository: SQLiteDownloadStateRepository
    let bookExtraRepository: SQLiteBookExtraRepository
    let bookmarkRepository: SQLiteBookmarkRepository
    let bookAnnotationRepository: SQLiteBookAnnotationRepository
    let bookCategoryRepository: SQLiteBookCategoryRepository
    /// 阅读统计 PR2：按天累加阅读秒数，供「阅读统计」页读取。
    let readingStatsRepository: SQLiteReadingStatsRepository
    var backupBookDataStore: BackupBookDataStore {
        BackupBookDataStore(
            comicProgress: comicReadingProgressRepository,
            bookmarks: bookmarkRepository,
            bookExtras: bookExtraRepository,
            annotations: bookAnnotationRepository
        )
    }
    let bookshelfRemovalRepository: SQLiteBookshelfRemovalRepository
    let validator: SourceValidator
    let normalizer: SourceNormalizer
    /// 登录/验证的唯一前台入口：单弹窗、请求合并、取消/超时后恢复令牌失效。
    lazy var sourceAuthCoordinator = SourceAuthenticationCoordinator(appLogger: logger)
    /// 书源脚本 java.toast 的呈现出口；只显示前台书源（如登录表单）的提示。
    lazy var sourceScriptToastCenter = SourceScriptToastCenter()
    lazy var sourceLoginRejections = SourceLoginRejectionStore()
    /// 启动时由 `mtskApp` 开始监听已验证交易。
    lazy var entitlementStore: EntitlementStore = {
        let config = LifetimeEntitlementCacheConfiguration.resolve()
        let installationID = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first.flatMap { LifetimeEntitlementCache.installationIdentifier(in: $0) }
        let recordStore = KeychainLifetimeEntitlementRecordStore(service: config.keychainService)
        let snapshotStore = KeychainLifetimeEntitlementRecordStore(
            service: config.keychainService, account: EntitlementSnapshotCache.keychainAccount
        )
        return EntitlementStore(
            client: StoreKitPremiumClient(), logger: logger,
            lifetimeCache: LifetimeEntitlementCache(store: recordStore, environment: config.environment, installationID: installationID, logger: logger),
            snapshotCache: EntitlementSnapshotCache(store: snapshotStore, environment: config.environment, logger: logger)
        )
    }()
    /// 设置页和抽屉共用的开源贡献快照，仅在打开关于页时载入。
    lazy var contributorStore = ContributorStore()
    /// 付费功能判断；Pro 入口隐藏时不加锁。
    lazy var premiumGate = PremiumGate(entitlements: entitlementStore)
    lazy var localBookLibrary = LocalBookLibrary()
    /// 局域网网页阅读服务由 App 容器持有：退出手机分享页后仍可继续保活，App 终止时再停止。
    private var lanReadingServiceStorage: LANReadingService?
    var lanReadingService: LANReadingService {
        if let existing = lanReadingServiceStorage { return existing }
        let service = LANReadingService(
            library: localBookLibrary,
            makeOnlineReading: { [weak self] in
                guard let self else { return nil }
                return LANOnlineReading(
                    cache: self.cacheRepository,
                    progress: self.progressRepository,
                    sourceRepository: self.sourceRepository,
                    coverStore: self.coverStore,
                    fetchList: self.fetchChapterListUseCase,
                    fetchContent: self.fetchChapterContentUseCase
                )
            },
            makeComicReading: { [weak self] online in
                guard let self else { return nil }
                return LANComicReading(
                    online: online,
                    assembly: self.comicChapterAssembly,
                    pipeline: self.comicImagePipeline,
                    comicProgress: self.comicReadingProgressRepository
                )
            },
            premiumGate: premiumGate
        )
        lanReadingServiceStorage = service
        return service
    }

    /// App 即将终止时主动关闭局域网服务；未打开过该页面时无需创建服务。
    func stopLANReadingIfNeeded() {
        lanReadingServiceStorage?.stop()
    }
    lazy var iCloudBackupController: ICloudBackupController = {
        // 延迟在真正执行备份/恢复时才构造协调器与旧版恢复所需的 MeViewModel，避免冷启动注册后台任务时提前拉起全部仓储。
        ICloudBackupController(
            library: localBookLibrary,
            gate: premiumGate,
            makeViewModel: { [weak self] in
                guard let self else { return nil }
                return MeViewModel(
                    sourceRepository: self.sourceRepository, cacheRepository: self.cacheRepository,
                    progressRepository: self.progressRepository, coverStore: self.coverStore,
                    fetchSearchHistoryUseCase: self.fetchSearchHistoryUseCase, saveSearchHistoryUseCase: self.saveSearchHistoryUseCase,
                    fetchBookDetailUseCase: self.fetchBookDetailUseCase, fetchChapterListUseCase: self.fetchChapterListUseCase,
                    fetchChapterContentUseCase: self.fetchChapterContentUseCase, appLogger: self.logger, bookDataStore: self.backupBookDataStore,
                    premiumGate: self.premiumGate
                )
            },
            makeCoordinator: { [weak self] in
                guard let self else { return nil }
                return self.makeLocalBackupCoordinator(localLibrary: self.localBookLibrary)
            }
        )
    }()
    // MARK: - Eager (lightweight, needed for bookshelf display)

    let cryptoBridge: CryptoBridge
    let cookieManager: CookieManager
    let urlNormalizer: URLNormalizer
    let pageGuard: PageGuard
    let htmlXPathParser: HTMLXPathParser
    let jsonPathParser: JSONPathParser
    let contentCleaner: ContentCleaner
    let deduplicator: SearchResultDeduplicator
    let xbsDecoder: XBSDecoder
    private lazy var legadoHTTPTransport: LegadoHTTPTransport = {
        LegadoHTTPTransport(
            timeout: environment.requestTimeout,
            cookieManager: cookieManager,
            trustsInvalidCertificates: environment.allowsInsecureCertificates,
            slowRequestLog: { [logger] line in logger.logRuntime(line, category: "network", level: .info) }
        )
    }()

    /// Internal access for opt-in performance profiles; runtime behavior is
    /// unchanged unless a test attaches a diagnostic observer.
    var diagnosticLegadoHTTPTransport: LegadoHTTPTransport { legadoHTTPTransport }

    let saveReadingProgressUseCase: SaveReadingProgressUseCase
    let saveComicProgressUseCase: SaveComicProgressUseCase
    let promoteBookToBookshelfUseCase: PromoteBookToBookshelfUseCase
    let syncReadingProgressFromReadAloudUseCase: SyncReadingProgressFromReadAloudUseCase
    lazy var removeBookFromBookshelfUseCase = RemoveBookFromBookshelfUseCase(
        repository: bookshelfRemovalRepository,
        bookExtraRepository: bookExtraRepository,
        comicProgressRepository: comicReadingProgressRepository,
        comicImageCache: ComicImageCache(),
        prepareSourceRemoval: { [weak self] bookID, catalogURL in
            await self?.prepareLegadoShelfRemoval(bookID: bookID, catalogURL: catalogURL)
        }
    )
    let fetchBookshelfUseCase: FetchBookshelfUseCase
    let fetchSearchHistoryUseCase: FetchSearchHistoryUseCase
    let saveSearchHistoryUseCase: SaveSearchHistoryUseCase
    let sanitizeReadingDataUseCase: SanitizeReadingDataUseCase

    func makeBookshelfViewModel() -> BookshelfViewModel {
        BookshelfViewModel(
            fetchBookshelfUseCase: fetchBookshelfUseCase,
            searchBooksUseCase: searchBooksUseCase,
            fetchBookDetailUseCase: fetchBookDetailUseCase,
            fetchChapterListUseCase: fetchChapterListUseCase,
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            saveReadingProgressUseCase: saveReadingProgressUseCase,
            progressRepository: progressRepository,
            removeBookFromBookshelfUseCase: removeBookFromBookshelfUseCase,
            commitPreparedSourceSwitchUseCase: commitPreparedSourceSwitchUseCase,
            bookExtraRepository: bookExtraRepository,
            sourceRepository: sourceRepository,
            appLogger: logger
        )
    }

    // MARK: - Lazy (heavy, only needed when doing network/parsing operations)

    lazy var javaScriptRuntime: JSRuntime = {
        let environment = environment
        let httpTransport = legadoHTTPTransport
        let logger = logger
        let runtime = JSRuntime(
            environment: environment,
            cryptoBridge: cryptoBridge,
            cookieManager: cookieManager,
            httpTransport: httpTransport,
            logHandler: { message in
                logger.logRuntime(message, category: "engine")
            }
        )
        runtime.webViewHandler = { [weak self] webViewRequest in
            let targetURL = webViewRequest.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let self,
                  !targetURL.isEmpty else {
                return JSRuntime.WebViewResult()
            }
            let request = Self.webViewDescriptor(for: webViewRequest)
            do {
                let response = try await self.webViewRunner.load(request)
                return JSRuntime.WebViewResult(
                    source: response.text ?? "",
                    finalURL: response.finalURL,
                    overrideURL: response.overrideURL ?? ""
                )
            } catch {
                logger.logRuntime("js webview bridge failed: \(error.localizedDescription)", category: "engine")
                return JSRuntime.WebViewResult()
            }
        }
        runtime.refreshTocURLHandler = { [weak self] sourceKey, bookURL, book in
            guard let self else { return nil }
            let semaphore = DispatchSemaphore(value: 0)
            let refreshedURLBox = LockedStringBox()
            Task { @MainActor in
                defer {
                    semaphore.signal()
                }
                do {
                    let (detail, _) = try await self.fetchBookDetailUseCase.execute(
                        sourceID: sourceKey,
                        detailURL: bookURL,
                        book: book
                    )
                    let value = detail.chapterListUrl ?? detail.url
                    refreshedURLBox.set(value?.trimmingCharacters(in: .whitespacesAndNewlines))
                } catch {
                    self.logger.log("refreshTocUrl failed: \(error.localizedDescription)", category: "engine", storeInMemory: false)
                }
            }
            if semaphore.wait(timeout: .now() + .seconds(15)) == .timedOut {
                self.logger.log("refreshTocUrl timed out: \(sourceKey) \(bookURL)", category: "engine", storeInMemory: false)
                return nil
            }
            let output = refreshedURLBox.get()
            guard let output, !output.isEmpty else {
                return nil
            }
            return output
        }
        // 用主队列而不是各自的 Task 切回主线程：主队列先进先出，
        // 脚本连续发出的提示（“正在登录中…”→“登录成功”）才能保持顺序。
        runtime.toastHandler = { [weak self] request in
            DispatchQueue.main.async {
                self?.sourceScriptToastCenter.post(request)
            }
        }
        // 前台已有登录弹窗时禁止脚本同步验证强抢顶层 VC 呈现。
        runtime.canPresentVerificationBrowser = { [weak self] in
            self?.sourceAuthCoordinator.isPrompting != true
        }
        return runtime
    }()

    lazy var legadoImageDecoder: LegadoImageDecoder = {
        LegadoImageDecoder(
            javaScriptRuntime: javaScriptRuntime,
            htmlXPathParser: htmlXPathParser,
            jsonPathParser: jsonPathParser,
            urlNormalizer: urlNormalizer,
            logger: logger
        )
    }()

    // K1：ParserExecutor 回到 frozen blob（cddd1f6e），不再直接依赖具体
    // AppLogger。parser 诊断进导出的事由后续 Observability Sink 边界统一做，
    // 不能为日志改 frozen 内核（见 review §15–17）。
    lazy var parserExecutor: ParserExecutor = {
        ParserExecutor(
            htmlXPathParser: htmlXPathParser,
            jsonPathParser: jsonPathParser,
            javaScriptRuntime: javaScriptRuntime
        )
    }()

    lazy var webViewRunner: WebViewRunner = {
        WebViewRunner(environment: environment, logger: logger, cookieManager: cookieManager, dataStores: webDataStores)
    }()

    lazy var responseLoader: ResponseLoader = {
        ResponseLoader(
            environment: environment,
            logger: logger,
            webViewRunner: webViewRunner,
            cookieManager: cookieManager,
            httpTransport: legadoHTTPTransport
        )
    }()

    lazy var legadoAccessActionService: LegadoAccessActionService = {
        LegadoAccessActionService(
            responseLoader: responseLoader,
            htmlXPathParser: htmlXPathParser,
            jsonPathParser: jsonPathParser,
            javaScriptRuntime: javaScriptRuntime,
            urlNormalizer: urlNormalizer,
            cookieManager: cookieManager,
            environment: environment
        )
    }()

    lazy var requestBuilder: RequestBuilder = {
        RequestBuilder(environment: environment, javaScriptRuntime: javaScriptRuntime, urlNormalizer: urlNormalizer)
    }()

    lazy var sourceActionRunner: SourceActionRunner = {
        SourceActionRunner(
            environment: environment,
            requestBuilder: requestBuilder,
            responseLoader: responseLoader,
            parserExecutor: parserExecutor,
            javaScriptRuntime: javaScriptRuntime,
            urlNormalizer: urlNormalizer,
            pageGuard: pageGuard,
            contentCleaner: contentCleaner,
            logger: logger
        )
    }()

    /// 香色书源的原始字典（新内核读原始字段，不经过有损的 `SourceAction` 投影）。
    lazy var xbsSourceRegistry: XBSSourceRegistry = {
        XBSSourceRegistry(lookup: XBSRepositorySourceLookup(repository: sourceRepository))
    }()

    lazy var xbsKernelService: XBSKernelService = {
        XBSKernelService(
            transport: XBSTransport(
                loader: responseLoader,
                cache: .shared,
                webView: XBSWebViewLoader(runner: webViewRunner, environment: environment, cookieManager: cookieManager, logger: logger),
                cookieManager: cookieManager
            ),
            cookieManager: cookieManager
        )
    }()

    /// 清除指定书源（含同站同步的新增 XBS 书源）在 XBS 磁盘缓存中的历史响应，避免登录后或重导后复用过期响应。
    func invalidateXBSResponseCache(for sources: [StoredSource]) {
        for source in sources where SourceRuntimeEngine.isNativeXiangse(source.normalized.ruleEngine) {
            XBSResponseCache.shared.removeAll(forOwnerKey: source.cookiePartitionKey)
        }
    }

    /// 按摘要列表清除被删 XBS 书源的磁盘响应缓存，不唤醒惰性网络/WebView 运行时。
    func invalidateXBSResponseCache(for summaries: [SourceSummary]) {
        for summary in summaries where summary.format == .xiangse {
            let key = XBSSourcePartition.cookieKey(sourceUrl: summary.sourceURL, alias: summary.alias)
            XBSResponseCache.shared.removeAll(forOwnerKey: key)
        }
    }

    /// 清除全部 XBS 书源分区的磁盘响应缓存（用于设置页清理正文/全部缓存）。
    func invalidateAllXBSResponseCache() {
        XBSResponseCache.shared.removeAll()
    }

    /// 搜索框联想词（原生香色书源的 `relatedWord`）。
    lazy var xbsRelatedWordProvider: XBSRelatedWordProvider = {
        let repository = sourceRepository
        return XBSRelatedWordProvider(
            sources: { (try? await repository.fetchSearchCandidates()) ?? [] },
            loadSource: { try? await repository.loadSearchSource($0) },
            registry: xbsSourceRegistry,
            kernel: xbsKernelService
        )
    }()

    /// 单文件 JS 书源（mainJs）的分流：有 mainJs 的源走 JS 引擎，其余原样交给 sourceActionRunner。
    /// 原生香色源在准入闸门内再分一次流（`XBSSourceActionRunner`，开关见 `XBSKernelRollout`）。
    /// 书源检测、回放、调试服务器直接用它；用户路径在它外面再套“登录失效”观察。
    ///
    /// 引擎的期限比规则脚本长得多：JS 源的 search / getChapters 等函数里自己发网络请求，
    /// 整个函数都在脚本内执行。各用例有自己的整体超时，取消也会一路传到这里。
    lazy var jsSourceAwareRunner: JSSourceActionRunner = {
        // 声明式链路先过准入闸门：它的规则脚本在调用线程上同步跑，不限并发会占满协作线程池
        // （搜索/换源卡死的根因，见 docs/KERNEL_MIGRATION_AND_HANG_AUDIT_2026-10-24.md）。
        // JS 源不进闸门——它们在 JSSourceExecution 的专用队列上执行。
        let logger = logger
        SourcePipelineAdmission.shared.setLogSink { message in
            logger.logRuntime(message, category: "engine")
        }
        return JSSourceActionRunner(
            base: AdmissionControlledSourceActionRunner(base: XBSSourceActionRunner(
                base: sourceActionRunner,
                rollout: .current,
                registry: xbsSourceRegistry,
                kernel: xbsKernelService,
                logger: logger
            )),
            engine: JSSourceEngine(
                htmlXPathParser: htmlXPathParser,
                jsonPathParser: jsonPathParser,
                javaScriptRuntime: javaScriptRuntime,
                urlNormalizer: urlNormalizer,
                timeout: max(environment.javaScriptTimeout, 60)
            ),
            javaScriptRuntime: javaScriptRuntime
        )
    }()

    /// 用户触发的搜索 / 发现 / 详情 / 目录 / 正文：请求被拒绝时标记“登录失效”。
    /// 书源检测、回放与调试服务器用 jsSourceAwareRunner，不计入。
    lazy var userFacingSourceActionRunner: SourceActionRunning = {
        SourceLoginRejectionObservingRunner(base: jsSourceAwareRunner, rejections: sourceLoginRejections)
    }()

    lazy var discoverEntryResolver: DiscoverEntryResolver = {
        DiscoverEntryResolver(
            htmlXPathParser: htmlXPathParser,
            jsonPathParser: jsonPathParser,
            javaScriptRuntime: javaScriptRuntime,
            urlNormalizer: urlNormalizer,
            logger: logger
        )
    }()

    lazy var importSourcesUseCase: ImportSourcesUseCase = {
        ImportSourcesUseCase(
            validator: validator,
            normalizer: normalizer,
            repository: sourceRepository,
            logger: logger,
            xbsDecoder: xbsDecoder,
            jsSourceExtractor: JSSourceConfigExtractor(
                runtime: javaScriptRuntime,
                timeout: environment.javaScriptTimeout
            ),
            onSourceMutated: { [weak self] stored in
                self?.invalidateXBSResponseCache(for: [stored])
                SourceTaxonomyStore.shared.invalidateIfFingerprintChanged(
                    alias: stored.alias,
                    fingerprint: FetchChapterListUseCase.ruleFingerprint(stored)
                )
            }
        )
    }()

    lazy var builtinSampleBooks = BuiltinSampleBooks(
        importer: importSourcesUseCase, sources: sourceRepository,
        extras: bookExtraRepository, promote: promoteBookToBookshelfUseCase
    )

    lazy var searchBooksUseCase: SearchBooksUseCase = {
        SearchBooksUseCase(
            environment: environment,
            sourceRepository: sourceRepository,
            runner: userFacingSourceActionRunner,
            deduplicator: deduplicator,
            appLogger: logger,
            progressRepository: progressRepository,
            readingStatsRepository: readingStatsRepository,
            healthStore: .shared,
            mirrorStore: .shared
        )
    }()

    lazy var searchBookCoversUseCase: SearchBookCoversUseCase = {
        SearchBookCoversUseCase(
            searchBooksUseCase: searchBooksUseCase,
            sourceRepository: sourceRepository,
            coverStore: coverStore,
            legadoImageDecoder: legadoImageDecoder
        )
    }()

    private lazy var sourceProbeWorkflow = SourceReadingWorkflow(
        runner: jsSourceAwareRunner, environment: environment, cacheRepository: cacheRepository,
        contentCleaner: contentCleaner
    )

    lazy var sourceCheckService: SourceCheckService = {
        SourceCheckService(
            sourceRepository: sourceRepository,
            workflow: sourceProbeWorkflow,
            timeout: 60
        )
    }()

    lazy var sourceCheckQuickService: SourceCheckService = {
        SourceCheckService(
            sourceRepository: sourceRepository,
            workflow: sourceProbeWorkflow,
            defaultKeyword: "我的",
            timeout: 25,
            options: SourceCheckOptions(mode: .quick)
        )
    }()

    lazy var sourceCheckReadingService: SourceCheckService = {
        SourceCheckService(
            sourceRepository: sourceRepository,
            workflow: sourceProbeWorkflow,
            timeout: 45,
            options: SourceCheckOptions(mode: .reading)
        )
    }()

    lazy var sourceCheckJobRepository: SQLiteSourceCheckJobRepository = {
        SQLiteSourceCheckJobRepository(database: database)
    }()

    lazy var sourceCheckCoordinator: SourceCheckCoordinator = {
        SourceCheckCoordinator(
            checkService: sourceCheckService,
            quickCheckService: sourceCheckQuickService,
            readingCheckService: sourceCheckReadingService,
            sourceRepository: sourceRepository,
            jobRepository: sourceCheckJobRepository,
            logger: logger
        )
    }()

    lazy var fetchBookDetailUseCase: FetchBookDetailUseCase = {
        FetchBookDetailUseCase(
            sourceRepository: sourceRepository,
            runner: userFacingSourceActionRunner
        )
    }()

    lazy var fetchChapterListUseCase: FetchChapterListUseCase = {
        FetchChapterListUseCase(
            sourceRepository: sourceRepository,
            cacheRepository: cacheRepository,
            runner: userFacingSourceActionRunner,
            logger: logger
        )
    }()

    /// 漫画目录解析：闭包注入两个查询，避免容器持有自身造成循环引用。
    lazy var comicCatalogResolver: ComicCatalogResolver = {
        let detail = fetchBookDetailUseCase
        let chapters = fetchChapterListUseCase
        return ComicCatalogResolver(
            fetchDetail: { sourceID, detailURL, bookContext in
                try await detail.execute(
                    sourceID: sourceID,
                    detailURL: detailURL,
                    book: bookContext
                ).0
            },
            fetchChapterList: { sourceID, chapterListURL, bookContext in
                try await chapters.execute(
                    sourceID: sourceID,
                    chapterListURL: chapterListURL,
                    bookContext: bookContext
                )
            }
        )
    }()

    lazy var fetchChapterContentUseCase: FetchChapterContentUseCase = {
        FetchChapterContentUseCase(
            environment: environment,
            sourceRepository: sourceRepository,
            cacheRepository: cacheRepository,
            runner: userFacingSourceActionRunner,
            contentCleaner: contentCleaner,
            logger: logger
        )
    }()

    /// manga PR-3：漫画图片加载管线（下载/鉴权/解码/磁盘+内存缓存/并发预加载）。
    lazy var comicImagePipeline: ComicImagePipeline = {
        ComicImagePipeline(
            transport: ResponseLoaderTransport(loader: responseLoader),
            bytesDecoder: LegadoScriptImageDecoder(decoder: legadoImageDecoder),
            diskCache: ComicImageCache()
        )
    }()

    /// manga PR-6：漫画离线下载（与阅读预加载分离的独立任务）。
    lazy var comicOfflineManager: ComicOfflineManager = {
        ComicOfflineManager(pipeline: comicImagePipeline)
    }()

    /// 漫画章节装配（清单 + 图片源包）：原生阅读、局域网阅读与下载管理共用同一份实现，
    /// 鉴权作用域算法只有这里一处，换源或 Cookie 变化时三处同时跟随。
    lazy var comicChapterAssembly = ComicChapterAssembly(
        sourceRepository: sourceRepository,
        cookieManager: cookieManager,
        fetchComicChapter: fetchComicChapterUseCase
    )

    /// 下载管理：书架抽屉「下载管理」与单本详情「更多 → 下载管理」共用的应用层服务。
    lazy var downloadManagement: DownloadManagementService = {
        DownloadManagementService(
            cache: cacheRepository,
            progress: progressRepository,
            sources: sourceRepository,
            manifestRepository: comicManifestRepository,
            stateRepository: downloadStateRepository,
            fetchDetail: fetchBookDetailUseCase,
            fetchCatalog: fetchChapterListUseCase,
            fetchContent: fetchChapterContentUseCase,
            assembly: comicChapterAssembly,
            pipeline: comicImagePipeline,
            offline: comicOfflineManager
        )
    }()

    /// manga PR-2：漫画章节清单获取（复用正文抓取，解析期关闭内联图片解码）。
    lazy var fetchComicChapterUseCase: FetchComicChapterUseCase = {
        FetchComicChapterUseCase(
            chapterContent: fetchChapterContentUseCase,
            sourceRepository: sourceRepository,
            manifestRepository: comicManifestRepository
        )
    }()

    lazy var sourceCandidatesCache = SourceCandidatesCache(defaults: .standard)

    lazy var switchBookSourceUseCase: SwitchBookSourceUseCase = {
        SwitchBookSourceUseCase(
            fetchBookDetailUseCase: fetchBookDetailUseCase,
            fetchChapterListUseCase: fetchChapterListUseCase,
            fetchChapterContentUseCase: fetchChapterContentUseCase,
            searchBooksUseCase: searchBooksUseCase,
            sourceRepository: sourceRepository,
            appLogger: logger,
            candidatesCache: sourceCandidatesCache
        )
    }()

    lazy var commitPreparedSourceSwitchUseCase: CommitPreparedSourceSwitchUseCase = {
        CommitPreparedSourceSwitchUseCase(
            migrationRepository: sourceSwitchMigrationRepository,
            progressRepository: progressRepository,
            bookExtraRepository: bookExtraRepository
        )
    }()

    lazy var fetchSourceBookWorldUseCase: FetchSourceBookWorldUseCase = {
        FetchSourceBookWorldUseCase(
            sourceRepository: sourceRepository,
            runner: userFacingSourceActionRunner,
            requestTimeout: environment.requestTimeout
        )
    }()

    lazy var replaySourceWorkflowUseCase: ReplaySourceWorkflowUseCase = {
        ReplaySourceWorkflowUseCase(
            sourceRepository: sourceRepository,
            workflow: sourceProbeWorkflow
        )
    }()

    lazy var legadoSourceDebugServer: LegadoSourceDebugServer = {
        LegadoSourceDebugServer(
            port: 1123,
            logger: logger,
            repository: sourceRepository,
            workflow: sourceProbeWorkflow
        )
    }()

    let sourceSwitchMigrationRepository: SQLiteSourceSwitchMigrationRepository

    /// Cookie 归属任务（v1 → v2 按书源分区，以及隔离开着时补跑的 `.ownerRuntime` 轮次）。
    /// 隔离关着时旧 API 读写的是合并视图，迁移前后行为一样，异步跑是安全的。隔离开着时，
    /// 属主 API 靠 `CookieManager.beginPendingOwnerAttribution()` 登记的闸门等这个任务，
    /// 登记发生在 `init` 返回之前，见 `startCookieAttribution`。
    private(set) var legacyCookieJarMigration: Task<Void, Never>?

    init(
        environment: AppEnvironment = .current,
        databaseFilename: String = "mtsk.sqlite",
        coverStore: CoverStore = CoverStore(),
        cookieManager: CookieManager = .shared,
        readingWidgets: ReadingWidgetPublisher? = nil,
        onReadingDataChange: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.readingWidgets = readingWidgets
        self.environment = environment
        self.logger = AppLogger()
        let perfLogger = self.logger
        PerfTrace.install { line in perfLogger.logRuntime(line, category: "diagnostic", level: .info) }
        PerfTrace.markOnce("coldStart.containerBegin")
        self.database = Database(filename: databaseFilename)
        self.coverStore = coverStore
        let contentFileStore = ChapterContentFileStore()
        self.sourceRepository = SQLiteSourceRepository(database: database, fileStore: contentFileStore)
        // 全量解码过的书源会留着复用（见 `SQLiteSourceRepository.cachedAll`，SE 上约 70 MB），
        // 内存告急或进入后台时让出来。
        MemoryPressureCoordinator.shared.registerHandler(name: "SQLiteSourceRepository.decodedSourceList") { [weak sourceRepository = self.sourceRepository] in
            Task { await sourceRepository?.dropDecodedSourceList() }
        }
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
        ) { [weak sourceRepository = self.sourceRepository] _ in
            Task { await sourceRepository?.dropDecodedSourceList() }
        }
        #endif
        self.cacheRepository = SQLiteCacheRepository(database: database, fileStore: contentFileStore)
        let progressChanged: @MainActor @Sendable () -> Void = {
            onReadingDataChange?()
            readingWidgets?.refresh()
        }
        self.progressRepository = SQLiteProgressRepository(database: database, didSave: progressChanged,
            didRemove: { readingWidgets?.refresh() })
        self.readAloudProgressRepository = SQLiteReadAloudProgressRepository(database: database)
        self.comicManifestRepository = SQLiteComicManifestRepository(database: database)
        self.comicReadingProgressRepository = SQLiteComicReadingProgressRepository(database: database, didSaveProgress: progressChanged)
        self.downloadStateRepository = SQLiteDownloadStateRepository(database: database)
        self.bookExtraRepository = SQLiteBookExtraRepository(database: database)
        self.bookmarkRepository = SQLiteBookmarkRepository(database: database)
        self.bookAnnotationRepository = SQLiteBookAnnotationRepository(database: database, didSave: onReadingDataChange)
        self.bookCategoryRepository = SQLiteBookCategoryRepository(database: database)
        self.readingStatsRepository = SQLiteReadingStatsRepository(database: database)
        self.bookshelfRemovalRepository = SQLiteBookshelfRemovalRepository(database: database)
        self.sourceSwitchMigrationRepository = SQLiteSourceSwitchMigrationRepository(database: database)
        self.validator = SourceValidator(environment: environment)
        self.normalizer = SourceNormalizer()
        self.cryptoBridge = CryptoBridge()
        self.cookieManager = cookieManager
        self.urlNormalizer = URLNormalizer()
        self.pageGuard = PageGuard()
        self.htmlXPathParser = HTMLXPathParser()
        self.jsonPathParser = JSONPathParser()
        self.contentCleaner = ContentCleaner()
        self.deduplicator = SearchResultDeduplicator()
        self.xbsDecoder = XBSDecoder()

        // Eager: only what bookshelf needs for first paint
        self.saveReadingProgressUseCase = SaveReadingProgressUseCase(
            progressRepository: progressRepository,
            coverStore: coverStore
        )
        self.saveComicProgressUseCase = SaveComicProgressUseCase(
            readingProgress: self.saveReadingProgressUseCase,
            comicProgressRepository: self.comicReadingProgressRepository
        )
        self.syncReadingProgressFromReadAloudUseCase = SyncReadingProgressFromReadAloudUseCase(
            progressRepository: progressRepository
        )
        self.promoteBookToBookshelfUseCase = PromoteBookToBookshelfUseCase(
            progressRepository: progressRepository
        )
        self.fetchBookshelfUseCase = FetchBookshelfUseCase(
            progressRepository: progressRepository,
            coverStore: coverStore,
            cacheRepository: cacheRepository,
            bookExtraRepository: bookExtraRepository,
            sourceRepository: sourceRepository
        )
        self.fetchSearchHistoryUseCase = FetchSearchHistoryUseCase()
        self.saveSearchHistoryUseCase = SaveSearchHistoryUseCase()
        let migrationDatabase = database
        self.sanitizeReadingDataUseCase = SanitizeReadingDataUseCase(
            cacheRepository: cacheRepository,
            progressRepository: progressRepository,
            logger: logger,
            isCacheSanitizeCompleted: {
                (try? await migrationDatabase.hasAppliedMigration(SanitizeReadingDataUseCase.cacheSanitizeMigrationID)) ?? false
            },
            markCacheSanitizeCompleted: {
                try? await migrationDatabase.markMigrationApplied(SanitizeReadingDataUseCase.cacheSanitizeMigrationID)
            }
        )
        // Heavy objects (JSRuntime, WebViewRunner, SourceActionRunner, network UseCases)
        // are lazy — initialized on first access when user navigates to discover/search/reader.
        let sourceRepository = self.sourceRepository
        self.legacyCookieJarMigration = Self.startCookieAttribution(
            cookieManager: cookieManager,
            logger: logger,
            loadSourceKeys: { @Sendable in try await sourceRepository.fetchSourceURLs() }
        )
        // Per-source WebKit stores (WebViewRunner, login page, source browser) log
        // their opening and sign-out wipes; ids and counts only.
        webDataStores.logger = logger
        webDataStores.startLegacyDefaultStoreCleanup()
    }

    /// Each source's WebKit website data store; shared with the login page and
    /// the source browser, which use `SourceWebsiteDataStoreProvider.shared` directly.
    var webDataStores: SourceWebsiteDataStoreProvider { .shared }

    private func prepareLegadoShelfRemoval(
        bookID: String,
        catalogURL: String?
    ) async -> (@MainActor @Sendable () -> Void)? {
        let sourceID = ReadingDataHealth.sourceID(from: bookID)
        guard let bookURL = ReadingDataHealth.detailURL(from: bookID),
              let stored = try? await sourceRepository.fetchSource(alias: sourceID),
              let source = stored.normalized.legadoSource, source.hasContentEventListener,
              let progress = try? await progressRepository.fetch(bookID: bookID),
              progress.isInBookshelf else { return nil }

        let summary = try? await cacheRepository.fetchBookshelfCatalogSummary(bookID: bookID)
        let tocURL = ReadingDataHealth.trustedChapterListURL(catalogURL)
            ?? ReadingDataHealth.trustedChapterListURL(summary?.catalogURL)
            ?? ReadingDataHealth.trustedChapterListURL(summary?.cacheChapterListURL)
        var context = ["bookUrl": bookURL, "name": progress.bookTitle, "author": progress.author]
        context["tocUrl"] = tocURL
        let service = legadoAccessActionService
        return { [context] in
            service.enqueueBookshelfEvent(.delBookShelf, source: source, book: context)
        }
    }

    /// The WebView request a script's `java.webView` call turns into. It reads
    /// and writes the calling source's cookie partition.
    nonisolated static func webViewDescriptor(for webViewRequest: JSRuntime.WebViewRequest) -> RequestDescriptor {
        let targetURL = webViewRequest.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let script = webViewRequest.js.trimmingCharacters(in: .whitespacesAndNewlines)
        let html = webViewRequest.html.trimmingCharacters(in: .whitespacesAndNewlines)
        var headers = webViewRequest.headers
        if !headers.keys.contains(where: { $0.caseInsensitiveCompare(CookieManager.cookieJarHeader) == .orderedSame }) {
            headers[CookieManager.cookieJarHeader] = "1"
        }
        return RequestDescriptor(
            url: targetURL,
            method: .get,
            headers: headers,
            queryItems: [:],
            bodyParams: [:],
            bodyData: nil,
            forbidCookie: webViewRequest.forbidCookie,
            forbidCache: false,
            cacheTime: nil,
            sourceRegex: webViewRequest.sourceRegex,
            useWebView: true,
            webViewHTML: html.isEmpty ? nil : html,
            webViewJs: script.isEmpty ? "document.documentElement.outerHTML" : script,
            webViewJsDelay: webViewRequest.jsDelay,
            webViewSkipUrls: [],
            webViewSkipUrlsUnless: [],
            webViewFinishOnCommit: false,
            overrideURLRegex: webViewRequest.overrideURLRegex,
            // Not an AnalyzeURL request; the owner only picks the cookie partition.
            cookieOwnerKey: webViewRequest.sourceKey
        )
    }

    /// Starts the cookie attribution this launch needs and returns its task.
    ///
    /// - Switch off (`isolatesByOwner == false`): only PR1's `.legacyJar` stage,
    ///   exactly as before. No gate is registered, so nothing waits.
    /// - Switch on: the `.ownerRuntime` stage, which attributes what the
    ///   owner-less APIs wrote after PR1's pass. The gate is registered here,
    ///   synchronously, before the task is created, so no `owner:` call can run
    ///   ahead of the attribution; it is released when the task ends, whether it
    ///   succeeded, could not list the sources or could not persist. A failure
    ///   leaves the stage where it was and the next launch retries.
    ///
    /// A stage that is already reached starts nothing and registers nothing.
    @discardableResult
    static func startCookieAttribution(
        cookieManager: CookieManager,
        logger: AppLogger,
        loadSourceKeys: @escaping @Sendable () async throws -> [String]
    ) -> Task<Void, Never> {
        let isolated = cookieManager.isolatesByOwner
        let stage: LegacyCookieJarAttributionStage = isolated ? .ownerRuntime : .legacyJar
        let reached = isolated ? cookieManager.hasAttributedForOwnerRuntime : cookieManager.hasMigratedLegacyCookieJar
        // Only the first launch after the upgrade pays for loading every source.
        guard !reached else { return Task {} }

        let pending = isolated ? cookieManager.beginPendingOwnerAttribution() : nil
        return Task.detached(priority: .utility) {
            defer { pending?.finish() }
            let sourceKeys: [String]
            do {
                sourceKeys = try await loadSourceKeys()
            } catch {
                logger.logRuntime("cookie jar attribution deferred: source list unavailable", level: .warning)
                return
            }
            // Counts only; never cookie names or values.
            let report = cookieManager.migrateLegacyCookieJar(sourceKeys: sourceKeys, stage: stage)
            logger.logRuntime(
                "cookie jar attribution stage=\(stage) \(report.status): sameOrigin=\(report.sameOriginCookies) "
                    + "writeLedger=\(report.writeLedgerCookies) unscoped=\(report.unscopedCookies) "
                    + "ownerCopies=\(report.ownerCopies) sources=\(sourceKeys.count)",
                level: .info
            )
        }
    }
}

private final class LockedStringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    func set(_ newValue: String?) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> String? {
        lock.lock()
        defer {
            lock.unlock()
        }
        return value
    }
}
