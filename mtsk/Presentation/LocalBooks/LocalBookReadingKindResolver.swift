//
//  LocalBookReadingKindResolver.swift
//  mtsk
//
//  阅读方式 → 是否用漫画阅读器。手动模式直接给答案，自动模式才去跑采样：
//  PDF 看内容判定缓存，EPUB 看章节采样。放在展示层是因为要读 LocalComicPages。
//  调用方在后台任务里 await，拿到结果后回主线程更新界面。
//

import Foundation

enum LocalBookReadingKindResolver {
    static func resolveIsComic(
        mode: LocalBookReadingMode,
        book: LocalBook,
        epubRoot: URL?,
        pdfURL: URL?
    ) async -> Bool {
        switch mode {
        case .comic:
            return true
        case .text:
            return false
        case .auto:
            switch book.format {
            case .pdf:
                guard let pdfURL else { return false }
                return await Task.detached(priority: .userInitiated) {
                    LocalPDFContentKindDetector.detect(url: pdfURL, bookID: book.id) == .comic
                }.value
            case .epub:
                guard let epubRoot else { return false }
                return await Task.detached(priority: .userInitiated) {
                    let layout = (try? EPUBPublicationParser.spineLayout(in: epubRoot)) ?? .unknown
                    return !layout.containsFixedPage && LocalComicPages.isComic(book, root: epubRoot)
                }.value
            case .txt:
                return false
            case .mobi, .azw3:
                // 图片型 MOBI / AZW3 只有漫画一条路，没有正文可判。
                return true
            }
        }
    }
}
