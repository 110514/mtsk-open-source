//
//  DisplayModels.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation

struct SearchBookItem: Codable, Hashable, Identifiable, Sendable {
    var id: String { "\(sourceID)::\(detailUrl)" }
    var stableID: String { id }
    /// A merged result represents a title/author, independent of the source
    /// selected as its representative. Different books may share a source URL.
    var searchResultID: String {
        SearchBookIdentity.key(name: bookName, author: author)
    }

    let sourceID: String
    let sourceName: String
    let sourceType: String?
    let weight: Int
    let bookName: String
    let author: String?
    let detailUrl: String
    let detailRequestUrl: String?
    let url: String?
    let cover: String?
    let desc: String?
    let category: String?
    let status: String?
    let lastChapterTitle: String?
    let wordCount: String?
    let origins: [String]
    let infoHtml: String?

    var originCount: Int {
        max(1, origins.count)
    }

    static func == (lhs: SearchBookItem, rhs: SearchBookItem) -> Bool {
        lhs.sourceID == rhs.sourceID
            && lhs.sourceName == rhs.sourceName
            && lhs.sourceType == rhs.sourceType
            && lhs.weight == rhs.weight
            && lhs.bookName == rhs.bookName
            && lhs.author == rhs.author
            && lhs.detailUrl == rhs.detailUrl
            && lhs.url == rhs.url
            && lhs.cover == rhs.cover
            && lhs.desc == rhs.desc
            && lhs.category == rhs.category
            && lhs.status == rhs.status
            && lhs.lastChapterTitle == rhs.lastChapterTitle
            && lhs.wordCount == rhs.wordCount
            && lhs.origins == rhs.origins
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(sourceID)
        hasher.combine(sourceName)
        hasher.combine(sourceType)
        hasher.combine(weight)
        hasher.combine(bookName)
        hasher.combine(author)
        hasher.combine(detailUrl)
        hasher.combine(url)
        hasher.combine(cover)
        hasher.combine(desc)
        hasher.combine(category)
        hasher.combine(status)
        hasher.combine(lastChapterTitle)
        hasher.combine(wordCount)
        hasher.combine(origins)
    }

    init(
        sourceID: String,
        sourceName: String,
        sourceType: String?,
        weight: Int,
        bookName: String,
        author: String?,
        detailUrl: String,
        detailRequestUrl: String? = nil,
        url: String?,
        cover: String?,
        desc: String?,
        category: String?,
        status: String?,
        lastChapterTitle: String?,
        wordCount: String?,
        origins: [String]? = nil,
        infoHtml: String? = nil
    ) {
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.sourceType = sourceType
        self.weight = weight
        self.bookName = bookName
        self.author = author
        self.detailUrl = detailUrl
        self.detailRequestUrl = Self.trimmedNonEmpty(detailRequestUrl)
        self.url = url
        self.cover = cover
        self.desc = desc
        self.category = category
        self.status = status
        self.lastChapterTitle = lastChapterTitle
        self.wordCount = wordCount
        self.origins = Self.makeOrigins(origins, fallback: sourceID)
        self.infoHtml = infoHtml
    }

    func withOrigins(_ origins: [String]) -> SearchBookItem {
        SearchBookItem(
            sourceID: sourceID,
            sourceName: sourceName,
            sourceType: sourceType,
            weight: weight,
            bookName: bookName,
            author: author,
            detailUrl: detailUrl,
            detailRequestUrl: detailRequestUrl,
            url: url,
            cover: cover,
            desc: desc,
            category: category,
            status: status,
            lastChapterTitle: lastChapterTitle,
            wordCount: wordCount,
            origins: origins,
            infoHtml: infoHtml
        )
    }

