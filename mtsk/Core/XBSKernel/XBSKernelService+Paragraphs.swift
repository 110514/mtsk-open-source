import Foundation

/// 用目录项原始信息构造请求，章 ID 全程保留字符串（可能超过 JS 的安全整数范围）。
struct XBSParagraphChapter: Sendable {
    let url: String
    let title: String
    let index: Int
    let book: [String: String]
    let variables: [String: String]

    private static func identifierField(_ value: Any?) -> String? {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.stringValue
        }
        return nil
    }

    static func identifier(_ url: String, queryInfo: [String: Any] = [:]) -> String {
        let value = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) { return value }
        if value.hasPrefix("{"),
           let object = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any],
           let explicit = identifierField(object["chapterId"]) ?? identifierField(object["id"]) {
            return explicit
        }
        // 无网址的旧式书源使用内核生成的目录定位符，哈希和内嵌页面中的数字不是章节号。
        if let explicit = identifierField(queryInfo["chapterId"]) ?? identifierField(queryInfo["cid"]) {
            return explicit
        }
        if !value.hasPrefix("xbs-chapter://"), !value.hasPrefix("data:"), !value.hasPrefix("{") {
            let digits = value.utf8.split { !(48...57).contains($0) }
            if let last = digits.last(where: { $0.count >= 6 }) { return String(decoding: last, as: UTF8.self) }
        }
        return identifierField(queryInfo["id"]) ?? ""
    }

    static func indexes(_ string: String) -> Set<Int> {
        var result = Set<Int>()
        for token in string.split(separator: ",") {
            let raw = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if let index = Int(raw), index >= 0 { result.insert(index) }
        }
        return result
    }
}

extension XBSSource {
    var paragraphRules: XBSParagraphRules? {
        guard sourceType == "text", let chapter = action(.chapterContent), chapter.raw["validConfig"] != nil else { return nil }
        return XBSParagraphRules(chapter)
    }
}

/// 文档提供的是表单名。把导入键名的兼容集中在这里，不改变原始字典、正文或书评配置。
struct XBSParagraphRules: Sendable {
    private let count: [String: SourceScalar]
    private let reviews: [String: SourceScalar]

    init?(_ chapter: XBSActionConfig) {
        let settings = chapter.raw.merging(chapter.moreKeys) { current, _ in current }
        func field(_ label: String, _ names: String...) -> String? {
            var keys = ["段评·" + label, "段评" + label]
            for prefix in ["para", "paraComment", "paragraph", "paragraphComment"] {
                keys += names.map { prefix + $0 }
            }
            for key in keys {
                if case .string(let value) = settings[key], !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return value
                }
            }
            return nil
        }
        guard let countRequest = field("计数请求", "CountRequestInfo", "CountRequest"),
              let parser = field("计数解析", "CountParser", "CountContent", "CountParse", "CountRule"),
              let request = field("请求信息", "RequestInfo") else { return nil }
        let list = field("列表", "List")
        let body = field("正文", "Content")
        guard (list != nil && body != nil) || chapter.jsParser != nil else { return nil }

