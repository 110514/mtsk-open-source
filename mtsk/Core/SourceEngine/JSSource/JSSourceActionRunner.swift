//
//  JSSourceActionRunner.swift
//  mtsk
//
//  Android `WebBook` 里 `isJsSource()` 的六处分流（搜索、发现、详情、目录、正文、批量正文）的 iOS 对应：
//  对 `mainJs` 书源改走 `JSSourceEngine`，其余书源原样交给底层运行器。
//  契约：docs/LEGADO_MAINJS_CONTRACT.md 第 5 节。
//
//  这是一个装饰器（先例：`SourceLoginRejectionObservingRunner`），不改任何冻结文件。
//  还不支持的能力：批量正文、段评、登录界面 V2；`runChapterReviews` 返回空结果。
//

import Foundation

struct JSSourceActionRunner: SourceActionRunning, SearchKeywordPrefilterConfigurable, LegadoChapterRuleVariableCarrying, BatchContentSourceActionRunning {
    static let runtimeEngine = "legado-js"

    let base: SourceActionRunning
    let engine: JSSourceEngine
    /// 用来把目录带来的章节变量种进章节作用域（与声明式运行器同一套存储）。
    let javaScriptRuntime: JSRuntime

    private func jsSource(_ source: NormalizedBookSource) -> LegadoBookSource? {
        guard let legado = source.legadoSource, legado.isJsSource else { return nil }
        return legado
    }

    // MARK: - search / explore

    func runSearch(
        source: NormalizedBookSource,
        keyword: String,
        page: Int
    ) async throws -> ([SearchBookItem], SourceRunReport) {
        try await runSearch(source: source, keyword: keyword, page: page, usesXBSKeywordPrefilter: true)
    }

    func runSearch(
        source: NormalizedBookSource,
        keyword: String,
        page: Int,
        usesXBSKeywordPrefilter: Bool
    ) async throws -> ([SearchBookItem], SourceRunReport) {
        guard let legado = jsSource(source) else {
            return try await base.runSearch(
                source: source,
                keyword: keyword,
                page: page,
                usesXBSKeywordPrefilter: usesXBSKeywordPrefilter
            )
        }
        let started = Date()
        let result = try await engine.call(
            "search",
            arguments: [.init("key", keyword), .init("page", page)],
            source: legado
        )
        let json = try JSSourceMarshaller.requiredText(result, function: "search")
        let parsed = try JSSourceMarshaller.parseSearchBooks(json, source: legado, sourceID: source.alias)
        await recordDeclaredItemKinds(parsed.declaredTypes, source: legado, alias: source.alias)
        return (parsed.items, report(source, actionID: "searchBook", message: "legado.js.search items=\(parsed.items.count)", started: started))
    }

    func runBookWorld(
        source: NormalizedBookSource,
        category: String,
        filterKey: String?,
        filterValue: String?,
        extraFilters: [String: String],
        actionOverride: NormalizedSourceAction?,
        pageIndex: Int
    ) async throws -> ([SearchBookItem], SourceRunReport) {
        guard let legado = jsSource(source) else {
            return try await base.runBookWorld(
                source: source,
                category: category,
                filterKey: filterKey,
                filterValue: filterValue,
                extraFilters: extraFilters,
                actionOverride: actionOverride,
                pageIndex: pageIndex
            )
        }
        let started = Date()
        // 分类 URL 的来源与声明式路径一致：发现菜单把每个分类的 url 放进 bookWorld 条目的 requestInfo。
        let action = actionOverride ?? source.bookWorld[category] ?? source.bookWorld.values.first
        let url = action?.requestInfo.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !url.isEmpty else {
            throw ReaderError.invalidSource("当前书源没有发现/分类 URL")
        }
        let result = try await engine.call(
            "explore",
            arguments: [.init("url", url), .init("page", pageIndex)],
            source: legado
        )
        let json = try JSSourceMarshaller.requiredText(result, function: "explore")
        let parsed = try JSSourceMarshaller.parseSearchBooks(json, source: legado, sourceID: source.alias)
        await recordDeclaredItemKinds(parsed.declaredTypes, source: legado, alias: source.alias)
        return (
            parsed.items,
            report(
                source,
                actionID: "bookWorld",
                requestURL: url,
                message: "legado.js.explore category=\(category), items=\(parsed.items.count)",
                started: started
            )
        )
    }

