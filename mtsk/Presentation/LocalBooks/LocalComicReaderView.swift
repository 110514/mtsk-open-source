import SwiftUI
import ImageIO
import UIKit

/// 纯图片 EPUB（漫画）的识别与页面列表。只读本书目录内的章节文件，不解码图片。
enum LocalComicPages {
    struct Anchor: Hashable, Comparable, Sendable {
        let chapter: Int
        let image: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.chapter, lhs.image) < (rhs.chapter, rhs.image)
        }
    }

    struct Page: Identifiable, Hashable, Sendable {
        /// 全书顺序，用于已确定页数的目录、进度条和 LAN 输出。
        let id: Int
        let chapterIndex: Int
        let url: URL
        var aspectRatio: CGFloat = 0.7
        var positionInChapter: Int = 0
        var anchor: Anchor { Anchor(chapter: chapterIndex, image: positionInChapter) }
    }

    private final class CachedIndex: NSObject {
        let chapterPaths: [String]
        let pages: [Page]

        init(chapterPaths: [String], pages: [Page]) {
            self.chapterPaths = chapterPaths
            self.pages = pages
        }
    }

    private final class CachedChapterList: NSObject {
        let chapterPaths: [String]
        let indices: [Int]

        init(chapterPaths: [String], indices: [Int]) {
            self.chapterPaths = chapterPaths
            self.indices = indices
        }
    }

    private static let indexes: NSCache<NSString, CachedIndex> = {
        let cache = NSCache<NSString, CachedIndex>()
        cache.countLimit = 3
        cache.totalCostLimit = 40_000
        return cache
    }()

    /// 章节表（只含有图片的书脊章节）单独缓存：开书与目录都用它，避免每次重扫。
    private static let chapterLists: NSCache<NSString, CachedChapterList> = {
        let cache = NSCache<NSString, CachedChapterList>()
        cache.countLimit = 3
        return cache
    }()

    /// 旧判定只看卷首，插图较多的小说会被误认成漫画。
    private static let cacheKey = "local_comic_detection_v3"

    /// EPUB 导入时资源解压在 `<id>/contents`，章节路径相对它（`LocalBookLibrary`、`LocalBookPublicationReader` 同此）。
    static func contentRoot(_ book: LocalBook) -> URL {
        LocalBookFiles.directory(book.id).appendingPathComponent("contents", isDirectory: true)
    }

    /// 抽样检查章节：绝大多数章节几乎没有文字、只有图片时按漫画打开。结果按书缓存。
    static func isComic(_ book: LocalBook, root: URL? = nil) -> Bool {
        guard book.format == .epub, !book.chapters.isEmpty else { return false }
        var cache = UserDefaults.standard.dictionary(forKey: cacheKey) as? [String: Bool] ?? [:]
        if let cached = cache[book.id] { return cached }
        let root = root ?? contentRoot(book)
        let sampleCount = min(12, book.chapters.count)
        let divider = max(1, sampleCount - 1)
        let sample = (0..<sampleCount).map { (book.chapters.count - 1) * $0 / divider }
        var imageOnly = 0
        var checked = 0
        for index in sample {
            guard let (text, images) = scan(book.chapters[index].path, root: root) else { continue }
            checked += 1
            if !images.isEmpty, text.count <= 30 { imageOnly += 1 }
        }
        let result = checked > 0 && Double(imageOnly) / Double(checked) >= 0.8
        if checked == sampleCount {
            cache[book.id] = result
            UserDefaults.standard.set(cache, forKey: cacheKey)
        }
        return result
    }

    /// 进度与正文阅读器同一含义：chapterIndex + 该章内的进度（0...1）。
    /// 这样升级前用正文阅读器读到一半的漫画 EPUB，换到漫画阅读器后仍从原章节继续。
    static func restoredPage(in pages: [Page], chapter: Int, progression: Double) -> Int {
        let inChapter = pages.filter { $0.chapterIndex == chapter }
        guard let first = inChapter.first else {
            // 保存的章节没有图片：落到它之后的第一页。
            return pages.first(where: { $0.chapterIndex > chapter })?.id ?? 0
        }
        let ratio = progression.isFinite ? min(max(progression, 0), 1) : 0
        return first.id + Int((ratio * Double(inChapter.count - 1)).rounded())
    }

    /// 每个章节扫描结果独立使用，补全全书清单时页的章内锚点保持不变。
    struct OpeningIndex: Sendable {
        let firstPages: [Page]
        let scannedChapters: Set<Int>
    }

    static func openingIndex(_ book: LocalBook, root: URL, chapter: Int) -> OpeningIndex {
        let start = min(max(chapter, 0), book.chapters.count)
        var scanned = Set<Int>()
        // 同旧入口：章节无图时优先找之后的章节，再回到全书第一页。
        for range in [start..<book.chapters.count, 0..<start] {
            for index in range {
                guard !Task.isCancelled else { break }
                scanned.insert(index)
                let pages = chapterPages(book, root: root, chapter: index)
                if !pages.isEmpty { return OpeningIndex(firstPages: pages, scannedChapters: scanned) }
            }
        }
        return OpeningIndex(firstPages: [], scannedChapters: scanned)
    }

    static func cachedPages(_ book: LocalBook, root: URL) -> [Page]? {
        let key = indexKey(book, root: root)
        guard let cached = indexes.object(forKey: key), cached.chapterPaths == book.chapters.map(\.path) else { return nil }
        return cached.pages
    }

    static func pages(_ book: LocalBook, root: URL? = nil, opening: OpeningIndex? = nil) -> [Page] {
        let root = root ?? contentRoot(book)
        var result: [Page] = []
        for index in book.chapters.indices {
            guard !Task.isCancelled else { return [] }
            let chapter: [Page]
            if opening?.firstPages.first?.chapterIndex == index {
                chapter = opening?.firstPages ?? []
            } else if opening?.scannedChapters.contains(index) == true {
                continue
            } else {
                chapter = chapterPages(book, root: root, chapter: index)
            }
            let first = result.count
            result.append(contentsOf: chapter.enumerated().map { offset, page in
                Page(id: first + offset, chapterIndex: index, url: page.url,
                     aspectRatio: page.aspectRatio, positionInChapter: page.positionInChapter)
            })
        }
        if opening != nil, !Task.isCancelled { cachePages(result, book: book, root: root) }
        return result
    }

    /// 引擎按连续的章节表翻页，只把有图片的章节交出去；纯文字的书脊章节
    /// （目录页、版权页）不进表，目录、章节衔接和进度都不会停在空章上。
    /// 存盘仍用书脊序号，与正文阅读器一致。
    static func imageChapters(_ book: LocalBook, root: URL) -> [Int] {
        let key = indexKey(book, root: root)
        let chapterPaths = book.chapters.map(\.path)
        if let cached = chapterLists.object(forKey: key), cached.chapterPaths == chapterPaths {
            return cached.indices
        }
        let indices = book.chapters.indices.filter { index in
            guard !Task.isCancelled, let (_, images) = scan(book.chapters[index].path, root: root) else { return false }
            return !images.isEmpty
        }
        if !Task.isCancelled {
            chapterLists.setObject(CachedChapterList(chapterPaths: chapterPaths, indices: indices), forKey: key)
        }
        return indices
    }

    static func cachePages(_ pages: [Page], book: LocalBook, root: URL) {
        guard !pages.isEmpty, pages.count <= indexes.totalCostLimit else { return }
        indexes.setObject(CachedIndex(chapterPaths: book.chapters.map(\.path), pages: pages),
                          forKey: indexKey(book, root: root), cost: pages.count)
    }

    private static func indexKey(_ book: LocalBook, root: URL) -> NSString {
        "\(root.standardizedFileURL.path)|\(book.id)|\(book.epubCatalogVersion ?? 0)" as NSString
    }

    static func chapterPages(_ book: LocalBook, root: URL, chapter: Int) -> [Page] {
        guard let (_, images) = scan(book.chapters[chapter].path, root: root) else { return [] }
        var pages: [Page] = []
        for (offset, url) in images.enumerated() {
            guard !Task.isCancelled else { return [] }
            pages.append(Page(id: offset, chapterIndex: chapter, url: url, aspectRatio: imageAspectRatio(url),
                              positionInChapter: offset))
        }
        return pages
    }

    /// Image metadata is read along with the page list off the main actor. Reserve the final
    /// height before decoding, so images loading above the viewport cannot move the reading line.
    static func imageAspectRatio(_ url: URL) -> CGFloat {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.doubleValue > 0, height.doubleValue > 0 else { return 0.7 }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let ratio = CGFloat(width.doubleValue / height.doubleValue)
        return (5...8).contains(orientation) ? 1 / ratio : ratio
    }

    /// Fit a width-based display demand into a per-page bitmap budget before decoding.
    static func displayPixelSize(width: CGFloat, scale: CGFloat, aspectRatio: CGFloat) -> CGSize {
        let demandWidth = width * scale
        guard demandWidth.isFinite, demandWidth > 0, aspectRatio.isFinite, aspectRatio > 0 else { return .zero }
        let demandHeight = demandWidth / aspectRatio
        guard demandHeight.isFinite, demandHeight > 0 else { return .zero }
        let longestLimit: CGFloat = 4096
        let pixelLimit: CGFloat = 4 * 1024 * 1024
        let factor = min(1, longestLimit / max(demandWidth, demandHeight),
                         sqrt(pixelLimit / (demandWidth * demandHeight)))
        return CGSize(width: max(1, (demandWidth * factor).rounded(.down)),
                      height: max(1, (demandHeight * factor).rounded(.down)))
    }

    /// 返回章节的纯文字和其中图片（<img src> 与 SVG 包装里的 <image href>）的本地地址。
    static func scan(_ path: String, root: URL) -> (String, [URL])? {
        let pathWithoutFragment = path.components(separatedBy: "#").first ?? path
        guard let fileURL = try? LocalBookFiles.resource(pathWithoutFragment, in: root),
              let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber,
              size.intValue <= 4 * 1024 * 1024,
              let html = try? String(contentsOf: fileURL, encoding: .utf8) else { return nil }
        let ns = html as NSString
        let pattern = #"<(?:img|image)\b[^>]*?\s(?:src|xlink:href|href)\s*=\s*["']([^"']+)["']"#
        let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        var images: [URL] = []
        let base = fileURL.deletingLastPathComponent()
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        for match in regex?.matches(in: html, range: NSRange(location: 0, length: ns.length)) ?? [] {
            let raw = ns.substring(with: match.range(at: 1)).removingPercentEncoding ?? ns.substring(with: match.range(at: 1))
            guard !raw.lowercased().hasPrefix("http"), !raw.lowercased().hasPrefix("data:") else { continue }
            let resolved = base.appendingPathComponent(raw).standardizedFileURL.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(rootPath), FileManager.default.fileExists(atPath: resolved.path) else { continue }
            images.append(resolved)
        }
        var body = html
        if let start = html.range(of: "<body", options: .caseInsensitive) { body = String(html[start.lowerBound...]) }
        let text = body
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: "")
            .filter { !$0.isWhitespace }
        return (text, images)
    }
}

