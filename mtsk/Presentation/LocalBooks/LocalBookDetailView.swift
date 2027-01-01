import SwiftUI

/// 本地书详情入口：从 `LocalBookLibrary` 取数据，复用在线阅读书的详情页。
/// 详情页内的「阅读」和目录章节由本页自己以全屏模态呈现本地阅读器，
/// 不再回调书架分区（避免刷新承载详情导航目标的视图而让详情页再次入栈）。
struct LocalBookDetailRoute: View {
    @EnvironmentObject private var container: DependencyContainer
    @ObservedObject var library: LocalBookLibrary
    let book: LocalBook
    var authorSearchFactory: ((String) -> AnyView)? = nil
    var onOpenReader: ((LocalBook, ChapterItem?) -> Void)? = nil
    /// 呈现方自己接管阅读方式切换（阅读器内的详情面板就地换阅读器）；为空时按默认方式打开。
    var onChooseReadingMode: ((LocalBook, LocalBookReadingMode) -> Void)? = nil
    @StateObject private var reader = LocalBookReaderController(opensFromDetail: true)

    init(
        book: LocalBook,
        library: LocalBookLibrary,
        authorSearchFactory: ((String) -> AnyView)? = nil,
        onOpenReader: ((LocalBook, ChapterItem?) -> Void)? = nil,
        onChooseReadingMode: ((LocalBook, LocalBookReadingMode) -> Void)? = nil
    ) {
        self.book = book
        self.library = library
        self.authorSearchFactory = authorSearchFactory
        self.onOpenReader = onOpenReader
        self.onChooseReadingMode = onChooseReadingMode
    }

    var body: some View {
        LocalBookDetailHost(
            container: container,
            book: book,
            library: library,
            authorSearchFactory: authorSearchFactory,
            onChooseReadingMode: onChooseReadingMode ?? (onOpenReader == nil ? { openedBook, mode in
                LocalBookReadingMode.store(mode, bookID: openedBook.id)
                reader.open(openedBook, in: library)
            } : nil)
        ) { openedBook, chapter in
            if let onOpenReader {
                onOpenReader(openedBook, chapter)
            } else {
                reader.openFromDetail(openedBook, in: library, chapter: chapter)
            }
        }
        .fullScreenCover(item: $reader.readingBook) { readingBook in
            LocalBookReaderCover(controller: reader, book: readingBook, library: library)
        }
    }
}

private struct LocalBookDetailHost: View {
    @StateObject private var viewModel: BookDetailViewModel
    @ObservedObject var library: LocalBookLibrary
    let authorSearchFactory: ((String) -> AnyView)?
    let onChooseReadingMode: ((LocalBook, LocalBookReadingMode) -> Void)?
    let onOpenReader: (LocalBook, ChapterItem?) -> Void

    init(
        container: DependencyContainer,
        book: LocalBook,
        library: LocalBookLibrary,
        authorSearchFactory: ((String) -> AnyView)? = nil,
        onChooseReadingMode: ((LocalBook, LocalBookReadingMode) -> Void)?,
        onOpenReader: @escaping (LocalBook, ChapterItem?) -> Void
    ) {
        self.library = library
        self.authorSearchFactory = authorSearchFactory
        self.onChooseReadingMode = onChooseReadingMode
        self.onOpenReader = onOpenReader
        _viewModel = StateObject(wrappedValue: BookDetailViewModel(
            item: SearchBookItem.localBook(book),
            searchBooksUseCase: container.searchBooksUseCase,
            fetchBookDetailUseCase: container.fetchBookDetailUseCase,
            fetchChapterListUseCase: container.fetchChapterListUseCase,
            fetchChapterContentUseCase: container.fetchChapterContentUseCase,
            saveReadingProgressUseCase: container.saveReadingProgressUseCase,
            progressRepository: container.progressRepository,
            bookExtraRepository: container.bookExtraRepository,
            removeBookFromBookshelfUseCase: container.removeBookFromBookshelfUseCase,
            sourceRepository: container.sourceRepository,
            switchBookSourceUseCase: container.switchBookSourceUseCase,
            commitPreparedSourceSwitchUseCase: container.commitPreparedSourceSwitchUseCase,
            appLogger: container.logger,
            comicProgressRepository: container.comicReadingProgressRepository,
            localBook: book,
            localLibrary: library
        ))
    }