        var base = chapter.raw
        // 保留传输参数与 JSParser。章节标题、正文提取及下一章链接不能参与评论字段求值。
        for key in XBSRuleKeys.normal + ["list", "content", "nextPageUrl"] { base[key] = nil }
        base["parserID"] = .string("DOM")
        base["cacheTime"] = .int(0)
        var count = base
        count["requestInfo"] = .string(countRequest)
        count["content"] = .string(parser)
        self.count = count
        base["requestInfo"] = .string(request)
        base["list"] = list.map(SourceScalar.string)
        base["content"] = body.map(SourceScalar.string)
        base["fromUserName"] = field("昵称", "FromUserName", "UserName", "Nickname").map(SourceScalar.string)
        base["fromUserCover"] = field("头像", "FromUserCover", "UserCover", "Avatar").map(SourceScalar.string)
        base["createdTime"] = field("时间", "CreatedTime", "Time").map(SourceScalar.string)
        base["score"] = field("点赞数", "Score", "LikeCount").map(SourceScalar.string)
        base["replyCount"] = field("回复数", "ReplyCount").map(SourceScalar.string)
        reviews = base
    }

    func action(source: XBSSource, chapter: XBSParagraphChapter, bookKey: String,
                index: Int?, text: String) -> (XBSActionConfig, XBSParserParams) {
        var query = chapter.variables[XBSKernelService.chapterInfoKey]
            .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        let chapterID = XBSParagraphChapter.identifier(chapter.url, queryInfo: query)
        let actionID: XBSActionID = index == nil ? .paraCount : .shupingList
        let fields = [
            "bookName": chapter.book["bookName"] ?? chapter.book["name"] ?? "",
            "bookAuthor": chapter.book["bookAuthor"] ?? chapter.book["author"] ?? "",
            "bookKey": bookKey,
            "chapterName": chapter.title, "chapterIndex": String(chapter.index), "chapterId": chapterID,
            "paragraph": index.map(String.init) ?? "", "paraText": text, "sourceUrl": source.sourceUrl
        ]
        var raw = index == nil ? count : reviews
        raw["actionID"] = .string(actionID.rawValue)
        for key in ["requestInfo", "JSParser", "list", "content", "fromUserName", "fromUserCover", "createdTime", "score", "replyCount"] {
            guard case .string(let template) = raw[key], template.contains("%@") else { continue }
            raw[key] = .string(Self.expand(template, fields: fields, script: key == "JSParser"))
        }
        for (key, value) in fields { query[key] = value }
        query["url"] = chapter.url
        query["title"] = chapter.title
        let result = chapterID.isEmpty ? chapter.url : chapterID
        if query["id"] == nil || query["id"] is NSNull { query["id"] = result }
        let params = XBSParserParams(actionID: actionID, pageIndex: 1, queryInfo: query,
                                     extra: ["result": result])
        return (XBSActionConfig(actionID: actionID, raw: raw, isParagraphList: index != nil), params)
    }

    /// 单次展开，URL 参数逐字节编码，脚本中的数据转义为 JS 字符串内容，避免引号、分隔符或嵌套占位符被求值。
    private static func expand(_ template: String, fields: [String: String], script: Bool) -> String {
        let jsStart = script ? template.startIndex : template.range(of: "@js:")?.upperBound ?? template.endIndex
        var output = ""
        var start = template.startIndex
        while let token = template.range(of: "%@", range: start..<template.endIndex) {
            output += template[start..<token.lowerBound]
            start = token.upperBound
            guard let key = fields.keys.first(where: { template[start...].hasPrefix($0) }), let value = fields[key] else {
                output += "%@"
                continue
            }
            start = template.index(start, offsetBy: key.count)
            if token.lowerBound >= jsStart {
                for u in value.utf16 {
                    switch u {
                    case 48...57, 65...90, 97...122, 95:
                        if let scalar = UnicodeScalar(u) { output.unicodeScalars.append(scalar) }
                    default:
                        output += String(format: "\\u%04x", u)
                    }
                }
            } else if key == "sourceUrl" {
                output += value
            } else {
                let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
                output += value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            }
        }
        return output + template[start...]
    }
}

extension XBSKernelService {
    private func paragraphBookKey(_ chapter: XBSParagraphChapter, alias: String) -> String {
        if let explicit = Self.text(chapter.book["bookKey"]) { return explicit }
        guard let url = Self.text(chapter.book["bookUrl"]) else { return "" }
        let info = queryInfo(alias: alias, detailURL: url, book: chapter.book)
        return Self.text(info["bookKey"]) ?? url
    }

    func paragraphIndexes(source: XBSSource, normalized: NormalizedBookSource,
                          chapter: XBSParagraphChapter) async throws -> Set<Int> {
        guard let rules = source.paragraphRules else { return [] }
        let (config, params) = rules.action(
            source: source, chapter: chapter, bookKey: paragraphBookKey(chapter, alias: normalized.alias),
            index: nil, text: ""
        )
        let value = try await perform(config, source: source, normalized: normalized, params: params,
                                      requestURL: nil, pageLimit: 1).0.value
        let content = (value as? [String: Any])?["content"] ?? value
        return XBSParagraphChapter.indexes(Self.text(content) ?? "")
    }

    func paragraphReviews(source: XBSSource, normalized: NormalizedBookSource,
                          chapter: XBSParagraphChapter, index: Int, text: String) async throws -> [XBSReview] {
        guard index >= 0, let rules = source.paragraphRules else { return [] }
        let (config, params) = rules.action(
            source: source, chapter: chapter, bookKey: paragraphBookKey(chapter, alias: normalized.alias),
            index: index, text: text
        )
        let output = try await perform(config, source: source, normalized: normalized, params: params,
                                       requestURL: nil, pageLimit: 1).0
        let reviews = Self.reviews(from: output.value)
        if reviews.isEmpty {
            let parsedRows = (output.value as? [String: Any])?["list"] as? [Any]
            // JSParser 可以主动过滤列表。普通规则取到了行却没有可显示字段时应允许重试。
            if parsedRows?.isEmpty == false || (config.jsParser == nil && output.rawListNodes > 0) {
                throw XBSActionError.invalidResponse("段评列表没有可显示的内容")
            }
        }
        return reviews
    }
}
