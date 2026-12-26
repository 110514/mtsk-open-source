//
//  ComicReaderViewModel.swift
//  mtsk
//
//  PR-4：漫画阅读会话。以参考 ReadManga.kt 三章节缓冲（上/当/下）为基础，滚动允许多留一章防止交界抖动，
//  但进度与图片位置显式建模（ReadPageModel 语义：章节序号/总数 + 页序号/总数 + 页内浮点）。
//  只负责阅读态与位置上报；持久化归 PR-5，UI 归容器/页面。
//

import Combine
import Foundation
import UIKit

/// 漫画阅读模式（首版：连续纵向滚动 + 单页左右翻页）。
enum ComicReadingMode: String, Sendable, CaseIterable {
    case scroll
    case page
}

extension ComicPage {
    func measuredRowHeight(imageSize: CGSize, contentWidth: CGFloat, nativeSource: Bool = false) -> CGFloat {
        let height = contentWidth * imageSize.height / imageSize.width
        guard nativeSource || resource.isNativeUnavailablePage else { return max(height, 44) }
        // The native reader divides the display bitmap height by two even when an
        // image already has the requested width and consequently retains its 1× raster.
        if imageSize.width == floor(contentWidth) {
            return max(floor(imageSize.height / 2), 1)
        }
        return max(floor(height), 1)
    }
}

/// 章节目录描述（调用方由 ChapterItem 转换）。
struct ComicChapterDescriptor: Sendable, Equatable {
    let index: Int
    let id: String
    let url: String
    let title: String
    let bookURL: String?
    let tocURL: String?
    let ruleVariables: [String: String]

    init(
        index: Int,
        id: String,
        url: String,
        title: String,
        bookURL: String? = nil,
        tocURL: String? = nil,
        ruleVariables: [String: String] = [:]
    ) {
        self.index = index
        self.id = id
        self.url = url
        self.title = title
        self.bookURL = bookURL
        self.tocURL = tocURL
        self.ruleVariables = ruleVariables
    }
}

extension ComicChapterDescriptor {
    /// 通用章节条目 → 漫画章节描述；`bookURL` / `tocURL` 为条目缺省时的回退地址。
    init(chapter: ChapterItem, bookURL: String?, tocURL: String?) {
        self.init(
            index: chapter.index,
            id: chapter.id,
            url: chapter.url,
            title: chapter.title,
            bookURL: chapter.bookUrl ?? bookURL,
            tocURL: chapter.baseUrl ?? chapter.detailUrl ?? tocURL,
            ruleVariables: chapter.ruleVariables
        )
    }

    /// 漫画章节描述 → 通用章节条目（复用 CatalogPageView 的目录页）。
    func chapterItem(sourceID: String, fallbackBookURL: String?) -> ChapterItem {
        ChapterItem(
            sourceID: sourceID,
            title: title,
            url: url,
            baseUrl: tocURL,
            detailUrl: tocURL,
            bookUrl: bookURL ?? fallbackBookURL,
            index: index,
            ruleVariables: ruleVariables
        )
    }
}

/// 图片源包：构造管线请求所需的书源侧信息。
/// legadoSource 为空表示非 Legado 系书源：跳过脚本解码（按原文直接加载）。
struct ComicImageSourceBundle: Sendable {
    let sourceHeaders: [String: String]
    let legadoSource: LegadoBookSource?
    let usesNativeXBS: Bool
    let authScope: String
    let bookURL: String?
    let bookContext: [String: String]
    /// 图片请求用的 Cookie 分区；为空时用 `legadoSource.bookSourceUrl`（香色源没有 Legado 源，分区键另算）。
    let cookieOwnerKey: String?

    init(
        sourceHeaders: [String: String],
        legadoSource: LegadoBookSource?,
        authScope: String,
        bookURL: String? = nil,
        bookContext: [String: String] = [:],
        cookieOwnerKey: String? = nil,
        usesNativeXBS: Bool = false
    ) {
        self.sourceHeaders = sourceHeaders
        self.legadoSource = legadoSource
        self.usesNativeXBS = usesNativeXBS
        self.authScope = authScope
        self.bookURL = bookURL
        self.bookContext = bookContext
        self.cookieOwnerKey = cookieOwnerKey
    }
}

