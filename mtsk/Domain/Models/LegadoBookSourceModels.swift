//
//  LegadoBookSourceModels.swift
//  mtsk
//
//  Created by Codex on 2026/4/24.
//

import Foundation

@propertyWrapper
struct LossyString: Codable, Hashable, Sendable {
    var wrappedValue: String?

    var stringValue: String? {
        wrappedValue
    }

    init(wrappedValue: String? = nil) {
        self.wrappedValue = wrappedValue
    }

    init(from decoder: Decoder) throws {
        let scalar = try SourceScalar(from: decoder)
        switch scalar {
        case .null:
            wrappedValue = nil
        default:
            wrappedValue = scalar.stringValue
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let wrappedValue {
            try container.encode(wrappedValue)
        } else {
            try container.encodeNil()
        }
    }
}

extension KeyedDecodingContainer {
    func decode(_ type: LossyString.Type, forKey key: Key) throws -> LossyString {
        try decodeIfPresent(type, forKey: key) ?? LossyString(wrappedValue: nil)
    }
}

/// 红笺扩展：发现页「数据」标签的入口声明。`key` 对应 `ruleBookInfo.statistics` 的键；
/// `localSort` 为 true 时先取回列表再按详情统计值在本地排序（列表接口不支持该指标排序时用）。
struct LegadoDiscoverDataItem: Codable, Hashable, Sendable {
    let title: String
    let key: String
    let url: String
    let localSort: Bool?
    /// 本地排序时只取候选列表的前 N 部（不填则取整页），避免为了排序拉取整页详情。
    let candidateLimit: Int?
    let note: String?

    init(
        title: String,
        key: String,
        url: String,
        localSort: Bool? = nil,
        candidateLimit: Int? = nil,
        note: String? = nil
    ) {
        self.title = title
        self.key = key
        self.url = url
        self.localSort = localSort
        self.candidateLimit = candidateLimit
        self.note = note
    }
}

struct LegadoBookSource: Codable, Hashable, Sendable {
    let bookSourceUrl: String
    let bookSourceName: String
    let bookSourceGroup: String?
    let bookSourceType: SourceScalar?
    let bookUrlPattern: String?
    let customOrder: SourceScalar?
    let enabled: SourceScalar?
    let enabledExplore: SourceScalar?
    let enabledCookieJar: SourceScalar?
    @LossyString var concurrentRate: String?
    @LossyString var jsLib: String?
    /// Android `BookSource.mainJs`：单文件 JS 书源的完整脚本。非空白即为 JS 源。
    let mainJs: String?
    @LossyString var header: String?
    let loginUrl: String?
    let loginUi: String?
    let loginCheckJs: String?
    let coverDecodeJs: String?
    let bookSourceComment: String?
    let variableComment: String?
    let lastUpdateTime: SourceScalar?
    let respondTime: SourceScalar?
    let weight: SourceScalar?
    let exploreUrl: String?
    let exploreScreen: String?
    /// 红笺扩展：发现页「数据」标签的统计入口，旧书源没有此字段。
    let discoverData: [LegadoDiscoverDataItem]?
    /// Android `BookSource.eventListener` / `customButton` control opt-in source callbacks.
    let eventListener: SourceScalar?
    let customButton: SourceScalar?
    let ruleExplore: LegadoExploreRule?
    let searchUrl: String?
    let ruleSearch: LegadoSearchRule?
    let ruleBookInfo: LegadoBookInfoRule?
    let ruleToc: LegadoTocRule?
    let ruleContent: LegadoContentRule?
    let ruleReview: LegadoReviewRule?

    private enum CodingKeys: String, CodingKey {
        case bookSourceUrl
        case bookSourceName
        case bookSourceGroup
        case bookSourceType
        case bookUrlPattern
        case customOrder
        case enabled
        case enabledExplore
        case enabledCookieJar
        case concurrentRate
        case jsLib
        case mainJs
        case eventListener
        case customButton
        case header
        case loginUrl
        case loginUi
        case loginCheckJs
        case coverDecodeJs
        case bookSourceComment
        case variableComment
        case lastUpdateTime
        case respondTime
        case weight
        case exploreUrl
        case exploreScreen
        case discoverData
        case ruleExplore
        case ruleSearch
        case ruleBookInfo
        case ruleToc
        case ruleContent
        case ruleReview
        case searchUrl
    }