// MARK: - 页面来源

/// 本地漫画的页面来源：宿主只交出页，排版、手势、双页和超分都交给漫画引擎。
/// `LocalComicSource` 从 EPUB 文件解码，`LocalPDFComicSource` 按请求像素现渲染 PDF 页。
@MainActor
protocol LocalComicPageSource: AnyObject {
    var book: LocalBook { get }
    var bundle: ComicImageSourceBundle { get }
    var chapterCount: Int { get }
    func chapterTitle(_ index: Int) -> String
    /// 已扫过该章时给出页数；目录不为未扫描的章额外扫全书。
    func knownPageCount(_ index: Int) -> Int?
    func manifest(chapterIndex: Int) async -> ComicChapterManifest
    func load(page: ComicPage, maxPixelDimension: CGFloat, mode: ComicReadingMode) async throws -> UIImage
    /// 内存告警时释放格式自己的页面缓存；EPUB 走共享的文件解码缓存，不额外占内存。
    func releaseCachedPages() async
}

extension LocalComicPageSource {
    func releaseCachedPages() async {}
}

/// 本地 EPUB 图片漫画的页面来源：按章现扫图片引用，按引擎请求的目标像素从文件解码。
/// 与 `LocalPDFComicSource` 同形——宿主只提供页，排版、手势、双页和超分都交给漫画引擎。
@MainActor
final class LocalComicSource: LocalComicPageSource {
    enum SourceError: LocalizedError {
        case missingPage

