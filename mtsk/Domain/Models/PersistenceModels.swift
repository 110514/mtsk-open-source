//
//  PersistenceModels.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation

struct ChapterCacheEntry: Codable, Hashable, Identifiable {
    var id: String { persistedID ?? Self.id(sourceID: sourceID, chapterURL: chapterURL, bookURL: bookURL) }

    /// An older SQLite row may use an unnormalized key. Keep its exact identity
    /// for removal/resave; portable encoded entries derive identity from their fields.
    private let persistedID: String?

    let sourceID: String
    let chapterURL: String
    let bookURL: String?
    let title: String?
    let rawContent: String
    let cleanContent: String
    let preservesSourceParagraphs: Bool?
    let fetchedAt: Date

    init(
        sourceID: String,
        chapterURL: String,
        bookURL: String? = nil,
        title: String?,
        rawContent: String,
        cleanContent: String,
        fetchedAt: Date,
        preservesSourceParagraphs: Bool? = nil,
        persistedID: String? = nil
    ) {
        self.sourceID = sourceID
        self.chapterURL = chapterURL
        self.bookURL = bookURL
        self.title = title
        self.rawContent = rawContent
        self.cleanContent = cleanContent
        self.fetchedAt = fetchedAt
        self.preservesSourceParagraphs = preservesSourceParagraphs
        self.persistedID = persistedID == Self.id(sourceID: sourceID, chapterURL: chapterURL, bookURL: bookURL)
            ? nil : persistedID
    }

    private enum CodingKeys: String, CodingKey {
        case sourceID
        case chapterURL
        case bookURL
        case title
        case rawContent
        case cleanContent
        case preservesSourceParagraphs
        case fetchedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourceID = try container.decode(String.self, forKey: .sourceID)
        chapterURL = try container.decode(String.self, forKey: .chapterURL)
        bookURL = try container.decodeIfPresent(String.self, forKey: .bookURL)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        rawContent = try container.decode(String.self, forKey: .rawContent)
        cleanContent = try container.decode(String.self, forKey: .cleanContent)
        preservesSourceParagraphs = try container.decodeIfPresent(Bool.self, forKey: .preservesSourceParagraphs)
        fetchedAt = try container.decode(Date.self, forKey: .fetchedAt)
        persistedID = nil
    }

    static func id(sourceID: String, chapterURL: String, bookURL: String? = nil) -> String {
        keyPrefix(sourceID: sourceID, bookURL: bookURL) + normalizedChapterURLMatchText(chapterURL)
    }

    static func keyPrefix(sourceID: String, bookURL: String?) -> String {
        guard let bookURL = trimmedNonEmptyString(bookURL) else { return "\(sourceID)::" }
        return "\(sourceID)::\(normalizedChapterURLMatchText(bookURL))::"
    }
}

/// 书架一本书的目录摘要：书架只要章数、最新一章标题和目录地址，不必每次加载都把整份目录解码出来
///（聚合源一份目录约 2 MB JSON，SE 实测 10 本书一次加载 7 秒、内存涨 100 MB）。
/// 摘要由完整目录按原逻辑（排序归一化）算出，绑定到目录缓存行（来源 + 地址 + 抓取时间）：
/// 行被替换或清掉就失效，下次按原路径重算。
struct BookshelfCatalogSummary: Hashable, Sendable {
    let bookID: String
    let sourceID: String
    let cacheChapterListURL: String
    let cacheFetchedAt: Double
    let chapterCount: Int
    let latestChapterTitle: String?
    /// 刷新、开书时用的目录地址（按章节 detailUrl 推出，与书架原逻辑一致），推不出时为 nil。
    let catalogURL: String?

    /// 缓存行版本：同一地址重新落库（抓取时间变）或换了地址都会变。
    var cacheRevision: String { "\(normalizedChapterURLMatchText(cacheChapterListURL))|\(cacheFetchedAt)" }
}

struct ChapterListCacheEntry: Codable, Hashable, Identifiable {
    var id: String { "\(sourceID)::\(normalizedChapterURLMatchText(chapterListURL))" }

    let sourceID: String
    let chapterListURL: String
    let chapters: [ChapterItem]
    let fetchedAt: Date
    let tocHtml: String?

