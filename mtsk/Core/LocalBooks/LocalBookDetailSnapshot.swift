import Foundation

struct LocalBookMatchedInfo: Sendable {
    let title: String?
    let author: String?
    let tags: [String]
    let introduction: String?

    static func parseTags(_ raw: String?, splittingWhitespace: Bool = true) -> [String] {
        var seen = Set<String>()
        var separators = CharacterSet(charactersIn: ",，|/、·").union(.newlines)
        if splittingWhitespace {
            separators.formUnion(.whitespaces)
        }
        return (raw ?? "")
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    init?(title: String? = nil, author: String?, category: String?, introduction: String?) {
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = trimmedTitle?.isEmpty == false ? trimmedTitle : nil
        let trimmedAuthor = author?.trimmingCharacters(in: .whitespacesAndNewlines)
        // 空作者视为缺失，避免把本地原有的作者覆盖成空串。
        self.author = (trimmedAuthor?.isEmpty == false && !SearchBookCoversUseCase.isUnknownAuthor(trimmedAuthor))
            ? trimmedAuthor : nil
        tags = Self.parseTags(category)
        self.introduction = introduction?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? introduction : nil
        if self.title == nil && self.author == nil && tags.isEmpty && self.introduction == nil { return nil }
    }
}

/// 本地书接入通用书籍详情页时，把 `LocalBook` 已有的信息映射成详情页使用的模型。
extension LocalBook {
    static let detailSourceID = "local-book"

    var detailBookID: String { LocalBookReadAloudSource.bookID(for: self) }

    var detailFormatName: String {
        switch format {
        case .pdf: return "PDF"
        case .epub: return "EPUB"
        case .txt: return "TXT"
        case .mobi: return "MOBI"
        case .azw3: return "AZW3"
        }
    }

    var detailCoverLocalPath: String? {
        guard let path = effectiveCoverPath else { return nil }
        return try? LocalBookFiles.resource(path, in: LocalBookFiles.directory(id)).path
    }

    var detailModel: BookDetailModel {
        let resolvedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTags = (tags ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return BookDetailModel(
            sourceID: Self.detailSourceID,
            sourceName: "本地书籍",
            title: resolvedTitle.isEmpty ? "未命名书籍" : title,
            bookName: resolvedTitle.isEmpty ? "未命名书籍" : title,
            author: resolvedAuthor.isEmpty ? nil : author,
            cover: nil,
            desc: introduction,
            category: resolvedTags.isEmpty ? detailFormatName : resolvedTags.joined(separator: " · "),
            status: "本地文件",
            lastChapterTitle: catalogEntries.last?.title,
            updateTime: nil,
            chapterListUrl: nil,
            url: nil
        )
    }

    var detailProgressEntry: ReadingProgressEntry? {
        guard lastReadAt != nil || chapterIndex > 0 || progression > 0 || textOffset != nil else {
            return nil
        }
        let safeChapter = min(max(chapterIndex, 0), max(chapters.count - 1, 0))
        var current = chapters.indices.contains(safeChapter) ? chapters[safeChapter] : nil
        if format == .epub, !navigation.isEmpty, let target = lastResourcePath ?? current?.path {
            let document = LocalBookFiles.documentPath(target)
            current = navigation.first { $0.path == target }
                ?? navigation.first { LocalBookFiles.documentPath($0.path) == document }
                ?? current
        }
        let path: String = {
            if format == .pdf { return "pdf-page-\(max(chapterIndex, 0))" }
            return current?.path ?? lastResourcePath ?? ""
        }()
        let chapterTitle: String = {
            if format == .pdf { return "第 \(max(chapterIndex, 0) + 1) 页" }
            return current?.title ?? title
        }()
        return ReadingProgressEntry(
            bookID: detailBookID,
            bookTitle: title,
            author: author,
            coverURL: "",
            coverLocalPath: detailCoverLocalPath ?? "",
            chapterURL: path,
            chapterTitle: chapterTitle,
            offset: progression,
            createdAt: importedAt,
            updatedAt: lastReadAt ?? importedAt,
            locator: nil,
            isInBookshelf: true
        )
    }

    /// 与本地阅读器目录使用同一套章节集合：TXT/重排 EPUB 用 catalogEntries。
    var detailChapters: [ChapterItem] {
        // PDF 页数和大纲来自原文件，由详情页在后台读取。
        if format == .pdf { return [] }
        return catalogEntries.enumerated().map { index, chapter in
            ChapterItem(
                sourceID: "local",
                title: chapter.title,
                url: chapter.path,
                bookUrl: id,
                index: index,
                volumeTitle: chapter.volumeTitle
            )
        }
    }
}

extension SearchBookItem {
    static func localBook(_ book: LocalBook) -> SearchBookItem {
        let resolvedTags = (book.tags ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return SearchBookItem(
            sourceID: LocalBook.detailSourceID,
            sourceName: "本地书籍",
            sourceType: "text",
            weight: 0,
            bookName: book.title,
            author: book.author.isEmpty ? nil : book.author,
            detailUrl: "local://\(book.id)",
            url: nil,
            cover: nil,
            desc: book.introduction,
            category: resolvedTags.isEmpty ? book.detailFormatName : resolvedTags.joined(separator: " · "),
            status: "本地文件",
            lastChapterTitle: book.catalogEntries.last?.title,
            wordCount: nil
        )
    }
}
