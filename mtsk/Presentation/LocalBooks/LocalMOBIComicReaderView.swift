import SwiftUI
import UIKit

// 本地 MOBI / AZW3 漫画的页面来源与格式适配器。整本作为一个章节、一条图片记录映射一页，
// 图片按引擎请求的目标像素从记录里的原始字节解码；外壳、引擎、设置全部复用
// `ComicReaderView`（滚动／平移／卡片、双页、封面对齐、超分、缩放、四向手势、阅读设置）。
// 宿主 `LocalComicReaderView` 不认识 MOBI，解析与目录都收在 `LocalMOBIComicFormat` 里。

/// 本地 MOBI / AZW3 的页面来源：记录表只读一次，按页从文件读图片记录的原始字节再解码。
@MainActor
final class LocalMOBIPageSource: LocalComicPageSource {
    enum SourceError: LocalizedError {
        case unreadable

        var errorDescription: String? { "这一页图片无法读取，文件可能已损坏。" }
    }

    let book: LocalBook
    let bundle = ComicImageSourceBundle(sourceHeaders: [:], legadoSource: nil, authScope: "local-mobi")
    private let url: URL
    private var info: MOBIPublicationInfo?
    private var builtManifest: ComicChapterManifest?

    init(book: LocalBook, url: URL) {
        self.book = book
        self.url = url
    }

    var chapterCount: Int { 1 }

    func chapterTitle(_ index: Int) -> String { book.title }

    func knownPageCount(_ index: Int) -> Int? { info?.pages.count }

    /// 记录表在后台读一次：整本只有一个章节，页表随之固定。
    private func publication() async -> MOBIPublicationInfo? {
        if let info { return info }
        let url = self.url
        let loaded = await Task.detached(priority: .userInitiated) {
            try? MOBIPublication.read(at: url)
        }.value
        if let loaded { info = loaded }
        return loaded
    }

    func pageCount() async throws -> Int {
        guard let publication = await publication() else { throw SourceError.unreadable }
        return publication.pages.count
    }

    /// 目录按页列出：MOBI 没有可靠的章节结构，页码与 PDF 漫画同一套语义。
    func catalog() async throws -> [ChapterItem] {
        let count = try await pageCount()
        return (0..<count).map { index in
            ChapterItem(sourceID: "local", title: "第 \(index + 1) 页", url: "mobi-page-\(index)",
                        bookUrl: book.id, index: index)
        }
    }

    /// 整本在引擎里就是一个章节：页身份按页码生成，地址用 `local-mobi://`。
    func manifest(chapterIndex: Int) async -> ComicChapterManifest {
        if let builtManifest { return builtManifest }
        let count = max((try? await pageCount()) ?? 0, 0)
        let pages = (0..<count).map { index in
            ComicPage(
                pageID: "local-mobi-\(book.id)#page-\(index)",
                pageIndex: index,
                resource: ComicImageResource(
                    originalReference: "mobi-page-\(index)",
                    resolvedURL: "local-mobi://\(book.id)/page/\(index)",
                    hasRequestOptions: false,
                    isDataURL: false
                )
            )
        }
        let manifest = ComicChapterManifest(
            bookID: book.id,
            sourceID: "",
            chapterID: "mobi-\(book.id)",
            chapterURL: "local-mobi://\(book.id)",
            chapterIndex: chapterIndex,
            title: book.title,
            revision: String(count),
            pages: pages
        )
        builtManifest = manifest
        return manifest
    }

    /// 与引擎约定一致：滚动模式传显示宽度，分页模式传显示最长边。
    func load(page: ComicPage, maxPixelDimension: CGFloat, mode: ComicReadingMode) async throws -> UIImage {
        guard let publication = await publication(),
              publication.pages.indices.contains(page.pageIndex) else { throw SourceError.unreadable }
        let record = publication.pages[page.pageIndex]
        let url = self.url
        let requested = maxPixelDimension.isFinite ? maxPixelDimension : 1024
        let side = min(max(requested.rounded(.up), 64), 4096)
        let box = mode == .scroll
            ? CGSize(width: side, height: min(side * 4, 4096))
            : CGSize(width: side, height: side)
        guard let data = await Task.detached(priority: .userInitiated, operation: {
            try? MOBIPublication.imageData(at: url, page: record)
        }).value else { throw SourceError.unreadable }
        guard let image = await DisplayImageDecoder.shared.image(
            data: data, identity: page.pageID, size: box, scale: 1, sizing: .fit
        ) else { throw SourceError.unreadable }
        return image
    }
}

/// MOBI / AZW3 漫画的格式适配器：整本一个章节、目录列页码、进度按页码存。
@MainActor
final class LocalMOBIComicFormat: LocalComicFormat {
    private let book: LocalBook
    private let url: URL
    private var source: LocalMOBIPageSource?

    init(book: LocalBook, url: URL) {
        self.book = book
        self.url = url
    }

    var loadingText: String { "正在打开漫画…" }

    var customization: ComicReaderCustomization {
        ComicReaderCustomization(
            capabilities: .localComic,
            allowsChapterRefresh: false,
            // 图片就是原图，值得叠加超分；本地文件没有按章缓存，下载与批量缓存不进场。
            allowsUpscaleOption: true,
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
        let loader: LocalMOBIPageSource
        if let existing = source {
            loader = existing
        } else {
            loader = LocalMOBIPageSource(book: book, url: url)
            source = loader
        }
        let count = try await loader.pageCount()
        guard count > 0 else { throw MOBIPublicationError.noImages }
        guard !Task.isCancelled else { throw CancellationError() }
        let requested = initialChapter ?? book.chapterIndex
        let start = min(max(requested, 0), count - 1)
        let chapters = [
            ComicChapterDescriptor(
                index: 0,
                id: "mobi-\(book.id)",
                url: "local-mobi://\(book.id)",
                title: book.title
            )
        ]
        return LocalComicPreparation(
            source: loader,
            chapters: chapters,
            startChapter: 0,
            startPage: start,
            startProgress: 0,
            supportsUpscaling: true
        )
    }

    /// 进度沿用「chapter = 页码」约定，与本地 PDF 漫画一致。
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
        AnyView(LocalMOBICatalog(source: source, currentPage: current, onSelect: onSelect))
    }

    func releaseCachedPages() async { await source?.releaseCachedPages() }
}

private struct LocalMOBICatalog: View {
    let source: LocalMOBIPageSource?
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
                    .accessibilityIdentifier("localMOBIComic.catalog.\(page.index)")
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
