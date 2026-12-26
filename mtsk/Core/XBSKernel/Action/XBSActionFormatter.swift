//
//  XBSActionFormatter.swift
//  mtsk
//
//  翻页合并之后的三步：
//  1. 清洗字符串字段的 HTML（parse2，`removeHtmlKeys` 名单里的字段除外）；
//  2. `-[BookQueryManager checkCallBackResponse:config:userInfo:]`（2.56.1，`0x10005e784`）按动作校验结构；
//  3. `formatCallBackResponse:config:userInfo:`（`0x10005f66c`）检查书名与关键词，发现缺作者补「未知」，
//     详情删掉书名与作者，封面补全地址，字段去首尾空白（白皮书 §4.1、§4.3.1）。
//
//  书城使用 App 级 forbidBookKeys 配置。目录更新时间、正文排版、繁简转换和替换由阅读链路处理。
//

import Foundation

enum XBSActionError: Error, Equatable, LocalizedError {
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse(let reason): return "书源返回的数据不符合要求：\(reason)"
        }
    }
}

enum XBSActionFormatter {
    /// 不清洗的结构键。
    private static let structuralKeys: Set<String> = ["list", "nextPageUrl", "success", "autoRequestMore"]

    static func finish(
        _ response: Any?,
        config: XBSActionConfig,
        source: XBSSource,
        keyWord: String? = nil,
        appDefaults: UserDefaults = .standard
    ) throws -> Any {
        guard let response else {
            // 列表类动作取不到列表时 parse1 没有结果（`parse2:` 失败），报得具体一点。
            let isList = ![.bookDetail, .chapterContent, .paraCount].contains(config.actionID)
            throw XBSActionError.invalidResponse(isList ? "列表为空" : "没有返回数据")
        }
        var keptHTML = XBSResponseParser.keptHTMLKeys(config)
        // 正文整理时一律清洗 HTML（§4.1）：`removeHtmlKeys` 里的 content 只是让提取阶段把原始 HTML 交给脚本。
        // 漫画、有声、视频源的正文是图片或媒体地址的标签，保留；视频源直接返回 url 键时也不对 url 做 HTML 剥离。
        if config.actionID == .chapterContent {
            if source.sourceType == "text" {
                keptHTML.remove("content")
            } else {
                keptHTML.insert("content")
            }
            if source.sourceType == "video" {
                keptHTML.insert("url")
            }
        }
        // 字符串正文先包成字典，和字典形式一起清洗。
        let shaped: Any = config.actionID == .chapterContent && response is String ? ["content": response] : response
        let cleaned = clean(shaped, keptHTML: keptHTML, regex: source.removeHtmlRegex)
        if config.isParagraphList, let list = (cleaned as? [String: Any])?["list"] as? [Any], list.isEmpty {
            return cleaned
        }
        try check(cleaned, actionID: config.actionID, sourceType: source.sourceType)
        let blocked = config.actionID == .bookWorld ? appDefaults.dictionary(forKey: "forbidBookKeys") : nil
        return format(cleaned, actionID: config.actionID, host: source.sourceUrl, keyWord: keyWord,
                      blockedBookKeys: blocked.map { Set($0.keys) } ?? [])
    }

    // MARK: - parse2：去 HTML

    static func clean(_ value: Any, keptHTML: Set<String>, regex: String?) -> Any {
        guard var dict = value as? [String: Any] else { return value }
        for (key, field) in dict where !structuralKeys.contains(key) && !keptHTML.contains(key) {
            if let text = field as? String { dict[key] = stripped(text, regex: regex) }
        }
        if let list = dict["list"] as? [Any] {
            dict["list"] = list.map { clean($0, keptHTML: keptHTML, regex: regex) }
        }
        return dict
    }

    /// 没有 `<` 和 `&` 的文本不会被 `removeHtml:` 改动，几千章的目录直接跳过正则。
    private static func stripped(_ text: String, regex: String?) -> String {
        guard text.contains("<") || text.contains("&") else { return text }
        return XBSHTMLStripper.removeHtml(text, regex: regex)
    }

    // MARK: - checkCallBackResponse

    static func check(_ response: Any?, actionID: XBSActionID, sourceType: String? = nil) throws {
        switch actionID {
        case .paraCount:
            guard response is String || (response as? [String: Any])?["content"] != nil else {
                throw XBSActionError.invalidResponse("没有段评计数")
            }
        case .bookDetail:
            guard response is [String: Any] else { throw XBSActionError.invalidResponse("详情不是字典") }
        case .chapterContent:
            if let text = response as? String, !text.isEmpty { return }
            if let dict = response as? [String: Any] {
                if let text = dict["content"] as? String, !text.isEmpty { return }
                if sourceType == "video", let url = dict["url"] as? String, !url.isEmpty { return }
            }
            throw XBSActionError.invalidResponse("正文为空")
        case .relatedWord:
            if response is [Any] || (response as? [String: Any])?["list"] is [Any] { return }
            throw XBSActionError.invalidResponse("联想词不是数组")
        case .chapterList, .searchBook, .bookWorld, .shudanList, .searchShudan, .shudanDetail, .shupingList, .shupingHome:
            _ = try nonEmptyList(response)
        }
    }

