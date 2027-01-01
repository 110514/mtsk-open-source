//
//  FetchBookDetailUseCase.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation

struct FetchBookDetailUseCase {
    private let sourceRepository: SourceRepositoryProtocol
    private let workflow: SourceReadingWorkflow

    init(sourceRepository: SourceRepositoryProtocol, runner: SourceActionRunning) {
        self.sourceRepository = sourceRepository
        self.workflow = SourceReadingWorkflow(runner: runner)
    }

    @MainActor
    func execute(
        sourceID: String,
        detailURL: String,
        book: [String: String] = [:],
        persistsRuntimeState: Bool = true
    ) async throws -> (BookDetailModel, SourceRunReport) {
        guard let source = try await sourceRepository.resolveBookSource(alias: sourceID) else {
            throw ReaderError.sourceNotFound(sourceID)
        }
        do {
            let result = try await workflow.detail(source: source, sourceID: sourceID, url: detailURL, book: book,
                                                   purpose: persistsRuntimeState ? .reading : .preview)
            if persistsRuntimeState {
                SourceExecutionSignalsStore.shared.recordStageOutcome(
                    alias: sourceID,
                    stage: .detail,
                    succeeded: result.1.success,
                    message: result.1.message
                )
            }
            return result
        } catch {
            if persistsRuntimeState, !(error is CancellationError), !Task.isCancelled {
                SourceExecutionSignalsStore.shared.recordStageOutcome(
                    alias: sourceID,
                    stage: .detail,
                    succeeded: false,
                    message: error.localizedDescription
                )
            }
            throw error
        }
    }
}

/// 书源校验与回放只传入有效字段。详情页另有保留显式空值的协议。
enum SourceProbeBookContext {
    static func search(_ item: SearchBookItem?) -> [String: String] {
        guard let item else { return [:] }
        var book = [
            "bookUrl": item.detailUrl, "bookName": item.bookName,
            "name": item.bookName, "title": item.bookName, "author": item.author ?? ""
        ].filter { trimmedNonEmptyString($0.value) != nil }
        book["wordCount"] = trimmedNonEmptyString(item.wordCount)
        book["detailRequestUrl"] = trimmedNonEmptyString(item.detailRequestUrl)
        assign(item.cover, to: ["coverUrl", "cover"], in: &book)
        assign(item.desc, to: ["intro", "desc"], in: &book)
        assign(item.category, to: ["kind", "category"], in: &book)
        assign(item.lastChapterTitle, to: ["latestChapterTitle", "lastChapterTitle"], in: &book)
        book["infoHtml"] = trimmedNonEmptyString(item.infoHtml)
        return book
    }

    static func catalog(_ search: [String: String], detail: BookDetailModel, chapterListURL: String) -> [String: String] {
        var book = search
        assign(detail.url ?? book["bookUrl"], to: ["bookUrl", "url"], in: &book)
        assign(chapterListURL, to: ["tocUrl", "chapterListUrl"], in: &book)
        assign(detail.displayTitle, to: ["bookName", "name", "title"], in: &book)
        assign(detail.author, to: ["author"], in: &book)
        assign(detail.cover, to: ["coverUrl", "cover"], in: &book)
        assign(detail.desc, to: ["intro", "desc"], in: &book)
        assign(detail.category, to: ["kind", "category"], in: &book)
        assign(detail.lastChapterTitle, to: ["latestChapterTitle", "lastChapterTitle"], in: &book)
        assign(detail.infoHtml, to: ["infoHtml"], in: &book)
        return book
    }

    private static func assign(_ raw: String?, to keys: [String], in book: inout [String: String]) {
        guard let value = trimmedNonEmptyString(raw) else { return }
        for key in keys { book[key] = value }
    }
}