        var errorDescription: String? { "漫画页无法读取。" }
    }

    let book: LocalBook
    /// 引擎章节序号 → 书脊序号，只含有图片的章节，见 `LocalComicPages.imageChapters`。
    let spineIndices: [Int]
    let bundle = ComicImageSourceBundle(sourceHeaders: [:], legadoSource: nil, authScope: "local-comic")
    private let root: URL
    private var manifests: [Int: ComicChapterManifest] = [:]
    private var scans: [Int: Task<[LocalComicPages.Page], Never>] = [:]
    private var fileURLs: [String: URL] = [:]

    init(book: LocalBook, root: URL, spineIndices: [Int]) {
        self.book = book
        self.root = root
        self.spineIndices = spineIndices
    }

    var chapterCount: Int { spineIndices.count }

    /// 进度、目录跳转与页地址都用书脊序号：与正文阅读器的存盘语义一致。
    func spineIndex(_ chapterIndex: Int) -> Int? {
        spineIndices.indices.contains(chapterIndex) ? spineIndices[chapterIndex] : nil
    }

    /// 书脊序号落到引擎章节序号；该书脊章节没有图片时取它之后最近的章节。
    func engineIndex(forSpine spine: Int) -> Int? {
        spineIndices.firstIndex(where: { $0 >= spine }) ?? spineIndices.indices.first
    }

