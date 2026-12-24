//
//  JSSourceMarshaller.swift
//  mtsk
//
//  Android `JsSourceMarshaller` 的 iOS 对应：把 JS 源函数返回的 JSON 文本整形成 iOS 的模型。
//  契约：docs/LEGADO_MAINJS_CONTRACT.md 第 4 节。纯函数，不依赖 JS 运行时。
//
//  与 Android 的有意差异（iOS 模型装不下的字段）：
//  - `SearchBookItem` 没有 tocUrl / variable / originOrder，搜索结果里的这几项丢弃；
//  - `ChapterItem` 没有 isVip / isPay / tag / resourceUrl / wordCount / imgUrl，丢弃；
//  - `variable`（章节）进 `ruleVariables`。
//

import Foundation

/// 详情阶段的书籍状态：`getBookInfo` 的返回值按 Android 的规则合并进来。
struct JSSourceBook: Equatable {
    var bookUrl: String
    var name: String = ""
    var author: String = ""
    var intro: String?
    var coverUrl: String?
    var kind: String?
    var wordCount: String?
    var latestChapterTitle: String?
    var tocUrl: String = ""
    var type: Int?
    var variable: [String: String] = [:]
    /// `getBookInfo` 返回了合法的 `variable`：Android 会整表替换书的变量，调用方据此写回变量仓库。
    var variableReplaced = false
    var downloadUrls: [String]?
}

/// 搜索 / 发现脚本返回值的解析结果。
struct JSSourceSearchResult {
    /// 脚本在条目 JSON 里显式声明了合法 `type` 的书籍；省略或非法 `type` 的书籍不在其中。
    struct DeclaredType: Equatable {
        let detailURL: String
        let sourceType: String
    }

    let items: [SearchBookItem]
    let declaredTypes: [DeclaredType]
}

enum JSSourceMarshaller {
    // Android BookType 的位。
    private static let video = 0b100
    private static let text = 0b1000
    private static let audio = 0b10_0000
    private static let image = 0b100_0000
    private static let webFile = 0b1000_0000
    private static let allBookType = video | text | image | audio | webFile

    /// Android `validateBookType`：非 0 且只含已知类型位。
    static func validateBookType(_ raw: Int) -> Int? {
        if raw == 0 || raw & ~allBookType != 0 { return nil }
        return raw
    }

    /// 书籍类型位对应 iOS 书源类型字符串。
    static func sourceTypeString(forBookType bits: Int) -> String {
        if bits & audio != 0 { return "audio" }
        if bits & image != 0 { return "comic" }
        if bits & video != 0 { return "video" }
        if bits & webFile != 0 { return "file" }
        return "text"
    }

    // MARK: - search / explore

    static func parseSearchBooks(
        _ json: String?,
        source: LegadoBookSource,
        sourceID: String
    ) throws -> JSSourceSearchResult {
        guard let array = try jsonArray(json, message: "search/explore 返回值不是数组") else {
            return JSSourceSearchResult(items: [], declaredTypes: [])
        }
        let sourceDefaultType = source.sourceTypeString
        var items: [SearchBookItem] = []
        var declaredTypes: [JSSourceSearchResult.DeclaredType] = []
        for element in array {
            guard let object = element as? [String: Any] else { continue }
            let name = scalarString(object["name"]) ?? ""
            let bookUrl = scalarString(object["bookUrl"]) ?? ""
            if isBlank(name) || isBlank(bookUrl) { continue }
            var typeString = sourceDefaultType
            if let rawType = object["type"], let raw = intValue(rawType), let valid = validateBookType(raw) {
                typeString = sourceTypeString(forBookType: valid)
                declaredTypes.append(.init(detailURL: bookUrl, sourceType: typeString))
            }
            items.append(SearchBookItem(
                sourceID: sourceID,
                sourceName: source.bookSourceName,
                sourceType: typeString,
                weight: source.normalizedWeight,
                bookName: name,
                author: nonBlank(scalarString(object["author"])),
                detailUrl: bookUrl,
                detailRequestUrl: bookUrl,
                url: bookUrl,
                cover: nonBlank(scalarString(object["coverUrl"])),
                desc: nonBlank(scalarString(object["intro"])),
                category: nonBlank(scalarString(object["kind"])),
                status: nil,
                lastChapterTitle: latestChapterTitle(from: object),
                wordCount: nonBlank(scalarString(object["wordCount"])),
                infoHtml: nonBlank(scalarString(object["infoHtml"]))
            ))
        }
        return JSSourceSearchResult(items: items, declaredTypes: declaredTypes)
    }

