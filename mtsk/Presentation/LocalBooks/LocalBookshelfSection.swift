import SwiftUI
import ImageIO

struct LocalBookshelfSection: View {
    @ObservedObject var library: LocalBookLibrary
    /// 在线书 + 本地书按当前排序模式与置顶顺序合并后的完整列表。
    let entries: [BookshelfShelfEntry]
    let focusedOnlineBookID: String?
    var staggerEnabled = false
    let onlineListRow: (BookshelfItemViewData, Bool) -> AnyView
    let onlineCoverRow: (BookshelfItemViewData, Bool, AppBookCoverPreset) -> AnyView
    let isEditing: Bool
    let displayMode: BookshelfDisplayMode
    let viewportWidth: CGFloat
    @Binding var requestedOpenBookID: String?
    var customGroups: [BookshelfCustomGroup] = []
    var onToast: ((String) -> Void)? = nil
    var onCreateGroupAndMove: ((String) -> Void)? = nil
    var authorSearchFactory: ((String) -> AnyView)? = nil
    @AppStorage("bs_tapCoverOpensDetail") private var tapCoverOpensDetail = false
    @ObservedObject private var rowCustomization = BookshelfRowCustomizationStore.shared
    @ObservedObject private var coverCustomization = BookshelfRowCustomizationStore.forCover
    @Environment(\.dynamicTypeSize) private var rowTypeSize
    let selectedBookIDs: Set<String>
    let canChangeSelection: Bool
    let onSelectBook: (String) -> Void
    let onRemoveBook: (LocalBook) async -> Bool
    /// 与在线书架共用同一个展开会话：同一时间整个书架只展开一行，也共用抽屉手势门禁。
    let swipeSession: BookshelfSwipeSession
    let detailZoomNamespace: Namespace.ID
    let pinnedBookIDs: [String]
    let onTogglePin: (String) -> Void
    @State private var readingBook: LocalBook?
    /// 打开前在后台读取版式及识别漫画，呈现时直接使用结果。
    @State private var comicBookIDs: Set<String> = []
    @State private var epubSpineLayout = EPUBPublicationParser.SpineLayout.unknown
    @State private var openingBookID: String?
    @State private var recognizingBook: LocalBook?
    @State private var lastOpenedID: String?
    @State private var preloadedPaging: (bookID: String, store: LocalBookPagingStore)?
    @State private var detailBook: LocalBook?
    @State private var readerInitialChapter: Int?
    @State private var readerInitialChapterPath: String?

    private func open(_ book: LocalBook, initialChapter: Int? = nil, initialChapterPath: String? = nil) {
        guard openingBookID == nil, readingBook == nil, !BookOpenAnimator.shared.isAnimating else { return }
        readerInitialChapter = initialChapter
        readerInitialChapterPath = initialChapterPath
        guard book.format == .epub else { present(book); return }
        let preference = UserDefaults.standard.object(forKey: book.originalEPUBPreferenceKey) as? Bool
        let root = LocalBookReaderView.contentRoot(for: book, in: library)
        openingBookID = book.id
        Task {
            let (layout, isComic) = await Task.detached(priority: .userInitiated) {
                let layout = (try? EPUBPublicationParser.spineLayout(in: root)) ?? .unknown
                // 漫画阅读器只支持书脊章节。书脊外的目录项交给原书浏览处理。
                let canOpenAsComic = initialChapterPath == nil || initialChapter != nil
                let isComic = canOpenAsComic && preference != true && !layout.containsFixedPage && LocalComicPages.isComic(book, root: root)
                return (layout, isComic)
            }.value
            if isComic { comicBookIDs.insert(book.id) } else { comicBookIDs.remove(book.id) }
            openingBookID = nil
            present(book, epubSpineLayout: layout)
        }
    }

