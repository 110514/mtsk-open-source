import SwiftUI

/// 本地书阅读器的全屏呈现状态与打开前准备（EPUB 版式 / 漫画识别 / 预加载分页）。
///
/// 书架分区和本地书详情各自持有一份控制器：
/// - 书架直接点书：由书架分区呈现阅读器，封面从书架格子翻开；
/// - 详情页点「阅读」或目录章节：由详情页自己呈现阅读器（封面从详情页封面翻开）。
///
/// 详情页不再回调书架分区去改它的状态：书架分区承载着 `navigationDestination(item: $detailBook)`，
/// 在详情页可见时刷新它的状态会重新求值导航目标，导致详情页被再次推入、需要多返回一次。
@MainActor
final class LocalBookReaderController: ObservableObject {
    @Published var readingBook: LocalBook? {
        didSet {
            guard readingBook == nil, oldValue != nil else { return }
            resetAfterClose()
        }
    }
    @Published private(set) var openingBookID: String?
    @Published private(set) var comicBookIDs: Set<String> = []
    @Published private(set) var epubSpineLayout = EPUBPublicationParser.SpineLayout.unknown
    @Published private(set) var preloadedPaging: (bookID: String, store: LocalBookPagingStore)?
    @Published private(set) var readerInitialChapter: Int?
    @Published private(set) var readerInitialChapterPath: String?
    @Published private(set) var opensPDFComic = false
    private(set) var lastOpenedID: String?

    /// 是否从本地书详情页打开：是则封面锚点取详情页封面（`detail:{detailBookID}`）。
    private let opensFromDetail: Bool

    init(opensFromDetail: Bool) {
        self.opensFromDetail = opensFromDetail
    }

    /// 打开一本书；可带目录里点选的章节（`nil` 表示按上次进度继续）。
    func open(
        _ book: LocalBook,
        in library: LocalBookLibrary,
        initialChapter: Int? = nil,
        initialChapterPath: String? = nil,
        asPDFComic: Bool = false
    ) {
        guard openingBookID == nil, readingBook == nil, !BookOpenAnimator.shared.isAnimating else { return }
        // 用哪个阅读器：手动入口优先，其次用户选择的阅读模式，最后才看自动判定结果。
        let readingMode = LocalBookReadingMode.stored(bookID: book.id)
        opensPDFComic = book.format == .pdf && (asPDFComic || readingMode == .comic)
        readerInitialChapter = initialChapter
        readerInitialChapterPath = initialChapterPath
        if book.format.isMOBIComic {
            // MOBI / AZW3 只有图片漫画一条路：不判定、不预分页，直接进漫画阅读器。
            comicBookIDs.insert(book.id)
            present(book, in: library)
            return
        }
        guard book.format == .epub else {
            if book.format == .pdf, !opensPDFComic, !asPDFComic, readingMode == .auto {
                let url = LocalBookFiles.directory(book.id).appendingPathComponent("original.pdf")
                if let kind = LocalPDFContentKindDetector.cachedKind(bookID: book.id) {
                    opensPDFComic = kind == .comic
                } else if FileManager.default.fileExists(atPath: url.path) {
                    // 首次打开：判定完再呈现，避免开着正文阅读器时被换掉、丢掉阅读位置。
                    openingBookID = book.id
                    Task { [weak self] in
                        let kind = await Task.detached(priority: .userInitiated) {
                            LocalPDFContentKindDetector.detect(url: url, bookID: book.id)
                        }.value
                        guard let self, !Task.isCancelled else { return }
                        self.opensPDFComic = kind == .comic
                        self.openingBookID = nil
                        self.present(book, in: library)
                    }
                    return
                }
            }
            present(book, in: library)
            return
        }
        let root = LocalBookReaderView.contentRoot(for: book, in: library)
        openingBookID = book.id
        Task { [weak self] in
            let (layout, isComic) = await Task.detached(priority: .userInitiated) {
                let layout = (try? EPUBPublicationParser.spineLayout(in: root)) ?? .unknown
                // 漫画阅读器只支持书脊章节。书脊外的目录项交给原书浏览处理。
                let canOpenAsComic = initialChapterPath == nil || initialChapter != nil
                let isComic: Bool
                switch readingMode {
                case .comic:
                    isComic = canOpenAsComic
                case .text:
                    isComic = false
                case .auto:
                    // 「原页」偏好只决定正文怎么排版，不再替用户否决漫画判定。
                    isComic = canOpenAsComic && !layout.containsFixedPage && LocalComicPages.isComic(book, root: root)
                }
                return (layout, isComic)
            }.value
            guard let self, !Task.isCancelled else { return }
            if isComic { self.comicBookIDs.insert(book.id) } else { self.comicBookIDs.remove(book.id) }
            self.openingBookID = nil
            self.present(book, in: library, epubSpineLayout: layout)
        }
    }