    func chapterTitle(_ index: Int) -> String {
        guard let spine = spineIndex(index) else { return "第 \(index + 1) 章" }
        let title = book.chapters[spine].title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "第 \(index + 1) 章" : title
    }

    func knownPageCount(_ index: Int) -> Int? { manifests[index]?.pages.count }

    /// 引擎会连邻章一起预取：扫描放到后台线程，同一章复用同一次扫描。
    func manifest(chapterIndex: Int) async -> ComicChapterManifest {
        if let cached = manifests[chapterIndex] { return cached }
        let scan: Task<[LocalComicPages.Page], Never>
        if let running = scans[chapterIndex] {
            scan = running
        } else {
            guard let spine = spineIndex(chapterIndex) else { return makeManifest(chapterIndex: chapterIndex, pages: []) }
            let book = self.book
            let root = self.root
            scan = Task.detached(priority: .userInitiated) {
                LocalComicPages.chapterPages(book, root: root, chapter: spine)
            }
            scans[chapterIndex] = scan
        }
        let pages = await scan.value
        scans[chapterIndex] = nil
        // 中途取消时扫描仍会跑完，回来若已有结果以先到的为准。
        if let cached = manifests[chapterIndex] { return cached }
        let manifest = makeManifest(chapterIndex: chapterIndex, pages: pages)
        manifests[chapterIndex] = manifest
        return manifest
    }

    /// 页表来自该章的扫描结果；空页表只在「章节表与书脊不对应」时出现，引擎按 0 页处理。
    private func makeManifest(chapterIndex: Int, pages: [LocalComicPages.Page]) -> ComicChapterManifest {
        let descriptors = pages.enumerated().map { index, page -> ComicPage in
            let pageID = "local-comic-\(book.id)-\(chapterIndex)-\(index)"
            fileURLs[pageID] = page.url
            return ComicPage(
                pageID: pageID,
                pageIndex: index,
                resource: ComicImageResource(
                    originalReference: page.url.lastPathComponent,
                    resolvedURL: "local-comic://\(book.id)/\(chapterIndex)/\(index)",
                    hasRequestOptions: false,
                    isDataURL: false
                )
            )
        }
        return ComicChapterManifest(
            bookID: book.id,
            sourceID: "",
            chapterID: "chapter-\(chapterIndex)",
            chapterURL: "local-comic://\(book.id)/\(chapterIndex)",
            chapterIndex: chapterIndex,
            title: chapterTitle(chapterIndex),
            revision: "\(pages.count)-\(book.epubCatalogVersion ?? 0)",
            pages: descriptors
        )
    }