    /// 与在线书架一样翻开封面，铺满屏幕时无动画弹出阅读器；不能播放时照常弹出。
    private func present(_ book: LocalBook, epubSpineLayout: EPUBPublicationParser.SpineLayout = .unknown) {
        LastActualReadingStore.shared.record(
            bookID: book.id,
            sourceID: "",
            mediaKind: comicBookIDs.contains(book.id) ? "comic" : "text",
            isLocal: true
        )
        self.epubSpineLayout = epubSpineLayout
        let preference = UserDefaults.standard.object(forKey: book.originalEPUBPreferenceKey) as? Bool
        let opensOriginal = book.format == .epub && (preference ?? epubSpineLayout.isEntirelyFixed)
        if book.format != .pdf, !opensOriginal, !comicBookIDs.contains(book.id), !book.chapters.isEmpty {
            let store = LocalBookPagingStore(book: book)
            let initialChapter = min(max(0, readerInitialChapter ?? book.chapterIndex), max(0, book.chapters.count - 1))
            let transform = ReadAloudTextTransform(rawValue: UserDefaults.standard.integer(forKey: "fanjianZi")) ?? .original
            Task { await store.load(index: initialChapter, count: book.chapters.count, transform: transform) }
            preloadedPaging = (book.id, store)
        } else {
            preloadedPaging = nil
        }
        // 目录页没有可见封面，不能截取下层详情页或书架的位置。
        if detailBook != nil, readerInitialChapter != nil || readerInitialChapterPath != nil {
            lastOpenedID = nil
            readingBook = book
            return
        }
        let anchor = detailBook?.id == book.id ? "detail:\(book.detailBookID)" : Self.anchorID(book)
        lastOpenedID = anchor
        let animated = BookOpenAnimator.shared.open(bookID: anchor) {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { readingBook = book }
        }
        if !animated { readingBook = book }
    }

    /// 阅读器的返回：合上封面再缩回书架。返回 false 时阅读器自己 dismiss。
    private func close(_ book: LocalBook) -> Bool {
        guard readingBook?.id == book.id, let lastOpenedID else { return false }
        return BookOpenAnimator.shared.close(bookID: lastOpenedID, pop: {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { readingBook = nil }
        })
    }

    /// 本地书与在线书共用封面锚点表，加前缀避免撞 ID。
    private static func anchorID(_ book: LocalBook) -> String { "local:\(book.id)" }
    @State private var deletingBook: LocalBook?

    private func openFromDetail(_ book: LocalBook, chapter: ChapterItem?) {
        guard let chapter else {
            open(book)
            return
        }
        switch book.format {
        case .epub:
            let root = LocalBookReaderView.contentRoot(for: book, in: library)
            if case .chapter(let index) = try? LocalBookNavigationTarget.resolve(chapter.url, book: book, root: root) {
                open(book, initialChapter: index, initialChapterPath: chapter.url)
            } else {
                // 保留原路径，阅读器会打开附录等资源，或显示解析错误。
                open(book, initialChapterPath: chapter.url)
            }
        case .txt:
            let index = book.chapters.firstIndex(where: { $0.path == chapter.url }) ?? chapter.index
            open(book, initialChapter: book.chapters.indices.contains(index) ? index : nil)
        case .pdf:
            open(book, initialChapter: chapter.index)
        }
    }

    private func handleBookTap(_ book: LocalBook) {
        if tapCoverOpensDetail {
            detailBook = book
        } else {
            open(book)
        }
    }

    private var listColumns: [GridItem] {
        ShelfCustomRowMetrics.columns(for: viewportWidth)
    }