    /// PR-18/F4: 保存该行时的 bookContext 归一作用域哈希(16 hex)。空串 = 升级前旧行/
    /// 测试手工构造行, 命中读对空串宽容(见 FetchChapterListUseCase.scopeFiltered);
    /// 非空则须与本次调用 scope 相等才命中(异 context 隔离, 审计 F4)。
    var contextScope: String = ""
}

struct ReadingProgressEntry: Codable, Hashable, Identifiable, Sendable {
    var id: String { bookID }

    let bookID: String
    let bookTitle: String
    let author: String
    let coverURL: String
    let coverLocalPath: String
    let chapterURL: String
    let chapterTitle: String
    let offset: Double
    let createdAt: Date
    let updatedAt: Date
    let locator: ReaderLocator?
    let isInBookshelf: Bool

    init(
        bookID: String,
        bookTitle: String,
        author: String,
        coverURL: String,
        coverLocalPath: String,
        chapterURL: String,
        chapterTitle: String,
        offset: Double,
        createdAt: Date,
        updatedAt: Date,
        locator: ReaderLocator? = nil,
        isInBookshelf: Bool = true
    ) {
        self.bookID = bookID
        self.bookTitle = bookTitle
        self.author = author
        self.coverURL = coverURL
        self.coverLocalPath = coverLocalPath
        self.chapterURL = chapterURL
        self.chapterTitle = chapterTitle
        self.offset = offset
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.locator = locator
        self.isInBookshelf = isInBookshelf
    }

    enum CodingKeys: String, CodingKey {
        case bookID
        case bookTitle
        case author
        case coverURL
        case coverLocalPath
        case chapterURL
        case chapterTitle
        case offset
        case createdAt
        case updatedAt
        case locator
        case isInBookshelf
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookID = try container.decode(String.self, forKey: .bookID)
        bookTitle = try container.decode(String.self, forKey: .bookTitle)
        author = try container.decode(String.self, forKey: .author)
        coverURL = try container.decode(String.self, forKey: .coverURL)
        coverLocalPath = try container.decode(String.self, forKey: .coverLocalPath)
        chapterURL = try container.decode(String.self, forKey: .chapterURL)
        chapterTitle = try container.decode(String.self, forKey: .chapterTitle)
        offset = try container.decode(Double.self, forKey: .offset)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        locator = try container.decodeIfPresent(ReaderLocator.self, forKey: .locator)
        isInBookshelf = try container.decodeIfPresent(Bool.self, forKey: .isInBookshelf) ?? true
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(bookID, forKey: .bookID)
        try container.encode(bookTitle, forKey: .bookTitle)
        try container.encode(author, forKey: .author)
        try container.encode(coverURL, forKey: .coverURL)
        try container.encode(coverLocalPath, forKey: .coverLocalPath)
        try container.encode(chapterURL, forKey: .chapterURL)
        try container.encode(chapterTitle, forKey: .chapterTitle)
        try container.encode(offset, forKey: .offset)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(locator, forKey: .locator)
        try container.encode(isInBookshelf, forKey: .isInBookshelf)
    }
}

struct BookExtraEntry: Codable, Hashable, Identifiable, Sendable {
    var id: String { bookID }

    let bookID: String
    var customCover: String?
    var customIntro: String?
    var groupID: String?
    var stopUpdate: Bool
    var totalChapterNum: Int
    var lastCheckTime: Date
    var customTag: String?
    var extraJSON: String?

    init(
        bookID: String,
        customCover: String? = nil,
        customIntro: String? = nil,
        groupID: String? = nil,
        stopUpdate: Bool = false,
        totalChapterNum: Int = 0,
        lastCheckTime: Date = Date(timeIntervalSince1970: 0),
        customTag: String? = nil,
        extraJSON: String? = nil
    ) {
        self.bookID = bookID
        self.customCover = customCover
        self.customIntro = customIntro
        self.groupID = groupID
        self.stopUpdate = stopUpdate
        self.totalChapterNum = totalChapterNum
        self.lastCheckTime = lastCheckTime
        self.customTag = customTag
        self.extraJSON = extraJSON
    }
}