    /// 与引擎约定一致：滚动模式传显示宽度，分页模式传显示最长边。
    func load(page: ComicPage, maxPixelDimension: CGFloat, mode: ComicReadingMode) async throws -> UIImage {
        guard let url = fileURLs[page.pageID] else { throw SourceError.missingPage }
        let requested = maxPixelDimension.isFinite ? maxPixelDimension : 1024
        let side = min(max(requested.rounded(.up), 64), 4096)
        let box = mode == .scroll
            ? CGSize(width: side, height: min(side * 4, 4096))
            : CGSize(width: side, height: side)
        guard let image = await DisplayImageDecoder.shared.image(
            contentsOfFile: url.path, identity: "local-comic", size: box, scale: 1, sizing: .fit
        ) else { throw SourceError.missingPage }
        return image
    }
}

// MARK: - 格式适配

/// 目录或章节选中后要去的引擎位置。
struct LocalComicTarget {
    var chapter: Int
    var page: Int = 0
}

struct LocalComicPreparation {
    var source: any LocalComicPageSource
    var chapters: [ComicChapterDescriptor]
    var startChapter: Int
    var startPage: Int
    var startProgress: Float
    /// 按目标像素现渲染的来源（PDF）不叠加超分。
    var supportsUpscaling: Bool
}

enum LocalComicFormatError: LocalizedError {
    case noImages

    var errorDescription: String? { "这本 EPUB 里没有找到图片。" }
}

/// 本地漫画的格式差异。宿主 `LocalComicReaderView` 只认这个协议：
/// 章节表、进度语义与目录条目都由适配器给出，视图里不再判断 PDF / EPUB。
@MainActor
protocol LocalComicFormat: AnyObject {
    /// 打开中的提示文案。
    var loadingText: String { get }
    /// 交给漫画引擎的定制项。
    var customization: ComicReaderCustomization { get }
    /// 建立页来源与章节表；重建会话时复用已有的页来源。
    func prepare(
        book: LocalBook,
        library: LocalBookLibrary,
        initialChapter: Int?
    ) async throws -> LocalComicPreparation
    /// 把引擎位置写回书架。位置语义由格式决定：EPUB 写章内比例，PDF 写页码。
    func persist(
        _ locator: ComicReaderLocator,
        book: LocalBook,
        library: LocalBookLibrary,
        refreshShelf: Bool
    ) async -> Bool
    /// 目录条目落在哪个引擎位置。
    func target(forCatalogIndex index: Int) -> LocalComicTarget?
    /// 目录当前高亮的位置。
    func catalogCurrent(_ session: ComicReaderViewModel?) -> Int
    /// 目录 sheet 的内容：两种格式的条目来源不同。
    func catalog(current: Int, onSelect: @escaping (Int) -> Void) -> AnyView
    /// 内存告警：释放格式自己的页面缓存。
    func releaseCachedPages() async
}

/// 格式解析：唯一一处按 `LocalBook.Format` 决定用哪个适配器。
@MainActor
enum LocalComicFormatFactory {
    static func make(for book: LocalBook, library: LocalBookLibrary) -> any LocalComicFormat {
        switch book.format {
        case .pdf:
            let url = library.rootURL
                .appendingPathComponent(book.id, isDirectory: true)
                .appendingPathComponent("original.pdf")
            return LocalPDFComicFormat(book: book, url: url)
        case .mobi, .azw3:
            let url = library.rootURL
                .appendingPathComponent(book.id, isDirectory: true)
                .appendingPathComponent("original.\(book.format.rawValue)")
            return LocalMOBIComicFormat(book: book, url: url)
        case .epub, .txt:
            return LocalEPUBComicFormat(book: book)
        }
    }
}

