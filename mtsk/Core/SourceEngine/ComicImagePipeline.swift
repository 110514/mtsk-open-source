//
//  ComicImagePipeline.swift
//  mtsk
//
//  PR-3：漫画图片加载管线（Actor 隔离）。
//  流程：内存 → 磁盘 → 请求构造 → 限流下载（失败有限重试，401/403 直接报鉴权错）
//       → imageDecode（JS 脚本或原生解码器）→ 格式校验 → 磁盘落盘 → ImageIO 显示解码 → 内存 → 返回。
//  data:/file: 短路，不走网络。
//  并发安全：同（书+作用域+页+尺寸）共享同一下载任务；缓存键按书隔离，
//  旧书任务不可能把图片写入新书页面；换书由调用方取消各自 Task，管线以
//  Task.isCancelled 在阶段间隙丢弃（共享任务为剩余等待者继续）。
//

import Foundation
import OSLog
import UIKit

/// 图片加载错误分类（下载失败/鉴权失败/无效数据严格区分，调用方可据此
/// 重登录、刷新地址、重试或报规则问题，禁止混为一类）。
enum ComicImageError: Error, Equatable, Sendable {
    case invalidURL
    case network(String)
    /// 资源不存在（404）：永久失败，不重试、不计入传输错误。
    case notFound
    case auth(statusCode: Int)
    case invalidData
    case decodeFailed(String)
    /// 要求落盘（离线下载）但磁盘写入失败：区别于纯显示路径（显示仍可继续）。
    case diskWriteFailed
    case cancelled
    /// 章节清单未就绪（调用方时序错误，非网络/数据问题）。
    case chapterNotLoaded

    /// 面向用户/日志的短描述：真机排查时能一眼分辨是哪一类失败。
    var shortDescription: String {
        switch self {
        case .invalidURL: return "地址无效"
        case .network(let message): return "网络失败（\(message)）"
        case .notFound: return "图片不存在（404）"
        case .auth(let statusCode): return "鉴权失败（\(statusCode)）"
        case .invalidData: return "数据无效"
        case .decodeFailed(let message): return "解码失败（\(message)）"
        case .cancelled: return "已取消"
        case .diskWriteFailed: return "离线写入失败"
        case .chapterNotLoaded: return "章节未就绪"
        }
    }
}

/// 显示图片承载：UIImage 本身非 Sendable，经此盒跨执行器传递
/// （图片创建后不可变；PR-4 在主执行器消费）。
struct ImageBox: @unchecked Sendable {
    let image: UIImage
}

/// 有效字节承载：网络下载 + imageDecode 后的结果，与显示尺寸无关，
/// 多尺寸等待者共享同一份（PR-5 字节级去重；各尺寸独立做显示解码）。
struct DataBox: Sendable {
    let data: Data
}

/// 网络传输缝（生产走 ResponseLoader，复用 Cookie/鉴权/并发能力；测试用 stub）。
protocol ComicImageTransport {
    func fetch(_ request: RequestDescriptor) async throws -> LoadedResponse
}

struct ResponseLoaderTransport: ComicImageTransport {
    let loader: ResponseLoader
    private let placeholderSession: URLSession

    private static let publicImageSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    init(loader: ResponseLoader, placeholderSession: URLSession? = nil) {
        self.loader = loader
        self.placeholderSession = placeholderSession ?? Self.publicImageSession
    }

    func fetch(_ request: RequestDescriptor) async throws -> LoadedResponse {
        guard request.forbidCookie, request.url == XBSMediaContent.unavailableComicPage,
              let url = URL(string: request.url) else { return try await loader.load(request) }
        // The reference reader fetches its own public error artwork independently of the book.
        // Source requests through ResponseLoader also synthesize a Referer.
        var imageRequest = URLRequest(url: url)
        imageRequest.httpShouldHandleCookies = false
        imageRequest.setValue("image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        let (data, response) = try await placeholderSession.data(for: imageRequest)
        let http = response as? HTTPURLResponse
        return LoadedResponse(finalURL: response.url?.absoluteString ?? request.url, statusCode: http?.statusCode,
                              headers: [:], rawData: data, text: nil, runtimeEngine: .http)
    }
}

/// 单页加载请求（全部 Sendable，可跨执行器传递）。
struct ComicImageLoadRequest: Sendable {
    let page: ComicPage
    let bookID: String
    let sourceID: String
    let chapterID: String
    let chapterURL: String
    let finalURL: String?
    let sourceHeaders: [String: String]
    let legadoSource: LegadoBookSource?
    /// 解码计划：JS 脚本或原生解码器二选一（见 ComicImageDecodePlan）。
    let decodePlan: ComicImageDecodePlan
    let authScope: String
    let chapterRevision: String
    let bookURL: String?
    let bookContext: [String: String]
    let chapterTitle: String
    /// 显示目标最长边（像素）；内存与去重按此分档。
    let maxPixelDimension: CGFloat
    /// 任务优先级（可见页 .userInitiated，预加载 .utility）。
    let priority: TaskPriority?
    /// 是否强制要求磁盘持久化（离线下载专用：绕过纯内存缓存命中，确保文件真正落盘）。
    let requireDiskPersistence: Bool
    /// 图片请求的 Cookie 分区（见 `ComicImageSourceBundle.cookieOwnerKey`）。
    let cookieOwnerKey: String?