/// 书签锚点：书签定位到「页首字」在章节正文里的 UTF-16 偏移，而不是第几页。
///
/// 页码只对当前排版成立（字号、行距、边距、横竖屏一变就失效）；字符偏移是章节正文的
/// 绝对坐标，分页只是对同一份正文的切分，因此对重新分页免疫。
/// 繁简转换逐 UTF-16 单元映射、长度不变，所以显示坐标与源坐标是同一个数值。
struct BookmarkContentAnchor: Codable, Equatable, Sendable {
    /// 尚未锚定的旧数据（迁移时只保留了页码）。
    static let unresolved = -1

    /// 页首字偏移；`unresolved` 表示这条书签还是旧的「按页」记录，等用户打开时回填。
    let utf16Offset: Int
    /// 从页首起最多 40 个 UTF-16 单元：精确校验与全章查找的针。
    let quote: String
    /// 锚点前 30 个 UTF-16 单元：quote 在章内重复时消歧。
    let prefix: String
    /// 锚点后 30 个 UTF-16 单元：同上。
    let suffix: String

    static let quoteLength = 40
    static let contextLength = 30

    static let empty = BookmarkContentAnchor(utf16Offset: unresolved, quote: "", prefix: "", suffix: "")

    var isResolved: Bool { utf16Offset >= 0 }
}

/// 书签锚点的截取与重定位。
///
/// 与 `BookAnnotationAnchorResolver` 同一套思路（先校验精确偏移，再用上下文打分找回），
/// 但书签有独立的窗口长度：锚点只需落在「某一页的第一个字」，比划线的选区更短也更稳。
enum BookmarkAnchorResolver {
    /// 截取锚点；偏移先对齐到字素簇边界，避免落在 emoji 等代理对中间。
    static func capture(in chapterText: String, utf16Offset: Int) -> BookmarkContentAnchor {
        let text = chapterText as NSString
        guard text.length > 0 else { return .empty }
        let aligned = graphemeAlignedOffset(utf16Offset, in: text)
        guard aligned < text.length else {
            return BookmarkContentAnchor(utf16Offset: text.length, quote: "", prefix: "", suffix: "")
        }
        let quoteLength = min(BookmarkContentAnchor.quoteLength, text.length - aligned)
        let quote = text.substring(with: NSRange(location: aligned, length: quoteLength))
        let prefixStart = max(0, aligned - BookmarkContentAnchor.contextLength)
        let prefix = text.substring(with: NSRange(location: prefixStart, length: aligned - prefixStart))
        let suffixStart = aligned + quoteLength
        let suffixLength = min(BookmarkContentAnchor.contextLength, text.length - suffixStart)
        let suffix = suffixLength > 0
            ? text.substring(with: NSRange(location: suffixStart, length: suffixLength))
            : ""
        return BookmarkContentAnchor(
            utf16Offset: aligned,
            quote: quote,
            prefix: prefix,
            suffix: suffix
        )
    }

    /// 把锚点解析回当前正文里的偏移：精确偏移 → 引文全章查找 + 上下文打分 → nil。
    static func resolve(_ anchor: BookmarkContentAnchor, in chapterText: String) -> Int? {
        guard anchor.isResolved else { return nil }
        let text = chapterText as NSString
        guard text.length > 0 else { return nil }
        if anchor.quote.isEmpty {
            return min(anchor.utf16Offset, text.length)
        }
        let exact = min(anchor.utf16Offset, max(text.length - anchor.quote.utf16.count, 0))
        let exactRange = NSRange(location: exact, length: min(anchor.quote.utf16.count, text.length - exact))
        if exactRange.length > 0, text.substring(with: exactRange) == anchor.quote {
            return exact
        }

        let candidates = matchRanges(of: anchor.quote, in: text)
        guard !candidates.isEmpty else { return nil }
        if candidates.count == 1 { return candidates[0].location }

        var best = candidates[0]
        var bestScore = Int.min
        for candidate in candidates {
            var score = 0
            if !anchor.prefix.isEmpty {
                let start = max(0, candidate.location - anchor.prefix.utf16.count)
                let slice = text.substring(with: NSRange(location: start, length: candidate.location - start))
                score += commonSuffixLength(slice, anchor.prefix) * 10
            }
            if !anchor.suffix.isEmpty {
                let start = NSMaxRange(candidate)
                let length = min(anchor.suffix.utf16.count, text.length - start)
                let slice = length > 0 ? text.substring(with: NSRange(location: start, length: length)) : ""
                score += commonPrefixLength(slice, anchor.suffix) * 10
            }
            score -= abs(candidate.location - anchor.utf16Offset) / 32
            if score > bestScore {
                bestScore = score
                best = candidate
            }
        }
        return best.location
    }