/// EPUB 图片漫画：只有图片的书脊章节进引擎章节表，进度按章内比例存。
@MainActor
final class LocalEPUBComicFormat: LocalComicFormat {
    private let book: LocalBook
    private var source: LocalComicSource?

    init(book: LocalBook) {
        self.book = book
    }

    var loadingText: String { "正在打开漫画…" }

    var customization: ComicReaderCustomization {
        ComicReaderCustomization(
            capabilities: .localComic,
            allowsChapterRefresh: false,
            allowsUpscaleOption: true,
            swipeSupportedActions: ReaderSwipeGestureConfiguration.comicLocalSupportedActions,
            swipeAvailableActions: ComicReaderSettings.localSwipeActions,
            showsPrefetchingToggle: false,
            pageStepping: false
        )
    }

    func prepare(
        book: LocalBook,
        library: LocalBookLibrary,
        initialChapter: Int?
    ) async throws -> LocalComicPreparation {
        let root = LocalComicPages.contentRoot(book)
        let loader: LocalComicSource
        if let existing = source {
            loader = existing
        } else {
            // 先只扫章节表（读 XHTML 找图片引用）：没有图片的书脊章节不进引擎章节表。
            let spineIndices = await Task.detached(priority: .userInitiated) {
                LocalComicPages.imageChapters(book, root: root)
            }.value
            guard !Task.isCancelled else { throw CancellationError() }
            guard !spineIndices.isEmpty else { throw LocalComicFormatError.noImages }
            loader = LocalComicSource(book: book, root: root, spineIndices: spineIndices)
            source = loader
        }
        let chapters = loader.spineIndices.indices.map { index in
            ComicChapterDescriptor(
                index: index,
                id: "chapter-\(index)",
                url: "local-comic://\(book.id)/\(index)",
                title: loader.chapterTitle(index)
            )
        }
        let requested = min(max(initialChapter ?? book.chapterIndex, 0), max(book.chapters.count - 1, 0))
        // 与旧入口一致：目标章节没有图片时先往后找，再回落到第一章。
        let chapterIndex = loader.engineIndex(forSpine: requested) ?? 0
        let openingManifest = await loader.manifest(chapterIndex: chapterIndex)
        guard !Task.isCancelled else { throw CancellationError() }
        // 与旧入口同一语义：章内页序 / (页数 - 1)，页内比例另存；存的章节
        // 不是这一章（没有图片，或从目录进来）时从该章第一页开始。
        var startPage = 0
        var startProgress: Float = 0
        if initialChapter == nil, loader.spineIndex(chapterIndex) == book.chapterIndex {
            let count = openingManifest.pages.count
            let ratio = book.progression.isFinite ? min(max(book.progression, 0), 1) : 0
            if count > 1 { startPage = Int((ratio * Double(count - 1)).rounded()) }
            startProgress = Float(book.comicPageOffset ?? 0)
        }
        return LocalComicPreparation(
            source: loader,
            chapters: chapters,
            startChapter: chapterIndex,
            startPage: startPage,
            startProgress: startProgress,
            supportsUpscaling: true
        )
    }

    /// 沿用旧入口的进度语义：章内页序 / (章页数 - 1)，可见页内比例写 `comicPageOffset`。
    func persist(
        _ locator: ComicReaderLocator,
        book: LocalBook,
        library: LocalBookLibrary,
        refreshShelf: Bool
    ) async -> Bool {
        // 存盘用书脊序号：与正文阅读器、旧漫画阅读器同一套位置。
        guard let source, let spine = source.spineIndex(locator.chapterIndex) else { return false }
        let count = max(locator.pageCount, 1)
        let page = min(max(locator.pageIndex, 0), count - 1)
        let progression = count > 1 ? Double(page) / Double(count - 1) : 0
        return await library.saveProgress(
            id: book.id,
            chapter: spine,
            progression: progression,
            comicPageOffset: Double(locator.progressInPage),
            refreshShelf: refreshShelf,
            eventTime: Date(),
            readingUpdateSource: .actualReading
        )
    }

