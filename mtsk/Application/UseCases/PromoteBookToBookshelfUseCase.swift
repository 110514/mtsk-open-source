//
//  PromoteBookToBookshelfUseCase.swift
//  mtsk
//
//  speech-resume：听过自动入书架，但绝不覆盖文字阅读位置。
//  已有 ReadingProgressEntry：只把 isInBookshelf 翻成 true，章节/locator/offset 原样保留。
//  完全没有记录：才创建最小书架记录（locator = nil，章节取听书章节）。
//  调用后发送 .bookshelfDidChange，书架即时出现。
//

import Foundation

struct PromoteBookToBookshelfUseCase {
    private let progressRepository: ProgressRepositoryProtocol

    init(progressRepository: ProgressRepositoryProtocol) {
        self.progressRepository = progressRepository
    }

    @discardableResult
    func execute(
        bookID: String,
        bookTitle: String,
        author: String,
        coverURL: String,
        coverLocalPath: String?,
        listenChapterURL: String,
        listenChapterTitle: String,
        sourceID: String? = nil,
        updatedAt: Date = Date()
    ) async throws -> ReadingProgressEntry {
        if let existing = try await progressRepository.fetch(bookID: bookID) {
            if existing.isInBookshelf {
                return existing
            }
            let promoted = ReadingProgressEntry(
                bookID: existing.bookID,
                bookTitle: existing.bookTitle,
                author: existing.author,
                coverURL: existing.coverURL,
                coverLocalPath: existing.coverLocalPath,
                chapterURL: existing.chapterURL,
                chapterTitle: existing.chapterTitle,
                offset: existing.offset,
                createdAt: existing.createdAt,
                updatedAt: updatedAt,
                locator: existing.locator,
                isInBookshelf: true
            )
            try await progressRepository.save(promoted)
            await MainActor.run {
                BookshelfChangeEvent.post(.bookUpserted(bookID: bookID))
            }
            return promoted
        }

        let trimmedSourceID = sourceID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let initialLocator: ReaderLocator? = trimmedSourceID.isEmpty ? nil : ReaderLocator.legacy(
            bookID: bookID,
            sourceID: trimmedSourceID,
            chapterID: "",
            chapterURL: listenChapterURL,
            chapterTitle: listenChapterTitle,
            chapterIndex: 0,
            offset: 0,
            updatedAt: updatedAt
        )
        let entry = ReadingProgressEntry(
            bookID: bookID,
            bookTitle: bookTitle,
            author: author,
            coverURL: coverURL,
            coverLocalPath: coverLocalPath ?? "",
            chapterURL: listenChapterURL,
            chapterTitle: listenChapterTitle,
            offset: 0,
            createdAt: updatedAt,
            updatedAt: updatedAt,
            locator: initialLocator,
            isInBookshelf: true
        )
        try await progressRepository.save(entry)
        await MainActor.run {
            BookshelfChangeEvent.post(.bookUpserted(bookID: bookID))
        }
        return entry
    }
}