    /// 把偏移推进到字素簇起点：落在代理对/组合字中间时退回该字符起始位置。
    static func graphemeAlignedOffset(_ offset: Int, in text: NSString) -> Int {
        guard text.length > 0 else { return 0 }
        var offset = min(max(offset, 0), text.length)
        guard offset < text.length else { return offset }
        let character = text.character(at: offset)
        let isLowSurrogate = character >= 0xDC00 && character <= 0xDFFF
        let isCombiningOrVariation = (0x0300...0x036F).contains(character)
            || (0xFE00...0xFE0F).contains(character)
            || (0x200D == character)
        guard isLowSurrogate || isCombiningOrVariation else { return offset }
        var cursor = offset
        while cursor > 0 {
            let previous = text.character(at: cursor - 1)
            let previousIsHighSurrogate = previous >= 0xD800 && previous <= 0xDBFF
            if previousIsHighSurrogate { return cursor - 1 }
            let previousIsCombining = (0x0300...0x036F).contains(previous)
                || (0xFE00...0xFE0F).contains(previous)
                || (0x200D == previous)
            guard previousIsCombining else { break }
            cursor -= 1
            offset = cursor
        }
        return offset
    }

    private static func matchRanges(of needle: String, in haystack: NSString) -> [NSRange] {
        var results: [NSRange] = []
        var searchStart = 0
        let totalLength = haystack.length
        while searchStart < totalLength {
            let found = haystack.range(
                of: needle,
                options: [.literal],
                range: NSRange(location: searchStart, length: totalLength - searchStart)
            )
            guard found.location != NSNotFound, found.length > 0 else { break }
            results.append(found)
            searchStart = found.location + max(1, found.length)
            if results.count >= 64 { break }
        }
        return results
    }

    private static func commonPrefixLength(_ lhs: String, _ rhs: String) -> Int {
        var count = 0
        for (a, b) in zip(lhs, rhs) {
            if a == b { count += 1 } else { break }
        }
        return count
    }

    private static func commonSuffixLength(_ lhs: String, _ rhs: String) -> Int {
        var count = 0
        for (a, b) in zip(lhs.reversed(), rhs.reversed()) {
            if a == b { count += 1 } else { break }
        }
        return count
    }
}

struct BookmarkEntry: Codable, Hashable, Identifiable, Sendable {
    let bookID: String
    let bookTitle: String
    let chapterURL: String
    let chapterTitle: String
    let pageIndex: Int
    let createdAt: Date
    let updatedAt: Date
    /// 内容坐标锚点；旧数据为 `.empty`（`utf16Offset == -1`），打开时按页码回填。
    let anchor: BookmarkContentAnchor

    init(
        bookID: String,
        bookTitle: String,
        chapterURL: String,
        chapterTitle: String,
        pageIndex: Int,
        createdAt: Date,
        updatedAt: Date,
        anchor: BookmarkContentAnchor = .empty
    ) {
        self.bookID = bookID
        self.bookTitle = bookTitle
        self.chapterURL = chapterURL
        self.chapterTitle = chapterTitle
        self.pageIndex = pageIndex
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.anchor = anchor
    }

    /// 同章多页：已锚定的书签按偏移区分，未锚定的旧记录仍按「书 + 章节」唯一。
    var id: String {
        Self.id(bookID: bookID, chapterURL: chapterURL, utf16Offset: anchor.utf16Offset)
    }

    static func id(bookID: String, chapterURL: String, utf16Offset: Int = BookmarkContentAnchor.unresolved) -> String {
        let key = "\(bookID)::\(normalizedChapterURLMatchText(chapterURL))"
        return utf16Offset >= 0 ? "\(key)#\(utf16Offset)" : key
    }

