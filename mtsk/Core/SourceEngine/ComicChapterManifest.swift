//
//  ComicChapterManifest.swift
//  mtsk
//
//  PR-2 漫画章节清单：漫画阅读器的唯一标准章节输入。
//  身份（章节）与资源身份（图片文件）分离：同一图片可被多页引用，
//  两页不因引用同一图片而变成同一页。签名过期刷新地址不改变页身份。
//

import Foundation

/// 漫画章节清单：有序页面 + 章节身份 + 内容版本。
struct ComicChapterManifest: Sendable, Equatable, Codable {
    let bookID: String
    let sourceID: String
    let chapterID: String
    let chapterURL: String
    let chapterIndex: Int
    let title: String
    /// 内容版本（正文指纹）：原文变化即失效，驱动清单缓存刷新。
    let revision: String
    let pages: [ComicPage]
    /// 章节级图片解码 JS 脚本（imageDecode 非原生标识时）；由 PR-3 管线执行，本层只透传。
    let decodeScript: String?
    /// 命中的原生解码器标识或参数化规则（如 `jm-scramble`、`slice-scramble?when=...`）；
    /// 与 decodeScript 互斥，由 ComicImageDecodePlan 解析。
    let decodeNativeDecoder: String?
    /// 章节级图片显示提示原文（imageStyle），由 PR-4 阅读器解释，本层只透传。
    let displayHintRaw: String?
    /// 混合内容块顺序（图文混排不断章；纯漫画章节可为空，按 pages 渲染）。
    let blocks: [ComicContentBlock]
    let fetchedAt: Date
    /// 章节正文请求最终响应地址（处理重定向后的实际 URL，用于相对图片基准与防盗链）。
    let finalURL: String?

    init(
        bookID: String,
        sourceID: String,
        chapterID: String,
        chapterURL: String,
        chapterIndex: Int,
        title: String,
        revision: String,
        pages: [ComicPage],
        decodeScript: String? = nil,
        decodeNativeDecoder: String? = nil,
        displayHintRaw: String? = nil,
        blocks: [ComicContentBlock] = [],
        fetchedAt: Date = Date(),
        finalURL: String? = nil
    ) {
        self.bookID = bookID
        self.sourceID = sourceID
        self.chapterID = chapterID
        self.chapterURL = chapterURL
        self.chapterIndex = chapterIndex
        self.title = title
        self.revision = revision
        self.pages = pages
        self.decodeScript = decodeScript
        self.decodeNativeDecoder = decodeNativeDecoder
        self.displayHintRaw = displayHintRaw
        self.blocks = blocks
        self.fetchedAt = fetchedAt
        self.finalURL = finalURL
    }

    /// 稳定页身份：章节 ID + 页序号（与图片 URL 无关，签名刷新不漂移）。
    static func pageID(chapterID: String, pageIndex: Int) -> String {
        "\(chapterID)#page-\(pageIndex)"
    }
}

extension ComicChapterManifest {
    /// 原始 imageDecode 文本（脚本或原生标识），用于缓存盐 / 请求版本。
    var decodeRule: String? { decodeScript ?? decodeNativeDecoder }

    /// 由已落库的两个字段还原解码计划（直接使用，不再判断字符串）。
    var decodePlan: ComicImageDecodePlan {
        if let native = decodeNativeDecoder {
            return ComicImageDecodePlan(raw: native)
        }
        return ComicImageDecodePlan(raw: decodeScript)
    }

    private enum CodingKeys: String, CodingKey {
        case bookID, sourceID, chapterID, chapterURL, chapterIndex, title, revision, pages
        case decodeScript, decodeNativeDecoder, decodeRule, displayHintRaw, blocks, fetchedAt, finalURL
    }

