//
//  SourceSwitchModels.swift
//  mtsk
//
//  Created by Codex on 2026/9/10.
//

import Foundation

/// Represents an alternative source candidate for source switching.
struct AlternativeSource: Codable, Identifiable, Hashable, Sendable {
    var id: String { "\(sourceID)::\(detailUrl)" }

    let sourceID: String
    let sourceName: String
    let detailUrl: String
    let weight: Int
    /// 手动排序值（custom_order，升序）。旧快照无此字段解码为 nil，
    /// 排序时按未排序处理（该级垫底，仍看权重），不压过评分层级。
    let customOrder: Int?
    let sourceType: String?
    let matchScore: Int
    /// 搜索结果里带的最新章节 / 字数 / 该源本次搜索耗时，仅用于候选行展示。
    let lastChapterTitle: String?
    let wordCount: String?
    let respondTimeMs: Int?
    /// 候选书籍自身的书名/作者与评分，用于展示作者和 Legado 式好/差评分。
    let bookName: String
    let author: String?
    let bookScore: Int
    let sourceScore: Int
    /// 搜索结果里带请求选项的详情地址（如 `data:…,{"type":"…"}`）。换源取详情时必须带上，
    /// 否则 type 选项丢失，规则里 `hexDecodeToString(result)` 拿到的不是十六进制，会 JSON 解析失败。
    let detailRequestUrl: String?

    /// 候选行里作者和最新章节都是**单行**标签，而书源常把多个值用换行拼在一起
    /// （国漫吧：`天蚕土豆\n《斗破苍穹》漫画创作组\n依漫`；最新章节：`149话\n2013-09-17 07:45`）。
    /// 直接渲染会折成四行、或者被省略号把日期吃掉。展示前把连续空白（含换行）折叠成一个空格，
    /// 原始值保持不动——匹配、落库都还用原值。
    var displayAuthor: String? { Self.singleLine(author) }
    var displayLastChapterTitle: String? { Self.singleLine(lastChapterTitle) }

    static func singleLine(_ value: String?) -> String? {
        value?.nonEmptySingleLine
    }

    init(
        sourceID: String,
        sourceName: String,
        detailUrl: String,
        weight: Int,
        customOrder: Int? = nil,
        sourceType: String? = nil,
        matchScore: Int = 0,
        lastChapterTitle: String? = nil,
        wordCount: String? = nil,
        respondTimeMs: Int? = nil,
        bookName: String = "",
        author: String? = nil,
        bookScore: Int = 0,
        sourceScore: Int = 0,
        detailRequestUrl: String? = nil
    ) {
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.detailUrl = detailUrl
        self.weight = weight
        self.customOrder = customOrder
        self.sourceType = sourceType
        self.matchScore = matchScore
        self.lastChapterTitle = lastChapterTitle
        self.wordCount = wordCount
        self.respondTimeMs = respondTimeMs
        self.bookName = bookName
        self.author = author
        self.bookScore = bookScore
        self.sourceScore = sourceScore
        self.detailRequestUrl = trimmedNonEmptyString(detailRequestUrl)
    }

    func withBookScore(_ score: Int, sourceScore: Int) -> AlternativeSource {
        AlternativeSource(
            sourceID: sourceID, sourceName: sourceName, detailUrl: detailUrl, weight: weight,
            customOrder: customOrder, sourceType: sourceType, matchScore: matchScore, lastChapterTitle: lastChapterTitle,
            wordCount: wordCount, respondTimeMs: respondTimeMs, bookName: bookName,
            author: author, bookScore: score, sourceScore: sourceScore,
            detailRequestUrl: detailRequestUrl
        )
    }

    /// 补充或更新候选来源的最新章节标题。
    func withLastChapterTitle(_ title: String?) -> AlternativeSource {
        AlternativeSource(
            sourceID: sourceID, sourceName: sourceName, detailUrl: detailUrl, weight: weight,
            customOrder: customOrder, sourceType: sourceType, matchScore: matchScore, lastChapterTitle: title,
            wordCount: wordCount, respondTimeMs: respondTimeMs, bookName: bookName,
            author: author, bookScore: bookScore, sourceScore: sourceScore,
            detailRequestUrl: detailRequestUrl
        )
    }