    /// 阅读器内切换阅读方式：记下模式并就地换阅读器，不重新翻开封面。
    func applyReadingMode(_ mode: LocalBookReadingMode, for book: LocalBook, in library: LocalBookLibrary) {
        LocalBookReadingMode.store(mode, bookID: book.id)
        // MOBI / AZW3 只有漫画一条路，正文模式对它没有意义。
        guard book.format != .txt, !book.isMOBIComic else { return }
        let epubRoot = book.format == .epub ? LocalBookReaderView.contentRoot(for: book, in: library) : nil
        let pdfURL = book.format == .pdf
            ? LocalBookFiles.directory(book.id).appendingPathComponent("original.pdf")
            : nil
        Task { [weak self] in
            let isComic = await LocalBookReadingKindResolver.resolveIsComic(
                mode: mode, book: book, epubRoot: epubRoot, pdfURL: pdfURL
            )
            guard let self else { return }
            switch book.format {
            case .pdf:
                self.opensPDFComic = isComic
            case .epub:
                if isComic { self.comicBookIDs.insert(book.id) } else { self.comicBookIDs.remove(book.id) }
            case .txt, .mobi, .azw3:
                break
            }
        }
    }

    /// 从详情页打开：带章节时直接弹出（目录没有可见封面），否则从详情页封面翻开。
    func openFromDetail(_ book: LocalBook, in library: LocalBookLibrary, chapter: ChapterItem?) {
        guard let chapter else {
            open(book, in: library)
            return
        }
        switch book.format {
        case .epub:
            let root = LocalBookReaderView.contentRoot(for: book, in: library)
            if case .chapter(let index) = try? LocalBookNavigationTarget.resolve(chapter.url, book: book, root: root) {
                open(book, in: library, initialChapter: index, initialChapterPath: chapter.url)
            } else {
                // 保留原路径，阅读器会打开附录等资源，或显示解析错误。
                open(book, in: library, initialChapterPath: chapter.url)
            }
        case .txt:
            let index = book.chapters.firstIndex(where: { $0.path == chapter.url }) ?? chapter.index
            open(book, in: library, initialChapter: book.chapters.indices.contains(index) ? index : nil)
        case .pdf:
            open(book, in: library, initialChapter: chapter.index)
        case .mobi, .azw3:
            // 目录条目就是页码，与 PDF 漫画一致。
            open(book, in: library, initialChapter: chapter.index)
        }
    }

    /// 阅读器的返回：合上封面再缩回来源页。返回 false 时阅读器自己 dismiss。
    func close(_ book: LocalBook) -> Bool {
        guard readingBook?.id == book.id, let lastOpenedID else { return false }
        return BookOpenAnimator.shared.close(bookID: lastOpenedID, pop: { [weak self] in
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { self?.readingBook = nil }
        })
    }