    private var displayedBooks: [LocalBook] {
        entries.compactMap { entry in
            if case .local(let book) = entry { return book }
            return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !entries.isEmpty {
                if displayMode == .cover {
                    coverEntries
                        .padding(.bottom, AppSpacing.standard)
                } else {
                    listEntries
                }
            }
        }
        .foregroundStyle(Color.primary)
        .sheet(item: $recognizingBook) { book in
            LocalTXTChapterEditor(book: book, library: library)
        }
        .compatibleNavigationDestination(item: $detailBook) { book in
            LocalBookDetailRoute(
                book: book,
                library: library,
                authorSearchFactory: authorSearchFactory
            ) { openedBook, chapter in
                openFromDetail(openedBook, chapter: chapter)
            }
            .appZoomDestination(id: BookshelfShelfEntry.local(book).id, in: detailZoomNamespace)
        }
        .fullScreenCover(item: $readingBook) { book in
            // 纯图片 EPUB 按漫画打开（竖向滚动，轻点显示返回栏），其余走正文阅读器。
            Group {
                if comicBookIDs.contains(book.id) {
                    LocalComicReaderView(book: book, library: library, initialChapter: readerInitialChapter)
                } else {
                    LocalBookReaderView(
                        book: book,
                        library: library,
                        epubSpineLayout: epubSpineLayout,
                        preloadedPaging: preloadedPaging?.bookID == book.id ? preloadedPaging?.store : nil,
                        initialChapter: readerInitialChapter,
                        initialChapterPath: readerInitialChapterPath
                    )
                }
            }
            // 全屏模态在 iOS 15/16 不继承自定义环境，这里显式传入。
            .environment(\.bookCloseAction, BookCloseAction { close(book) })
            .readerSystemStatusBarHost(defaultColorScheme: nil)
        }
        .onChangeCompat(of: readingBook?.id) { id in
            if id == nil {
                preloadedPaging = nil
                readerInitialChapter = nil
                readerInitialChapterPath = nil
                if let opened = lastOpenedID { BookOpenAnimator.shared.forgetCover(bookID: opened) }
                lastOpenedID = nil
            }
        }
        .onChangeCompat(of: requestedOpenBookID) { id in
            guard let id else { return }
            requestedOpenBookID = nil
            if !isEditing, let book = displayedBooks.first(where: { $0.id == id }) { open(book) }
        }
        .alert("删除本地书籍？", isPresented: Binding(get: { deletingBook != nil }, set: { if !$0 { deletingBook = nil } }), presenting: deletingBook) { book in
            Button("取消", role: .cancel) { deletingBook = nil }
            Button("删除", role: .destructive) {
                Task { _ = await onRemoveBook(book) }
                deletingBook = nil
            }
        } message: { _ in Text("将删除应用内的书籍、资源和阅读进度，原始文件不受影响。") }
    }
    @ViewBuilder
    private func localBookCell<Card: View>(_ book: LocalBook, @ViewBuilder card: @escaping () -> Card) -> some View {
        let identifier = "bookshelf.local.\(book.id)"
        if isEditing {
            BookshelfSelectionButton(title: book.title, identifier: identifier,
                isSelected: selectedBookIDs.contains(book.id), isCover: displayMode == .cover,
                action: { onSelectBook(book.id) }, label: card)
                .disabled(!canChangeSelection)
        } else {
            Button {
                guard !BookshelfSwipeGate.isDrawerDragging,
                      !BookshelfSwipeGate.shouldSuppressTap() else { return }
                handleBookTap(book)
            } label: { card() }
            .buttonStyle(AppRowHighlightButtonStyle())
            .accessibilityIdentifier(identifier)
            .contextMenu { localBookshelfContextMenu(book) }

        }
    }