struct ComicNavigationTarget: Equatable, Sendable {
    let chapterIndex: Int
    let pageIndex: Int
    let progressInPage: Float

    init(chapterIndex: Int, pageIndex: Int, progressInPage: Float = 0.0) {
        self.chapterIndex = chapterIndex
        self.pageIndex = pageIndex
        self.progressInPage = progressInPage
    }
}

enum ComicChapterLoadState: Equatable {
    case notRequested, loading, failed, ready
}

struct ComicChapterInterruption {
    enum Cause: Equatable {
        case connection(URLError.Code)
        case serverWait(until: TimeInterval)
    }

    let firstFailure: TimeInterval
    let requestStarted: TimeInterval
    let requestFailed: TimeInterval
    let cause: Cause
}

@MainActor
final class ComicReaderViewModel: ObservableObject {
    typealias ChapterProvider = (Int) async throws -> (manifest: ComicChapterManifest, source: ComicImageSourceBundle)

    @Published private(set) var currentChapterIndex: Int = 0
    @Published private(set) var currentPageIndex: Int = 0
    /// 页内比例仅用于位置恢复与落盘，不驱动 SwiftUI 视图；不标 @Published 避免滚动期间每 0.12s 重算阅读页。
    private(set) var progressInPage: Float = 0
    @Published private(set) var isLoadingChapter = false
    @Published private(set) var chapterErrorMessage: String?
    @Published private(set) var accessFailure: SourceAccessFailure?
    @Published var mode: ComicReadingMode = .scroll
    @Published private(set) var bufferRevision: Int = 0
    @Published var programmaticNavigationTarget: ComicNavigationTarget?

    var onProgressUpdate: ((ComicReaderLocator) -> Void)?

    private let chapters: [ComicChapterDescriptor]
    private let provider: ChapterProvider
    private let imagePipeline: ComicImagePipeline
    private let settings: ComicReaderSettings
    private let logger: AppLogger?
    /// 目录顺序的章节 index（卷已过滤，序号可能不连续；上下章按此顺序走）。
    private let orderedIndices: [Int]

    /// 章节缓冲（key 为 chapterIndex）；滚动窗口最多四章，另保留尚在显示/导航中的章节。
    private var manifests: [Int: ComicChapterManifest] = [:]
    private var sources: [Int: ComicImageSourceBundle] = [:]
    /// 在途加载任务：并发 ensure 同一章节时共享等待，不重复解析（预取与导航竞态收敛）。
    private var loadingTasks: [Int: (id: UUID, task: Task<Void, Never>)] = [:]
    // Pruning runs during bridge updates; publish only asynchronous load changes.
    private var chapterLoadStates: [Int: ComicChapterLoadState] = [:]
    private var interruptedChapters: [Int: ComicChapterInterruption] = [:]
    private var automaticOnlyLoads: [Int: UUID] = [:]
    /// 取消只结束当前调用者的等待；共享的 provider 请求仍由 loadingTasks 持有。
    private let chapterLoadWaiters = SharedAsyncRequestStore<Void>()
    /// 加载完成前仍显示旧章；缓存裁剪必须额外保留最新导航的目标章。
    private var pendingNavigation: (id: UUID, chapterIndex: Int)?
    /// 已测量的页显示尺寸（pageID → size），滚动容器据此定行高。
    private var measuredSizes: [String: CGSize] = [:]
    private var nextChapterImageTask: (chapter: Int, id: UUID, task: Task<Void, Never>)?