    // MARK: - detail / catalog

    func runBookDetail(
        source: NormalizedBookSource,
        inputURL: String,
        book: [String: String]
    ) async throws -> (BookDetailModel, SourceRunReport) {
        guard let legado = jsSource(source) else {
            return try await base.runBookDetail(source: source, inputURL: inputURL, book: book)
        }
        let started = Date()
        let state = initialBook(from: book, inputURL: inputURL)
        let scriptBook = scriptBookContext(legado, book: book, state: state)
        let outcome = try await engine.callWithContext(
            "getBookInfo",
            arguments: [.global("book")],
            source: legado,
            book: scriptBook
        )
        // getBookInfo 是可选函数：缺失或返回空时沿用搜索阶段带来的字段。
        var json: String?
        if case .text(let text) = outcome.result { json = text }
        var merged = try JSSourceMarshaller.mergeBookInfo(state, json: json, canReName: true)
        if merged.tocUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            merged.tocUrl = merged.bookUrl
        }
        // Android mergeVariable：返回的 variable 整表替换书的变量。后面的 getChapters / getContent
        // 通过 book.getVariable 读同一份仓库，所以要写回去，否则只有脚本里 putVariable 的才跨阶段保留。
        if merged.variableReplaced,
           let scopeID = LegadoRuleScopeContext
            .compatibility(sourceID: legado.bookSourceUrl, book: scriptBook, chapter: [:]).bookScopeID {
            javaScriptRuntime.replaceLegadoVariables(sourceKey: scopeID, values: merged.variable)
        }
        // 详情返回的 type 优先（Android 先跑脚本再合并），其次是脚本直接给 book.type 赋的值。
        let rawType: Any? = merged.type ?? outcome.book["type"]
        await recordKind(
            rawType, alias: source.alias, urls: [inputURL, merged.bookUrl, merged.tocUrl],
            sourceDefaultType: legado.sourceTypeString
        )
        let title = merged.name.isEmpty ? (book["name"] ?? book["bookName"] ?? inputURL) : merged.name
        let detail = BookDetailModel(
            sourceID: source.alias,
            sourceName: source.sourceName,
            title: title,
            bookName: merged.name.isEmpty ? nil : merged.name,
            author: merged.author.isEmpty ? nil : merged.author,
            cover: merged.coverUrl,
            desc: merged.intro,
            category: merged.kind,
            lastChapterTitle: merged.latestChapterTitle,
            chapterListUrl: merged.tocUrl,
            url: merged.bookUrl,
            // 搜索阶段带来的页面缓存：后面的阶段（getChapters 等）还要从 book.infoHtml 读。
            infoHtml: nonBlank(outcome.book["infoHtml"]) ?? nonBlank(book["infoHtml"])
        )
        return (
            detail,
            report(source, actionID: "bookDetail", message: "legado.js.getBookInfo title=\(detail.displayTitle)", started: started)
        )
    }

    func runChapterList(
        source: NormalizedBookSource,
        inputURL: String,
        book: [String: String],
        runPreUpdateJs: Bool
    ) async throws -> ([ChapterItem], SourceRunReport) {
        guard let legado = jsSource(source) else {
            return try await base.runChapterList(
                source: source, inputURL: inputURL, book: book, runPreUpdateJs: runPreUpdateJs
            )
        }
        let started = Date()
        var state = initialBook(from: book, inputURL: book["bookUrl"] ?? inputURL)
        // 目录地址：调用方传入的目录 URL 优先，其次书里记录的 tocUrl，最后是书地址。
        let tocUrl = nonBlank(inputURL) ?? nonBlank(state.tocUrl) ?? state.bookUrl
        state.tocUrl = tocUrl
        let scriptBook = scriptBookContext(legado, book: book, state: state)
        let outcome = try await engine.callWithContext(
            "getChapters",
            arguments: [.global("book")],
            source: legado,
            book: scriptBook
        )
        let json = try JSSourceMarshaller.requiredText(outcome.result, function: "getChapters")
        let chapters = try JSSourceMarshaller.parseChapters(
            json, sourceID: source.alias, bookUrl: state.bookUrl, tocUrl: tocUrl
        )
        // Android：目录为空即 TocEmptyException。
        guard !chapters.isEmpty else {
            throw ReaderError.parserFailure("legado.js.chapterList：目录为空")
        }
        // 混合媒体书源在目录函数里按书设置 book.type（例如听书分类）：与声明式路径一样记下来，
        // 详情页据此选择文字阅读器还是听书播放器。
        await recordKind(
            outcome.book["type"], alias: source.alias, urls: [tocUrl, state.bookUrl],
            sourceDefaultType: legado.sourceTypeString
        )
        return (
            chapters,
            report(source, actionID: "chapterList", requestURL: tocUrl, message: "legado.js.getChapters chapters=\(chapters.count)", started: started)
        )
    }

    // MARK: - content

    func runChapterContent(
        source: NormalizedBookSource,
        inputURL: String,
        maxPageCount: Int,
        nextChapterURL: String?,
        chapterTitle: String?,
        book: [String: String]
    ) async throws -> (ChapterContentModel, SourceRunReport) {
        guard jsSource(source) != nil else {
            return try await base.runChapterContent(
                source: source,
                inputURL: inputURL,
                maxPageCount: maxPageCount,
                nextChapterURL: nextChapterURL,
                chapterTitle: chapterTitle,
                book: book
            )
        }
        return try await runChapterContent(
            source: source,
            inputURL: inputURL,
            maxPageCount: maxPageCount,
            nextChapterURL: nextChapterURL,
            chapterTitle: chapterTitle,
            book: book,
            chapterVariables: [:]
        )
    }

    /// 目录携带的章节变量先种进章节作用域，`chapter.getVariable` 才读得到。
    func runChapterContent(
        source: NormalizedBookSource,
        inputURL: String,
        maxPageCount: Int,
        nextChapterURL: String?,
        chapterTitle: String?,
        book: [String: String],
        chapterVariables: [String: String]
    ) async throws -> (ChapterContentModel, SourceRunReport) {
        guard let legado = jsSource(source) else {
            return try await base.runChapterContent(
                source: source,
                inputURL: inputURL,
                maxPageCount: maxPageCount,
                nextChapterURL: nextChapterURL,
                chapterTitle: chapterTitle,
                book: book,
                chapterVariables: chapterVariables
            )
        }
        let started = Date()
        let state = initialBook(from: book, inputURL: book["bookUrl"] ?? inputURL)
        let scriptBook = scriptBookContext(legado, book: book, state: state)
        let title = chapterTitle ?? ""
        // 卷名占位章节（url 与标题相同）不解析正文，Android 直接返回空串。
        let isVolume = !title.isEmpty && inputURL == title
        if JSSourceMarshaller.isVolumePlaceholder(url: inputURL, title: title, isVolume: isVolume) {
            let empty = ChapterContentModel(
                sourceID: source.alias, title: chapterTitle, rawContent: "", cleanContent: "",
                nextPageUrl: nil, finalURL: inputURL
            )
            return (empty, report(source, actionID: "chapterContent", requestURL: inputURL, message: "legado.js.getContent volume skipped", started: started))
        }
        var scriptChapter: [String: String] = [
            "url": inputURL, "chapterUrl": inputURL, "title": title, "bookUrl": state.bookUrl
        ]
        if let toc = nonBlank(state.tocUrl) { scriptChapter["baseUrl"] = toc }
        if let next = nextChapterURL { scriptChapter["nextChapterUrl"] = next }

        let scopeID = LegadoRuleScopeContext
            .compatibility(sourceID: legado.bookSourceUrl, book: scriptBook, chapter: scriptChapter)
            .chapterScopeID
        if let scopeID, !chapterVariables.isEmpty {
            javaScriptRuntime.replaceLegadoVariables(sourceKey: scopeID, values: chapterVariables)
        }
        defer {
            if let scopeID { javaScriptRuntime.resetLegadoVariableScope(sourceKey: scopeID) }
        }
        let result = try await engine.call(
            "getContent",
            arguments: [.global("chapter"), .global("book"), .init("nextChapterUrl", nextChapterURL)],
            source: legado,
            book: scriptBook,
            chapter: scriptChapter
        )
        let text = try JSSourceMarshaller.requiredText(result, function: "getContent")
        let raw = try JSSourceMarshaller.validateContent(text, isVolume: false)
        // 与声明式路径一致：净化规则作用在清洗后的正文上，原文保持不变。
        let clean = LegadoContentPostProcessor.applyGlobalReplaceRules(raw)
        let content = ChapterContentModel(
            sourceID: source.alias, title: chapterTitle, rawContent: raw, cleanContent: clean,
            nextPageUrl: nil, finalURL: inputURL
        )
        return (
            content,
            report(source, actionID: "chapterContent", requestURL: inputURL, message: "legado.js.getContent length=\(raw.count)", started: started)
        )
    }

    func runChapterReviews(
        source: NormalizedBookSource,
        chapterURL: String,
        title: String?,
        nextChapterURL: String?
    ) async throws -> ([LegadoChapterReviewItem], SourceRunReport) {
        guard jsSource(source) != nil else {
            return try await base.runChapterReviews(
                source: source, chapterURL: chapterURL, title: title, nextChapterURL: nextChapterURL
            )
        }
        // 段评函数（getReviewSummary / Detail / Replies）暂未接入。
        return (
            [],
            report(source, actionID: "chapterReviews", requestURL: chapterURL, message: "legado.js 暂不支持段评", started: Date())
        )
    }

    // MARK: - batch content

    func runBatchContent(
        source: NormalizedBookSource,
        book: [String: String],
        chapters: [ChapterItem],
        batchContext: BatchContentContext?
    ) async throws -> ([ChapterItem], SourceRunReport) {
        guard let legado = jsSource(source) else {
            if let baseBatch = base as? BatchContentSourceActionRunning {
                return try await baseBatch.runBatchContent(
                    source: source,
                    book: book,
                    chapters: chapters,
                    batchContext: batchContext
                )
            }
            return (chapters, report(source, actionID: "batchContent", message: "底座不支持批量正文", started: Date()))
        }
        guard !chapters.isEmpty else {
            return ([], report(source, actionID: "batchContent", message: "本批章节为空", started: Date()))
        }
        let started = Date()
        guard legado.supportContentBatch() else {
            return (chapters, report(source, actionID: "batchContent", message: "JS源未声明批量正文能力", started: started))
        }

        let effectiveBatchContext = batchContext ?? BatchContentContext(
            bookSource: legado,
            book: book,
            chapters: chapters
        )
        defer {
            effectiveBatchContext.close()
        }

        let state = initialBook(from: book, inputURL: book["bookUrl"] ?? (chapters.first?.url ?? ""))
        let scriptBook = scriptBookContext(legado, book: book, state: state)

        do {
            let callResult = try await engine.callContentBatch(
                batchContext: effectiveBatchContext,
                chapters: chapters,
                source: legado,
                book: scriptBook
            )
            if !callResult.exists {
                return (chapters, report(source, actionID: "batchContent", message: "JS源缺少 getContentBatch 函数,退回单章下载", started: started))
            }
        } catch {
            // A script may have saved some chapters before failing. Keep that progress.
            let missing = effectiveBatchContext.missingChapters()
            return (missing, report(source, actionID: "batchContent", message: "JS批量正文执行失败: \(error.localizedDescription)", started: started))
        }

        let missing = effectiveBatchContext.missingChapters()
        return (missing, report(source, actionID: "batchContent", message: "saved=\(effectiveBatchContext.savedCount()), missing=\(missing.count)", started: started))
    }

    // MARK: - helpers

    private func initialBook(from book: [String: String], inputURL: String) -> JSSourceBook {
        var state = JSSourceBook(bookUrl: nonBlank(book["bookUrl"]) ?? inputURL)
        state.name = nonBlank(book["name"]) ?? nonBlank(book["bookName"]) ?? ""
        state.author = nonBlank(book["author"]) ?? ""
        state.intro = nonBlank(book["intro"])
        state.coverUrl = nonBlank(book["coverUrl"])
        state.kind = nonBlank(book["kind"])
        state.wordCount = nonBlank(book["wordCount"])
        state.latestChapterTitle = nonBlank(book["latestChapterTitle"])
        state.tocUrl = nonBlank(book["tocUrl"]) ?? nonBlank(book["chapterListUrl"]) ?? ""
        return state
    }

    /// 脚本里 `book` 对象的字段（Android `Book`）。`bookUrl` 必须非空，否则全局 `book` 不存在。
    private func scriptBookContext(
        _ legado: LegadoBookSource,
        book: [String: String],
        state: JSSourceBook
    ) -> [String: String] {
        var context = book.filter { nonBlank($0.value) != nil }
        context["bookUrl"] = state.bookUrl
        if !state.name.isEmpty { context["name"] = state.name }
        if !state.author.isEmpty { context["author"] = state.author }
        if let toc = nonBlank(state.tocUrl) { context["tocUrl"] = toc }
        context["origin"] = legado.bookSourceUrl
        context["originName"] = legado.bookSourceName
        return context
    }

    /// 与声明式目录路径同一套：按「书源 + 书/目录地址」记住每本书的类型（`BookRuntimeKindStore`）。
    private func recordKind(_ rawType: Any?, alias: String, urls: [String?], sourceDefaultType: String) async {
        guard let kind = BookRuntimeKindStore.sourceType(fromBookType: rawType) else { return }
        await BookRuntimeKindStore.shared.record(
            sourceType: kind, sourceID: alias, urls: urls, sourceDefaultType: sourceDefaultType
        )
    }

    /// 搜索 / 发现结果里脚本**显式**声明的类型（`type` 位：8 文字 / 32 音频 / 64 漫画 / 4 视频）。
    /// 必须按「脚本是否写了 type」而不是「类型是否与书源默认不同」落表：
    /// 脚本显式把书声明回书源默认类型时，也要更新/清除之前的脚本声明缓存
    /// （书源默认文字时 `record` 会移除旧记录），否则旧漫画/音频声明会继续压过书源默认类型。
    /// 只改脚本声明表，不触碰用户手动覆盖与正文确认缓存。
    private func recordDeclaredItemKinds(
        _ declaredTypes: [JSSourceSearchResult.DeclaredType],
        source: LegadoBookSource,
        alias: String
    ) async {
        let defaultKind = source.sourceTypeString
        for declared in declaredTypes {
            await BookRuntimeKindStore.shared.record(
                sourceType: declared.sourceType,
                sourceID: alias,
                urls: [declared.detailURL],
                sourceDefaultType: defaultKind
            )
        }
    }

    private func nonBlank(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    private func report(
        _ source: NormalizedBookSource,
        actionID: String,
        requestURL: String? = nil,
        message: String,
        started: Date
    ) -> SourceRunReport {
        SourceRunReport(
            sourceID: source.alias,
            sourceName: source.sourceName,
            actionID: actionID,
            success: true,
            runtimeEngine: Self.runtimeEngine,
            requestURL: requestURL,
            message: message,
            elapsedMs: Int(Date().timeIntervalSince(started) * 1000)
        )
    }
}