    /// 本地书列表行左滑：与在线书共用同一套「置顶 / 详情 / 删除」动作与手势门禁。
    @ViewBuilder
    private func localListCell(_ book: LocalBook) -> some View {
        let swipeID = BookshelfPinStore.localKey(book.id)
        let identifier = "bookshelf.local.\(book.id)"
        let presentation = ShelfCustomRowMetrics.presentation(
            viewportWidth: viewportWidth, editing: isEditing, size: rowTypeSize,
            configuration: rowCustomization.configuration,
            values: ShelfCustomRowValues(local: book)
        )
        if isEditing {
            localBookCell(book) { localListRow(book, presentation: presentation) }
        } else {
            BookshelfSwipeRow(
                session: swipeSession,
                rowHeight: presentation.rowHeight,
                isPinned: pinnedBookIDs.contains(swipeID),
                onPin: { onTogglePin(swipeID) },
                onDetail: { detailBook = book },
                onDelete: { deletingBook = book },
                onTap: { open(book) },
                onTapCover: tapCoverOpensDetail ? { detailBook = book } : nil
            ) { coverAction in
                localListRow(book, presentation: presentation, coverAction: coverAction)
                    .contextMenu { localBookshelfContextMenu(book) }
                    .accessibilityElement(children: coverAction == nil ? .combine : .contain)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("轻点继续阅读，左滑置顶、查看详情或删除，长按置顶、查看详情、移动分组或删除")
                    .accessibilityIdentifier(identifier)
            }
        }
    }