    deinit { nextChapterImageTask?.task.cancel() }
    /// 滚动引擎尚在显示的章节；手势结束裁剪窗口后释放，避免回滑时重请求。
    private var retainedScrollChapters: Set<Int> = []
    /// 目录位置范围（不是章节编号）。保留一次反向跨章所需的邻章，避免交界处反复裁剪。
    private var scrollBufferRange: Range<Int>?
    private var actualReadingGate = ActualReadingSessionGate()

    var hasConfirmedActualReading: Bool { actualReadingGate.hasConfirmedActualReading }
    var canRecordActualReadingProgressSave: Bool {
        actualReadingGate.canRecordProgressSave(source: .actualReading)
    }

    func activateActualReadingSessionIfNeeded() {
        guard !actualReadingGate.isActive else { return }
        actualReadingGate.reset(active: true)
    }

    func invalidateActualReadingSession() {
        actualReadingGate.invalidate()
    }

    /// 仅当当前可见目标页已真实显示非空漫画图片时确认「实际阅读」并立即记录。
    @discardableResult
    func confirmDisplayedImage(chapterIndex: Int, pageIndex: Int, eventTime: Date = Date()) -> Bool {
        guard chapterIndex == currentChapterIndex,
              pageIndex == currentPageIndex,
              let manifest = manifests[chapterIndex] else { return false }
        let wasConfirmed = actualReadingGate.hasConfirmedActualReading
        guard let confirmedTime = actualReadingGate.confirmActualReading(
            trigger: .comicImageDisplayed,
            eventTime: eventTime
        ) else { return false }
        LastActualReadingStore.shared.record(
            bookID: manifest.bookID,
            sourceID: manifest.sourceID,
            mediaKind: "comic",
            isLocal: false,
            lastReadAt: confirmedTime,
            source: .actualReading
        )
        if !wasConfirmed {
            publishProgress()
        }
        return true
    }

    init(
        chapters: [ComicChapterDescriptor],
        startIndex: Int,
        provider: @escaping ChapterProvider,
        imagePipeline: ComicImagePipeline,
        settings: ComicReaderSettings,
        logger: AppLogger? = nil,
        onProgressUpdate: ((ComicReaderLocator) -> Void)? = nil
    ) {
        self.chapters = chapters
        self.orderedIndices = chapters.map(\.index).sorted()
        self.currentChapterIndex = startIndex
        self.provider = provider
        self.imagePipeline = imagePipeline
        self.settings = settings
        self.logger = logger
        self.onProgressUpdate = onProgressUpdate
    }

    /// 图片加载失败上报。管线只抛错，失败原因必须在日志里可查 ——
    /// 真机「图片无法加载」的排查此前完全无从下手（只有请求、没有结果）。
    func reportImageLoadFailure(chapterIndex: Int, page: ComicPage, error: Error) {
        let reason = (error as? ComicImageError)?.shortDescription ?? error.localizedDescription
        logger?.log(
            "[ComicImage] failed ch=\(chapterIndex) page=\(page.pageIndex + 1) url=\(page.resource.resolvedURL) reason=\(reason)",
            category: .reader,
            level: .error
        )
    }

    var currentManifest: ComicChapterManifest? { manifests[currentChapterIndex] }
    var usesNativeXBS: Bool { sources[currentChapterIndex]?.usesNativeXBS == true }
    var chapterCount: Int { chapters.count }

    /// 当前章在**目录里的逻辑位置**。章节序号可能因卷过滤而不连续（如 [1, 3, 5]），
    /// 百分比、首末章判断都必须走这里，不能拿序号当数组下标。
    var chapterPosition: Int? { orderedIndices.firstIndex(of: currentChapterIndex) }

    /// 指定章节是不是目录里的最后一章。
    func isLastChapter(_ chapterIndex: Int) -> Bool { orderedIndices.last == chapterIndex }

    /// 全书百分比（按目录逻辑位置计；序号不连续时按序号算会超过 100%）。
    var chapterProgressPercent: Int {
        guard let position = chapterPosition, !orderedIndices.isEmpty else { return 0 }
        return Int(Double(position + 1) / Double(orderedIndices.count) * 100)
    }

