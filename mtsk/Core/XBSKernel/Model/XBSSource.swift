//
//  XBSSource.swift
//  mtsk
//
//  香色书源原始字典的强类型视图。规则一律从原始字段读，不经过 `SourceAction` 那层有损投影
//  （它只认一部分键，`moreKeys` 之外的 Action 字段、`JSParser` 大小写、二级分类都会丢）。
//
//  字段与缺省值照白皮书 §3.1 / §3.2.1（`customSourceModelInfo:`）；
//  旧版规则的迁移（`upgradeModel211031:`）不在这里做，由 X1 的迁移器在入库前完成。
//

import Foundation

/// 香色的 11 个业务动作和仅用于章节段评的派生计数动作。
enum XBSActionID: String, CaseIterable, Sendable {
    case searchBook
    case bookDetail
    case chapterList
    case chapterContent
    case paraCount
    case bookWorld
    case shudanList
    case searchShudan
    case shudanDetail
    case shupingList
    case shupingHome
    case relatedWord

    /// 这两个是「分类名 → 动作配置」的二级字典，其余是一级。
    var isCategorized: Bool {
        self == .bookWorld || self == .shudanList
    }
}

/// `parserType`：缺省或不是 `"JS"` 时一律按 DOM（白皮书 §3.1）。
enum XBSParserType: String, Sendable {
    case dom = "DOM"
    case js = "JS"
}

struct XBSSource: Sendable, Equatable {
    let raw: [String: SourceScalar]

    /// `sourceName`、`sourceUrl` 都必须是字符串（`addModels:` 的准入条件），否则不是有效的香色书源。
    init?(raw: [String: SourceScalar]) {
        guard case .string(let name)? = raw["sourceName"], !name.isEmpty,
              case .string? = raw["sourceUrl"] else { return nil }
        self.raw = raw
    }

    init?(rawJSON: String) {
        guard let data = rawJSON.data(using: .utf8),
              let raw = try? JSONDecoder().decode([String: SourceScalar].self, from: data) else { return nil }
        self.init(raw: raw)
    }

    var sourceName: String { raw["sourceName"]?.stringValue ?? "" }
    var sourceUrl: String { raw["sourceUrl"]?.stringValue ?? "" }

    var parserType: XBSParserType {
        raw["parserType"]?.stringValue == XBSParserType.js.rawValue ? .js : .dom
    }