    @ViewBuilder
    private var listEntries: some View {
        if ShelfListAppearanceKind.active.usesInkLayout {
            LazyVGrid(columns: listColumns, alignment: .leading, spacing: 0) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    detailZoomable(entry) { listEntry(entry) }
                        .inkStaggeredAppear(index: index, enabled: staggerEnabled)
                }
            }
            .background(ShelfListAppearanceKind.active.hasTransparentBackground ? Color.clear : InkPaper.canvas)
            .padding(.top, AppSpacing.xSmall)
            .padding(.bottom, AppSpacing.large)
        } else {
            LazyVGrid(columns: listColumns, alignment: .leading, spacing: 0) {
                ForEach(entries) { entry in
                    detailZoomable(entry) { listEntry(entry) }
                }
            }
            .background(Color(.systemBackground))
            .padding(.top, AppSpacing.xSmall)
            .padding(.bottom, AppSpacing.large)
        }
    }

    @ViewBuilder
    private var coverEntries: some View {
        // 灯下的彩色书封网格与列表模式共用同一个浮入开关：首次出现逐格上浮，其余主题关闭时为原样。
        BookshelfCoverGrid(viewportWidth: viewportWidth,
                           booksPerRow: coverCustomization.configuration.booksPerRow) { preset in
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                detailZoomable(entry) { coverEntry(entry, preset: preset) }
                    .inkStaggeredAppear(index: index, enabled: staggerEnabled)
            }
        }
    }

    @ViewBuilder
    private func detailZoomable<Content: View>(
        _ entry: BookshelfShelfEntry,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if isEditing {
            content()
        } else {
            content().appZoomSource(id: entry.id, in: detailZoomNamespace)
        }
    }

    @ViewBuilder
    private func listEntry(_ entry: BookshelfShelfEntry) -> some View {
        switch entry {
        case .online(let item):
            onlineListRow(item, focusedOnlineBookID == item.bookID)
        case .local(let book):
            localListCell(book)
        }
    }

    @ViewBuilder
    private func coverEntry(_ entry: BookshelfShelfEntry, preset: AppBookCoverPreset) -> some View {
        switch entry {
        case .online(let item):
            onlineCoverRow(item, focusedOnlineBookID == item.bookID, preset)
        case .local(let book):
            localBookCell(book) { localCoverCard(book, preset: preset) }
        }
    }

    @ViewBuilder
    private func localBookshelfContextMenu(_ book: LocalBook) -> some View {
        let key = BookshelfPinStore.localKey(book.id)
        let isPinned = pinnedBookIDs.contains(key)
        Button { onTogglePin(key) } label: {
            Label(isPinned ? "取消置顶" : "置顶", systemImage: isPinned ? "pin.slash" : "pin")
        }
        Button { detailBook = book } label: { Label("书籍详情", systemImage: "info.circle") }
        BookshelfMoveGroupMenu(
            bookID: key,
            currentGroupID: book.groupID,
            customGroups: customGroups,
            onSelectGroup: { groupID in move(book, to: groupID) },
            onCreateAndMove: onCreateGroupAndMove.map { handler in { handler(book.id) } }
        )
        if book.format == .txt {
            Button { recognizingBook = book } label: { Label("重新识别目录", systemImage: "list.bullet.rectangle") }
        }
        Button(role: .destructive) { deletingBook = book } label: { Label("删除本地书籍", systemImage: "trash") }
    }

    @ViewBuilder
    private func localListRow(
        _ book: LocalBook, presentation: ShelfRowPresentation, coverAction: (() -> Void)? = nil
    ) -> some View {
        ShelfCustomListRow(presentation: presentation) {
            localListCover(book, action: coverAction)
        }
    }

    @ViewBuilder
    private func localListCover(_ book: LocalBook, action: (() -> Void)?) -> some View {
        if let action {
            Button(action: action) { localCover(book, preset: .shelfRow) }
                .buttonStyle(.plain)
                .accessibilityLabel("查看《\(book.title)》详情")
                .accessibilityIdentifier("bookshelf.cover.detail.\(book.title)")
        } else {
            localCover(book, preset: .shelfRow)
        }
    }

    private func localCoverCard(_ book: LocalBook, preset: AppBookCoverPreset) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            localCover(book, preset: preset)
            ShelfRowFieldsView(presentation: localCoverPresentation(book, preset: preset))
        }
        .frame(width: preset.width, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// 本地书封文字区：与在线书共用书封自定义配置和自适应缩放规则。
    private func localCoverPresentation(_ book: LocalBook, preset: AppBookCoverPreset) -> ShelfRowPresentation {
        ShelfCoverTextMetrics.presentation(
            viewportWidth: viewportWidth, appearance: .active, itemWidth: preset.width, size: rowTypeSize,
            configuration: coverCustomization.configuration,
            values: ShelfCustomRowValues(local: book)
        )
    }

    /// 经典：原来的系统灰占位 + 发丝描边。新版：和在线书同一套纸墨封面（暖色占位、投影、书脊）。
    private func localCover(_ book: LocalBook, preset: AppBookCoverPreset) -> some View {
        let ink = AppSkinLayout.active.localShelf.isInk
        let cornerRadius = ink ? max(6, preset.cornerRadius) : preset.cornerRadius
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let cover = LocalBookCover(book: book, width: preset.width, height: preset.height)
            .frame(width: preset.width, height: preset.height)
            .clipShape(shape)
        return Group {
            if ink {
                cover
                    .overlay(shape.stroke(InkPaper.hairline, lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.14), radius: 4, x: 0, y: 3)
                    .shadow(color: .black.opacity(0.06), radius: 1, x: 0, y: 1)
            } else {
                cover.overlay(shape.strokeBorder(AppPalette.hairline, lineWidth: 0.6))
            }
        }
        .bookCoverAnchor(Self.anchorID(book))
    }

    private func progressText(_ book: LocalBook) -> String {
        if book.format == .pdf { return "读到第 \(book.chapterIndex + 1) 页 · PDF" }
        let title = book.chapters.indices.contains(book.chapterIndex) ? book.chapters[book.chapterIndex].title : "继续阅读"
        // 与阅读器页脚同一份算法：章序 + 章内进度，再折算总章数。
        // 与阅读器页脚同样保留一位小数，避免 21.6% 被四舍五入成 22% 后看起来不一致。
        let percent = String(format: "%.1f", book.storedWholeBookProgress * 100)
        return "\(title) · \(percent)%"
    }

    private func move(_ book: LocalBook, to groupID: String?) {
        Task {
            do {
                try await library.move(id: book.id, toGroupID: groupID)
                onToast?(String(localized: "已移动书籍分组"))
            } catch {
                onToast?(String(localized: "移动失败：\(error.localizedDescription)"))
            }
        }
    }
}