    /// 缓冲中的章节清单（容器装配行/页表用；未加载返回 nil）。
    func manifest(chapterIndex: Int) -> ComicChapterManifest? {
        manifests[chapterIndex]
    }

    func chapterLoadState(at index: Int) -> ComicChapterLoadState {
        manifests[index] != nil ? .ready : (chapterLoadStates[index] ?? .notRequested)
    }

    func canRecoverInterruptedChapter(_ index: Int) -> Bool {
        interruption(at: index) != nil
    }

    func interruption(at index: Int) -> ComicChapterInterruption? {
        guard usesNativeXBS, chapterLoadState(at: index) == .failed else { return nil }
        return interruptedChapters[index]
    }

    func recoverInterruptedChapter(_ index: Int) async {
        guard !Task.isCancelled, canRecoverInterruptedChapter(index) else { return }
        await ensureChapter(index, automaticRecovery: true)
    }

    func pageCount(chapterIndex: Int) -> Int? {
        manifests[chapterIndex]?.pages.count
    }

    func descriptor(at index: Int) -> ComicChapterDescriptor? {
        chapters.first(where: { $0.index == index })
    }

    /// 首屏加载：当前章节 + 按设置预取相邻章节。
    @discardableResult
    func loadInitial(startPage: Int = 0, startProgress: Float = 0.0) async -> Bool {
        await moveToChapter(currentChapterIndex, page: startPage, progressInPage: startProgress)
    }

    /// 跳章（目录/上一章/下一章）：保证目标在缓冲内，越界返回 false。
    @discardableResult
    func moveToChapter(_ index: Int, page: Int = 0, progressInPage: Float = 0.0) async -> Bool {
        guard descriptor(at: index) != nil, !Task.isCancelled else { return false }
        let requestID = UUID()
        pendingNavigation = (requestID, index)
        isLoadingChapter = true
        chapterErrorMessage = nil
        accessFailure = nil
        logger?.log("[ComicNavigation] start id=\(requestID) from=\(currentChapterIndex) to=\(index)",
                    category: .reader, storeInMemory: false)
        defer {
            if pendingNavigation?.id == requestID {
                pendingNavigation = nil
                isLoadingChapter = false
                if Task.isCancelled {
                    chapterErrorMessage = nil
                    accessFailure = nil
                }
                pruneBuffer(around: currentChapterIndex)
            }
        }
        await ensureChapter(index)
        // 先发请求可能最后返回，不能覆盖用户更新的选择或已取消的目录操作。
        guard pendingNavigation?.id == requestID, !Task.isCancelled else { return false }
        guard manifests[index] != nil else {
            chapterErrorMessage = chapterErrorMessage ?? "章节暂时无法打开，请重试。"
            logger?.log("[ComicNavigation] failed id=\(requestID) target=\(index)",
                        category: .reader, level: .error, storeInMemory: false)
            return false
        }
        updateScrollBuffer(around: index, reset: true)
        currentChapterIndex = index
        let restoredPage = page
        currentPageIndex = min(max(page, 0), max((manifests[index]?.pages.count ?? 1) - 1, 0))
        // 与 loadInitial 同一条规则：页码被钳制即换了图，页内比例归零。
        self.progressInPage = currentPageIndex == restoredPage
            ? max(0, min(1, progressInPage))
            : 0
        programmaticNavigationTarget = ComicNavigationTarget(
            chapterIndex: currentChapterIndex,
            pageIndex: currentPageIndex,
            progressInPage: self.progressInPage
        )
        publishProgress()
        prefetchAdjacent()
        logger?.log("[ComicNavigation] success id=\(requestID) chapter=\(index) page=\(currentPageIndex)",
                    category: .reader, storeInMemory: false)
        return true
    }

    @discardableResult
    func retryCurrentChapter() async -> Bool {
        accessFailure = nil
        chapterErrorMessage = nil
        if chapterLoadStates[currentChapterIndex] == .failed {
            chapterLoadStates[currentChapterIndex] = .notRequested
        }
        return await moveToChapter(
            currentChapterIndex,
            page: currentPageIndex,
            progressInPage: progressInPage
        )
    }

