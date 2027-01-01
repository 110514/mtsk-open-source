import SwiftUI
import UIKit

// 本地 PDF 漫画的页面来源与格式适配器。整本 PDF 作为漫画阅读器的一个章节、每页映射为
// `ComicPage`，页面图像按引擎请求的目标像素现渲染；外壳、引擎、设置全部复用
// `ComicReaderView`（滚动／平移／卡片、双页、缩放、四向手势、背景色、亮度、阅读设置）。
// 宿主 `LocalComicReaderView` 不认识 PDF，PDF 专属功能都收在 `LocalPDFComicFormat` 里。

/// 本地 PDF 页面来源：按漫画引擎请求的目标像素把页面现渲染为 `UIImage`，并复用 `LocalPDFPageRenderer` 的缓存。
@MainActor
final class LocalPDFComicSource: LocalComicPageSource {
    let book: LocalBook
    let bundle = ComicImageSourceBundle(sourceHeaders: [:], legadoSource: nil, authScope: "local-pdf")
    let renderer: LocalPDFPageRenderer
    private let trim: Bool
    private var countedPages: Int?
    private var builtManifest: ComicChapterManifest?

    init(book: LocalBook, url: URL, trim: Bool) {
        self.book = book
        renderer = LocalPDFPageRenderer(url: url)
        self.trim = trim
    }

    var chapterCount: Int { 1 }

    func chapterTitle(_ index: Int) -> String { book.title }

    func knownPageCount(_ index: Int) -> Int? { countedPages }

    func pageCount() async throws -> Int {
        if let countedPages { return countedPages }
        let count = try await renderer.pageCount()
        countedPages = count
        return count
    }

    func catalog() async throws -> [ChapterItem] { try await renderer.catalog(bookID: book.id) }

    /// 整本 PDF 在引擎里就是一个章节：页身份按页码生成，地址用 `local-pdf://`。
    func manifest(chapterIndex: Int) async -> ComicChapterManifest {
        if let builtManifest { return builtManifest }
        let count = max((try? await pageCount()) ?? 0, 0)
        let pages = (0..<count).map { index in
            ComicPage(
                pageID: "local-pdf-\(book.id)#page-\(index)",
                pageIndex: index,
                resource: ComicImageResource(
                    originalReference: "pdf-page-\(index)",
                    resolvedURL: "local-pdf://\(book.id)/page/\(index)",
                    hasRequestOptions: false,
                    isDataURL: false
                )
            )
        }
        let manifest = ComicChapterManifest(
            bookID: book.id,
            sourceID: "",
            chapterID: "pdf-\(book.id)",
            chapterURL: "local-pdf://\(book.id)",
            chapterIndex: chapterIndex,
            title: book.title,
            revision: String(count),
            pages: pages
        )
        builtManifest = manifest
        return manifest
    }

    func load(page: ComicPage, maxPixelDimension: CGFloat, mode: ComicReadingMode) async throws -> UIImage {
        let requested = maxPixelDimension.isFinite ? maxPixelDimension : 1024
        let side = min(max(requested.rounded(.up), 64), 4096)
        // 滚动模式传的是显示宽度：横向按宽度、纵向给足高度；分页模式传的是显示最长边，用正方形框等比收紧。
        let box = mode == .scroll
            ? CGSize(width: side, height: min(side * 4, 4096))
            : CGSize(width: side, height: side)
        guard let viewport = LocalPDFPageRenderer.Viewport(size: box, scale: 1) else {
            throw LocalBookImportError.invalid("PDF 页面无法展示。")
        }
        let result = try await renderer.image(at: page.pageIndex, viewport: viewport, trimMargins: trim)
        return result.image
    }

    func releaseCachedPages() async { await renderer.clearCachedPages() }
}

/// PDF 漫画的格式适配器：整本一个章节、目录列页码、进度按页码存。
@MainActor
final class LocalPDFComicFormat: LocalComicFormat {
    private let book: LocalBook
    private let url: URL
    private var source: LocalPDFComicSource?
    private let trim: Bool

