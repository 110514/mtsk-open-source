//
//  BookMediaTypeAutoResolver.swift
//  mtsk
//
//  打开阅读器前的阅读类型自动识别：把「书源脚本按书声明 book.type」的探测从详情页抽出来，详情页与书架共用。
//

import Foundation

/// 自动识别链路：用户手动指定 > 已确认的正文类型 > 书源脚本动态声明 > 书源默认类型 > 文本兜底；缓存没有时，
/// 为目录脚本里写 `book.type` 的聚合源补跑一次目录开头，把类型记到 `BookRuntimeKindStore`。
@MainActor
struct BookMediaTypeAutoResolver {
    let sourceRepository: SourceRepositoryProtocol
    let fetchChapterListUseCase: FetchChapterListUseCase
    var runtimeKindStore: BookRuntimeKindStore? = nil

    private var kinds: BookRuntimeKindStore { runtimeKindStore ?? .shared }

    /// 书源目录脚本是否会按书设置类型：声明式目录规则（`chapterList` / `preUpdateJs`）里写 `book.type` /
    /// `setType`，或单文件 JS 源（`mainJs` 的目录函数可按书设置 `book.type`）。普通书源不命中，不额外发请求。
    func sourceDeclaresBookType(sourceID: String) async -> Bool {
        guard let stored = try? await sourceRepository.fetchSource(alias: sourceID),
              let legado = stored.normalized.legadoSource else { return false }
        return Self.declaresBookType(in: legado)
    }

    nonisolated static func declaresBookType(in legado: LegadoBookSource) -> Bool {
        if declaresBookType(inRule: legado.ruleToc?.chapterList)
            || declaresBookType(inRule: legado.ruleToc?.preUpdateJs) {
            return true
        }
        guard legado.isJsSource else { return false }
        return declaresBookType(inRule: legado.mainJs)
    }

    private nonisolated static func declaresBookType(inRule rule: String?) -> Bool {
        guard let rule, !rule.isEmpty else { return false }
        return rule.contains("book.type")
            || rule.contains("setType")
            || rule.contains(#"book["type"]"#)
            || rule.contains("book['type']")
    }

    /// 仅当尚无类型、未检查过、且目录规则里写了 `book.type` 时，跑一次目录开头并等脚本把类型记下（类型在目录第 1 页
    /// 解析时就已记下，不另发请求；只有目录命中缓存才补跑一次 `openingHead`；脚本跑过却没设类型记为已检查，失败不记）。
    func detectScriptDeclaredTypeIfNeeded(
        sourceID: String, bookID: String?, urls: [String?], chapterListURL: String, bookContext: [String: String]
    ) async {
        let store = kinds, tocURL = chapterListURL.trimmingCharacters(in: .whitespacesAndNewlines)
        // 调用方的候选地址里已有类型（脚本记在目录地址/重定向后的详情地址上，或已有手动/已确认类型）：
        // 先把脚本声明的类型补挂到调用方的全部查询地址再返回。书架只按自己的详情地址与已缓存目录地址查，
        // 不在已知时就补挂，书架上会查不到类型而回落到书源默认（文本）阅读器。
        if store.sourceType(sourceID: sourceID, bookID: bookID, urls: urls) != nil {
            store.aliasScriptDeclaredType(sourceID: sourceID, urls: urls)
            return
        }
        guard !tocURL.isEmpty, !store.wasChecked(sourceID: sourceID, urls: urls),
              await sourceDeclaresBookType(sourceID: sourceID) else { return }
        let useCase = fetchChapterListUseCase
        let join = Task {
            try? await useCase.readerOpeningCatalogResult(sourceID: sourceID, chapterListURL: tocURL, bookContext: bookContext).1
        }
        let recorded = await withTaskCancellationHandler {
            await store.waitForRecord(sourceID: sourceID, urls: urls, orCompletionOf: join)
        } onCancel: { join.cancel() }
        if !recorded, !Task.isCancelled, let report = await join.value {
            var checked = report.runtimeEngine != "cache"
            if !checked {
                checked = (try? await useCase.openingHead(sourceID: sourceID, chapterListURL: tocURL, bookContext: bookContext, limit: 1)) != nil
            }
            if checked { store.markChecked(sourceID: sourceID, urls: urls) }
        }
        // 脚本记录的键可能是目录/重定向后的详情地址，补挂到调用方查询地址上，书架下次打开才查得到。
        store.aliasScriptDeclaredType(sourceID: sourceID, urls: urls)
    }
}