    /// 与 `id` 同源的键：用于「同一条书签的记录身份」，不含偏移。
    static func chapterKey(bookID: String, chapterURL: String) -> String {
        id(bookID: bookID, chapterURL: chapterURL)
    }

    private enum CodingKeys: String, CodingKey {
        case bookID, bookTitle, chapterURL, chapterTitle, pageIndex, createdAt, updatedAt, anchor
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookID = try container.decode(String.self, forKey: .bookID)
        bookTitle = try container.decodeIfPresent(String.self, forKey: .bookTitle) ?? ""
        chapterURL = try container.decode(String.self, forKey: .chapterURL)
        chapterTitle = try container.decodeIfPresent(String.self, forKey: .chapterTitle) ?? ""
        pageIndex = try container.decodeIfPresent(Int.self, forKey: .pageIndex) ?? 0
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        // 旧备份没有 anchor：视为未锚定，等打开时回填。
        anchor = try container.decodeIfPresent(BookmarkContentAnchor.self, forKey: .anchor) ?? .empty
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(bookID, forKey: .bookID)
        try container.encode(bookTitle, forKey: .bookTitle)
        try container.encode(chapterURL, forKey: .chapterURL)
        try container.encode(chapterTitle, forKey: .chapterTitle)
        try container.encode(pageIndex, forKey: .pageIndex)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        // 未锚定时不写 anchor，旧版本 App 仍能读回这份备份。
        if anchor.isResolved {
            try container.encode(anchor, forKey: .anchor)
        }
    }

    static func == (lhs: BookmarkEntry, rhs: BookmarkEntry) -> Bool {
        lhs.bookID == rhs.bookID
            && lhs.bookTitle == rhs.bookTitle
            && lhs.chapterURL == rhs.chapterURL
            && lhs.chapterTitle == rhs.chapterTitle
            && lhs.pageIndex == rhs.pageIndex
            && lhs.createdAt == rhs.createdAt
            && lhs.updatedAt == rhs.updatedAt
            && lhs.anchor == rhs.anchor
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(bookID)
        hasher.combine(chapterURL)
        hasher.combine(pageIndex)
        hasher.combine(createdAt)
        hasher.combine(updatedAt)
        hasher.combine(anchor.utf16Offset)
    }
}

/// 听书进度（speech-resume）：与文字阅读进度彻底解耦。
/// 阅读位置用 ReadingProgressEntry.locator，听书位置用本表 + 整章 UTF-16 坐标。
/// 耳朵听到第 35 章时，眼睛仍可停在第 20 章，互不覆盖。
struct ReadAloudProgressEntry: Codable, Hashable, Identifiable, Sendable {
    var id: String { bookID }

    let bookID: String
    let sourceID: String
    let chapterID: String
    let chapterURL: String
    let chapterTitle: String
    let chapterIndex: Int
    /// 整章 UTF-16 坐标（与 ReadAloudSessionStore.currentUTF16Offset 同坐标系）。
    let textOffset: Int
    /// 可选：更精确恢复到句。
    let cueID: String?
    /// 偏移处开头的一小段原文（见 ReadAloudAnchor）：文本变化后用来重新定位。旧数据为 nil。
    let anchorText: String?
    /// 偏移之前的一小段上下文，用来区分重复对白。
    let anchorPrefix: String?
    /// 保存时的章节长度（UTF-16），锚点文字找不到时用来按百分比估算。
    let chapterLength: Int?
    let updatedAt: Date

    init(
        bookID: String,
        sourceID: String = "",
        chapterID: String = "",
        chapterURL: String = "",
        chapterTitle: String = "",
        chapterIndex: Int = 0,
        textOffset: Int = 0,
        cueID: String? = nil,
        anchorText: String? = nil,
        anchorPrefix: String? = nil,
        chapterLength: Int? = nil,
        updatedAt: Date = Date()
    ) {
        self.bookID = bookID
        self.sourceID = sourceID
        self.chapterID = chapterID
        self.chapterURL = chapterURL
        self.chapterTitle = chapterTitle
        self.chapterIndex = chapterIndex
        self.textOffset = textOffset
        self.cueID = cueID
        self.anchorText = anchorText
        self.anchorPrefix = anchorPrefix
        self.chapterLength = chapterLength
        self.updatedAt = updatedAt
    }
}