    init(
        page: ComicPage,
        bookID: String,
        sourceID: String,
        chapterID: String,
        chapterURL: String,
        finalURL: String? = nil,
        sourceHeaders: [String: String] = [:],
        legadoSource: LegadoBookSource? = nil,
        decodePlan: ComicImageDecodePlan = .none,
        authScope: String,
        chapterRevision: String = "",
        bookURL: String? = nil,
        bookContext: [String: String] = [:],
        chapterTitle: String = "",
        maxPixelDimension: CGFloat,
        priority: TaskPriority? = nil,
        requireDiskPersistence: Bool = false,
        cookieOwnerKey: String? = nil
    ) {
        self.page = page
        self.bookID = bookID
        self.sourceID = sourceID
        self.chapterID = chapterID
        self.chapterURL = chapterURL
        self.finalURL = finalURL
        self.sourceHeaders = sourceHeaders
        self.legadoSource = legadoSource
        self.decodePlan = page.resource.isNativeUnavailablePage ? .none : decodePlan
        self.authScope = authScope
        self.chapterRevision = chapterRevision
        self.bookURL = bookURL
        self.bookContext = bookContext
        self.chapterTitle = chapterTitle
        self.maxPixelDimension = maxPixelDimension
        self.priority = priority
        self.requireDiskPersistence = requireDiskPersistence
        self.cookieOwnerKey = cookieOwnerKey
    }

    var resolvedBookContext: [String: String] {
        var dict = bookContext
        if dict["bookUrl"] == nil, let bookURL, !bookURL.isEmpty {
            dict["bookUrl"] = bookURL
        }
        if dict["bookUrl"] == nil {
            dict["bookUrl"] = chapterURL
        }
        return dict
    }

    var requestContext: ComicImageRequestContext {
        ComicImageRequestContext(
            sourceID: sourceID,
            bookID: bookID,
            chapterURL: chapterURL,
            finalURL: finalURL
        )
    }

    var cacheKey: ComicImageCacheKey {
        ComicImageCacheKey(
            sourceID: sourceID,
            bookID: bookID,
            chapterID: chapterID,
            pageIndex: page.pageIndex,
            chapterRevision: chapterRevision,
            scriptSalt: decodePlan.salt,
            authScope: authScope
        )
    }

    /// 去重稳定身份：页身份 + 尺寸档（与签名 URL 无关，签名刷新仍共享任务）。
    var stableID: String {
        let rev = chapterRevision.isEmpty ? "" : "#\(chapterRevision)"
        return "\(page.pageID)\(rev)@\(Int(maxPixelDimension))"
    }
}

/// 每源并发门（默认 3；ResponseLoader 另有按 host 上限 2，两层叠加不冲突）。
/// 等待可取消：调用方取消后不再占位，避免离线任务取消时泄漏挂起。
actor ComicImageConcurrencyGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    private var permits: Int
    private var waiters: [Waiter] = []
    /// 已发放待领取的许可（release 与取消竞态时守恒许可数，不泄漏不膨胀）。
    private var granted: Set<UUID> = []

    init(permits: Int) {
        self.permits = max(permits, 1)
    }

    func acquire() async throws {
        if permits > 0 {
            permits -= 1
            return
        }
        let id = UUID()
        // Preserve this actor's executor after the continuation suspends, including
        // in optimized builds, before accessing granted or releasing a permit.
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                waiters.append(Waiter(id: id, continuation: continuation))
            }
        }, onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }, isolation: self)
        // 被 release 唤醒 → granted；被取消唤醒 → 不在 granted。
        guard granted.remove(id) != nil else {
            throw CancellationError()
        }
        // 唤醒与取消竞态：已拿到许可但同时被取消，归还许可后再抛。
        if Task.isCancelled {
            release()
            throw CancellationError()
        }
    }

    private func cancelWaiter(id: UUID) {
        // 仍在排队才移除并唤醒；若已被 release 取走则不动（由 acquire 侧归还），
        // 避免双重 resume。
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume()
    }

    func release() {
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            granted.insert(waiter.id)
            waiter.continuation.resume()
        } else {
            permits += 1
        }
    }
}