    /// 兼容旧版清单：旧 JSON 只有 `decodeRule` 字符串，按注册表拆回脚本 / 原生标识。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookID = try container.decode(String.self, forKey: .bookID)
        sourceID = try container.decode(String.self, forKey: .sourceID)
        chapterID = try container.decode(String.self, forKey: .chapterID)
        chapterURL = try container.decode(String.self, forKey: .chapterURL)
        chapterIndex = try container.decode(Int.self, forKey: .chapterIndex)
        title = try container.decode(String.self, forKey: .title)
        revision = try container.decode(String.self, forKey: .revision)
        pages = try container.decode([ComicPage].self, forKey: .pages)
        let legacyPlan = ComicImageDecodePlan(raw: try container.decodeIfPresent(String.self, forKey: .decodeRule))
        decodeScript = try container.decodeIfPresent(String.self, forKey: .decodeScript) ?? legacyPlan.script
        decodeNativeDecoder = try container.decodeIfPresent(String.self, forKey: .decodeNativeDecoder) ?? legacyPlan.nativeDecoderIdentifier
        displayHintRaw = try container.decodeIfPresent(String.self, forKey: .displayHintRaw)
        blocks = try container.decodeIfPresent([ComicContentBlock].self, forKey: .blocks) ?? []
        fetchedAt = try container.decode(Date.self, forKey: .fetchedAt)
        finalURL = try container.decodeIfPresent(String.self, forKey: .finalURL)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(bookID, forKey: .bookID)
        try container.encode(sourceID, forKey: .sourceID)
        try container.encode(chapterID, forKey: .chapterID)
        try container.encode(chapterURL, forKey: .chapterURL)
        try container.encode(chapterIndex, forKey: .chapterIndex)
        try container.encode(title, forKey: .title)
        try container.encode(revision, forKey: .revision)
        try container.encode(pages, forKey: .pages)
        try container.encodeIfPresent(decodeScript, forKey: .decodeScript)
        try container.encodeIfPresent(decodeNativeDecoder, forKey: .decodeNativeDecoder)
        // 同时写回旧字段，保证回退旧版本 App 时仍能读到原始 imageDecode 文本。
        try container.encodeIfPresent(decodeRule, forKey: .decodeRule)
        try container.encodeIfPresent(displayHintRaw, forKey: .displayHintRaw)
        try container.encode(blocks, forKey: .blocks)
        try container.encode(fetchedAt, forKey: .fetchedAt)
        try container.encodeIfPresent(finalURL, forKey: .finalURL)
    }
}

/// 漫画页：位置 + 资源引用（不持有图片字节）。
struct ComicPage: Sendable, Equatable, Codable, Identifiable {
    var id: String { pageID }
    let pageID: String
    let pageIndex: Int
    let resource: ComicImageResource
}

/// 图片资源引用。
struct ComicImageResource: Sendable, Equatable, Codable {
    /// 标签中的原始引用（含可能的 Legado 请求选项）。
    let originalReference: String
    /// 解析后的请求地址（相对地址已绝对化，`{...}` 选项已分离）。
    let resolvedURL: String
    let hasRequestOptions: Bool
    let isDataURL: Bool
    var isNativeUnavailablePage: Bool {
        originalReference == XBSMediaContent.unavailableComicReference || resolvedURL == XBSMediaContent.unavailableComicReference
    }
    /// 是否为已落盘的本地文件（正文内联解码产物；管线按本地资源处理）。
    var isLocalFile: Bool {
        resolvedURL.lowercased().hasPrefix("file:")
    }
}

/// 图片请求上下文：书源身份 + 章节来源 + 授权作用域（PR-3 构造真实请求用）。
struct ComicImageRequestContext: Sendable, Equatable, Codable {
    let sourceID: String
    let bookID: String
    let chapterURL: String
    /// 构造请求时的章节最终响应地址（相对 URL 解析与 Referer 语义基准）。
    let finalURL: String?
}

/// 混合内容块：保留图文混排的正文块顺序。
enum ComicContentBlock: Sendable, Equatable, Codable {
    case text(String)
    case image(pageIndex: Int)
}