    // MARK: - getBookInfo

    private static let latestChapterKeys = [
        "latestChapterTitle", "lastChapterTitle", "lastChapter", "latestChapter"
    ]

    private static func latestChapterTitle(from object: [String: Any]) -> String? {
        for key in latestChapterKeys {
            if let value = nonBlank(scalarString(object[key])) {
                return value
            }
        }
        return nil
    }

    /// 只合并允许的字段（`bookUrl`、阅读进度等一律忽略）；`null` 值跳过。
    static func mergeBookInfo(
        _ book: JSSourceBook,
        json: String?,
        canReName: Bool
    ) throws -> JSSourceBook {
        guard let json, !isBlank(json) else { return book }
        guard let data = json.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ReaderError.invalidSource("getBookInfo 返回值不是对象")
        }
        var merged = book
        var latestCandidates: [String: String] = [:]
        for (key, value) in object {
            if value is NSNull { continue }
            switch key {
            case "name":
                if canReName { merged.name = try requireString(value, key) }
            case "author":
                if canReName || merged.author.isEmpty { merged.author = try requireString(value, key) }
            case "intro": merged.intro = try requireString(value, key)
            case "coverUrl": merged.coverUrl = try requireString(value, key)
            case "kind": merged.kind = try requireString(value, key)
            case "wordCount": merged.wordCount = try requireString(value, key)
            case "latestChapterTitle", "lastChapterTitle", "lastChapter", "latestChapter":
                latestCandidates[key] = try requireString(value, key)
            case "tocUrl": merged.tocUrl = try requireString(value, key)
            case "downloadUrls":
                // 不是字符串数组就忽略，不报错。
                if let urls = downloadURLs(value, bookUrl: book.bookUrl) { merged.downloadUrls = urls }
            case "variable":
                if let variables = variableMap(value) {
                    merged.variable = variables
                    merged.variableReplaced = true
                }
            case "type":
                // 非数字或非法类型位：忽略，沿用书籍原有类型。
                if let raw = intValue(value), let valid = validateBookType(raw) { merged.type = valid }
            default:
                break
            }
        }
        if let resolvedLatest = latestChapterKeys.compactMap({ nonBlank(latestCandidates[$0]) }).first
            ?? latestChapterKeys.compactMap({ latestCandidates[$0] }).first {
            merged.latestChapterTitle = resolvedLatest
        }
        return merged
    }

    // MARK: - getChapters

    static func parseChapters(
        _ json: String?,
        sourceID: String,
        bookUrl: String,
        tocUrl: String
    ) throws -> [ChapterItem] {
        guard let array = try jsonArray(json, message: "getChapters 返回值不是数组") else { return [] }
        let normalizer = URLNormalizer()
        var chapters: [ChapterItem] = []
        for element in array {
            guard let object = element as? [String: Any] else { continue }
            let title = scalarString(object["title"]) ?? ""
            var url = scalarString(object["url"]) ?? ""
            if isBlank(title) || isBlank(url) { continue }
            let isVolume = boolValue(object["isVolume"]) ?? false
            // 卷名章节的 url 与标题相同，保持原样；其余章节按目录地址转绝对地址。
            if !(isVolume && url == title) {
                url = normalizer.absoluteURL(base: tocUrl, path: url) ?? url
            }
            chapters.append(ChapterItem(
                sourceID: sourceID,
                title: title,
                url: url,
                baseUrl: tocUrl,
                detailUrl: tocUrl,
                bookUrl: bookUrl,
                index: chapters.count,
                isVolume: isVolume,
                ruleVariables: variableMap(object["variable"]) ?? [:]
            ))
        }
        return chapters
    }

    // MARK: - getContent

    /// 引擎结果转文本：必备函数缺失抛错，空值得 nil。
    static func requiredText(_ result: JSSourceEngine.CallResult, function: String) throws -> String? {
        switch result {
        case .missing: throw ReaderError.invalidSource("JS源缺少函数 \(function)")
        case .null: return nil
        case .text(let text): return text
        }
    }

    /// Android `JsSourceBook.getContentAwait`：卷名占位章节不解析正文；非卷名的空白正文报错。
    static func validateContent(_ content: String?, isVolume: Bool) throws -> String {
        let text = content ?? ""
        if !isVolume, isBlank(text) {
            throw ReaderError.parserFailure("legado.js.chapterContent：内容为空")
        }
        return text
    }

    /// Android：`chapter.isVolume && chapter.url.startsWith(chapter.title)` 时直接返回空串。
    static func isVolumePlaceholder(url: String, title: String, isVolume: Bool) -> Bool {
        isVolume && url.hasPrefix(title)
    }

    // MARK: - JSON helpers

    /// nil / 空白 → nil（视为空结果）；非 JSON 或不是数组 → 抛错。
    private static func jsonArray(_ json: String?, message: String) throws -> [Any]? {
        guard let json, !isBlank(json) else { return nil }
        guard let data = json.data(using: .utf8),
              let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else {
            throw ReaderError.invalidSource(message)
        }
        return array
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func nonBlank(_ text: String?) -> String? {
        guard let text, !isBlank(text) else { return nil }
        return text
    }

    /// Gson `JsonPrimitive.asString`：字符串、数字、布尔都有字符串形式。
    private static func scalarString(_ value: Any?) -> String? {
        switch value {
        case let text as String:
            return text
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            return number.stringValue
        default:
            return nil
        }
    }

    private static func requireString(_ value: Any, _ key: String) throws -> String {
        guard let text = scalarString(value) else {
            throw ReaderError.invalidSource("getBookInfo.\(key) 不是字符串")
        }
        return text
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let double = number.doubleValue
            guard double.isFinite, double == double.rounded(.towardZero),
                  abs(double) <= Double(Int32.max) else { return nil }
            return Int(double)
        case let text as String:
            return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    private static func boolValue(_ value: Any?) -> Bool? {
        switch value {
        case let number as NSNumber:
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? number.boolValue : nil
        case let text as String:
            switch text.lowercased() {
            case "true": return true
            case "false": return false
            default: return nil
            }
        default:
            return nil
        }
    }

    /// Android `mergeVariable`：对象，或内容是 JSON 对象的字符串；整张表替换。
    private static func variableMap(_ value: Any?) -> [String: String]? {
        var object = value as? [String: Any]
        if object == nil, let text = value as? String,
           let data = text.data(using: .utf8) {
            object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        guard let object else { return nil }
        var map: [String: String] = [:]
        for (key, entry) in object {
            guard let text = scalarString(entry) else { return nil }
            map[key] = text
        }
        return map
    }

    /// 必须是字符串数组；去空白、去空串与 `javascript` 开头项、转绝对地址、去重（保序）。
    private static func downloadURLs(_ value: Any, bookUrl: String) -> [String]? {
        guard let array = value as? [Any] else { return nil }
        var urls: [String] = []
        let normalizer = URLNormalizer()
        for element in array {
            guard let text = element as? String else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.lowercased().hasPrefix("javascript") { continue }
            let absolute = normalizer.absoluteURL(base: bookUrl, path: trimmed) ?? trimmed
            if !absolute.isEmpty, !urls.contains(absolute) { urls.append(absolute) }
        }
        return urls
    }
}