actor ComicImagePipeline {
    /// 阶段诊断日志（真机 syslog 可见）：只记页身份/尺寸/字节数/状态，
    /// 不记 URL 全文、脚本正文、Cookie/Authorization。
    private static let stageLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "mtsk",
        category: "comic-image"
    )
    private let transport: any ComicImageTransport
    private let bytesDecoder: any ComicImageBytesDecoding
    private let diskCache: ComicImageCache
    private let memoryCache = NSCache<NSString, UIImage>()
    private var gates: [String: ComicImageConcurrencyGate] = [:]
    private let permitsPerSource: Int
    private let maxRetries: Int
    private let coordinatorKey: String
    private struct InFlightEntry {
        let generation: UUID
        let task: Task<ImageBox, Error>
    }
    /// 同键共享任务（调用方各自 await；调用方取消只影响自己，不取消共享任务）。
    /// 任务结果用 Box 承载，保证跨执行器传递的 Sendable 性。
    private var inFlight: [String: InFlightEntry] = [:]
    /// 共享任务等待者计数（按任务代次隔离）：归零且退出者已取消时取消共享任务
    /// （`Task.value` 等待不向等待者抛取消，不显式处理则取消者 permanent 等待）。
    private var inFlightWaiters: [UUID: Set<UUID>] = [:]
    private struct InFlightBytesEntry {
        let generation: UUID
        let task: Task<DataBox, Error>
    }
    /// 字节级共享任务：key 与显示尺寸无关（同页多尺寸只下载一次）。
    /// 显示解码仍按尺寸在各自 ImageBox 任务里做，内存缓存也按尺寸分档。
    private var inFlightBytes: [String: InFlightBytesEntry] = [:]
    private var inFlightBytesWaiters: [UUID: Set<UUID>] = [:]
    /// 按书跟踪内存键，供整书清理。
    private var memoryKeysByBook: [String: Set<String>] = [:]
    /// 内存键 → 页标签（book#chapter#page），供单页驱逐反查。
    private var memoryPageTags: [String: String] = [:]

    init(
        transport: any ComicImageTransport,
        bytesDecoder: any ComicImageBytesDecoding,
        diskCache: ComicImageCache,
        perSourceConcurrency: Int = 3,
        memoryCostLimit: Int = 120_000_000,
        memoryCountLimit: Int = 60,
        maxRetries: Int = 2
    ) {
        self.transport = transport
        self.bytesDecoder = bytesDecoder
        self.diskCache = diskCache
        self.permitsPerSource = perSourceConcurrency
        self.maxRetries = max(0, maxRetries)
        memoryCache.totalCostLimit = memoryCostLimit
        memoryCache.countLimit = memoryCountLimit
        let key = "ComicImagePipeline-\(UUID().uuidString)"
        self.coordinatorKey = key
        MemoryPressureCoordinator.shared.registerHandler(name: key) { [weak self] in
            guard let self else { return }
            Task { await self.clearMemoryCache() }
        }
    }

    deinit {
        MemoryPressureCoordinator.shared.unregisterHandler(name: coordinatorKey)
    }

    /// 清空内存缓存（响应内存告警）。
    func clearMemoryCache() {
        memoryCache.removeAllObjects()
        memoryPageTags.removeAll()
        memoryKeysByBook.removeAll()
    }

    /// 加载一页并返回显示用图片。取消/换书由调用方取消各自 Task；
    /// 阶段间隙检查取消，已取消不再写缓存。
    func load(_ request: ComicImageLoadRequest) async throws -> UIImage {
        let image = try await performLoad(request)
        // 离线验收（P1）：共享字节任务的首个调用方决定不了本请求的持久化
        // 语义——在线请求创建的任务可能 store 失败但仍成功返回字节。
        // 拿到图后必须再确认有效字节真在磁盘上，否则离线任务会暂标 .done。
        if request.requireDiskPersistence, !(await verifyDisk(request)) {
            Self.stageLog.debug("[comicImage] offlineVerifyFailed \(request.page.pageID, privacy: .public)")
            throw ComicImageError.diskWriteFailed
        }
        return image
    }

    private func performLoad(_ request: ComicImageLoadRequest) async throws -> UIImage {
        try Task.checkCancellation()
        // data:/file: 短路（无网络，但仍复用内存缓存，避免往返跨章预取重复 Base64 与 ImageIO 解码）。
        if let localKey = localMemoryKey(for: request) {
            if let cached = memoryCache.object(forKey: localKey) {
                Self.stageLog.debug("[comicImage] localMemoryHit \(request.page.pageID, privacy: .public) maxDim=\(Int(request.maxPixelDimension), privacy: .public)")
                return cached
            }
            if let local = loadLocalResource(request) {
                return try await finish(data: local, request: request, memoryKey: localKey)
            }
        }
        guard let built = ComicImageRequestBuilder.makeRequest(
            resource: request.page.resource,
            stableID: request.stableID,
            context: request.requestContext,
            sourceHeaders: request.sourceHeaders,
            authScope: request.authScope,
            cookieOwnerKey: request.cookieOwnerKey ?? request.legadoSource?.bookSourceUrl
        ) else {
            throw ComicImageError.invalidURL
        }
        let memoryKey = built.dedupKey as NSString
        let cacheKey = request.cacheKey
        let ext = fileExtensionHint(request.page.resource.resolvedURL)
        let pageTag = request.page.pageID
        let maxDim = Int(request.maxPixelDimension)
        if !request.requireDiskPersistence, let cached = memoryCache.object(forKey: memoryKey) {
            Self.stageLog.debug("[comicImage] memoryHit \(pageTag, privacy: .public) maxDim=\(maxDim, privacy: .public)")
            return cached
        }
        if let data = await diskCache.data(forKey: cacheKey, fileExtension: ext) {
            Self.stageLog.debug("[comicImage] diskHit \(pageTag, privacy: .public) maxDim=\(maxDim, privacy: .public) bytes=\(data.count, privacy: .public)")
            return try await finish(data: data, request: request, memoryKey: memoryKey)
        }
        Self.stageLog.debug("[comicImage] cacheMiss \(pageTag, privacy: .public) maxDim=\(maxDim, privacy: .public)")
        if let existing = inFlight[built.dedupKey] {
            if !existing.task.isCancelled {
                Self.stageLog.debug("[comicImage] inflightHit \(pageTag, privacy: .public) maxDim=\(maxDim, privacy: .public)")
                return try await loadSharing(
                    existing.task,
                    generation: existing.generation,
                    key: built.dedupKey,
                    request: request,
                    memoryKey: memoryKey
                )
            } else {
                inFlight.removeValue(forKey: built.dedupKey)
            }
        }
        // detached：CPU 开销（显示解码）不挤占管线 Actor，其余经 await 串行。
        // 门与字节任务句柄在 Actor 上下文中预取，避免 detached 闭包捕获 self。
        let transport = transport
        let bytesDecoder = bytesDecoder
        let diskCache = diskCache
        let maxRetries = request.page.resource.isNativeUnavailablePage ? 0 : maxRetries
        let gate = gate(for: request.sourceID)
        let bytesHandle = bytesTaskHandle(
            descriptor: built.descriptor,
            request: request,
            transport: transport,
            bytesDecoder: bytesDecoder,
            diskCache: diskCache,
            gate: gate,
            cacheKey: cacheKey,
            fileExtension: ext,
            maxRetries: maxRetries
        )
        let dedupKey = built.dedupKey
        let generation = UUID()
        let maxDimForDisplay = request.maxPixelDimension
        let shared = Task.detached(priority: request.priority) { [weak self] in
            Self.stageLog.debug("[comicImage] fetch \(pageTag, privacy: .public) maxDim=\(maxDim, privacy: .public)")
            do {
                guard let strongSelf = self else { throw CancellationError() }
                let data = try await strongSelf.sharedEffectiveBytes(
                    bytesHandle.task,
                    generation: bytesHandle.generation,
                    key: bytesHandle.key,
                    token: bytesHandle.waiterToken
                )
                guard let image = ComicImageDecoder.displayImage(from: data, maxPixelDimension: maxDimForDisplay) else {
                    Self.stageLog.debug("[comicImage] displayDecodeFailed bytes=\(data.count, privacy: .public) \(pageTag, privacy: .public)")
                    throw ComicImageError.decodeFailed("显示解码失败")
                }
                Self.stageLog.debug("[comicImage] displayOk w=\(Int(image.size.width), privacy: .public) h=\(Int(image.size.height), privacy: .public) \(pageTag, privacy: .public)")
                await self?.forgetInFlight(dedupKey, generation: generation)
                return ImageBox(image: image)
            } catch {
                await self?.forgetInFlight(dedupKey, generation: generation)
                throw error
            }
        }
        inFlight[dedupKey] = InFlightEntry(generation: generation, task: shared)
        return try await loadSharing(
            shared,
            generation: generation,
            key: dedupKey,
            request: request,
            memoryKey: memoryKey
        )
    }

    /// 等待共享任务并登记内存。等待者以 token 加入集合，正常/异常返回与
    /// 取消回调都经 leave 幂等移除；最后一个离开的已取消等待者负责取消共享任务
    /// （`Task.value` 的等待不向等待者抛取消，不显式处理则取消者 permanent 等待）。
    private func loadSharing(
        _ shared: Task<ImageBox, Error>,
        generation: UUID,
        key: String,
        request: ComicImageLoadRequest,
        memoryKey: NSString
    ) async throws -> UIImage {
        let token = UUID()
        joinWaiters(generation: generation, token: token)
        do {
            let image = try await withTaskCancellationHandler {
                try await cancellableSharedValue(shared)
            } onCancel: {
                Task { [weak self] in
                    await self?.waiterCancelled(key: key, generation: generation, token: token, shared: shared)
                }
            }
            leaveWaiters(generation: generation, token: token)
            rememberMemoryKey(
                memoryKey as String,
                bookID: request.bookID,
                pageTag: Self.pageTag(
                    bookID: request.bookID,
                    chapterID: request.chapterID,
                    pageIndex: request.page.pageIndex,
                    chapterRevision: request.chapterRevision
                )
            )
            memoryCache.setObject(image, forKey: memoryKey, cost: ComicImageDecoder.memoryCost(of: image))
            return image
        } catch {
            leaveWaiters(generation: generation, token: token)
            throw Self.mapError(error)
        }
    }

    /// 某等待者被取消：幂等移除；若已无等待者则取消共享任务。
    /// 仅在当前 inFlight 条目仍属于自身代次时才清理，避免取消收尾误删新任务。
    private func waiterCancelled(key: String, generation: UUID, token: UUID, shared: Task<ImageBox, Error>) {
        leaveWaiters(generation: generation, token: token)
        if inFlightWaiters[generation]?.isEmpty ?? true {
            shared.cancel()
            if inFlight[key]?.generation == generation {
                inFlight.removeValue(forKey: key)
            }
        }
    }

    private func joinWaiters(generation: UUID, token: UUID) {
        inFlightWaiters[generation, default: []].insert(token)
    }

    private func leaveWaiters(generation: UUID, token: UUID) {
        guard var set = inFlightWaiters[generation] else { return }
        set.remove(token)
        if set.isEmpty {
            inFlightWaiters.removeValue(forKey: generation)
        } else {
            inFlightWaiters[generation] = set
        }
    }

    private final class SharedWaiterContinuationGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<UIImage, Error>?
        private var isCancelled = false

        func setContinuation(_ continuation: CheckedContinuation<UIImage, Error>) {
            lock.lock()
            defer { lock.unlock() }
            if isCancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                self.continuation = continuation
            }
        }

        func cancel() {
            lock.lock()
            defer { lock.unlock() }
            isCancelled = true
            continuation?.resume(throwing: CancellationError())
            continuation = nil
        }

        func resume(returning value: UIImage) {
            lock.lock()
            defer { lock.unlock() }
            continuation?.resume(returning: value)
            continuation = nil
        }

        func resume(throwing error: Error) {
            lock.lock()
            defer { lock.unlock() }
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }

    /// 可取消地等待共享任务：使用独立 continuation + 取消处理器，
    /// 调用方取消立即抛 CancellationError，不阻塞在共享任务结束上；
    /// 共享任务在后台为其他等待者继续运行。
    private func cancellableSharedValue(_ shared: Task<ImageBox, Error>) async throws -> UIImage {
        try Task.checkCancellation()
        let gate = SharedWaiterContinuationGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.setContinuation(continuation)
                Task {
                    do {
                        let box = try await shared.value
                        gate.resume(returning: box.image)
                    } catch {
                        gate.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            gate.cancel()
        }
    }

    private func forgetInFlight(_ key: String, generation: UUID) {
        if inFlight[key]?.generation == generation {
            inFlight.removeValue(forKey: key)
        }
    }

    /// 磁盘容量裁剪（PR-6）：返回实际删除字节数。
    @discardableResult
    func pruneDisk(targetBytes: Int, protectedShards: Set<String> = []) async -> Int {
        await diskCache.prune(targetBytes: targetBytes, protectedShards: protectedShards)
    }

    /// 按默认上限裁剪磁盘缓存（启动时补跑一次）。
    @discardableResult
    func pruneDiskToBudget() async -> Int {
        await diskCache.pruneToBudget()
    }

    /// 磁盘缓存总字节数（「我的」缓存统计）。
    func diskCacheBytes() async -> Int {
        await diskCache.totalBytes()
    }

    /// 清空全部漫画图片缓存（内存 + 磁盘）。离线下载的页同样会被清掉。
    func removeAllCachedImages() async {
        memoryCache.removeAllObjects()
        memoryKeysByBook.removeAll()
        memoryPageTags.removeAll()
        await diskCache.removeAll()
    }

    /// 整书清理：内存键 + 磁盘分片目录（PR-6 离线管理复用）。
    func removeBook(sourceID: String, bookID: String) async {        if let keys = memoryKeysByBook[bookID] {
            for key in keys {
                memoryCache.removeObject(forKey: key as NSString)
                memoryPageTags.removeValue(forKey: key)
            }
            memoryKeysByBook.removeValue(forKey: bookID)
        }
        await diskCache.removeBook(sourceID: sourceID, bookID: bookID)
    }

    /// 缓存命中检查（离线完整性判定用）：内存或磁盘有有效条目即 true，不下载。
    /// 注意只查存在性；有效性由下载时校验 + verify 复检保证。
    func isCached(_ request: ComicImageLoadRequest) async -> Bool {
        let prefix = request.page.resource.resolvedURL.drop(while: \.isWhitespace).prefix(5).lowercased()
        if prefix == "data:" || prefix == "file:" {
            // 本地资源短路路径无需磁盘缓存。
            return true
        }
        guard let built = ComicImageRequestBuilder.makeRequest(
            resource: request.page.resource,
            stableID: request.stableID,
            context: request.requestContext,
            sourceHeaders: request.sourceHeaders,
            authScope: request.authScope,
            cookieOwnerKey: request.cookieOwnerKey ?? request.legadoSource?.bookSourceUrl
        ) else {
            return false
        }
        if memoryCache.object(forKey: built.dedupKey as NSString) != nil {
            return true
        }
        return await diskCache.data(
            forKey: request.cacheKey,
            fileExtension: ComicImageCache.fileExtensionHint(request.page.resource.resolvedURL)
        ) != nil
    }

    // MARK: - 内部流程

    private func gate(for sourceID: String) -> ComicImageConcurrencyGate {
        if let gate = gates[sourceID] {
            return gate
        }
        let gate = ComicImageConcurrencyGate(permits: permitsPerSource)
        gates[sourceID] = gate
        return gate
    }

    /// 字节任务句柄（Actor 上下文中获取/创建，供 detached 任务等待）。
    private struct BytesHandle {
        let key: String
        let generation: UUID
        let task: Task<DataBox, Error>
        let waiterToken: UUID
    }

    /// 获取或创建字节级共享任务。key 取自磁盘缓存 fileKey（书+章+页+版本+
    /// 脚本盐+鉴权），与显示尺寸无关：同页 @1024/@1170 只下载一次。
    private func bytesTaskHandle(
        descriptor: RequestDescriptor,
        request: ComicImageLoadRequest,
        transport: any ComicImageTransport,
        bytesDecoder: any ComicImageBytesDecoding,
        diskCache: ComicImageCache,
        gate: ComicImageConcurrencyGate,
        cacheKey: ComicImageCacheKey,
        fileExtension: String,
        maxRetries: Int
    ) -> BytesHandle {
        let key = "bytes|" + request.cacheKey.fileKey
        // Reserve ownership before handing the task to a detached display worker.
        // Otherwise an old caller can cancel these bytes before the new worker
        // reaches sharedEffectiveBytes and registers its waiter.
        let token = UUID()
        if let existing = inFlightBytes[key] {
            if !existing.task.isCancelled {
                Self.stageLog.debug("[comicImage] bytesHit \(request.page.pageID, privacy: .public)")
                joinBytesWaiters(generation: existing.generation, token: token)
                return BytesHandle(key: key, generation: existing.generation, task: existing.task, waiterToken: token)
            } else {
                inFlightBytes.removeValue(forKey: key)
            }
        }
        let generation = UUID()
        let pageTag = request.page.pageID
        let task = Task.detached(priority: request.priority) { [weak self] in
            Self.stageLog.debug("[comicImage] bytesFetch \(pageTag, privacy: .public)")
            do {
                let data = try await Self.fetchEffectiveBytes(
                    descriptor: descriptor,
                    request: request,
                    transport: transport,
                    bytesDecoder: bytesDecoder,
                    diskCache: diskCache,
                    gate: gate,
                    cacheKey: cacheKey,
                    fileExtension: fileExtension,
                    maxRetries: maxRetries
                )
                await self?.forgetInFlightBytes(key, generation: generation)
                return DataBox(data: data)
            } catch {
                await self?.forgetInFlightBytes(key, generation: generation)
                throw error
            }
        }
        inFlightBytes[key] = InFlightBytesEntry(generation: generation, task: task)
        joinBytesWaiters(generation: generation, token: token)
        return BytesHandle(key: key, generation: generation, task: task, waiterToken: token)
    }

    /// 等待字节级共享任务（等待者计数 + 可取消；语义与 loadSharing 一致）。
    private func sharedEffectiveBytes(
        _ shared: Task<DataBox, Error>,
        generation: UUID,
        key: String,
        token: UUID
    ) async throws -> Data {
        do {
            let data = try await withTaskCancellationHandler {
                try await cancellableBytesValue(shared)
            } onCancel: {
                Task { [weak self] in
                    await self?.bytesWaiterCancelled(key: key, generation: generation, token: token, shared: shared)
                }
            }
            leaveBytesWaiters(generation: generation, token: token)
            return data
        } catch {
            leaveBytesWaiters(generation: generation, token: token)
            throw Self.mapError(error)
        }
    }

    private func bytesWaiterCancelled(key: String, generation: UUID, token: UUID, shared: Task<DataBox, Error>) {
        leaveBytesWaiters(generation: generation, token: token)
        if inFlightBytesWaiters[generation]?.isEmpty ?? true {
            shared.cancel()
            if inFlightBytes[key]?.generation == generation {
                inFlightBytes.removeValue(forKey: key)
            }
        }
    }

    private func joinBytesWaiters(generation: UUID, token: UUID) {
        inFlightBytesWaiters[generation, default: []].insert(token)
    }

    private func leaveBytesWaiters(generation: UUID, token: UUID) {
        guard var set = inFlightBytesWaiters[generation] else { return }
        set.remove(token)
        if set.isEmpty {
            inFlightBytesWaiters.removeValue(forKey: generation)
        } else {
            inFlightBytesWaiters[generation] = set
        }
    }

    private final class BytesWaiterGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Data, Error>?
        private var isCancelled = false

        func setContinuation(_ continuation: CheckedContinuation<Data, Error>) {
            lock.lock()
            defer { lock.unlock() }
            if isCancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                self.continuation = continuation
            }
        }

        func cancel() {
            lock.lock()
            defer { lock.unlock() }
            isCancelled = true
            continuation?.resume(throwing: CancellationError())
            continuation = nil
        }

        func resume(returning value: Data) {
            lock.lock()
            defer { lock.unlock() }
            continuation?.resume(returning: value)
            continuation = nil
        }

        func resume(throwing error: Error) {
            lock.lock()
            defer { lock.unlock() }
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }

    private func cancellableBytesValue(_ shared: Task<DataBox, Error>) async throws -> Data {
        try Task.checkCancellation()
        let gate = BytesWaiterGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.setContinuation(continuation)
                Task {
                    do {
                        let box = try await shared.value
                        gate.resume(returning: box.data)
                    } catch {
                        gate.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            gate.cancel()
        }
    }

    private func forgetInFlightBytes(_ key: String, generation: UUID) {
        if inFlightBytes[key]?.generation == generation {
            inFlightBytes.removeValue(forKey: key)
        }
    }

    /// 下载 + imageDecode + 校验 + 落盘，返回有效字节（显示解码由各尺寸等待者独立做）。
    private static func fetchEffectiveBytes(
        descriptor: RequestDescriptor,
        request: ComicImageLoadRequest,
        transport: any ComicImageTransport,
        bytesDecoder: any ComicImageBytesDecoding,
        diskCache: ComicImageCache,
        gate: ComicImageConcurrencyGate,
        cacheKey: ComicImageCacheKey,
        fileExtension: String,
        maxRetries: Int
    ) async throws -> Data {
        Self.stageLog.debug("[comicImage] gateWait \(request.page.pageID, privacy: .public)")
        try await gate.acquire()
        Self.stageLog.debug("[comicImage] gateAcquired \(request.page.pageID, privacy: .public)")
        defer { Task { await gate.release() } }
        do {
            try Task.checkCancellation()
            Self.stageLog.debug("[comicImage] fetchStart \(request.page.pageID, privacy: .public)")
            let response: LoadedResponse
            do {
                response = try await fetchWithRetry(
                    descriptor: descriptor,
                    transport: transport,
                    maxRetries: maxRetries
                )
            } catch {
                Self.stageLog.debug("[comicImage] fetchFailed \(String(describing: error), privacy: .public) \(request.page.pageID, privacy: .public)")
                throw error
            }
            let pageTag = request.page.pageID
            let contentType = response.headers.first(where: { $0.key.lowercased() == "content-type" })?.value ?? "-"
            Self.stageLog.debug("[comicImage] http status=\(response.statusCode ?? -1, privacy: .public) bytes=\(response.rawData.count, privacy: .public) ct=\(contentType, privacy: .public) \(pageTag, privacy: .public)")
            try Task.checkCancellation()
            let decodePlan = request.decodePlan
            let decoded: Data?
            if let nativeDecoder = decodePlan.nativeDecoder {
                // 原生解码器（如 jm-scramble）在字节层还原；不进 JS 沙箱。
                decoded = nativeDecoder.decode(response.rawData, imageURL: request.page.resource.resolvedURL)
            } else {
                decoded = await bytesDecoder.decode(
                    data: response.rawData,
                    script: decodePlan.script,
                    source: request.legadoSource,
                    src: request.page.resource.resolvedURL,
                    book: request.resolvedBookContext,
                    chapter: ["url": request.chapterURL, "title": request.chapterTitle],
                    baseURL: request.finalURL ?? request.chapterURL
                )
            }
            Self.stageLog.debug("[comicImage] decode plan=\(decodePlan.logLabel, privacy: .public) in=\(response.rawData.count, privacy: .public) out=\(decoded?.count ?? -1, privacy: .public) \(pageTag, privacy: .public)")
            guard let effective = decoded, !effective.isEmpty else {
                throw ComicImageError.decodeFailed("imageDecode 无输出")
            }
            guard ComicImageDecoder.isValidImageData(effective) else {
                Self.stageLog.debug("[comicImage] invalidData bytes=\(effective.count, privacy: .public) \(pageTag, privacy: .public)")
                throw ComicImageError.invalidData
            }
            try Task.checkCancellation()
            let stored = await diskCache.store(effective, forKey: cacheKey, fileExtension: fileExtension)
            Self.stageLog.debug("[comicImage] diskStore ok=\(stored ? "yes" : "no", privacy: .public) bytes=\(effective.count, privacy: .public) \(pageTag, privacy: .public)")
            // 离线下载要求真落盘：写失败必须失败（否则任务内标 .done 但磁盘缺页）；
            // 在线阅读允许 store=false 继续显示。
            if request.requireDiskPersistence && !stored {
                throw ComicImageError.diskWriteFailed
            }
            return effective
        } catch {
            throw mapError(error)
        }
    }

    /// 内存/磁盘命中后的收尾：单次解析显示解码 + 内存登记（调用方取消则直接抛，不写缓存）。
    private func finish(
        data: Data,
        request: ComicImageLoadRequest,
        memoryKey: NSString?
    ) async throws -> UIImage {
        try Task.checkCancellation()
        let image: UIImage
        switch ComicImageDecoder.decodeDisplayImage(from: data, maxPixelDimension: request.maxPixelDimension) {
        case .valid(let decoded):
            image = decoded
        case .invalidData:
            Self.stageLog.debug("[comicImage] cachedInvalidData bytes=\(data.count, privacy: .public) \(request.page.pageID, privacy: .public)")
            throw ComicImageError.invalidData
        case .decodeFailed:
            Self.stageLog.debug("[comicImage] cachedDisplayFailed bytes=\(data.count, privacy: .public) \(request.page.pageID, privacy: .public)")
            throw ComicImageError.decodeFailed("显示解码失败")
        }
        if let memoryKey {
            rememberMemoryKey(
                memoryKey as String,
                bookID: request.bookID,
                pageTag: Self.pageTag(
                    bookID: request.bookID,
                    chapterID: request.chapterID,
                    pageIndex: request.page.pageIndex,
                    chapterRevision: request.chapterRevision
                )
            )
            memoryCache.setObject(image, forKey: memoryKey, cost: ComicImageDecoder.memoryCost(of: image))
        }
        return image
    }

    /// 本地资源的轻量内存键：优先用 O(1) 的 chapterRevision，避免对内联 Base64 整串扫描或重复 lowercase。
    private func localMemoryKey(for request: ComicImageLoadRequest) -> NSString? {
        let raw = request.page.resource.resolvedURL
        let trimmed = raw.drop(while: \.isWhitespace)
        let prefix = trimmed.prefix(5).lowercased()
        guard prefix == "data:" || prefix == "file:" else { return nil }
        if !request.chapterRevision.isEmpty {
            return "local|\(request.bookID)|\(request.authScope)|\(request.stableID)" as NSString
        }
        let urlString = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = ComicImageCacheKey.hex(urlString)
        return "local|\(request.bookID)|\(request.authScope)|\(request.stableID)|\(digest)" as NSString
    }

    /// data:/file: 本地资源短路。
    private func loadLocalResource(_ request: ComicImageLoadRequest) -> Data? {
        let raw = request.page.resource.resolvedURL
        let trimmed = raw.drop(while: \.isWhitespace)
        let prefix = trimmed.prefix(5).lowercased()
        if prefix == "data:" {
            guard let comma = trimmed.firstIndex(of: ",") else { return nil }
            let header = trimmed[..<comma]
            let payload = trimmed[trimmed.index(after: comma)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if header.contains(";base64") {
                return Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
            }
            return payload.removingPercentEncoding?.data(using: .utf8)
        }
        if prefix == "file:" {
            let urlString = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: urlString) else { return nil }
            return try? Data(contentsOf: url)
        }
        return nil
    }

    private func rememberMemoryKey(_ key: String, bookID: String, pageTag: String) {
        memoryKeysByBook[bookID, default: []].insert(key)
        memoryPageTags[key] = pageTag
    }

    private static func pageTag(bookID: String, chapterID: String, pageIndex: Int, chapterRevision: String = "") -> String {
        if chapterRevision.isEmpty {
            return "\(bookID)#\(chapterID)#\(pageIndex)"
        } else {
            return "\(bookID)#\(chapterID)#\(pageIndex)#\(chapterRevision)"
        }
    }

    /// 单页驱逐（失败重试用）：清该页全尺寸内存条目 + 磁盘条目。
    /// 不碰同书其他页；调用方随后按用户优先级重载。
    func evict(
        bookID: String,
        sourceID: String,
        chapterID: String,
        pageIndex: Int,
        chapterRevision: String = "",
        scriptSalt: String,
        authScope: String
    ) async {
        let baseTag = "\(bookID)#\(chapterID)#\(pageIndex)"
        let targetTag = chapterRevision.isEmpty ? baseTag : "\(baseTag)#\(chapterRevision)"
        let keys = memoryPageTags.filter { pair in
            if chapterRevision.isEmpty {
                return pair.value == baseTag || pair.value.hasPrefix("\(baseTag)#")
            } else {
                return pair.value == targetTag || pair.value == baseTag
            }
        }.map(\.key)
        for key in keys {
            memoryCache.removeObject(forKey: key as NSString)
            memoryPageTags.removeValue(forKey: key)
        }
        if var set = memoryKeysByBook[bookID] {
            set.subtract(keys)
            memoryKeysByBook[bookID] = set
        }
        await diskCache.removeAllExtensions(
            key: ComicImageCacheKey(
                sourceID: sourceID,
                bookID: bookID,
                chapterID: chapterID,
                pageIndex: pageIndex,
                chapterRevision: chapterRevision,
                scriptSalt: scriptSalt,
                authScope: authScope
            )
        )
    }

    /// 有限重试：传输错误与 5xx 重试；401/403 鉴权失败与 404 直接上抛
    /// （前者走登录恢复，后者刷新章节；两者都不盲重试）。
    private static func fetchWithRetry(
        descriptor: RequestDescriptor,
        transport: any ComicImageTransport,
        maxRetries: Int
    ) async throws -> LoadedResponse {
        var lastError: Error = ComicImageError.network("unknown")
        for attempt in 0...maxRetries {
            try Task.checkCancellation()
            do {
                let response = try await transport.fetch(descriptor)
                if let code = response.statusCode {
                    if code == 401 || code == 403 {
                        throw ComicImageError.auth(statusCode: code)
                    }
                    if code == 404 {
                        throw ComicImageError.notFound
                    }
                    if !(200...299).contains(code) {
                        throw ComicImageError.network("HTTP \(code)")
                    }
                }
                return response
            } catch is CancellationError {
                throw ComicImageError.cancelled
            } catch let imageError as ComicImageError {
                if imageError == .cancelled { throw imageError }
                // auth/notFound 永不重试；其他图片错误按次数重试。
                switch imageError {
                case .auth, .notFound:
                    throw imageError
                default:
                    lastError = imageError
                    if attempt == maxRetries { throw imageError }
                }
            } catch {
                lastError = ComicImageError.network(error.localizedDescription)
                if attempt == maxRetries { throw lastError }
            }
            let backoff = UInt64(200_000_000 * (attempt + 1))
            try? await Task.sleep(nanoseconds: backoff)
        }
        throw lastError
    }

    private static func mapError(_ error: Error) -> Error {
        if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
            return ComicImageError.cancelled
        }
        return error
    }

    private func fileExtensionHint(_ urlString: String) -> String {
        URL(string: urlString)?.pathExtension ?? ""
    }

    /// 磁盘条目有效性复检（离线完整性判定用）：存在且为可识别图片格式，按需通过 ImageIO 检查，无需整文件读入内存。
    func verifyDisk(_ request: ComicImageLoadRequest) async -> Bool {
        if loadLocalResource(request) != nil {
            return true
        }
        let ext = ComicImageCache.fileExtensionHint(request.page.resource.resolvedURL)
        return await diskCache.verifyImageFile(forKey: request.cacheKey, fileExtension: ext)
    }
}

extension ComicImageLoadRequest {
    /// 统一请求构造（会话加载/离线下载共用，字段语义一致）。
    static func make(
        page: ComicPage,
        manifest: ComicChapterManifest,
        bundle: ComicImageSourceBundle,
        maxPixelDimension: CGFloat,
        priority: TaskPriority?,
        requireDiskPersistence: Bool = false
    ) -> ComicImageLoadRequest {
        ComicImageLoadRequest(
            page: page,
            bookID: manifest.bookID,
            sourceID: manifest.sourceID,
            chapterID: manifest.chapterID,
            chapterURL: manifest.chapterURL,
            finalURL: manifest.finalURL,
            sourceHeaders: bundle.sourceHeaders,
            legadoSource: bundle.legadoSource,
            decodePlan: manifest.decodePlan,
            authScope: bundle.authScope,
            chapterRevision: manifest.revision,
            bookURL: bundle.bookURL,
            bookContext: bundle.bookContext,
            chapterTitle: manifest.title,
            maxPixelDimension: maxPixelDimension,
            priority: priority,
            requireDiskPersistence: requireDiskPersistence,
            cookieOwnerKey: bundle.cookieOwnerKey
        )
    }
}