    @discardableResult
    func nextChapter() async -> Bool {
        guard let position = orderedIndices.firstIndex(of: currentChapterIndex),
              position + 1 < orderedIndices.count else {
            return false
        }
        return await moveToChapter(orderedIndices[position + 1])
    }

    /// 上一章：落到目标章节末页（与参考 gotoRecord 语义一致）。
    @discardableResult
    func previousChapter() async -> Bool {
        guard let position = orderedIndices.firstIndex(of: currentChapterIndex),
              position > 0 else {
            return false
        }
        let target = orderedIndices[position - 1]
        // 页数在导航加载完成后才确定，由 moveToChapter 钳制到真实末页。
        return await moveToChapter(target, page: Int.max)
    }

    /// 目录顺序的相邻章节 index 窗口（前一章、当前章、后一章）
    func windowIndices(around chapterIndex: Int) -> [Int] {
        guard let pos = orderedIndices.firstIndex(of: chapterIndex) else {
            return [chapterIndex]
        }
        var result: [Int] = []
        if pos > 0 {
            result.append(orderedIndices[pos - 1])
        }
        result.append(orderedIndices[pos])
        if pos + 1 < orderedIndices.count {
            result.append(orderedIndices[pos + 1])
        }
        return result
    }

    /// 连续滚动保留三至四章。当前章在已覆盖范围内往返时，行表和坐标系保持稳定。
    func scrollWindowIndices(around chapterIndex: Int) -> [Int] {
        guard let required = defaultScrollBufferRange(around: chapterIndex) else { return [chapterIndex] }
        let range = chapterIndex == currentChapterIndex ? (scrollBufferRange ?? required) : required
        return Array(orderedIndices[range])
    }

    /// 桥接层判定「窗口内容是否需要重建」的签名：清单修订 / 页数或加载态变化时改变。
    func windowContentSignature(_ indices: [Int], tracksLoadState: Bool) -> String {
        indices.map { index in
            if let manifest = manifests[index] {
                return "\(index):\(manifest.revision):\(manifest.pages.count)"
            }
            return tracksLoadState ? "\(index):\(chapterLoadState(at: index))" : "\(index):none"
        }.joined(separator: "|")
    }

    /// 窗口内已就绪章节的线性页表（单页引擎装配用）。
    func bufferedPages(in indices: [Int]) -> [(chapterIndex: Int, page: ComicPage)] {
        var pages: [(chapterIndex: Int, page: ComicPage)] = []
        for index in indices {
            guard let manifest = manifests[index] else { continue }
            pages += manifest.pages.map { (index, $0) }
        }
        return pages
    }

    private func defaultScrollBufferRange(around chapterIndex: Int) -> Range<Int>? {
        guard let position = orderedIndices.firstIndex(of: chapterIndex) else { return nil }
        let end = min(orderedIndices.count, max(0, position - 1) + 3)
        let start = max(0, end - 3)
        return start..<end
    }

    private func updateScrollBuffer(around chapterIndex: Int, reset: Bool = false) {
        guard let required = defaultScrollBufferRange(around: chapterIndex) else { return }
        guard !reset, let previous = scrollBufferRange else {
            scrollBufferRange = required
            return
        }
        if required.lowerBound >= previous.lowerBound, required.upperBound <= previous.upperBound { return }
        let combined = min(previous.lowerBound, required.lowerBound)..<max(previous.upperBound, required.upperBound)
        if combined.count <= 4 {
            scrollBufferRange = combined
        } else if required.upperBound > previous.upperBound {
            scrollBufferRange = max(0, required.upperBound - 4)..<required.upperBound
        } else {
            scrollBufferRange = required.lowerBound..<min(orderedIndices.count, required.lowerBound + 4)
        }
    }

