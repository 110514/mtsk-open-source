//
//  FetchComicChapterUseCase.swift
//  mtsk
//
//  PR-2：漫画章节清单获取。
//  复用正文抓取（缓存 → 解析 → 回写），但解析全程关闭内联图片下载/解码：
//  章节调用返回后即由 ComicContentAdapter 生成清单并存入清单缓存。
//  用户等待的是首屏解析，不是整章图片下载（下载/解码归 PR-3 管线）。
//

import Foundation

extension ChapterContentManifestOptions {
    @TaskLocal static var preservesXBSConnectionErrors = false

    static func forComicReader<T>(_ operation: () async throws -> T) async rethrows -> T {
        // iOS 16.0–16.3 TaskLocal.withValue 崩溃（详见 SourcePipelineAdmission.withPermit 注释）。
        // 老系统跳过：漫画阅读默认 decodeInlineImages 行为，功能降级不崩。
        if #available(iOS 17.0, *) {
            return try await $preservesXBSConnectionErrors.withValue(true) {
                try await $decodeInlineImages.withValue(false, operation: operation)
            }
        } else {
            return try await operation()
        }
    }
}

struct FetchComicChapterUseCase {
    private let chapterContent: FetchChapterContentUseCase
    private let sourceRepository: SourceRepositoryProtocol
    private let manifestRepository: ComicManifestRepositoryProtocol

    init(
        chapterContent: FetchChapterContentUseCase,
        sourceRepository: SourceRepositoryProtocol,
        manifestRepository: ComicManifestRepositoryProtocol
    ) {
        self.chapterContent = chapterContent
        self.sourceRepository = sourceRepository
        self.manifestRepository = manifestRepository
    }

    /// 获取章节清单。`forceRefresh` 跳过正文缓存与清单缓存，重新解析。
    func execute(
        bookID: String,
        sourceID: String,
        chapterID: String,
        chapterURL: String,
        chapterIndex: Int,
        title: String,
        nextChapterURL: String? = nil,
        forceRefresh: Bool = false,
        bookContext: [String: String] = [:],
        chapterVariables: [String: String] = [:]
    ) async throws -> (ComicChapterManifest, SourceRunReport) {
        // 清单缓存优先：revision 与正文指纹一致才命中，原文变化自动失效。
        // 注意：命中判断需要正文 revision，因此仍需先拿到正文（缓存或网络）。
        var (content, report) = try await ChapterContentManifestOptions.forComicReader {
            try await chapterContent.execute(
                sourceID: sourceID,
                chapterURL: chapterURL,
                nextChapterURL: nextChapterURL,
                forceRefresh: forceRefresh,
                chapterTitle: title,
                bookContext: bookContext,
                chapterVariables: chapterVariables,
                validateReadability: false,
                allowImageOnlyCache: true
            )
        }
        // 若此前旧版本曾缓存了把内置漫画 data:image 替换成占位符的损坏正文，自动刷新一次。
        if !forceRefresh,
           sourceID == BuiltinSampleKind.comic.alias,
           !content.rawContent.localizedCaseInsensitiveContains("data:image/") {
            (content, report) = try await ChapterContentManifestOptions.forComicReader {
                try await chapterContent.execute(
                    sourceID: sourceID,
                    chapterURL: chapterURL,
                    nextChapterURL: nextChapterURL,
                    forceRefresh: true,
                    chapterTitle: title,
                    bookContext: bookContext,
                    chapterVariables: chapterVariables,
                    validateReadability: false,
                    allowImageOnlyCache: true
                )
            }
        }
        let source = try await sourceRepository.resolveBookSource(alias: sourceID)
        let isLegacyHTML = report.runtimeEngine == "cache" && source?.format == .xiangse &&
            !content.rawContent.hasPrefix(XBSKernelService.comicManifestMarker) &&
            content.rawContent.range(of: "<img", options: .caseInsensitive) != nil
        let rawContent = isLegacyHTML ? XBSMediaContent.cachedComicHTML(content.rawContent)
            : source.map { Self.comicRawContent(content, source: $0) } ?? content.rawContent
        let revision = ComicContentAdapter.revision(for: rawContent)
        let rules = Self.imageRules(source)
        let decodePlan = ComicImageDecodePlan(raw: rules.decode)
        if !forceRefresh,
           let cached = try await manifestRepository.fetch(sourceID: sourceID, chapterURL: chapterURL, bookID: bookID),
           cached.revision == revision || (isLegacyHTML && cached.revision == ComicContentAdapter.revision(for: content.rawContent)),
           cached.decodePlan == decodePlan,
           cached.displayHintRaw == rules.style,
           // finalURL 参与相对图片地址解析与 imageDecode 的 baseURL：
           // 正文逐字不变但最终响应地址变了（重定向/CDN 切换）时清单必须重建，
           // 否则会继续用旧基准解析图片地址。
           // 正文缓存不存响应地址，命中时 finalURL 只是章节地址；这时清单里记的才是真实地址，照用。
           report.runtimeEngine == "cache" || (cached.finalURL ?? "") == (content.finalURL ?? "") {
            return (cached, report)
        }
        switch ComicContentAdapter.makeManifest(
            bookID: bookID,
            sourceID: sourceID,
            chapterID: chapterID,
            chapterURL: chapterURL,
            chapterIndex: chapterIndex,
            title: content.title ?? title,
            rawContent: rawContent,
            finalURL: content.finalURL,
            decodePlan: decodePlan,
            displayHintRaw: rules.style
        ) {
        case .success(let manifest):
            try await manifestRepository.save(manifest)
            return (manifest, report)
        case .failure(.emptyContent):
            throw ReaderError.parserFailure("legado.comicChapter：正文为空或 content 规则未命中")
        case .failure(.noImagesFound):
            throw ReaderError.parserFailure("legado.comicChapter：正文无图片，疑似纯文字章节或规则未命中图片")
        }
    }

    /// 章节图片规则原文（执行语义见 PR-1 基线；实际执行归 PR-3）。
    private static func imageRules(_ source: StoredSource?) -> (decode: String?, style: String?) {
        guard let source else { return (nil, nil) }
        if let ruleContent = source.normalized.legadoSource?.ruleContent {
            return (ruleContent.imageDecode, ruleContent.imageStyle)
        }
        return (
            source.normalized.chapterContent.moreKeys["imageDecode"],
            source.normalized.chapterContent.moreKeys["imageStyle"]
        )
    }

    static func comicRawContent(_ content: ChapterContentModel, source: StoredSource) -> String {
        guard source.format == .xiangse,
              !content.rawContent.hasPrefix(XBSKernelService.comicManifestMarker) else { return content.rawContent }
        return XBSKernelService.comicContent(
            content.rawContent, baseURL: content.finalURL ?? "", sourceURL: source.normalized.sourceUrl
        )
    }
}