    /// 缺省 `"text"`。归一与 `BookSourceKind` 一致：导出/旧数据里可能是数字或别名写法
    /// （`"2"`/`"image"`/`"manga"`/`"picture"` → comic，`"1"`/`"tts"` → audio，`"4"` → video，`"0"` → text）。
    /// 内核按 `sourceType == "comic"` 等比较决定正文解析与分流，未归一会让漫画/视频源按文字处理。
    var sourceType: String {
        let value = (raw["sourceType"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "text" }
        switch value.lowercased() {
        case "text", "0": return "text"
        case "audio", "1", "tts": return "audio"
        case "comic", "image", "manga", "picture", "2": return "comic"
        case "file", "3": return "file"
        case "video", "4": return "video"
        default: return value
        }
    }

    /// 缺省启用。
    var isEnabled: Bool {
        guard let value = raw["enable"], value != .null else { return true }
        return (value.intValue ?? 1) != 0
    }

    /// `integerValue`，`<= 0` 时归一为 1。
    var weight: Int {
        let value = raw["weight"]?.intValue ?? 0
        return value <= 0 ? 1 : value
    }

    var miniAppVersion: String? { raw["miniAppVersion"]?.nonEmptyString }

    /// 顶层请求头：字典，或可解析为字典的 JSON 字符串。动作级的 `httpHeaders` 优先（运行时由 X3 处理）。
    var httpHeaders: [String: String] { XBSSource.headers(raw["httpHeaders"]) }

    /// 动作没设 `requestDelay` 时继承这里。
    var requestDelay: Double? { raw["requestDelay"]?.doubleValue }

    /// 覆盖默认的 `<[^>]*>|&nbsp;|&ensp;|&emsp;`。
    var removeHtmlRegex: String? { raw["removeHtmlRegex"]?.nonEmptyString }

    /// 站点顶层登录入口：支持普通 URL、相对路径或 StandarReader 兼容的 JSON `{"url": "...", "httpHeaders": {...}}`。
    var loginUrl: String? {
        guard let trimmed = raw["loginUrl"]?.nonEmptyString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    var loginDescriptor: XBSLoginDescriptor? {
        XBSLoginDescriptor.parse(loginUrl)
    }

    /// 一级动作的配置。二级动作（`bookWorld` / `shudanList`）用 `categories(of:)`。
    func action(_ id: XBSActionID) -> XBSActionConfig? {
        guard !id.isCategorized, case .object(let dict)? = raw[id.rawValue] else { return nil }
        return XBSActionConfig(actionID: id, raw: dict)
    }

    /// 二级动作的「分类名 → 配置」。字典本身无序，展示顺序用 `categoryOrder(of:)`。
    func categories(of id: XBSActionID) -> [String: XBSActionConfig] {
        guard id.isCategorized, case .object(let dict)? = raw[id.rawValue] else { return [:] }
        var result: [String: XBSActionConfig] = [:]
        for (name, value) in dict {
            if case .object(let config) = value {
                result[name] = XBSActionConfig(actionID: id, raw: config)
            }
        }
        return result
    }

    /// 分类的展示顺序，照原版书城：分类配置里带 `_sIndex`（官方编辑器保存时写入）就按它升序，缺的当 0；
    /// 首个分类没有 `_sIndex` 就按名字 `compare:` 排。键序本身原版也拿不到（`NSJSONSerialization` 出来是无序字典）。
    func categoryOrder(of id: XBSActionID) -> [String] {
        let categories = categories(of: id)
        let names = categories.keys.sorted { ($0 as NSString).compare($1) == .orderedAscending }
        guard let first = names.first, categories[first]?.raw["_sIndex"] != nil else { return names }
        func index(_ name: String) -> Int { categories[name]?.raw["_sIndex"]?.intValue ?? 0 }
        // 同序号保持名字顺序，结果稳定。
        return names.enumerated().sorted { lhs, rhs in
            let (l, r) = (index(lhs.element), index(rhs.element))
            return l != r ? l < r : lhs.offset < rhs.offset
        }.map(\.element)
    }

    static func headers(_ value: SourceScalar?) -> [String: String] {
        switch value {
        case .object(let dict)?:
            return dict.mapValues(\.stringValue)
        case .string(let text)?:
            guard let data = text.data(using: .utf8),
                  let dict = try? JSONDecoder().decode([String: SourceScalar].self, from: data) else { return [:] }
            return dict.mapValues(\.stringValue)
        default:
            return [:]
        }
    }
}

/// 单个动作的配置字典。
struct XBSActionConfig: Sendable, Equatable {
    let actionID: XBSActionID
    let raw: [String: SourceScalar]

    // 段评复用书评动作 ID，只有派生的列表会逐项提取 content。
    var isParagraphList = false

    subscript(key: String) -> SourceScalar? { raw[key] }

    /// 规则字符串；空串和缺省一样当作没配。
    func rule(_ key: String) -> String? { raw[key]?.nonEmptyString }

    /// 2.56.1 按每个动作的 parserID 分流。同一个书源可以同时使用 DOM 和旧式 JS。
    var usesLegacyJavaScript: Bool { raw["parserID"] == .string("JS") }

    var hasLegacyJavaScriptRequest: Bool {
        usesLegacyJavaScript && raw["validConfig"] != nil
            && rule("requestFunction") != nil && rule("requestJavascript") != nil
    }

    var requestInfo: String? { rule("requestInfo") }

    /// 可带可不带 `@js:` 前缀，剥前缀由求值器处理（白皮书 §8.6）。
    var jsParser: String? { rule("JSParser") }

    /// 字典，或可解析为字典的 JSON 字符串。
    var moreKeys: [String: SourceScalar] {
        switch raw["moreKeys"] {
        case .object(let dict)?:
            return dict
        case .string(let text)?:
            guard let data = text.data(using: .utf8),
                  let dict = try? JSONDecoder().decode([String: SourceScalar].self, from: data) else { return [:] }
            return dict
        default:
            return [:]
        }
    }

    /// 网络、WebView、响应格式这类设置，动作字典顶层优先，其次 `moreKeys`。
    /// `requestInfo` 返回字典里的同名键优先级更高，那一层在请求构造时叠加（白皮书 §5.3）。
    func setting(_ key: String) -> SourceScalar? {
        if let value = raw[key], value != .null { return value }
        if let value = moreKeys[key], value != .null { return value }
        return nil
    }
}

/// `parseNormalNode:` 自动提取的常规字段（白皮书 §8.1.1 的 23 个，加上二进制里另有的 5 个）。不在表里的自定义键内核不会求值。
enum XBSRuleKeys {
    static let normal: [String] = [
        "author", "bookId", "bookName", "cat", "commentsCount", "cover", "date", "desc",
        "detailUrl", "free", "html", "id", "lastChapterTitle", "maxPage", "more", "score",
        "status", "subTitle", "title", "total", "updateTime", "url", "wordCount",
        // 2.56.1 的 `-[DomModelParser init]`（0x1000c876c）注册的键里还有这 5 个（白皮书的表漏了）：
        // 书单的简介 `detail`，书评的回复数、时间、作者、头像。不求值的话书单简介和书评作者全是空的。
        "detail", "replyCount", "createdTime", "fromUserName", "fromUserCover"
    ]

    /// 结构控制键：列表容器、正文、下一页、后处理脚本。
    static let structural: [String] = ["list", "content", "nextPageUrl", "JSParser"]
}

extension SourceScalar {
    /// 空串、`null` 视为没有值。
    var nonEmptyString: String? {
        guard self != .null else { return nil }
        let value = stringValue
        return value.isEmpty ? nil : value
    }

    var doubleValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        case .string(let value): return Double(value.trimmingCharacters(in: .whitespacesAndNewlines))
        case .bool(let value): return value ? 1 : 0
        case .array, .object, .null: return nil
        }
    }
}

/// StandarReader 兼容的登录配置：支持纯 URL / 相对路径，或以 `{` 开头的 `{"url": "...", "httpHeaders": {...}}`。
struct XBSLoginDescriptor: Sendable, Equatable {
    let url: String
    let httpHeaders: [String: String]

    static func parse(_ rawLoginUrl: String?) -> XBSLoginDescriptor? {
        guard let trimmed = rawLoginUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("{") {
            guard let data = trimmed.data(using: .utf8),
                  let object = try? JSONDecoder().decode([String: SourceScalar].self, from: data),
                  let url = object["url"]?.nonEmptyString?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !url.isEmpty else {
                return nil
            }
            return XBSLoginDescriptor(
                url: url,
                httpHeaders: XBSSource.headers(object["httpHeaders"])
            )
        }
        return XBSLoginDescriptor(url: trimmed, httpHeaders: [:])
    }
}