    func target(forCatalogIndex index: Int) -> LocalComicTarget? { LocalComicTarget(chapter: index) }

    func catalogCurrent(_ session: ComicReaderViewModel?) -> Int { session?.currentChapterIndex ?? 0 }

    func catalog(current: Int, onSelect: @escaping (Int) -> Void) -> AnyView {
        AnyView(
            LocalComicCatalog(
                source: source,
                chapterCount: source?.chapterCount ?? 0,
                currentChapter: current,
                onSelect: onSelect
            )
        )
    }

    func releaseCachedPages() async { await source?.releaseCachedPages() }
}

// MARK: - 宿主

/// 本地漫画阅读器的唯一宿主：页面来源与格式差异由 `LocalComicFormat` 提供，
/// 外壳、引擎与设置全部复用 `ComicReaderView`（滚动／平移／卡片、双页、缩放、
/// 四向手势、背景色、亮度、快速超分）。EPUB 与 PDF 只差一个适配器。
@MainActor
struct LocalComicReaderView: View {
    private enum Sheet: String, Identifiable {
        case catalog
        var id: String { rawValue }
    }

    let book: LocalBook
    @ObservedObject var library: LocalBookLibrary
    /// EPUB 给书脊序号，PDF 给页码；`nil` 表示按上次进度继续。
    var initialChapter: Int? = nil