    var isEnabled: Bool {
        enabled?.boolValue ?? true
    }

    var isExploreEnabled: Bool {
        enabledExplore?.boolValue ?? true
    }

    /// Android `BookSource.isJsSource()`：`mainJs` 非空白。
    var isJsSource: Bool {
        mainJs?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// 统一书源类型（PR-1）：唯一映射入口，对齐 Android BookSourceType。
    /// 注意类型 3 为 file（下载站），历史代码曾误判为 text。
    var sourceKind: BookSourceKind {
        BookSourceKind(intValue: bookSourceType?.intValue)
    }

    /// 规范类型字符串（JS 作用域 bookSourceType、兼容报告共用）。
    /// file 类型会如实输出 "file"（Android 侧为整数 3），不再伪装成 text。
    var sourceTypeString: String {
        sourceKind.stringValue
    }

    var normalizedWeight: Int {
        weight?.intValue ?? customOrder?.intValue ?? 0
    }

    static let maxContentBatchSize = 50

    /// 是否支持批量下载正文（对标 Android BookSource.supportContentBatch）
    /// 常规源需要配置批量规则和大于1的最大批量数量;
    /// JS源的批量规则是 getContentBatch 函数,只看 config.maxBatchSize。
    func supportContentBatch() -> Bool {
        guard let rule = ruleContent else { return false }
        let maxBatch = rule.maxBatchSize?.intValue ?? 0
        guard maxBatch > 1 else { return false }
        return isJsSource || !(rule.contentBatch?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// 每批下载的章节数,未配置或不支持批量时返回1（对标 Android BookSource.contentBatchSize）
    func contentBatchSize() -> Int {
        guard supportContentBatch() else { return 1 }
        let configured = ruleContent?.maxBatchSize?.intValue ?? 1
        return min(max(1, configured), Self.maxContentBatchSize)
    }

    /// 是否为登录 V2 源（对标 Android BaseSource.isLoginUiV2）
    func isLoginUiV2() -> Bool {
        LoginUiV2.isV2(loginUi)
    }

    /// 是否存在有效登录表单（对标 Android BaseSource.hasLoginForm）
    func hasLoginForm() -> Bool {
        guard let form = loginUi?.trimmingCharacters(in: .whitespacesAndNewlines), !form.isEmpty else { return false }
        return form.filter { !$0.isWhitespace } != "[]"
    }

    /// 获取登录使用的 JS 脚本（对标 Android BookSource.getLoginJs / BaseSource.getLoginJs）
    func getLoginJs() -> String? {
        if isJsSource, let mainJs, !mainJs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return mainJs
        }
        guard let raw = loginUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.hasPrefix("<js>") && raw.hasSuffix("</js>") {
            return String(raw.dropFirst(4).dropLast(5)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if raw.hasPrefix("@js:") {
            return String(raw.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw
    }

    /// 执行登录 UI V2 渲染（对标 Android BaseSource.evalLoginUiV2）
    func evalLoginUiV2(
        _ stateJson: String,
        book: [String: Any]? = nil,
        chapter: [String: Any]? = nil,
        evaluator: LoginUiV2Evaluator = LoginUiV2Evaluator()
    ) async throws -> String? {
        try await evaluator.evalLoginUiV2(source: self, stateJson: stateJson, book: book, chapter: chapter)
    }

    /// 执行登录 UI V2 表单动作（对标 Android BaseSource.evalLoginActionV2）
    func evalLoginActionV2(
        _ action: String,
        _ stateJson: String,
        _ formJson: String,
        book: [String: Any]? = nil,
        chapter: [String: Any]? = nil,
        evaluator: LoginUiV2Evaluator = LoginUiV2Evaluator()
    ) async throws -> String? {
        try await evaluator.evalLoginActionV2(
            source: self,
            action: action,
            stateJson: stateJson,
            formJson: formJson,
            book: book,
            chapter: chapter
        )
    }

    init(
        bookSourceUrl: String,
        bookSourceName: String,
        bookSourceGroup: String? = nil,
        bookSourceType: SourceScalar? = nil,
        bookUrlPattern: String? = nil,
        customOrder: SourceScalar? = nil,
        enabled: SourceScalar? = nil,
        enabledExplore: SourceScalar? = nil,
        enabledCookieJar: SourceScalar? = nil,
        concurrentRate: String? = nil,
        jsLib: String? = nil,
        header: String? = nil,
        loginUrl: String? = nil,
        loginUi: String? = nil,
        loginCheckJs: String? = nil,
        coverDecodeJs: String? = nil,
        bookSourceComment: String? = nil,
        variableComment: String? = nil,
        lastUpdateTime: SourceScalar? = nil,
        respondTime: SourceScalar? = nil,
        weight: SourceScalar? = nil,
        exploreUrl: String? = nil,
        exploreScreen: String? = nil,
        ruleExplore: LegadoExploreRule? = nil,
        searchUrl: String? = nil,
        ruleSearch: LegadoSearchRule? = nil,
        ruleBookInfo: LegadoBookInfoRule? = nil,
        ruleToc: LegadoTocRule? = nil,
        ruleContent: LegadoContentRule? = nil,
        ruleReview: LegadoReviewRule? = nil,
        mainJs: String? = nil,
        eventListener: SourceScalar? = nil,
        customButton: SourceScalar? = nil,
        discoverData: [LegadoDiscoverDataItem]? = nil
    ) {
        self.mainJs = mainJs
        self.eventListener = eventListener
        self.customButton = customButton
        self.bookSourceUrl = bookSourceUrl
        self.bookSourceName = bookSourceName
        self.bookSourceGroup = bookSourceGroup
        self.bookSourceType = bookSourceType
        self.bookUrlPattern = bookUrlPattern
        self.customOrder = customOrder
        self.enabled = enabled
        self.enabledExplore = enabledExplore
        self.enabledCookieJar = enabledCookieJar
        self.concurrentRate = concurrentRate
        self.jsLib = jsLib
        self.header = header
        self.loginUrl = loginUrl
        self.loginUi = loginUi
        self.loginCheckJs = loginCheckJs
        self.coverDecodeJs = coverDecodeJs
        self.bookSourceComment = bookSourceComment
        self.variableComment = variableComment
        self.lastUpdateTime = lastUpdateTime
        self.respondTime = respondTime
        self.weight = weight
        self.exploreUrl = exploreUrl
        self.exploreScreen = exploreScreen
        self.discoverData = discoverData
        self.ruleExplore = ruleExplore
        self.searchUrl = searchUrl
        self.ruleSearch = ruleSearch
        self.ruleBookInfo = ruleBookInfo
        self.ruleToc = ruleToc
        self.ruleContent = ruleContent
        self.ruleReview = ruleReview
    }
}

struct LegadoSearchRule: Codable, Hashable, Sendable {
    @LossyString var checkKeyWord: String?
    @LossyString var bookList: String?
    @LossyString var name: String?
    @LossyString var author: String?
    @LossyString var intro: String?
    @LossyString var kind: String?
    @LossyString var lastChapter: String?
    @LossyString var updateTime: String?
    @LossyString var bookUrl: String?
    @LossyString var coverUrl: String?
    @LossyString var wordCount: String?

    init(
        checkKeyWord: String? = nil,
        bookList: String? = nil,
        name: String? = nil,
        author: String? = nil,
        intro: String? = nil,
        kind: String? = nil,
        lastChapter: String? = nil,
        updateTime: String? = nil,
        bookUrl: String? = nil,
        coverUrl: String? = nil,
        wordCount: String? = nil
    ) {
        self.checkKeyWord = checkKeyWord
        self.bookList = bookList
        self.name = name
        self.author = author
        self.intro = intro
        self.kind = kind
        self.lastChapter = lastChapter
        self.updateTime = updateTime
        self.bookUrl = bookUrl
        self.coverUrl = coverUrl
        self.wordCount = wordCount
    }
}

struct LegadoExploreRule: Codable, Hashable, Sendable {
    @LossyString var bookList: String?
    @LossyString var name: String?
    @LossyString var author: String?
    @LossyString var intro: String?
    @LossyString var kind: String?
    @LossyString var lastChapter: String?
    @LossyString var updateTime: String?
    @LossyString var bookUrl: String?
    @LossyString var coverUrl: String?
    @LossyString var wordCount: String?

    init(
        bookList: String? = nil,
        name: String? = nil,
        author: String? = nil,
        intro: String? = nil,
        kind: String? = nil,
        lastChapter: String? = nil,
        updateTime: String? = nil,
        bookUrl: String? = nil,
        coverUrl: String? = nil,
        wordCount: String? = nil
    ) {
        self.bookList = bookList
        self.name = name
        self.author = author
        self.intro = intro
        self.kind = kind
        self.lastChapter = lastChapter
        self.updateTime = updateTime
        self.bookUrl = bookUrl
        self.coverUrl = coverUrl
        self.wordCount = wordCount
    }
}

struct LegadoBookInfoRule: Codable, Hashable, Sendable {
    @LossyString var `init`: String?
    @LossyString var name: String?
    @LossyString var author: String?
    @LossyString var intro: String?
    @LossyString var kind: String?
    @LossyString var lastChapter: String?
    @LossyString var updateTime: String?
    @LossyString var coverUrl: String?
    @LossyString var tocUrl: String?
    @LossyString var wordCount: String?
    @LossyString var canReName: String?
    @LossyString var downloadUrls: String?
    /// 红笺扩展：详情页附加统计规则。JSON 对象（统计键 → 详情规则）或其 JSON 字符串。
    var statistics: SourceScalar?

    init(
        `init`: String? = nil,
        name: String? = nil,
        author: String? = nil,
        intro: String? = nil,
        kind: String? = nil,
        lastChapter: String? = nil,
        updateTime: String? = nil,
        coverUrl: String? = nil,
        tocUrl: String? = nil,
        wordCount: String? = nil,
        canReName: String? = nil,
        downloadUrls: String? = nil,
        statistics: SourceScalar? = nil
    ) {
        self.`init` = `init`
        self.name = name
        self.author = author
        self.intro = intro
        self.kind = kind
        self.lastChapter = lastChapter
        self.updateTime = updateTime
        self.coverUrl = coverUrl
        self.tocUrl = tocUrl
        self.wordCount = wordCount
        self.canReName = canReName
        self.downloadUrls = downloadUrls
        self.statistics = statistics
    }
}

extension LegadoBookInfoRule {
    /// 解析 `statistics`：统计键 → 以详情初始化后的根节点求值的规则。无效条目跳过，不影响详情解析。
    var statisticsRules: [String: String] {
        guard let statistics else { return [:] }
        func cleaned(_ rule: String) -> String? {
            let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        switch statistics {
        case .object(let map):
            return map.reduce(into: [String: String]()) { result, entry in
                let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, case .string(let rule) = entry.value, let rule = cleaned(rule) else { return }
                result[key] = rule
            }
        case .string(let text):
            guard let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return [:]
            }
            return object.reduce(into: [String: String]()) { result, entry in
                let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, let raw = entry.value as? String, let rule = cleaned(raw) else { return }
                result[key] = rule
            }
        default:
            return [:]
        }
    }
}

struct LegadoTocRule: Codable, Hashable, Sendable {
    @LossyString var preUpdateJs: String?
    @LossyString var chapterList: String?
    @LossyString var chapterName: String?
    @LossyString var chapterUrl: String?
    @LossyString var formatJs: String?
    @LossyString var isVolume: String?
    @LossyString var isVip: String?
    @LossyString var isPay: String?
    @LossyString var updateTime: String?
    @LossyString var nextTocUrl: String?

    init(
        preUpdateJs: String? = nil,
        chapterList: String? = nil,
        chapterName: String? = nil,
        chapterUrl: String? = nil,
        formatJs: String? = nil,
        isVolume: String? = nil,
        isVip: String? = nil,
        isPay: String? = nil,
        updateTime: String? = nil,
        nextTocUrl: String? = nil
    ) {
        self.preUpdateJs = preUpdateJs
        self.chapterList = chapterList
        self.chapterName = chapterName
        self.chapterUrl = chapterUrl
        self.formatJs = formatJs
        self.isVolume = isVolume
        self.isVip = isVip
        self.isPay = isPay
        self.updateTime = updateTime
        self.nextTocUrl = nextTocUrl
    }
}

struct LegadoContentRule: Codable, Hashable, Sendable {
    @LossyString var content: String?
    @LossyString var subContent: String?
    @LossyString var callBackJs: String?
    @LossyString var title: String?
    @LossyString var nextContentUrl: String?
    @LossyString var webJs: String?
    @LossyString var sourceRegex: String?
    @LossyString var replaceRegex: String?
    @LossyString var imageStyle: String?
    @LossyString var imageDecode: String?
    @LossyString var payAction: String?
    /// Android `ContentRule.maxBatchSize`：批量正文每批章节数，nil 表示不支持批量。
    /// JS 源由提取器从 `config.maxBatchSize` 回填；批量调度本身是后续 PR。
    var maxBatchSize: SourceScalar?
    /// Android `ContentRule.contentBatch`：批量正文规则，支持 JavaScript
    @LossyString var contentBatch: String?

    init(
        content: String? = nil,
        title: String? = nil,
        nextContentUrl: String? = nil,
        webJs: String? = nil,
        sourceRegex: String? = nil,
        replaceRegex: String? = nil,
        imageStyle: String? = nil,
        imageDecode: String? = nil,
        payAction: String? = nil,
        maxBatchSize: SourceScalar? = nil,
        contentBatch: String? = nil,
        subContent: String? = nil,
        callBackJs: String? = nil
    ) {
        self.maxBatchSize = maxBatchSize
        self.content = content
        self.subContent = subContent
        self.callBackJs = callBackJs
        self.title = title
        self.nextContentUrl = nextContentUrl
        self.webJs = webJs
        self.sourceRegex = sourceRegex
        self.replaceRegex = replaceRegex
        self.imageStyle = imageStyle
        self.imageDecode = imageDecode
        self.payAction = payAction
        self.contentBatch = contentBatch
    }
}

enum LegadoContentEvent: String, Sendable {
    case clickCustomButton
    case addBookShelf
    case delBookShelf
}

extension LegadoBookSource {
    var hasContentEventListener: Bool {
        eventListener?.boolValue == true
            && ruleContent?.callBackJs?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    var hasContentCustomButton: Bool {
        hasContentEventListener && customButton?.boolValue == true
    }
}

struct LegadoReviewRule: Codable, Hashable, Sendable {
    @LossyString var reviewUrl: String?
    @LossyString var avatarRule: String?
    @LossyString var contentRule: String?
    @LossyString var postTimeRule: String?
    @LossyString var reviewQuoteUrl: String?
    @LossyString var voteUpUrl: String?
    @LossyString var voteDownUrl: String?
    @LossyString var postReviewUrl: String?
    @LossyString var postQuoteUrl: String?
    @LossyString var deleteUrl: String?

    init(
        reviewUrl: String? = nil,
        avatarRule: String? = nil,
        contentRule: String? = nil,
        postTimeRule: String? = nil,
        reviewQuoteUrl: String? = nil,
        voteUpUrl: String? = nil,
        voteDownUrl: String? = nil,
        postReviewUrl: String? = nil,
        postQuoteUrl: String? = nil,
        deleteUrl: String? = nil
    ) {
        self.reviewUrl = reviewUrl
        self.avatarRule = avatarRule
        self.contentRule = contentRule
        self.postTimeRule = postTimeRule
        self.reviewQuoteUrl = reviewQuoteUrl
        self.voteUpUrl = voteUpUrl
        self.voteDownUrl = voteDownUrl
        self.postReviewUrl = postReviewUrl
        self.postQuoteUrl = postQuoteUrl
        self.deleteUrl = deleteUrl
    }
}

extension SourceScalar {
    var boolValue: Bool? {
        switch self {
        case .bool(let value):
            return value
        case .int(let value):
            return value != 0
        case .double(let value):
            return value != 0
        case .string(let value):
            let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["true", "1", "yes", "on"].contains(normalized) {
                return true
            }
            if ["false", "0", "no", "off"].contains(normalized) {
                return false
            }
            return nil
        case .array, .object, .null:
            return nil
        }
    }
}