    /// Loading a scroll boundary never changes the reading position or skips a chapter.
    func loadScrollChapter(_ index: Int) async {
        guard descriptor(at: index) != nil else { return }
        await ensureChapter(index)
    }

    func retainScrollChapters(_ indices: Set<Int>) {
        retainedScrollChapters = indices
        pruneBuffer(around: currentChapterIndex)
    }

    /// 容器上报可见位置（滚动/翻页回调）。
    func reportVisiblePosition(chapterIndex: Int, pageIndex: Int, progressInPage: Float) {
        guard let manifest = manifests[chapterIndex] else { return }
        // 只有真正进入新章节内容区才推进章节（预加载不算进度，见 PR-4 交互）。
        if chapterIndex != currentChapterIndex {
            updateScrollBuffer(around: chapterIndex, reset: mode != .scroll)
            currentChapterIndex = chapterIndex
            prefetchAdjacent()
        }
        let visiblePage = min(max(pageIndex, 0), max(manifest.pages.count - 1, 0))
        if currentPageIndex != visiblePage { currentPageIndex = visiblePage }
        let visibleProgress = min(max(progressInPage, 0), 1)
        if self.progressInPage != visibleProgress { self.progressInPage = visibleProgress }
        publishProgress()
    }

    /// 单页图片加载（cell 按稳定页身份绑定，异步结果核对后显示）。
    func loadImage(
        chapterIndex: Int,
        page: ComicPage,
        maxPixelDimension: CGFloat,
        priority: TaskPriority? = nil
    ) async throws -> (image: UIImage, pageID: String) {
        guard let manifest = manifests[chapterIndex],
              let source = sources[chapterIndex] else {
            throw ComicImageError.chapterNotLoaded
        }
        let request = ComicImageLoadRequest.make(
            page: page,
            manifest: manifest,
            bundle: source,
            maxPixelDimension: maxPixelDimension,
            priority: priority
        )
        let image = try await imagePipeline.load(request)
        return (image, page.pageID)
    }

    /// 下一章图片预取（可见屏优先由容器 prefetch 行覆盖，此处补下一章前几页）。
    func prefetchNextChapterImages(count: Int = 3) {
        guard settings.prefetchingEnabled, count > 0,
              let position = orderedIndices.firstIndex(of: currentChapterIndex),
              position + 1 < orderedIndices.count else {
            cancelImagePrefetch()
            return
        }
        let next = orderedIndices[position + 1]
        guard nextChapterImageTask?.chapter != next else { return }
        cancelImagePrefetch()
        let id = UUID()
        let pipeline = imagePipeline
        let maxDimension = max(WindowMetrics.current.width * UIScreen.main.scale, 1024)
        let task = Task { [weak self] in
            defer {
                if self?.nextChapterImageTask?.id == id { self?.nextChapterImageTask = nil }
            }
            await self?.ensureChapter(next)
            guard !Task.isCancelled, let manifest = self?.manifest(chapterIndex: next),
                  let source = self?.sourceBundle(chapterIndex: next) else { return }
            for page in manifest.pages.prefix(count) {
                guard !Task.isCancelled else { return }
                _ = try? await pipeline.load(ComicImageLoadRequest.make(
                    page: page, manifest: manifest, bundle: source,
                    maxPixelDimension: maxDimension, priority: .utility
                ))
            }
        }
        nextChapterImageTask = (next, id, task)
    }

    func cancelImagePrefetch() {
        nextChapterImageTask?.task.cancel()
        nextChapterImageTask = nil
    }

    /// 测试/外部装配用：取缓冲章节的图片源包。
    func sourceBundle(chapterIndex: Int) -> ComicImageSourceBundle? {
        sources[chapterIndex]
    }