    @EnvironmentObject private var container: DependencyContainer
    @Environment(\.dismiss) private var dismiss
    @Environment(\.bookCloseAction) private var bookCloseAction
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var settings = ComicReaderSettings()
    @State private var format: (any LocalComicFormat)?
    @State private var viewModel: ComicReaderViewModel?
    @State private var sessionID = 0
    @State private var loadError: String?
    @State private var sheet: Sheet?
    @State private var readingSession = ReadingSessionCoordinator(mediaType: .comic)
    @State private var isVisible = false
    @State private var isClosing = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let viewModel {
                ComicReaderView(
                    viewModel: viewModel,
                    settings: settings,
                    bookTitle: book.title,
                    sessionSourceID: "local",
                    isCatalogPresented: sheet == .catalog,
                    customization: format?.customization ?? ComicReaderCustomization(capabilities: .localComic),
                    onOpenCatalog: { sheet = .catalog },
                    onDismiss: { finish() }
                )
                .id(sessionID)
            } else if let loadError {
                VStack(spacing: AppSpacing.compact) {
                    Text(loadError).multilineTextAlignment(.center).foregroundStyle(.white)
                    Button("返回书架", action: finish).buttonStyle(.borderedProminent)
                }
                .padding()
            } else {
                ProgressView(format?.loadingText ?? "正在打开…")
                    .tint(.white)
                    .foregroundStyle(.white)
            }
        }
        .sheet(item: $sheet) { item in
            switch item {
            case .catalog:
                catalogSheet
            }
        }
        .task { await bootstrap() }
        .onAppear {
            isClosing = false
            isVisible = true
            LocalReaderPresentationState.shared.begin()
            viewModel?.activateActualReadingSessionIfNeeded()
            syncReadingSession()
        }
        .onDisappear {
            LocalReaderPresentationState.shared.end()
            endReading()
        }
        .onChangeCompat(of: scenePhase) { phase in
            if phase == .background { saveProgress(refreshShelf: false) }
            syncReadingSession(phase: phase)
        }
        .onChangeCompat(of: sheet) { _ in syncReadingSession() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            let adapter = format
            Task { await adapter?.releaseCachedPages() }
        }
    }

    private var catalogCurrent: Int {
        format?.catalogCurrent(viewModel) ?? 0
    }

    @ViewBuilder
    private var catalogSheet: some View {
        if let format {
            format.catalog(current: catalogCurrent, onSelect: { index in
                if let target = format.target(forCatalogIndex: index) { jump(target) }
            })
        }
    }

    // MARK: - 会话装配

    private func bootstrap() async {
        guard viewModel == nil else { return }
        loadError = nil
        let adapter: any LocalComicFormat
        if let existing = format {
            adapter = existing
        } else {
            let made = LocalComicFormatFactory.make(for: book, library: library)
            format = made
            adapter = made
        }
        do {
            let preparation = try await adapter.prepare(
                book: book,
                library: library,
                initialChapter: initialChapter
            )
            guard !Task.isCancelled, viewModel == nil else { return }
            let source = preparation.source
            let viewModel = ComicReaderViewModel(
                chapters: preparation.chapters,
                startIndex: preparation.startChapter,
                provider: { index in
                    let manifest = await source.manifest(chapterIndex: index)
                    return (manifest: manifest, source: source.bundle)
                },
                refreshProvider: { index in
                    let manifest = await source.manifest(chapterIndex: index)
                    return (manifest: manifest, source: source.bundle)
                },
                imagePipeline: container.comicImagePipeline,
                settings: settings,
                logger: container.logger,
                localPageImageLoader: { page, dimension, mode in
                    try await source.load(page: page, maxPixelDimension: dimension, mode: mode)
                },
                supportsUpscaling: preparation.supportsUpscaling,
                recordsLocalReading: true
            )
            self.viewModel = viewModel
            sessionID &+= 1
            viewModel.activateActualReadingSessionIfNeeded()
            await viewModel.loadInitial(startPage: preparation.startPage, startProgress: preparation.startProgress)
            syncReadingSession()
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    // MARK: - 宿主操作

    private func jump(_ target: LocalComicTarget) {
        guard let viewModel else { return }
        Task { _ = await viewModel.moveToChapter(target.chapter, page: target.page) }
    }

    // MARK: - 进度与会话

    private func saveProgress(refreshShelf: Bool) {
        guard let viewModel, viewModel.canRecordActualReadingProgressSave,
              let locator = viewModel.locatorForSave(), let format else { return }
        Task { await format.persist(locator, book: book, library: library, refreshShelf: refreshShelf) }
    }

    private func syncReadingSession(phase: ScenePhase? = nil) {
        let effectivePhase = phase ?? scenePhase
        let canTrack = ReadingSessionPolicy.canTrack(
            isSceneActive: effectivePhase == .active,
            isViewVisible: isVisible && sheet == nil,
            isClosing: isClosing,
            hasReadableContent: viewModel?.currentManifest != nil
        )
        readingSession.sync(
            bookID: LocalBookReadAloudSource.bookID(for: book),
            bookTitle: book.title,
            canTrack: canTrack
        )
    }

    private func endReading() {
        guard isVisible else { return }
        isVisible = false
        saveProgress(refreshShelf: true)
        viewModel?.invalidateActualReadingSession()
        readingSession.end()
    }

    private func finish() {
        guard !isClosing else { return }
        isClosing = true
        endReading()
        if bookCloseAction?() != true { dismiss() }
    }
}

/// 章节目录：只列有图片的书脊章节，已扫描过的章显示页数，避免为目录扫全书。
private struct LocalComicCatalog: View {
    let source: LocalComicSource?
    let chapterCount: Int
    let currentChapter: Int
    let onSelect: (Int) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatibleNavigationRoot {
            ScrollViewReader { proxy in
                List(0..<chapterCount, id: \.self) { index in
                    Button {
                        onSelect(index)
                        dismiss()
                    } label: {
                        HStack(spacing: 8) {
                            Text(source?.chapterTitle(index) ?? "第 \(index + 1) 章")
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            if let count = source?.knownPageCount(index) {
                                Text("\(count) 页")
                                    .appFont(size: 12)
                                    .foregroundStyle(.secondary)
                            }
                            if index == currentChapter {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .id(index)
                    .accessibilityIdentifier("localComic.catalog.chapter.\(index)")
                }
                .onAppear {
                    if chapterCount > currentChapter { proxy.scrollTo(currentChapter, anchor: .center) }
                }
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }
}