struct LocalBookCover: View {
    let book: LocalBook
    var width: CGFloat = 60
    var height: CGFloat = 84
    @State private var image: UIImage?
    @State private var placeholderSince: TimeInterval?

    init(book: LocalBook, width: CGFloat = 60, height: CGFloat = 84) {
        self.book = book
        self.width = width
        self.height = height
        if let path = book.effectiveCoverPath,
           let cached = RecentCoverImages.cache.object(forKey: Self.cacheKey(path: path, width: width, height: height)) {
            _image = State(initialValue: cached)
        } else {
            _image = State(initialValue: nil)
        }
    }

    private static func cacheKey(path: String, width: CGFloat, height: CGFloat) -> NSString {
        "local-book-cover|\(path)|\(width)x\(height)" as NSString
    }

    var body: some View {
        ZStack {
            if AppSkinLayout.active.localShelf.isInk {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: width, height: height)
                        .clipped()
                        .overlay(InkBookSpine(coverWidth: width))
                        .transition(.opacity)
                } else if AppBookCoverAppearanceKind.active.usesBundledInkCoverFallback {
                    // 夜阑：没有封面时用内置的水墨封面，同一本书永远挑到同一张。
                    YelanDefaultCoverView(seed: "\(book.id)" + book.title, width: width,
                                          height: height, cornerRadius: 6)
                        .overlay(alignment: .bottom) {
                            Text(book.format.rawValue.uppercased())
                                .font(.system(size: 8, weight: .bold, design: .rounded))
                                .tracking(0.6)
                                .foregroundStyle(Color.white.opacity(0.85))
                                .padding(.bottom, 7)
                                .padding(.leading, 5)
                        }
                } else {
                    InkPlaceholderCover(title: book.title, kind: .text,
                                        width: width, height: height, cornerRadius: 6)
                        .overlay(alignment: .bottom) {
                            Text(book.format.rawValue.uppercased())
                                .font(.system(size: 8, weight: .bold, design: .rounded))
                                .tracking(0.6)
                                .foregroundStyle(Color.white.opacity(0.85))
                                .padding(.bottom, 7)
                                .padding(.leading, 5)
                        }
                }
            } else {
                Color(.secondarySystemBackground)
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: width, height: height)
                        .clipped()
                        .transition(.opacity)
                }
                else {
                    VStack(spacing: AppSpacing.small) {
                        Image(systemName: book.format == .pdf ? "doc.richtext" : "book.closed").font(.title2)
                        Text(book.format.rawValue.uppercased()).font(.caption2.weight(.semibold))
                    }.foregroundStyle(.secondary)
                }
            }
        }
        .task(id: book.effectiveCoverPath) {
            guard let path = book.effectiveCoverPath else {
                image = nil
                placeholderSince = nil
                return
            }
            let key = Self.cacheKey(path: path, width: width, height: height)
            // 书架行在原生左滑/重排时会重建 SwiftUI 根视图：命中最近封面缓存时首帧直接复用，
            // 不再先清空成占位图再异步读盘，避免整行（封面位）闪烁。
            if let cached = RecentCoverImages.cache.object(forKey: key) {
                image = cached
                placeholderSince = nil
                return
            }
            image = nil
            placeholderSince = ProcessInfo.processInfo.systemUptime
            let bookID = book.id
            let maxPixelSize = Int(height * 3)
            let thumbnail = await Task.detached(priority: .utility) {
                guard let url = try? LocalBookFiles.resource(path, in: LocalBookFiles.directory(bookID)),
                      let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixelSize, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil as UIImage? }
                return UIImage(cgImage: thumbnail)
            }.value
            guard !Task.isCancelled else { return }
            if let thumbnail {
                RecentCoverImages.store(thumbnail, forKey: key as String)
                CoverImageFadeIn.apply(placeholderSince: placeholderSince) { image = thumbnail }
            } else {
                image = nil
            }
            placeholderSince = nil
        }
    }
}