    /// 失败页重试：先驱逐该页缓存再按用户优先级重载。
    func retryPage(chapterIndex: Int, page: ComicPage, maxPixelDimension: CGFloat) async throws -> (image: UIImage, pageID: String) {
        guard let manifest = manifests[chapterIndex],
              let source = sources[chapterIndex] else {
            throw ComicImageError.chapterNotLoaded
        }
        await imagePipeline.evict(
            bookID: manifest.bookID,
            sourceID: manifest.sourceID,
            chapterID: manifest.chapterID,
            pageIndex: page.pageIndex,
            chapterRevision: manifest.revision,
            scriptSalt: manifest.decodePlan.salt,
            authScope: source.authScope
        )
        return try await loadImage(chapterIndex: chapterIndex, page: page, maxPixelDimension: maxPixelDimension, priority: .userInitiated)
    }

    /// 记录实测显示尺寸（容器图片加载完成后回调），供行高计算。
    func noteMeasuredSize(_ size: CGSize, forPageID pageID: String) {
        guard size.width > 0, size.height > 0 else { return }
        measuredSizes[pageID] = size
    }

    /// 已知尺寸按图片计算。下载前，原生 XBS 行占满视口，其他来源按宽度估算。
    func rowHeight(for page: ComicPage, chapterIndex: Int? = nil, contentWidth: CGFloat, viewportHeight: CGFloat = 0) -> CGFloat {
        let nativeSource = sources[chapterIndex ?? currentChapterIndex]?.usesNativeXBS == true
        if let measured = measuredSizes[page.pageID], measured.width > 0 {
            return page.measuredRowHeight(imageSize: measured, contentWidth: contentWidth, nativeSource: nativeSource)
        }
        if nativeSource || page.resource.isNativeUnavailablePage, viewportHeight > 0 {
            return viewportHeight
        }
        return max(contentWidth * 1.4, 44)
    }

    // MARK: - 进度文本（设置开关控制显隐）

    /// 进度浮标文案，对齐参考漫画阅读页右下角胶囊：`章节标题 页/总页 · 全书%`。
    /// 标题与页进度之间是空格（参考「第一话 1/2」），全书百分比才用 `·` 分隔。
    func progressText() -> String {
        guard let manifest = currentManifest else { return "" }
        var leading: [String] = []
        if settings.showChapterTitle {
            // Source titles may contain line breaks. Keep the badge on one line
            // so its page count is not placed on a hidden second line.
            leading.append(manifest.title.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        }
        if settings.showPageProgress, !manifest.pages.isEmpty {
            leading.append("\(currentPageIndex + 1)/\(manifest.pages.count)")
        }
        var text = leading.joined(separator: " ")
        if settings.showFullProgress, chapterCount > 0 {
            let percentText = "\(chapterProgressPercent)%"
            text = text.isEmpty ? percentText : "\(text) · \(percentText)"
        }
        return text
    }

    // MARK: - 内部

    /// 缺失清单按章合并加载；已就绪的清单直接复用。
    private func ensureChapter(_ index: Int, automaticRecovery: Bool = false) async {
        if manifests[index] != nil { return }
        let request: (id: UUID, task: Task<Void, Never>)
        if let running = loadingTasks[index] {
            if !automaticRecovery { automaticOnlyLoads[index] = nil }
            request = running
        } else {
            let requestID = UUID()
            if automaticRecovery {
                // Keep the failed page visible while it owns a background retry.
                automaticOnlyLoads[index] = requestID
            } else {
                objectWillChange.send()
                interruptedChapters[index] = nil
                chapterLoadStates[index] = .loading
            }
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.loadChapterIntoBuffer(index, automaticRecovery: automaticRecovery)
                // 调用者可提前取消；provider 完成后才释放在途身份，避免重复加载。
                if self.loadingTasks[index]?.id == requestID {
                    self.loadingTasks[index] = nil
                    self.automaticOnlyLoads[index] = nil
                }
            }
            request = (requestID, task)
            loadingTasks[index] = request
        }
        let task = request.task
        _ = try? await chapterLoadWaiters.value(for: request.id.uuidString) {
            await task.value
        }
        if automaticRecovery, Task.isCancelled, automaticOnlyLoads[index] == request.id,
           chapterLoadWaiters.subscriberCount(for: request.id.uuidString) == 0 {
            task.cancel()
        }
    }