    var sourceTypeLabel: String {
        switch sourceType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "comic", "image", "manga", "picture":
            return "漫画"
        case "audio", "tts":
            return "音频"
        case "video":
            return "视频"
        default:
            return "小说"
        }
    }

    var matchLevelLabel: String {
        switch matchScore {
        case 4...:
            return "匹配度高"
        case 2...:
            return "匹配度中"
        default:
            return "匹配度低"
        }
    }
}

/// The method by which a reading position was mapped to the candidate source TOC.
enum ChapterMappingMethod: String, Codable, Sendable {
    case urlMatch
    case indexMatch
    case titleMatch
    case fallbackFirstChapter
}

/// The result of mapping a reading chapter into a candidate source's chapter list.
struct ChapterMappingResult: Equatable, Sendable {
    let chapter: ChapterItem
    let index: Int
    let method: ChapterMappingMethod
    let isFallbackToFirstChapter: Bool
    let suggestedOffset: Double
}

/// Encapsulates the verified, prepared outcome of a source switch before any mutation is performed.
///
/// Invariant: `targetDetail.chapterListUrl` and `targetChapterListURL` carry the same canonical
/// TOC URL. The Reader consumes `targetChapterListURL` directly, while Detail and TOC persist
/// `targetDetail` and later read `chapterListUrl` from it, so both must be canonicalized before
/// this value is constructed.
struct PreparedSourceSwitch: Equatable, Sendable {
    let targetSourceID: String
    let targetBookID: String
    let targetDetailURL: String
    let targetChapterListURL: String
    let targetDetail: BookDetailModel
    let targetChapters: [ChapterItem]
    let mappedChapter: ChapterItem
    let mappingMethod: ChapterMappingMethod
    let isFallbackToFirstChapter: Bool
    let suggestedOffset: Double
    let prefetchedContent: ChapterContentModel?
    let reports: [SourceRunReport]
    /// 换源时只解析了目录开头到当前章附近（懒加载）；阅读器切换后要在后台补齐完整目录。
    var isPartialCatalog: Bool = false
    var catalogBookContext: [String: String]? = nil

    init(
        targetSourceID: String,
        targetBookID: String,
        targetDetailURL: String? = nil,
        targetChapterListURL: String? = nil,
        targetDetail: BookDetailModel,
        targetChapters: [ChapterItem],
        mappedChapter: ChapterItem,
        mappingMethod: ChapterMappingMethod,
        isFallbackToFirstChapter: Bool,
        suggestedOffset: Double,
        prefetchedContent: ChapterContentModel? = nil,
        reports: [SourceRunReport] = []
    ) {
        self.targetSourceID = targetSourceID
        self.targetBookID = targetBookID
        self.targetDetailURL = targetDetailURL ?? targetDetail.url ?? ""
        self.targetChapterListURL = targetChapterListURL ?? targetDetail.chapterListUrl ?? ""
        self.targetDetail = targetDetail
        self.targetChapters = targetChapters
        self.mappedChapter = mappedChapter
        self.mappingMethod = mappingMethod
        self.isFallbackToFirstChapter = isFallbackToFirstChapter
        self.suggestedOffset = suggestedOffset
        self.prefetchedContent = prefetchedContent
        self.reports = reports
    }
}

/// Errors specific to the source-switch prepare / validate lifecycle.
enum SourceSwitchError: LocalizedError, Equatable {
    case candidateNotFound(String)
    case emptyChapterList(String)
    case unreadableContent(String)
    case candidateDetailFailed(String)
    case incompatibleSourceType(current: String, candidate: String)
    case unknownSourceType(sourceID: String, rawType: String?)