    /// 书架格子封面的锚点 ID（本地书与在线书共用锚点表，加前缀避免撞 ID）。
    static func shelfAnchorID(_ book: LocalBook) -> String { "local:\(book.id)" }

    /// 封面锚点：从详情页打开用详情页封面，书架上直接打开用书架格子封面。
    private static func anchorID(for book: LocalBook, opensFromDetail: Bool) -> String {
        opensFromDetail ? "detail:\(book.detailBookID)" : shelfAnchorID(book)
    }

    private func present(
        _ book: LocalBook,
        in library: LocalBookLibrary,
        epubSpineLayout: EPUBPublicationParser.SpineLayout = .unknown
    ) {
        self.epubSpineLayout = epubSpineLayout
        let preference = UserDefaults.standard.object(forKey: book.originalEPUBPreferenceKey) as? Bool
        let opensOriginal = book.format == .epub && (preference ?? epubSpineLayout.isEntirelyFixed)
        if book.format != .pdf, !opensOriginal, !comicBookIDs.contains(book.id), !book.chapters.isEmpty {
            let store = LocalBookPagingStore(book: book)
            let initialChapter = min(max(0, readerInitialChapter ?? book.chapterIndex), max(0, book.chapters.count - 1))
            let effectiveFanjianMode = book.fanjianMode.flatMap { (0...2).contains($0) ? $0 : nil }
                ?? UserDefaults.standard.integer(forKey: "fanjianZi")
            let transform = ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original
            Task { await store.load(index: initialChapter, count: book.chapters.count, transform: transform) }
            preloadedPaging = (book.id, store)
        } else {
            preloadedPaging = nil
        }
        // 目录页没有可见封面，不能截取下层详情页或书架的位置。
        if readerInitialChapter != nil || readerInitialChapterPath != nil {
            lastOpenedID = nil
            readingBook = book
            return
        }
        let anchor = Self.anchorID(for: book, opensFromDetail: opensFromDetail)
        lastOpenedID = anchor
        let animated = BookOpenAnimator.shared.open(
            bookID: anchor,
            appearanceBookID: LocalBookReaderView.initialAppearanceBookID(for: book, epubSpineLayout: epubSpineLayout)
        ) { [weak self] in
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { self?.readingBook = book }
        }
        if !animated { readingBook = book }
    }

    private func resetAfterClose() {
        preloadedPaging = nil
        readerInitialChapter = nil
        readerInitialChapterPath = nil
        if let opened = lastOpenedID { BookOpenAnimator.shared.forgetCover(bookID: opened) }
        lastOpenedID = nil
    }
}

/// 本地书阅读器的全屏内容（正文 / 原书排版 / 纯图片漫画）。
struct LocalBookReaderCover: View {
    @ObservedObject var controller: LocalBookReaderController
    let book: LocalBook
    @ObservedObject var library: LocalBookLibrary

    var body: some View {
        Group {
            if controller.opensPDFComic || controller.comicBookIDs.contains(book.id) {
                // 本地漫画唯一宿主：PDF 与 EPUB 的差异由适配器解析，这里不再分派。
                LocalComicReaderView(
                    book: book,
                    library: library,
                    initialChapter: controller.readerInitialChapter
                )
            } else {
                LocalBookReaderView(
                    book: book,
                    library: library,
                    epubSpineLayout: controller.epubSpineLayout,
                    preloadedPaging: controller.preloadedPaging?.bookID == book.id ? controller.preloadedPaging?.store : nil,
                    initialChapter: controller.readerInitialChapter,
                    initialChapterPath: controller.readerInitialChapterPath,
                    onChangeReadingMode: { mode in controller.applyReadingMode(mode, for: book, in: library) }
                )
            }
        }
        // 全屏模态在 iOS 15/16 不继承自定义环境，这里显式传入。
        .environment(\.bookCloseAction, BookCloseAction { controller.close(book) })
        .readerSystemStatusBarHost(defaultColorScheme: nil)
    }
}