    private func loadChapterIntoBuffer(_ index: Int, automaticRecovery: Bool) async {
        guard descriptor(at: index) != nil else { return }
        let started = ProcessInfo.processInfo.systemUptime
        do {
            let (manifest, source) = try await provider(index)
            try Task.checkCancellation()
            objectWillChange.send()
            manifests[index] = manifest
            sources[index] = source
            chapterLoadStates[index] = .ready
            interruptedChapters[index] = nil
            if pendingNavigation?.chapterIndex == index || currentChapterIndex == index {
                chapterErrorMessage = nil
                accessFailure = nil
            }
            bufferRevision &+= 1
            pruneBuffer(around: currentChapterIndex)
        } catch {
            if automaticRecovery && Task.isCancelled { return }
            objectWillChange.send()
            chapterLoadStates[index] = error is CancellationError ? .notRequested : .failed
            let transient: Set<URLError.Code> = [.networkConnectionLost, .notConnectedToInternet, .timedOut,
                                                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed]
            let failed = ProcessInfo.processInfo.systemUptime
            let cause: ComicChapterInterruption.Cause?
            if let urlError = error as? URLError, transient.contains(urlError.code) {
                cause = .connection(urlError.code)
            } else if let transport = error as? XBSTransportError, case .comicRetryAfter(_, let delay) = transport {
                cause = .serverWait(until: failed + delay)
            } else { cause = nil }
            let firstFailure = interruptedChapters[index]?.firstFailure ?? failed
            interruptedChapters[index] = cause.map {
                ComicChapterInterruption(firstFailure: firstFailure, requestStarted: started, requestFailed: failed, cause: $0)
            }
            if pendingNavigation?.chapterIndex == index || (manifests[currentChapterIndex] == nil && index == currentChapterIndex) {
                chapterErrorMessage = error.localizedDescription
                accessFailure = error is CancellationError ? nil : SourceAccessFailure.from(error)
            }
        }
    }

    private func pruneBuffer(around index: Int) {
        let window = mode == .scroll ? scrollWindowIndices(around: index) : windowIndices(around: index)
        var keep = Set(window).union(retainedScrollChapters)
        if let pendingNavigation { keep.insert(pendingNavigation.chapterIndex) }
        for key in Array(manifests.keys) where !keep.contains(key) {
            manifests.removeValue(forKey: key)
            sources.removeValue(forKey: key)
            chapterLoadStates.removeValue(forKey: key)
        }
    }

    private func prefetchAdjacent() {
        guard settings.prefetchingEnabled else { return }
        let window = mode == .scroll
            ? scrollWindowIndices(around: currentChapterIndex)
            : windowIndices(around: currentChapterIndex)
        let neighbors = window.filter { $0 != currentChapterIndex }
        for next in neighbors {
            Task { [weak self] in
                await self?.ensureChapter(next)
            }
        }
        // 下一章清单就绪后补前几页图片（可见屏优先由容器行覆盖）。
        prefetchNextChapterImages()
    }

    private func publishProgress() {
        guard let locator = currentLocator() else { return }
        onProgressUpdate?(locator)
    }

    /// 当前阅读位置快照（清单未就绪时为 nil）。
    func currentLocator() -> ComicReaderLocator? {
        guard let manifest = currentManifest else { return nil }
        return ComicReaderLocator(
            bookID: manifest.bookID,
            sourceID: manifest.sourceID,
            chapterID: manifest.chapterID,
            chapterURL: manifest.chapterURL,
            chapterTitle: manifest.title,
            chapterIndex: currentChapterIndex,
            pageIndex: min(currentPageIndex, max(manifest.pages.count - 1, 0)),
            pageCount: manifest.pages.count,
            progressInPage: progressInPage,
            mode: mode.rawValue,
            updatedAt: Date()
        )
    }
}