    var body: some View {
        BookDetailView(
            viewModel: viewModel,
            authorSearchFactory: authorSearchFactory,
            onOpenLocalReader: onOpenReader,
            onChooseLocalReadingMode: onChooseReadingMode
        )
            .task {
                guard let book = viewModel.localBook else { return }
                if book.format == .epub {
                    await library.refreshEPUBCatalogIfNeeded(id: book.id)
                    return
                }
                guard book.format == .pdf,
                      viewModel.chapterListViewModel?.chapters.isEmpty != false else { return }
                let pages = await Task.detached(priority: .userInitiated) {
                    LocalBookReaderView.pdfCatalog(for: book)
                }.value
                guard !Task.isCancelled else { return }
                viewModel.applyPDFCatalog(pages)
            }
            .onChangeCompat(of: library.books) { _ in
                Task { await viewModel.refreshReadingProgress() }
            }
    }
}

/// 本地书籍信息手动编辑表单：覆盖书名、作者、标签与简介。
struct LocalBookInfoEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var author: String
    @State private var tagsText: String
    @State private var introduction: String
    @State private var isSaving = false
    @State private var errorMessage: String?
    private let originalTags: [String]?
    private let initialTagsText: String
    private let onSave: @MainActor (String, String, [String]?, String?) async throws -> Void

    init(
        book: LocalBook,
        onSave: @escaping @MainActor (String, String, [String]?, String?) async throws -> Void
    ) {
        let initialTags = (book.tags ?? []).joined(separator: "、")
        _title = State(initialValue: book.title)
        _author = State(initialValue: book.author)
        _tagsText = State(initialValue: initialTags)
        _introduction = State(initialValue: book.introduction ?? "")
        self.originalTags = book.tags
        self.initialTagsText = initialTags
        self.onSave = onSave
    }

    /// 未修改标签文本时原样保留旧数组（避免拆分含空格的多词标签）；修改后按标点分隔并保留词内空格。
    static func resolvedTags(input: String, initialInput: String, original: [String]?) -> [String]? {
        guard input != initialInput else { return original }
        let parsed = LocalBookMatchedInfo.parseTags(input, splittingWhitespace: false)
        return parsed.isEmpty ? nil : parsed
    }

    private var canSave: Bool {
        !isSaving && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        CompatibleNavigationRoot {
            Form {
                Section("基本信息") {
                    TextField("书名（必填）", text: $title)
                        .accessibilityIdentifier("localBook.infoEditor.title")
                    TextField("作者", text: $author)
                        .accessibilityIdentifier("localBook.infoEditor.author")
                    TextField("标签（用逗号或顿号分隔）", text: $tagsText)
                        .accessibilityIdentifier("localBook.infoEditor.tags")
                }

                Section("简介") {
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $introduction)
                            .frame(minHeight: 140)
                            .accessibilityIdentifier("localBook.infoEditor.introduction")
                        if introduction.isEmpty {
                            Text("输入书籍简介（留空可清除）")
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .appSettingsSurface()
            .disabled(isSaving)
            .navigationTitle("编辑书籍信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(!canSave)
                        .accessibilityIdentifier("localBook.infoEditor.save")
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
    }

    private func save() {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !isSaving else { return }
        let finalTags = Self.resolvedTags(input: tagsText, initialInput: initialTagsText, original: originalTags)
        isSaving = true
        errorMessage = nil
        Task { @MainActor in
            defer { isSaving = false }
            do {
                try await onSave(trimmedTitle, author, finalTags, introduction)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
