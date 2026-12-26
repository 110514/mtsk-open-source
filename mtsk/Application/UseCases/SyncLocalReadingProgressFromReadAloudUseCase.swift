//
//  SyncLocalReadingProgressFromReadAloudUseCase.swift
//  mtsk
//
//  听书停止/暂停时，把本地书听到的位置写回本地书库进度（对应在线的 SyncReadingProgressFromReadAloudUseCase）。
//  在线书会同时写阅读进度并加入书架；本地书本来就在本地书库里，这里只同步进度并刷新书架展示。
//

import Foundation

@MainActor
struct SyncLocalReadingProgressFromReadAloudUseCase {
    let library: LocalBookLibrary

    init(library: LocalBookLibrary) {
        self.library = library
    }

    /// 只写本地书库仍存在的书；章节越界、听书记录比书库现有进度更旧时不动进度。
    @discardableResult
    func execute(_ listening: ReadAloudProgressEntry) async -> Bool {
        guard let bookID = LocalBookReadAloudSource.localBookID(from: listening.bookID),
              let book = library.books.first(where: { $0.id == bookID }),
              listening.chapterIndex >= 0 else { return false }
        if book.format != .pdf, !book.chapters.indices.contains(listening.chapterIndex) { return false }
        guard listening.updatedAt >= (book.lastReadAt ?? .distantPast) else { return false }
        let offset = max(0, listening.textOffset)
        let length = listening.chapterLength ?? 0
        let progression = length > 0 ? min(max(Double(offset) / Double(length), 0), 1) : 0
        let resourcePath = book.format == .pdf ? nil : book.chapters[listening.chapterIndex].path
        await library.saveProgress(
            id: book.id,
            chapter: listening.chapterIndex,
            progression: progression,
            resourcePath: resourcePath,
            textOffset: offset,
            refreshShelf: true,
            eventTime: listening.updatedAt
        )
        return true
    }
}
