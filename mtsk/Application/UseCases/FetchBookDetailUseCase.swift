//
//  FetchBookDetailUseCase.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation

struct FetchBookDetailUseCase {
    private let sourceRepository: SourceRepositoryProtocol
    private let runner: SourceActionRunning

    init(sourceRepository: SourceRepositoryProtocol, runner: SourceActionRunning) {
        self.sourceRepository = sourceRepository
        self.runner = runner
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
        var resolvedBook = book
        // 聚合源的 data 桥详情地址带请求选项（如 `data:detailsUrl;base64,…,{"type":"susan"}`）。
        // 书架、历史等入口只剩去掉选项的展示地址；补回记录过的完整请求地址，否则响应不按十六进制返回，
        // 详情脚本 `hexDecodeToString(result)` 得到空串并抛 JSON Parse error: Unexpected EOF。
        let requestURL = Self.effectiveRequestURL(sourceID: sourceID, detailURL: detailURL, book: book)
        if let requestURL {
            if Self.trimmedNonEmpty(resolvedBook["detailRequestUrl"]) == nil {
                resolvedBook["detailRequestUrl"] = requestURL
            }
            if persistsRuntimeState {
                DetailRequestURLStore.shared.record(sourceID: sourceID, detailURL: detailURL, requestURL: requestURL)
            }
        }
        let output: (BookDetailModel, SourceRunReport)
        if persistsRuntimeState {
            output = try await runner.runBookDetail(
                source: source.normalized,
                inputURL: detailURL,
                book: resolvedBook
            )
        } else {
            // 发现页「数据」只读详情统计：不把每本排行作品的详情塞进目录/类型运行时缓存。
            output = try await LegadoSourceActionRunner.$skipsDetailRuntimeCaching.withValue(true) {
                try await runner.runBookDetail(
                    source: source.normalized,
                    inputURL: detailURL,
                    book: resolvedBook
                )
            }
        }
        if let requestURL, persistsRuntimeState {
            // 详情响应可能重定向到最终地址，最终地址同样可按同一请求地址补回选项。
            DetailRequestURLStore.shared.record(sourceID: sourceID, detailURL: output.0.url, requestURL: requestURL)
        }
        return output
    }

    @MainActor
    private static func effectiveRequestURL(
        sourceID: String,
        detailURL: String,
        book: [String: String]
    ) -> String? {
        if let explicit = trimmedNonEmpty(book["detailRequestUrl"]) {
            return explicit
        }
        let trimmedDetail = detailURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let (urlPart, options) = LegadoURLOptionSplitter.splitRawURLOptions(trimmedDetail)
        if options != nil {
            return trimmedDetail
        }
        let display = urlPart.trimmingCharacters(in: .whitespacesAndNewlines)
        return DetailRequestURLStore.shared.requestURL(
            sourceID: sourceID,
            detailURL: display.isEmpty ? trimmedDetail : display
        )
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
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