    private enum CodingKeys: String, CodingKey {
        case sourceID
        case sourceName
        case sourceType
        case weight
        case bookName
        case author
        case detailUrl
        case detailRequestUrl
        case url
        case cover
        case desc
        case category
        case status
        case lastChapterTitle
        case wordCount
        case origins
        case infoHtml
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourceID = try container.decode(String.self, forKey: .sourceID)
        sourceName = try container.decode(String.self, forKey: .sourceName)
        sourceType = try container.decodeIfPresent(String.self, forKey: .sourceType)
        weight = try container.decode(Int.self, forKey: .weight)
        bookName = try container.decode(String.self, forKey: .bookName)
        author = try container.decodeIfPresent(String.self, forKey: .author)
        detailUrl = try container.decode(String.self, forKey: .detailUrl)
        detailRequestUrl = Self.trimmedNonEmpty(try container.decodeIfPresent(String.self, forKey: .detailRequestUrl))
        url = try container.decodeIfPresent(String.self, forKey: .url)
        cover = try container.decodeIfPresent(String.self, forKey: .cover)
        desc = try container.decodeIfPresent(String.self, forKey: .desc)
        category = try container.decodeIfPresent(String.self, forKey: .category)
        status = try container.decodeIfPresent(String.self, forKey: .status)
        lastChapterTitle = try container.decodeIfPresent(String.self, forKey: .lastChapterTitle)
        wordCount = try container.decodeIfPresent(String.self, forKey: .wordCount)
        origins = Self.makeOrigins(try container.decodeIfPresent([String].self, forKey: .origins), fallback: sourceID)
        infoHtml = try container.decodeIfPresent(String.self, forKey: .infoHtml)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sourceID, forKey: .sourceID)
        try container.encode(sourceName, forKey: .sourceName)
        try container.encodeIfPresent(sourceType, forKey: .sourceType)
        try container.encode(weight, forKey: .weight)
        try container.encode(bookName, forKey: .bookName)
        try container.encodeIfPresent(author, forKey: .author)
        try container.encode(detailUrl, forKey: .detailUrl)
        try container.encodeIfPresent(detailRequestUrl, forKey: .detailRequestUrl)
        try container.encodeIfPresent(url, forKey: .url)
        try container.encodeIfPresent(cover, forKey: .cover)
        try container.encodeIfPresent(desc, forKey: .desc)
        try container.encodeIfPresent(category, forKey: .category)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encodeIfPresent(lastChapterTitle, forKey: .lastChapterTitle)
        try container.encodeIfPresent(wordCount, forKey: .wordCount)
        try container.encode(origins, forKey: .origins)
    }

    private static func makeOrigins(_ origins: [String]?, fallback: String) -> [String] {
        var seen = Set<String>()
        let seed = origins?.isEmpty == false ? origins ?? [] : [fallback]
        let unique = seed
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        return unique.isEmpty ? [fallback] : unique
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

struct BookshelfItemViewData: Codable, Hashable, Identifiable {
    let bookID: String
    let sourceID: String
    var sourceType: String? = nil
    let detailURL: String?
    let title: String
    var originalTitle: String? = nil
    let author: String
    let coverURL: String?
    let localCoverPath: String?
    let progressText: String
    let chapterURL: String
    let chapterTitle: String
    let chapterIndex: Int
    /// 完整缓存目录。书架加载不再填它（只填下面的摘要），最近几本书在后台按需补上，开书时直接用。
    var cachedChapters: [ChapterItem]?
    let isUpdatePaused: Bool
    let createdAt: Date
    let updatedAt: Date
    /// 目录中的未读章节数。漫画当前章读完后才从计数中扣除。没有目录数据时为 nil。
    /// 必须是 Optional：该类型是 Codable，合成的解码不会用默认值补缺失的键，
    /// 非 Optional 会让不带这个键的旧备份解码失败。
    var unreadChapterCount: Int? = nil
    /// 已读漫画章节占已知目录的比例。仍在读最后一章时不会显示为读完。
    var comicReadFraction: Double? = nil
    /// 已保存的漫画章内进度。混合书源也可有漫画进度。
    var comicChapterFinished: Bool? = nil
    /// 缓存目录摘要：章数、最新一章标题、刷新/开书用的目录地址。都是 Optional，理由同上。
    var cachedChapterCount: Int? = nil
    var latestCachedChapterTitle: String? = nil
    var cachedChapterListURL: String? = nil
    /// 摘要取自的缓存行版本（地址 + 抓取时间）。重载时只有版本相同才沿用已补上的完整目录。
    var cachedCatalogRevision: String? = nil
    var groupID: String? = nil
    /// 整书阅读进度（0…1），由阅读位置和章数折算；仅用于可定制的列表百分比字段。
    var storedWholeBookProgress: Double? = nil

    var id: String { bookID }

    /// 阅读模式自动识别查缓存时用的 URL 候选：详情地址 + 已缓存的目录地址（书架打开、续读卡、历史共用）。
    var readingModeLookupURLs: [String?] { [detailURL, cachedChapterListURL] }

    mutating func attachCachedChapters(_ chapters: [ChapterItem]) {
        cachedChapters = chapters
        guard comicChapterFinished != nil || BookSourceKind.isComic(sourceType) else { return }

        // 阅读器跳过卷标题。目录重排时，磁盘里的原章序可能已经过期。
        let readable = chapters.filter { !$0.isVolume }
        var finishedCount = 0
        if let comicChapterFinished {
            let url = normalizedChapterURLMatchText(chapterURL)
            if !url.isEmpty,
               let position = readable.firstIndex(where: { normalizedChapterURLMatchText($0.url) == url }) {
                finishedCount = position + (comicChapterFinished ? 1 : 0)
            } else {
                finishedCount = readable.prefix(while: { $0.index < chapterIndex }).count
            }
        }
        unreadChapterCount = readable.count - finishedCount
        comicReadFraction = readable.isEmpty ? 0 : Double(finishedCount) / Double(readable.count)
        latestCachedChapterTitle = readable.last?.title
    }

    func asSearchBookItem(sourceName: String? = nil) -> SearchBookItem? {
        guard let detailURL = Self.trimmedNonEmpty(detailURL) else {
            return nil
        }
        let resolvedSourceName = Self.trimmedNonEmpty(sourceName) ?? sourceID
        return SearchBookItem(
            sourceID: sourceID,
            sourceName: resolvedSourceName,
            sourceType: sourceType,
            weight: 0,
            bookName: originalTitle ?? title,
            author: author,
            detailUrl: detailURL,
            url: detailURL,
            cover: coverURL,
            desc: nil,
            category: nil,
            status: nil,
            lastChapterTitle: chapterTitle,
            wordCount: nil
        )
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

struct SearchHistoryItem: Codable, Hashable, Identifiable, Sendable {
    let keyword: String
    var id: String { keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
}

struct BookDetailModel: Codable, Hashable, Sendable {
    let sourceID: String
    let sourceName: String
    let title: String
    let bookName: String?
    let author: String?
    let cover: String?
    let desc: String?
    let category: String?
    let status: String?
    let lastChapterTitle: String?
    let updateTime: String?
    let chapterListUrl: String?
    let url: String?
    let infoHtml: String?
    let tocHtml: String?
    /// 书源 `ruleBookInfo.statistics` 解析出的详情统计（如 likes / total_views）；旧详情或源没有该规则时为 nil。
    let statistics: [String: String]?

    init(
        sourceID: String,
        sourceName: String,
        title: String,
        bookName: String? = nil,
        author: String? = nil,
        cover: String? = nil,
        desc: String? = nil,
        category: String? = nil,
        status: String? = nil,
        lastChapterTitle: String? = nil,
        updateTime: String? = nil,
        chapterListUrl: String? = nil,
        url: String? = nil,
        infoHtml: String? = nil,
        tocHtml: String? = nil,
        statistics: [String: String]? = nil
    ) {
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.title = title
        self.bookName = bookName
        self.author = author
        self.cover = cover
        self.desc = desc
        self.category = category
        self.status = status
        self.lastChapterTitle = lastChapterTitle
        self.updateTime = updateTime
        self.chapterListUrl = chapterListUrl
        self.url = url
        self.infoHtml = infoHtml
        self.tocHtml = tocHtml
        self.statistics = statistics
    }

    var displayTitle: String {
        bookName ?? title
    }

    /// 书架详情缓存用的精简快照：去掉体积较大的原始 HTML，联网后会重新补全。
    var displaySnapshot: BookDetailModel {
        // 简介限制在 2 万字以内，避免个别书源的长简介把缓存和备份撑大。
        let cachedDesc = desc.map { $0.count > 20_000 ? String($0.prefix(20_000)) : $0 }
        return BookDetailModel(
            sourceID: sourceID,
            sourceName: sourceName,
            title: title,
            bookName: bookName,
            author: author,
            cover: cover,
            desc: cachedDesc,
            category: category,
            status: status,
            lastChapterTitle: lastChapterTitle,
            updateTime: updateTime,
            chapterListUrl: chapterListUrl,
            url: url,
            infoHtml: nil,
            tocHtml: nil,
            statistics: statistics
        )
    }

    /// 展示时用用户保存的简介覆盖书源简介；原始详情仍用于缓存和换源。
    func replacingDescription(_ description: String?) -> BookDetailModel {
        BookDetailModel(
            sourceID: sourceID,
            sourceName: sourceName,
            title: title,
            bookName: bookName,
            author: author,
            cover: cover,
            desc: description,
            category: category,
            status: status,
            lastChapterTitle: lastChapterTitle,
            updateTime: updateTime,
            chapterListUrl: chapterListUrl,
            url: url,
            infoHtml: infoHtml,
            tocHtml: tocHtml,
            statistics: statistics
        )
    }

    /// 沿用列表已显示的封面地址：同一个书源下，发现/搜索列表已经显示了封面时，
    /// 详情接口即便返回另一个地址（聚合源常见：签名参数、CDN 主机或尺寸不同）也不再切换，
    /// 直接命中已缓存/正在显示的那张图，避免进入详情页后再次加载封面。
    func keepingListCover(_ listCover: String?, sourceID listSourceID: String) -> BookDetailModel {
        let trimmed = listCover?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard sourceID == listSourceID, !trimmed.isEmpty, cover != trimmed else { return self }
        return BookDetailModel(
            sourceID: sourceID,
            sourceName: sourceName,
            title: title,
            bookName: bookName,
            author: author,
            cover: trimmed,
            desc: desc,
            category: category,
            status: status,
            lastChapterTitle: lastChapterTitle,
            updateTime: updateTime,
            chapterListUrl: chapterListUrl,
            url: url,
            infoHtml: infoHtml,
            tocHtml: tocHtml,
            statistics: statistics
        )
    }

    /// 用发现/搜索页的条目补详情接口没给出的字段：空串、空白与 nil 一样视为缺失。
    /// 书源规则解析不到封面时返回的是 ""，不是 nil，`??` 会让它盖掉发现页已有的封面。
    func filled(from item: SearchBookItem) -> BookDetailModel {
        func pick(_ primary: String?, _ fallback: String?) -> String? {
            [primary, fallback].compactMap { $0 }.first {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
        let resolvedTitle = title == "未命名书籍" || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? item.bookName
            : title
        return BookDetailModel(
            sourceID: sourceID,
            sourceName: sourceName,
            title: resolvedTitle,
            bookName: pick(bookName, item.bookName),
            author: pick(author, item.author),
            cover: pick(cover, item.cover),
            desc: pick(desc, item.desc),
            category: pick(category, item.category),
            status: pick(status, item.status),
            lastChapterTitle: pick(lastChapterTitle, item.lastChapterTitle),
            updateTime: updateTime,
            chapterListUrl: pick(chapterListUrl, item.detailUrl),
            url: pick(url, pick(item.url, item.detailUrl)),
            infoHtml: infoHtml,
            tocHtml: tocHtml,
            statistics: statistics
        )
    }
}

struct ChapterItem: Codable, Hashable, Identifiable, Sendable {
    var id: String { "\(sourceID)::\(bookUrl ?? "")::\(url)" }

    /// Older catalogs omit bookUrl. Use the same owner when reading and looking up offline content.
    func contentCacheBookURL(fallback: String?) -> String? {
        trimmedNonEmptyString(bookUrl) ?? trimmedNonEmptyString(fallback) ?? trimmedNonEmptyString(url)
    }

    let sourceID: String
    let title: String
    let url: String
    /// The response URL of the catalog/TOC page where this chapter was parsed (Android BookChapter.baseUrl).
    let baseUrl: String?
    /// Canonical catalog/base URL used to resolve and refresh this chapter.
    /// Kept as `detailUrl` for persisted-data compatibility; it is not the chapter URL.
    let detailUrl: String?
    /// The book identity (Android BookChapter.bookUrl).
    let bookUrl: String?
    let index: Int
    let isVolume: Bool
    /// Optional parent volume/part title (e.g. EPUB nested TOC or TXT volume container).
    let volumeTitle: String?
    /// Display text returned by the source's per-chapter TOC rule.
    let updateTime: String?
    /// Android BookChapter.variableMap carried by a chapter from TOC parsing
    /// into content parsing. Keep this separate from the chapter's regular
    /// model fields so java.get("title") still observes the real title.
    let ruleVariables: [String: String]

    init(
        sourceID: String,
        title: String,
        url: String,
        baseUrl: String? = nil,
        detailUrl: String? = nil,
        bookUrl: String? = nil,
        index: Int,
        isVolume: Bool = false,
        updateTime: String? = nil,
        ruleVariables: [String: String] = [:],
        volumeTitle: String? = nil
    ) {
        self.sourceID = sourceID
        self.title = title
        self.url = url
        self.baseUrl = baseUrl ?? detailUrl
        self.detailUrl = detailUrl ?? baseUrl
        self.bookUrl = bookUrl
        self.index = index
        self.isVolume = isVolume
        self.volumeTitle = volumeTitle
        self.updateTime = updateTime
        self.ruleVariables = ruleVariables
    }

    /// Returns the same persisted chapter identity with the variables captured
    /// while Android's BookChapter was being parsed from the TOC.
    func withRuleVariables(_ variables: [String: String]) -> ChapterItem {
        ChapterItem(
            sourceID: sourceID,
            title: title,
            url: url,
            baseUrl: baseUrl,
            detailUrl: detailUrl,
            bookUrl: bookUrl,
            index: index,
            isVolume: isVolume,
            updateTime: updateTime,
            ruleVariables: variables,
            volumeTitle: volumeTitle
        )
    }

    private enum CodingKeys: String, CodingKey {
        case sourceID
        case title
        case url
        case baseUrl
        case detailUrl
        case bookUrl
        case index
        case isVolume
        case volumeTitle
        case updateTime
        case ruleVariables
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourceID = try container.decode(String.self, forKey: .sourceID)
        title = try container.decode(String.self, forKey: .title)
        url = try container.decode(String.self, forKey: .url)
        let decodedBaseUrl = try container.decodeIfPresent(String.self, forKey: .baseUrl)
        let decodedDetailUrl = try container.decodeIfPresent(String.self, forKey: .detailUrl)
        baseUrl = decodedBaseUrl ?? decodedDetailUrl
        detailUrl = decodedDetailUrl ?? decodedBaseUrl
        bookUrl = try container.decodeIfPresent(String.self, forKey: .bookUrl)
        index = try container.decode(Int.self, forKey: .index)
        isVolume = try container.decodeIfPresent(Bool.self, forKey: .isVolume) ?? false
        volumeTitle = try container.decodeIfPresent(String.self, forKey: .volumeTitle)
        updateTime = try container.decodeIfPresent(String.self, forKey: .updateTime)
        ruleVariables = try container.decodeIfPresent([String: String].self, forKey: .ruleVariables) ?? [:]
    }

    // MTSK source-scoped adaptation of Android raw-url equality: depends on (sourceID, url).
    // baseUrl does NOT enter equality or hashing!
    static func == (lhs: ChapterItem, rhs: ChapterItem) -> Bool {
        lhs.sourceID == rhs.sourceID && lhs.url == rhs.url
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(sourceID)
        hasher.combine(url)
    }
}

struct ChapterContentModel: Codable, Hashable {
    let sourceID: String
    let title: String?
    let rawContent: String
    let cleanContent: String
    let nextPageUrl: String?
    let finalURL: String?
}