    init(book: LocalBook, url: URL) {
        self.book = book
        self.url = url
        let previousMode = UserDefaults.standard.integer(forKey: book.pdfDisplayModePreferenceKey)
        trim = previousMode == LocalPDFDisplayMode.trimmed.rawValue
    }

    var loadingText: String { "正在打开 PDF…" }

    var customization: ComicReaderCustomization {
        ComicReaderCustomization(
            capabilities: .localPDFComic,
            allowsChapterRefresh: false,
            allowsUpscaleOption: false,
            swipeSupportedActions: ReaderSwipeGestureConfiguration.comicLocalSupportedActions,
            swipeAvailableActions: ComicReaderSettings.localSwipeActions,
            showsPrefetchingToggle: false,
            pageStepping: true
        )
    }

    func prepare(
        book: LocalBook,
        library: LocalBookLibrary,
        initialChapter: Int?
    ) async throws -> LocalComicPreparation {
        let loader: LocalPDFComicSource
        if let existing = source {
            loader = existing
        } else {
            loader = LocalPDFComicSource(book: book, url: url, trim: trim)
            source = loader
        }
        let count = try await loader.pageCount()
        guard count > 0 else { throw LocalBookImportError.invalid("PDF 无法打开，请重新导入。") }
        guard !Task.isCancelled else { throw CancellationError() }
        let requested = initialChapter ?? book.chapterIndex
        let start = min(max(requested, 0), count - 1)
        let chapters = [
            ComicChapterDescriptor(
                index: 0,
                id: "pdf-\(book.id)",
                url: "local-pdf://\(book.id)",
                title: book.title
            )
        ]
        return LocalComicPreparation(
            source: loader,
            chapters: chapters,
            startChapter: 0,
            startPage: start,
            startProgress: 0,
            supportsUpscaling: false
        )
    }

    /// 本地 PDF 的进度沿用「chapter = 页码」约定，与正文 PDF 模式互通。
    func persist(
        _ locator: ComicReaderLocator,
        book: LocalBook,
        library: LocalBookLibrary,
        refreshShelf: Bool
    ) async -> Bool {
        let page = max(0, locator.pageIndex)
        let samePage = page == book.chapterIndex
        return await library.saveProgress(
            id: book.id,
            chapter: page,
            progression: samePage ? book.progression : 0,
            resourcePath: samePage ? book.lastResourcePath : nil,
            textOffset: samePage ? book.textOffset : nil,
            comicPageOffset: 0,
            refreshShelf: refreshShelf,
            eventTime: Date(),
            readingUpdateSource: .actualReading
        )
    }

    func target(forCatalogIndex index: Int) -> LocalComicTarget? { LocalComicTarget(chapter: 0, page: index) }

    func catalogCurrent(_ session: ComicReaderViewModel?) -> Int { session?.currentPageIndex ?? 0 }

    func catalog(current: Int, onSelect: @escaping (Int) -> Void) -> AnyView {
        AnyView(LocalPDFComicCatalog(source: source, currentPage: current, onSelect: onSelect))
    }

    func releaseCachedPages() async { await source?.releaseCachedPages() }
}

private struct LocalPDFComicCatalog: View {
    let source: LocalPDFComicSource?
    let currentPage: Int
    let onSelect: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var pages: [ChapterItem] = []
    @State private var error: String?

    var body: some View {
        CompatibleNavigationRoot {
            ScrollViewReader { proxy in
                List(pages, id: \.index) { page in
                    Button {
                        onSelect(page.index)
                        dismiss()
                    } label: {
                        HStack {
                            Text(page.title)
                            Spacer()
                            if page.index == currentPage { Image(systemName: "checkmark") }
                        }
                    }
                    .id(page.index)
                    .accessibilityIdentifier("localPDFComic.catalog.\(page.index)")
                }
                .overlay {
                    if let error { Text(error).padding() }
                    else if pages.isEmpty { ProgressView("正在读取目录…") }
                }
                .onChangeCompat(of: pages.count) { count in
                    if count > currentPage { proxy.scrollTo(currentPage, anchor: .center) }
                }
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .task {
            guard let source else { return }
            do {
                let items = try await source.catalog()
                if !Task.isCancelled { pages = items }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}