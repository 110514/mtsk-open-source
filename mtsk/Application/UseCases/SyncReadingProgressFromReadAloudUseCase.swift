//
//  SyncReadingProgressFromReadAloudUseCase.swift
//  mtsk
//
//  听书停止/暂停时，把听到的位置写回阅读进度，退出听书后阅读和书架都从这里继续。
//  只在「听书刚刚播放过」的时刻调用；对已暂停的会话再点停止不应同步，否则会把读到更后面的进度倒退回旧听书位置。
//

import Foundation

struct SyncReadingProgressFromReadAloudUseCase {
    private let progressRepository: ProgressRepositoryProtocol

    init(progressRepository: ProgressRepositoryProtocol) {
        self.progressRepository = progressRepository
    }

    @discardableResult
    func execute(_ listening: ReadAloudProgressEntry) async throws -> Bool {
        guard !LocalBookReadAloudSource.isLocalBookID(listening.bookID),
              !listening.chapterURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let existing = try await progressRepository.fetch(bookID: listening.bookID) else { return false }
        let existingSource = existing.locator?.sourceID ?? ""
        // 换源后的旧听书记录不能写到新书源的进度上。
        if !listening.sourceID.isEmpty, !existingSource.isEmpty, existingSource != listening.sourceID {
            return false
        }
        guard listening.updatedAt > existing.updatedAt else { return false }
        if let locator = existing.locator,
           locator.chapterURL == listening.chapterURL, locator.textOffset == listening.textOffset {
            return false
        }

        let previous = existing.locator
        let percent: Double
        if let length = listening.chapterLength, length > 0 {
            percent = min(max(Double(listening.textOffset) / Double(length), 0), 1)
        } else {
            percent = 0
        }
        let locator = ReaderLocator(
            bookID: listening.bookID,
            sourceID: listening.sourceID.isEmpty ? existingSource : listening.sourceID,
            chapterID: listening.chapterID,
            chapterURL: listening.chapterURL,
            chapterTitle: listening.chapterTitle,
            chapterIndex: listening.chapterIndex,
            paragraphIndex: 0,
            textOffset: listening.textOffset,
            scrollOffset: 0,
            pageIndex: 0,
            totalPages: 1,
            progressPercent: percent,
            fontSize: previous?.fontSize ?? 0,
            lineHeight: previous?.lineHeight ?? 0,
            screenSize: previous?.screenSize ?? .zero,
            readingMode: previous?.readingMode ?? .paged,
            updatedAt: listening.updatedAt
        )
        let synced = ReadingProgressEntry(
            bookID: existing.bookID,
            bookTitle: existing.bookTitle,
            author: existing.author,
            coverURL: existing.coverURL,
            coverLocalPath: existing.coverLocalPath,
            chapterURL: listening.chapterURL,
            chapterTitle: listening.chapterTitle,
            offset: 0,
            createdAt: existing.createdAt,
            updatedAt: listening.updatedAt,
            locator: locator,
            isInBookshelf: existing.isInBookshelf
        )
        try await progressRepository.save(synced)
        await MainActor.run {
            LastActualReadingStore.shared.record(
                bookID: existing.bookID,
                sourceID: locator.sourceID,
                mediaKind: "text",
                isLocal: false,
                lastReadAt: listening.updatedAt
            )
            BookshelfChangeEvent.post(.progressUpdated(bookID: existing.bookID))
        }
        return true
    }
}
