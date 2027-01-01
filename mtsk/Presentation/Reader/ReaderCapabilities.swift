import Foundation

/// 阅读器能力配置：决定在线/本地/漫画阅读器显示哪些入口。
///
/// 阅读器外壳只读取这里的能力，不在各个面板里散落 `if isLocalBook`。
/// 已接入的消费点：顶栏书签（`ReaderTopBar.showsBookmark`）、底栏条目（`ReaderBottomBar.makeItems`）、
/// 目录书签/笔记页签与刷新按钮（`CatalogPageView.showsBookmarks/showsAnnotations/showsRefreshButton`）、
/// 本地阅读器听书入口（`LocalBookReaderView` 浮动听书钮与听书胶囊）。
struct ReaderCapabilities: Equatable, Sendable {
    var showsBookmarks: Bool
    var showsAnnotations: Bool
    var showsCatalogRefresh: Bool
    var showsSourceSwitch: Bool
    var showsChapterCache: Bool
    var showsReadAloud: Bool
    var showsOriginalLayout: Bool
    /// 漫画底栏的「翻页」入口（翻页方式菜单）。文字阅读器的翻页方式收在设置里，不占底栏。
    var showsPageTurnMenu: Bool = false

    static let online = ReaderCapabilities(
        showsBookmarks: true,
        showsAnnotations: true,
        showsCatalogRefresh: true,
        showsSourceSwitch: true,
        showsChapterCache: true,
        showsReadAloud: true,
        showsOriginalLayout: false
    )

    static func local(format: LocalBook.Format, usesOriginalEPUB: Bool) -> ReaderCapabilities {
        let readableText = format != .pdf && !usesOriginalEPUB
        return ReaderCapabilities(
            showsBookmarks: readableText,
            showsAnnotations: readableText,
            showsCatalogRefresh: false,
            showsSourceSwitch: false,
            showsChapterCache: false,
            // PDF 页面文字层可朗读（`LocalBookPublicationReader.speechText`），只有原始 EPUB 排版没有可朗读正文。
            showsReadAloud: !usesOriginalEPUB,
            showsOriginalLayout: format == .epub
        )
    }

    /// 在线漫画阅读器：目录、翻页、缓存、设置、换源；不提供书签、笔记与听书入口。
    static let comic = ReaderCapabilities(
        showsBookmarks: false,
        showsAnnotations: false,
        showsCatalogRefresh: false,
        showsSourceSwitch: true,
        showsChapterCache: true,
        showsReadAloud: false,
        showsOriginalLayout: false,
        showsPageTurnMenu: true
    )

    /// 本地 EPUB 漫画阅读器：接入漫画引擎后与 PDF 漫画同形——目录、翻页方式（滚动／平移／卡片）、
    /// 双页与阅读设置；不提供换源、缓存、书签、笔记与听书。
    static let localComic = ReaderCapabilities(
        showsBookmarks: false,
        showsAnnotations: false,
        showsCatalogRefresh: false,
        showsSourceSwitch: false,
        showsChapterCache: false,
        showsReadAloud: false,
        showsOriginalLayout: false,
        showsPageTurnMenu: true
    )

    /// 本地 PDF 漫画阅读器：复用在线漫画引擎，提供目录、翻页方式（滚动／平移／卡片）与阅读设置；
    /// 不提供换源、缓存、书签、笔记与听书。
    static let localPDFComic = ReaderCapabilities(
        showsBookmarks: false,
        showsAnnotations: false,
        showsCatalogRefresh: false,
        showsSourceSwitch: false,
        showsChapterCache: false,
        showsReadAloud: false,
        showsOriginalLayout: false,
        showsPageTurnMenu: true
    )
}