    var errorDescription: String? {
        switch self {
        case .candidateNotFound(let message):
            return "未找到候选书源：\(message)"
        case .emptyChapterList(let message):
            return "换源失败，目标目录为空：\(message)"
        case .unreadableContent(let message):
            return "换源预检失败，正文不可读：\(message)"
        case .candidateDetailFailed(let message):
            return "获取新书源详情失败：\(message)"
        case .incompatibleSourceType(let current, let candidate):
            return "无法切换书源：当前书籍类型为 \(current)，候选书源类型为 \(candidate)"
        case .unknownSourceType(let sourceID, let rawType):
            if let rawType, !rawType.isEmpty {
                return "无法识别书源类型：书源 \(sourceID) 的类型为未知类型 \(rawType)"
            } else {
                return "无法识别书源类型：书源 \(sourceID) 未指定书籍类型"
            }
        }
    }
}

func isKnownCanonicalSourceType(_ type: String) -> Bool {
    switch type {
    case "text", "image", "audio", "file", "video":
        return true
    default:
        return false
    }
}

/// Normalizes source type identifiers to canonical categories: text, image, audio, file, video.
func normalizedSourceType(_ value: String?) -> String {
    let raw = (value ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
    switch raw {
    case "", "0", "book", "novel", "text":
        return "text"
    case "2", "image", "comic", "manga", "picture":
        return "image"
    case "1", "audio", "tts":
        return "audio"
    case "3", "file", "download":
        return "file"
    case "4", "video":
        return "video"
    default:
        return raw
    }
}

// MARK: - Matching & Normalization Utilities

func makeAlternativeSources(
    from items: [SearchBookItem],
    currentSourceID: String,
    preferredTitle: String,
    preferredAuthor: String?,
    requireAuthorMatch: Bool = true,
    responseTimes: [String: Int] = [:],
    customOrders: [String: Int] = [:],
    scoreStore: SourceScoreStore = .shared,
    latencyStore: SourceLatencyStore = .shared
) -> [AlternativeSource] {
    // 对标 legado ChangeBookSourceViewModel: name == name && (!checkAuthor || author.contains(author))。
    // 书名只允许在去掉「（精校版）」之类括号注释后全等；不再接受互相包含或仅作者相同。
    let normalizedTitle = normalizedBookMatchText(preferredTitle)
    let strippedTitle = bookTitleCoreMatchText(preferredTitle)
    let normalizedAuthor = bookAuthorMatchText(preferredAuthor)

    let ranked = items
        .filter { $0.sourceID != currentSourceID }
        .compactMap { item -> (item: SearchBookItem, titleScore: Int, authorScore: Int)? in
            let candidateTitle = normalizedBookMatchText(item.bookName)
            let titleScore: Int
            if !normalizedTitle.isEmpty, candidateTitle == normalizedTitle {
                titleScore = 3
            } else if !strippedTitle.isEmpty, bookTitleCoreMatchText(item.bookName) == strippedTitle {
                titleScore = 2
            } else {
                return nil
            }

            let candidateAuthor = bookAuthorMatchText(item.author)
            let authorScore: Int
            if normalizedAuthor.isEmpty {
                authorScore = 0
            } else if candidateAuthor.isEmpty {
                // 很多书源不返回作者；缺失不等于不同，保留但不加分。
                authorScore = 0
            } else if candidateAuthor == normalizedAuthor {
                authorScore = 2
            } else if candidateAuthor.contains(normalizedAuthor) || normalizedAuthor.contains(candidateAuthor) {
                authorScore = 1
            } else if requireAuthorMatch {
                return nil
            } else {
                authorScore = 0
            }
            return (item, titleScore, authorScore)
        }
        .sorted { lhs, rhs in
            if lhs.titleScore != rhs.titleScore {
                return lhs.titleScore > rhs.titleScore
            }
            if lhs.authorScore != rhs.authorScore {
                return lhs.authorScore > rhs.authorScore
            }
            if lhs.item.weight != rhs.item.weight {
                return lhs.item.weight > rhs.item.weight
            }
            return lhs.item.sourceName < rhs.item.sourceName
        }

    var seen = Set<String>()
    var output: [AlternativeSource] = []

    for candidate in ranked {
        let source = AlternativeSource(
            sourceID: candidate.item.sourceID,
            sourceName: candidate.item.sourceName,
            detailUrl: candidate.item.detailUrl,
            weight: candidate.item.weight,
            customOrder: customOrders[candidate.item.sourceID],
            sourceType: candidate.item.sourceType,
            matchScore: candidate.titleScore + candidate.authorScore,
            lastChapterTitle: trimmedNonEmptyString(candidate.item.lastChapterTitle),
            wordCount: trimmedNonEmptyString(candidate.item.wordCount),
            respondTimeMs: responseTimes[candidate.item.sourceID]
                ?? latencyStore.latencyMs(for: candidate.item.sourceID),
            bookName: candidate.item.bookName,
            author: trimmedNonEmptyString(candidate.item.author),
            bookScore: scoreStore.bookScore(
                origin: candidate.item.sourceID,
                name: candidate.item.bookName,
                author: candidate.item.author ?? ""
            ),
            sourceScore: scoreStore.sourceScore(origin: candidate.item.sourceID),
            detailRequestUrl: candidate.item.detailRequestUrl
        )
        guard !seen.contains(source.id) else { continue }
        seen.insert(source.id)
        output.append(source)
    }

    let liveScores = SourceIntelligenceLiveScores.scores(
        for: output.map {
            SourceIntelligenceLiveScores.EntryInput(
                alias: $0.sourceID,
                rawWeight: $0.weight,
                latencyMsOverride: $0.respondTimeMs,
                manualSourceScoreOverride: $0.sourceScore
            )
        },
        useConfirmedManualTier: true,
        latencyStore: latencyStore,
        scoreStore: scoreStore
    )
    return sortedAlternativeSources(output, effectiveScores: liveScores)
}

/// 换源候选排序：
/// 单书手动好差评（bookScore）→ 匹配度（matchScore）始终最高优先；
/// 传入 `effectiveScores` 时（线上换源入口），后续按 `EffectiveSourceScore`（客观信誉 + 个人亲和 +
/// 已确认手排层级 + 响应速度 + 换源净胜，写源人 weight 退化为 0...1 同分微调）排序；
/// 未传入时保持既有确定性顺序（供纯逻辑单测使用）。
func sortedAlternativeSources(
    _ sources: [AlternativeSource],
    effectiveScores: [String: SourceIntelligenceScorer.EffectiveSourceScore] = [:]
) -> [AlternativeSource] {
    sources.sorted { lhs, rhs in
        if lhs.bookScore != rhs.bookScore { return lhs.bookScore > rhs.bookScore }
        if !effectiveScores.isEmpty {
            if lhs.matchScore != rhs.matchScore { return lhs.matchScore > rhs.matchScore }
            if let ls = effectiveScores[lhs.sourceID], let rs = effectiveScores[rhs.sourceID] {
                if ls.isDead != rs.isDead { return !ls.isDead }
                if ls.priorityTier != rs.priorityTier { return ls.priorityTier > rs.priorityTier }
                if ls.priorityTier == 1 {
                    let lhsOrder = lhs.customOrder ?? Int.max
                    let rhsOrder = rhs.customOrder ?? Int.max
                    if lhsOrder != rhsOrder { return lhsOrder < rhsOrder }
                }
                if abs(ls.totalScore - rs.totalScore) > 0.001 { return ls.totalScore > rs.totalScore }
                if ls.speedTier != rs.speedTier { return ls.speedTier.rawValue < rs.speedTier.rawValue }
                if let lhsMs = lhs.respondTimeMs, let rhsMs = rhs.respondTimeMs, lhsMs != rhsMs {
                    return lhsMs < rhsMs
                }
                let lhsOrder = lhs.customOrder ?? Int.max
                let rhsOrder = rhs.customOrder ?? Int.max
                if lhsOrder != rhsOrder { return lhsOrder < rhsOrder }
                if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
                return lhs.sourceName < rhs.sourceName
            }
        }
        if lhs.sourceScore != rhs.sourceScore { return lhs.sourceScore > rhs.sourceScore }
        if lhs.matchScore != rhs.matchScore { return lhs.matchScore > rhs.matchScore }
        let lhsSpeed = SourceLatencyPolicy.speed(for: lhs.respondTimeMs).rawValue
        let rhsSpeed = SourceLatencyPolicy.speed(for: rhs.respondTimeMs).rawValue
        if lhsSpeed != rhsSpeed { return lhsSpeed < rhsSpeed }
        if let lhsMs = lhs.respondTimeMs, let rhsMs = rhs.respondTimeMs, lhsMs != rhsMs {
            return lhsMs < rhsMs
        }
        let lhsOrder = lhs.customOrder ?? Int.max
        let rhsOrder = rhs.customOrder ?? Int.max
        if lhsOrder != rhsOrder { return lhsOrder < rhsOrder }
        if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
        return lhs.sourceName < rhs.sourceName
    }
}

/// 搜索结果里同一本书的多个来源排序：
/// 单书手动好差评（bookScore）绝对优先，其后由 `EffectiveSourceScore` 主导排序
/// （消除外部写源人假高 weight 霸占前排）。
func sortedSearchOrigins(
    _ items: [SearchBookItem],
    scoreStore: SourceScoreStore = .shared,
    effectiveScores: [String: SourceIntelligenceScorer.EffectiveSourceScore]? = nil
) -> [SearchBookItem] {
    let resolvedScores = effectiveScores ?? SourceIntelligenceLiveScores.scores(
        for: items.map {
            SourceIntelligenceLiveScores.EntryInput(
                alias: $0.sourceID,
                rawWeight: $0.weight,
                manualSourceScoreOverride: scoreStore.sourceScore(origin: $0.sourceID)
            )
        },
        scoreStore: scoreStore
    )
    func scores(_ item: SearchBookItem) -> (book: Int, source: Int) {
        (
            scoreStore.bookScore(origin: item.sourceID, name: item.bookName, author: item.author ?? ""),
            scoreStore.sourceScore(origin: item.sourceID)
        )
    }
    return items
        .map { (item: $0, scores: scores($0), effective: resolvedScores[$0.sourceID]) }
        .sorted { lhs, rhs in
            if lhs.scores.book != rhs.scores.book { return lhs.scores.book > rhs.scores.book }
            if let ls = lhs.effective, let rs = rhs.effective {
                return SourceIntelligenceScorer.isPreferred(ls, over: rs)
            }
            if lhs.scores.source != rhs.scores.source { return lhs.scores.source > rhs.scores.source }
            if lhs.item.weight != rhs.item.weight { return lhs.item.weight > rhs.item.weight }
            return lhs.item.sourceName < rhs.item.sourceName
        }
        .map(\.item)
}

extension Array where Element == AlternativeSource {
    /// 评分后更新该书源下所有候选的分数并重新排序（列表里同一书源只会有一条，但保持通用）。
    func ratingApplied(
        to source: AlternativeSource,
        score: Int,
        scoreStore: SourceScoreStore = .shared
    ) -> [AlternativeSource] {
        scoreStore.setBookScore(
            origin: source.sourceID,
            name: source.bookName,
            author: source.author ?? "",
            score: score
        )
        let newSourceScore = scoreStore.sourceScore(origin: source.sourceID)
        let updated = map { candidate in
            guard candidate.sourceID == source.sourceID else { return candidate }
            return candidate.withBookScore(
                candidate.id == source.id ? score : candidate.bookScore,
                sourceScore: newSourceScore
            )
        }
        let liveScores = SourceIntelligenceLiveScores.scores(
            for: updated.map {
                SourceIntelligenceLiveScores.EntryInput(
                    alias: $0.sourceID,
                    rawWeight: $0.weight,
                    latencyMsOverride: $0.respondTimeMs,
                    manualSourceScoreOverride: $0.sourceScore
                )
            },
            useConfirmedManualTier: true,
            scoreStore: scoreStore
        )
        return sortedAlternativeSources(updated, effectiveScores: liveScores)
    }
}

/// 去掉括号注释（「（精校版）」「[全本]」「【完结】」）后的书名匹配文本。
func bookTitleCoreMatchText(_ value: String?) -> String {
    guard let value else { return "" }
    let stripped = value.replacingOccurrences(
        of: #"[（(\[【《〈][^）)\]】》〉]*[）)\]】》〉]"#,
        with: "",
        options: .regularExpression
    )
    return normalizedBookMatchText(stripped)
}

/// 作者匹配文本：去「作者：」前缀，全角转半角后只留字母数字。
func bookAuthorMatchText(_ value: String?) -> String {
    guard let value else { return "" }
    let stripped = value.replacingOccurrences(
        of: #"^\s*作\s*者\s*[:：]\s*"#,
        with: "",
        options: .regularExpression
    )
    return normalizedBookMatchText(stripped)
}

/// 书名/作者匹配文本：繁转简、全角转半角后只留字母数字。
/// 换源、目录与章节定位、封面匹配、阅读过滤范围共用；与搜索侧共用 `TextMatchNormalizer.matchKey`。
func normalizedBookMatchText(_ value: String?) -> String {
    TextMatchNormalizer.matchKey(value)
}

extension BookDetailModel {
    /// Returns a copy of this detail whose `chapterListUrl` is replaced by the resolved
    /// canonical TOC URL. Every other field is preserved verbatim.
    ///
    /// This is what makes the canonical TOC URL authoritative for every downstream surface:
    /// Detail keeps the canonicalized detail, ChapterList opens it on `chapterListUrl`, and
    /// the Reader reads the same value from `PreparedSourceSwitch.targetChapterListURL`.
    func withChapterListURL(_ chapterListURL: String) -> BookDetailModel {
        BookDetailModel(
            sourceID: sourceID,
            sourceName: sourceName,
            title: title,
            bookName: bookName,
            author: author,
            cover: cover,
            desc: desc,
            category: category,
            status: status,
            lastChapterTitle: lastChapterTitle,
            updateTime: updateTime,
            chapterListUrl: chapterListURL,
            url: url,
            infoHtml: infoHtml,
            tocHtml: tocHtml
        )
    }
}

func preferredChapterListURL(for detail: BookDetailModel, fallback: String? = nil) -> String {
    let candidates = [detail.chapterListUrl, fallback, detail.url]
    return candidates
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first(where: { !$0.isEmpty }) ?? ""
}

/// Fallback chapter URL used only when the catalog yields no usable chapter.
///
/// Evidence rule: a fallback chapter must be anchored by confirmed reading
/// progress (a real chapter URL the user has actually opened). Anything else
/// returns "" (blocked):
/// - root-like progress URLs (never a readable chapter);
/// - progress URLs identical to the book-detail or catalog URL. Such rows are
///   residue of the old detail-as-chapter bug, not proof that the detail page
///   is readable content — feeding them back into the content rule reproduces
///   the same misleading parser failure (verified with 七猫官方 id=1793005).
/// A "detail page is also content" source needs explicit proof (a test that
/// loads content from the detail URL) before any exception is added.
func fallbackReadableChapterURL(
    progressChapterURL: String?,
    detail: BookDetailModel,
    chapterListURL: String? = nil
) -> String {
    guard let progressChapterURL = trimmedNonEmptyString(progressChapterURL),
          !ReadingDataHealth.looksLikeBookRootURL(progressChapterURL)
    else {
        return ""
    }
    let effectiveChapterListURL = trimmedNonEmptyString(chapterListURL) ?? preferredChapterListURL(for: detail)
    if chapterURLMatches(progressChapterURL, effectiveChapterListURL)
        || isSameEndpointWithFewerParameters(progressChapterURL, effectiveChapterListURL) {
        return ""
    }
    if chapterURLMatches(progressChapterURL, detail.url)
        || isSameEndpointWithFewerParameters(progressChapterURL, detail.url) {
        return ""
    }
    return progressChapterURL
}

/// 同一个接口（协议、主机、路径都相同），候选只是少了几个参数（如签名、设备号）：
/// 旧进度里存的详情/目录地址常被截掉签名，严格比较认不出来，会被当成章节地址回填。
/// 真实章节地址要么路径不同，要么多出章节参数，不会是对方参数的子集。
func isSameEndpointWithFewerParameters(_ candidate: String?, _ reference: String?) -> Bool {
    guard let candidate = trimmedNonEmptyString(candidate),
          let reference = trimmedNonEmptyString(reference),
          let lhs = URLComponents(string: candidate),
          let rhs = URLComponents(string: reference),
          let scheme = lhs.scheme?.lowercased(), scheme == rhs.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          lhs.host?.lowercased() == rhs.host?.lowercased(),
          lhs.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            == rhs.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    else {
        return false
    }
    let candidateItems = (lhs.queryItems ?? []).filter { !$0.name.isEmpty }
    let referenceItems = Set((rhs.queryItems ?? []).filter { !$0.name.isEmpty }.map { "\($0.name)=\($0.value ?? "")" })
    return candidateItems.count < referenceItems.count
        && candidateItems.allSatisfy { referenceItems.contains("\($0.name)=\($0.value ?? "")") }
}

/// Compare content identities. A chapter number can repeat across volumes,
/// and detailUrl is shared by chapters that came from the same catalog.
func chaptersRepresentSameChapter(_ lhs: ChapterItem, _ rhs: ChapterItem) -> Bool {
    guard lhs.sourceID == rhs.sourceID else { return false }
    if trimmedNonEmptyString(lhs.url) != nil, trimmedNonEmptyString(rhs.url) != nil {
        return lhs.url == rhs.url || chapterURLMatches(lhs.url, rhs.url)
    }
    let title = normalizedBookMatchText(lhs.title)
    return !title.isEmpty && title == normalizedBookMatchText(rhs.title)
}

func chapterURLMatches(_ lhs: String?, _ rhs: String?) -> Bool {
    let normalizedLHS = normalizedChapterURLMatchText(lhs)
    let normalizedRHS = normalizedChapterURLMatchText(rhs)
    return !normalizedLHS.isEmpty && normalizedLHS == normalizedRHS
}

/// True when the URL still carries a Legado options suffix. Legacy
/// progress that lost its suffix has none; a URL that retains complete
/// options must only ever match strictly, never via the stripped key.
func chapterURLHasURLOptions(_ value: String?) -> Bool {
    guard let raw = trimmedNonEmptyString(value) else { return false }
    return LegadoURLOptionSplitter.splitRawURLOptions(raw).options != nil
}

/// Identity with Legado URL options removed. Only for matching legacy
/// progress that was persisted after the options suffix was stripped;
/// callers must require an unambiguous (single) candidate, because
/// same-path chapters distinguished only by request options collapse
/// to the same key here.
func legacyStrippedChapterURLMatchText(_ value: String?) -> String {
    guard let raw = trimmedNonEmptyString(value) else { return "" }
    return normalizedChapterURLMatchText(LegadoURLOptionSplitter.splitRawURLOptions(raw).url)
}

/// Strict chapter identity. Legado URL options are part of the identity:
/// the same path with different options (POST method/body, headers, js…)
/// can be a different chapter or catalog page, so they must not be dropped
/// here. Legacy progress stored without the options suffix is handled by
/// the unambiguous fallback in `ChapterCatalogSnapshot.firstProgressMatch`.
func normalizedChapterURLMatchText(_ value: String?) -> String {
    guard let trimmed = trimmedNonEmptyString(value) else { return "" }
    guard var components = URLComponents(string: trimmed) else {
        return fallbackNormalizedChapterURL(trimmed)
    }

    components.fragment = nil
    components.scheme = components.scheme?.lowercased()
    components.host = components.host?.lowercased()

    // File URLs must keep the full normalized path: collapsing to
    // lastPathComponent makes file:///books/A/001.html and
    // file:///books/B/001.html identical and can return wrong chapter content.
    if components.scheme == "file" {
        let normalizedPath = components.percentEncodedPath
            .replacingOccurrences(of: "/{2,}", with: "/", options: .regularExpression)
        let trimmed = normalizedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.percentEncodedPath = trimmed.isEmpty ? "/" : "/" + trimmed
        components.queryItems = nil
        if let normalized = components.string {
            return normalized.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        return fallbackNormalizedChapterURL(trimmed)
    }

    let filteredQueryItems = (components.queryItems ?? [])
        .filter { !chapterNoiseQueryKeys.contains($0.name.lowercased()) }
        .sorted { lhs, rhs in
            if lhs.name != rhs.name {
                return lhs.name < rhs.name
            }
            return (lhs.value ?? "") < (rhs.value ?? "")
        }
    components.queryItems = filteredQueryItems.isEmpty ? nil : filteredQueryItems

    let normalizedPath = components.percentEncodedPath
        .replacingOccurrences(of: "/{2,}", with: "/", options: .regularExpression)
        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    components.percentEncodedPath = normalizedPath.isEmpty ? "/" : "/" + normalizedPath

    if let normalized = components.string {
        return normalized.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    return fallbackNormalizedChapterURL(trimmed)
}

func parseChineseNumeral(_ string: String) -> Int? {
    let digits: [Character: Int] = [
        "零": 0, "○": 0, "〇": 0,
        "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
        "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
    ]
    let units: [Character: Int] = [
        "十": 10, "拾": 10,
        "百": 100, "佰": 100,
        "千": 1000, "仟": 1000,
        "万": 10000
    ]

    var total = 0
    var currentSection = 0
    var currentNumber = 0
    var hasValidDigit = false

    for char in string {
        if let digit = digits[char] {
            currentNumber = digit
            hasValidDigit = true
        } else if let unit = units[char] {
            hasValidDigit = true
            if unit == 10000 {
                currentSection = (currentSection + currentNumber) * unit
                total += currentSection
                currentSection = 0
                currentNumber = 0
            } else {
                if currentNumber == 0 && unit == 10 {
                    currentNumber = 1
                }
                currentSection += currentNumber * unit
                currentNumber = 0
            }
        } else {
            return nil
        }
    }
    currentSection += currentNumber
    total += currentSection
    return hasValidDigit ? total : nil
}

func chapterMainTitle(from value: String?) -> String {
    guard let value = trimmedNonEmptyString(value) else { return "" }
    var result = value
    if let range = result.range(of: #"^第\s*(\d+|[零○〇一二两三四五六七八九十拾百佰千仟万]+)\s*[章节话卷回幕]\s*"#, options: .regularExpression) {
        result.removeSubrange(range)
    } else if let range = result.range(of: #"^\d{1,6}[\.、\s]\s*"#, options: .regularExpression) {
        result.removeSubrange(range)
    }
    return normalizedBookMatchText(result)
}

func chapterSerialNumber(from value: String?) -> Int? {
    guard let value = trimmedNonEmptyString(value) else { return nil }

    if let explicitRange = value.range(
        of: #"第\s*\d{1,6}\s*[章节话卷回幕]"#,
        options: .regularExpression
    ),
       let numberRange = value[explicitRange].range(of: #"\d{1,6}"#, options: .regularExpression) {
        return Int(value[explicitRange][numberRange])
    }

    if let chineseRange = value.range(
        of: #"第\s*[零○〇一二两三四五六七八九十拾百佰千仟万]{1,10}\s*[章节话卷回幕]"#,
        options: .regularExpression
    ) {
        let matched = String(value[chineseRange])
        let inner = matched
            .replacingOccurrences(of: "第", with: "")
            .replacingOccurrences(of: "章", with: "")
            .replacingOccurrences(of: "节", with: "")
            .replacingOccurrences(of: "话", with: "")
            .replacingOccurrences(of: "卷", with: "")
            .replacingOccurrences(of: "回", with: "")
            .replacingOccurrences(of: "幕", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let num = parseChineseNumeral(inner) {
            return num
        }
    }

    if let prefixRange = value.range(
        of: #"^\d{1,6}(?=[\.、\s])"#,
        options: .regularExpression
    ) {
        return Int(value[prefixRange])
    }

    return nil
}

let chapterNoiseQueryKeys: Set<String> = [
    "page",
    "p",
    "spage",
    "from",
    "sort",
    "order",
    "orderby",
    "ts",
    "timestamp",
    "_"
]

func trimmedNonEmptyString(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
        return nil
    }
    return trimmed
}

func fallbackNormalizedChapterURL(_ value: String) -> String {
    value
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .replacingOccurrences(of: "#.*$", with: "", options: .regularExpression)
        .replacingOccurrences(of: "/{2,}", with: "/", options: .regularExpression)
        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
}