    private static func nonEmptyList(_ response: Any?) throws -> [Any] {
        guard let list = (response as? [String: Any])?["list"] as? [Any], !list.isEmpty else {
            throw XBSActionError.invalidResponse("列表为空")
        }
        guard list.first is [String: Any], list.last is [String: Any] else {
            throw XBSActionError.invalidResponse("列表项不是字典")
        }
        return list
    }

    // MARK: - formatCallBackResponse

    private static func format(_ response: Any, actionID: XBSActionID, host: String, keyWord: String?,
                               blockedBookKeys: Set<String>) -> Any {
        switch actionID {
        case .searchBook, .bookWorld:
            guard var dict = response as? [String: Any], let list = dict["list"] as? [Any] else { return response }
            let needle = keyWord.map(normalizedForMatch).flatMap { $0.isEmpty ? nil : $0 }
            dict["list"] = list.compactMap { element -> [String: Any]? in
                guard var book = element as? [String: Any] else { return nil }
                book = trimmed(book)
                let name = book["bookName"] as? String ?? ""
                var author = book["author"] as? String ?? ""
                if !blockedBookKeys.isEmpty, let key = bookKey(name: name, author: author), blockedBookKeys.contains(key) {
                    return nil
                }
                if actionID == .bookWorld, author.isEmpty {
                    author = "未知"
                    book["author"] = author
                }
                guard !name.isEmpty else { return nil }
                if actionID == .searchBook, let needle,
                   !normalizedForMatch(name).contains(needle), !normalizedForMatch(author).contains(needle) {
                    return nil
                }
                return withFullCover(book, host: host)
            }
            return dict
        case .bookDetail:
            guard var dict = response as? [String: Any] else { return response }
            dict = trimmed(dict)
            dict["bookName"] = nil
            dict["author"] = nil
            return withFullCover(dict, host: host)
        case .chapterList:
            guard var dict = response as? [String: Any], let list = dict["list"] as? [Any] else { return response }
            dict["list"] = list.enumerated().map { index, item -> Any in
                guard let row = item as? [String: Any] else { return item }
                var chapter = trimmed(row)
                if (chapter["title"] as? String ?? "").isEmpty { chapter["title"] = "第\(index + 1)章" }
                return chapter
            }
            return dict
        case .chapterContent, .paraCount:
            if let text = response as? String { return ["content": text] }
            return response
        case .relatedWord:
            let list = response as? [Any] ?? (response as? [String: Any])?["list"] as? [Any] ?? []
            return list.compactMap { item -> String? in
                let text = (item as? String) ?? ((item as? [String: Any])?["title"]).map(XBSRuleEvaluator.stringValue)
                return text.flatMap { $0.isEmpty ? nil : $0 }
            }
        case .shudanList, .searchShudan, .shudanDetail, .shupingList, .shupingHome:
            return response
        }
    }

    private static func trimmed(_ dict: [String: Any]) -> [String: Any] {
        dict.mapValues { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? $0 }
    }

    private static func withFullCover(_ dict: [String: Any], host: String) -> [String: Any] {
        guard let cover = dict["cover"] as? String, !cover.isEmpty else { return dict }
        var dict = dict
        dict["cover"] = XBSURLResolver.fullURL(host: host, url: cover)
        return dict
    }

    private static let bookKeyTrim = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        .union(.illegalCharacters).union(.punctuationCharacters).union(.symbols)

    /// AppConfig getBookKeyByBookName:author: uses NSString lengths and a literal slash removal.
    private static func bookKey(name: String, author: String) -> String? {
        func component(_ text: String) -> String {
            let trimmed = text.trimmingCharacters(in: bookKeyTrim) as NSString
            return trimmed.substring(to: min(20, trimmed.length))
        }
        let title = component(name)
        guard !title.isEmpty else { return nil }
        let writer = author.replacingOccurrences(of: "作者：", with: "").replacingOccurrences(of: "作者:", with: "")
        return (title + "_" + component(writer)).replacingOccurrences(of: "/", with: "")
    }

    /// 关键词匹配不分大小写、不分繁简。
    private static func normalizedForMatch(_ text: String) -> String {
        ChineseConverter.traditionalToSimplified(text).lowercased()
    }
}
