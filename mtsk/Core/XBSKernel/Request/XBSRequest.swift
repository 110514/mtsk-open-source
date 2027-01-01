//
//  XBSRequest.swift
//  mtsk
//
//  一次香色请求的全部参数（白皮书 §5.3），以及 URL 补全（§5.4）与参数的百分号编码（§5.2.4、§11.2 模块二）。
//
//  每个键按「`requestInfo` 返回的字典 > 动作配置 > `moreKeys` > 书源顶层」的顺序取第一个有值的。
//  `httpHeaders` 也一样整体覆盖、不合并：书源要叠加顶层请求头，会自己在脚本里读 `config.httpHeaders`。
//

import CryptoKit
import Foundation

/// `requestInfo` 求出来的东西：URL 字符串，或请求配置字典（白皮书 §5.2.3）。
enum XBSRequestInfo {
    case url(String)
    case dictionary([String: Any])
}

/// 交给传输层之前的最后一步：`response` 短路时不发请求，直接拿它去解析（§11.3 第 17 条）。
enum XBSPreparedRequest {
    case respond(Any)
    case fetch(XBSRequest)
}

enum XBSRequestError: Error, Equatable, LocalizedError {
    struct OriginalException: Equatable, Sendable {
        let name: String
        let reason: String
    }

    private static let nilTaskRequest = OriginalException(
        name: NSExceptionName.invalidArgumentException.rawValue,
        reason: "Cannot create task from nil request"
    )

    case missingRequest
    case missingURL
    case legacyURLNotFound(requestInfoPresent: Bool, requestURLs: [String])
    case cannotCreatePropertyListRequest
    case invalidConfig
    case scriptUnavailable
    case invalidScriptResult(String)
    case cannotCreateJSONRequest

    /// 原版同步抛出的诊断。书源无需触发 Objective-C 异常即可将相同原因交给调用方。
    var originalException: OriginalException? {
        switch self {
        case .cannotCreatePropertyListRequest, .cannotCreateJSONRequest: return Self.nilTaskRequest
        default: return nil
        }
    }

    var failureReason: String? { originalException?.reason }

    var errorDescription: String? {
        switch self {
        case .missingRequest: return "没有可请求的地址"
        case .missingURL: return "requestInfo 缺少 url 字段"
        case .legacyURLNotFound: return "找不到URL\n"
        case .cannotCreatePropertyListRequest, .cannotCreateJSONRequest:
            let format = self == .cannotCreatePropertyListRequest ? "Property List" : "JSON"
            return "无法创建 \(format) 请求（\(Self.nilTaskRequest.name)）\n\(Self.nilTaskRequest.reason)"
        case .invalidConfig: return "站点配置/用户信息/请求代码错误"
        case .scriptUnavailable: return "requestInfo 需要脚本引擎"
        case .invalidScriptResult(let type): return "requestInfo 脚本返回了无法识别的结果（\(type)）"
        }
    }
}

/// `cachePolicy`（`0x1000f2304`）。
enum XBSCachePolicy: Int, Sendable, Equatable {
    /// 未过期的缓存直接用，否则请求网络。
    case normal = 0
    /// 忽略缓存，请求成功后更新缓存。
    case reload = 1
    /// 有缓存就用，过期也用。
    case staleIfPresent = 2
    /// 只读缓存，没有就报「找不到缓存」。
    case cacheOnly = 3
}

/// 交给传输层的参数：表单字段或已经构造好的查询串和请求体。
enum XBSHTTPParams: Sendable, Equatable {
    /// 已按 AFNetworking 的规则展开、排好序。
    case fields([XBSFormField])
    case text(String)
}

struct XBSFormField: Sendable, Equatable {
    let name: String
    let value: String
}

/// WebView 的设置（§6.2），已按 `LPWebView` 的取值规则化简（以二进制为准，见计划 §9）；由 `XBSWebViewLoader` 执行。
struct XBSWebViewOptions: Sendable, Equatable {
    /// 页面加载完、等过 `scriptDelay` 后执行，返回值就是响应；nil 为 `document.documentElement.outerHTML`。
    var script: String?
    /// 秒。`webViewJsDelay` 是数字或字符串就取它的 floatValue，否则配了 `sourceRegex` 为 3、没配为 1。
    var scriptDelay: TimeInterval
    /// 已去掉 `/…/` 包裹，不区分大小写。配了它就只认嗅探结果：没命中不执行 `webViewJs`，直接失败。
    var sourceRegex: String?
    /// 用嗅探池（子资源也过跳过名单、也参与嗅探）：`webViewSniff` 为真，或 `sourceRegex` 是非空字符串。
    var sniff: Bool
    /// 网址包含其中任一项就不加载。
    var skipURLs: [String]
    /// 只在没配 `skipURLs` 时生效：网址包含其中某项才加载，且这样放行的网址不再匹配 `sourceRegex`。
    var skipURLsUnless: [String]
    /// `WKContentRuleList` 的 JSON。没配是内置的拦图片和样式表；配成空串则不加。
    var contentRules: String?

    /// `LPWebView` 内置的内容规则。
    static let defaultContentRules = #"[{ "trigger": { "url-filter": ".*", "resource-type": ["image", "style-sheet"] }, "action": { "type": "block" } }]"#
}

struct XBSRequest: Sendable, Equatable {
    /// 已经补全的完整地址，GET 的 `httpParams` 尚未拼进去（见 `XBSTransport`）。
    var url: String
    var isPOST: Bool
    var httpParams: XBSHTTPParams?
    var headers: [String: String]
    /// `NSStringEncoding` 数值，0 表示没配（UTF-8）。
    var requestParamsEncode: UInt
    var responseEncode: UInt
    var responseFormatType: String?
    var responseDecryptType: String?
    var forbidCookie: Bool
    var requestDelay: TimeInterval
    /// 含首次，1...5。
    var tryCount: Int
    /// 秒，0 表示不缓存。
    var cacheTime: TimeInterval
    /// MD5 十六进制。
    var cacheKey: String
    var cachePolicy: XBSCachePolicy
    /// 手工创建的 HTTP POST 将参数原样写入请求体。
    var sendsRawBody: Bool
    var webView: XBSWebViewOptions?
    /// 通道 1、2 将 HTTP 错误状态的响应体也交给解析器。默认通道按状态码重试。
    var acceptsHTTPErrorResponses = false

    /// 各动作的默认缓存时长（`_dicCacheTime`，§4.1）。
    /// 有声与视频源的正文多为带时效签名的媒体流地址，默认不落 1000 天长效盘缓存；
    /// 若书源在配置中显式声明 `cacheTime`，调用方仍优先采用其声明值。
    static func defaultCacheTime(for actionID: XBSActionID, sourceType: String? = nil) -> TimeInterval {
        switch actionID {
        case .searchBook: return 604_800
        case .bookDetail, .searchShudan, .shudanDetail, .relatedWord: return 864_000
        case .chapterList: return 600
        case .chapterContent:
            if sourceType == "audio" || sourceType == "video" { return 0 }
            return 86_400_000
        case .paraCount: return 0
        case .bookWorld, .shudanList: return 86_400
        case .shupingList: return 3_600
        case .shupingHome: return 60
        }
    }

    /// 把 `requestInfo` 的结果与各层配置合成一次请求。
    static func prepare(
        _ info: XBSRequestInfo,
        config: XBSActionConfig,
        source: XBSSource
    ) throws -> XBSPreparedRequest {
        let layers = XBSRequestLayers(info: info, config: config, source: source)
        if let response = layers.requestInfo?["response"], config.usesLegacyJavaScript || !(response is NSNull) {
            return .respond(response)
        }
        let rawURL: String
        switch info {
        case .url(let url):
            rawURL = url
        case .dictionary(let dict):
            guard let url = dict["url"].flatMap(XBSValue.string) else { throw XBSRequestError.missingURL }
            rawURL = url
        }
        guard !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw XBSRequestError.missingURL }
        // `queryConfigInThread:userInfo:`（0x1000f23e0）拿动作配置里的 `host` 去补全地址；没配才退回书源地址。
        let url = XBSURLResolver.fullURL(host: config.rule("host") ?? source.sourceUrl, url: rawURL)

        let isPOST = XBSValue.bool(layers.value("POST"))
        let headers = layers.value("httpHeaders").map(XBSValue.headers) ?? [:]
        let createType = XBSValue.int(layers.value("requestCreateType")) ?? 0
        let webView = layers.webViewOptions()
        let httpPOST = isPOST && webView == nil
        let manualHTTP = httpPOST && createType > 0
        let contentType = headers.first { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value ?? ""
        // 普通请求的序列化器按区分大小写的 json / plist 标记选择，请求头名称本身不区分大小写。
        let usesJSONSerializer = webView == nil ? contentType.contains("json") : contentType.lowercased().contains("json")
        var canonicalJSONCachePart: String?
        let params = try layers.value("httpParams").flatMap { value -> XBSHTTPParams? in
            if httpPOST {
                // 顶层只接收字典或字符串。字典内部仍可包含数组、数字等任意 JSON 值。
                guard value is NSDictionary || value is String else { return nil }
                if !manualHTTP {
                    if contentType.contains("plist") { throw XBSRequestError.cannotCreatePropertyListRequest }
                    if let text = value as? String {
                        if usesJSONSerializer { throw XBSRequestError.cannotCreateJSONRequest }
                        return .fields([XBSFormField(name: "", value: text)])
                    }
                }
            }
            if manualHTTP, let dictionary = value as? NSDictionary {
                // 手工创建器用顶层 key=value 串联参数，嵌套对象以 Foundation 原始描述传输。
                let fields = dictionary.allKeys.compactMap { key -> String? in
                    guard let name = key as? String, let field = dictionary[key] as? NSObject else { return nil }
                    return "\(name)=\(field)"
                }
                return .text(fields.joined(separator: "&"))
            }
            if isPOST, !manualHTTP, usesJSONSerializer {
                if JSONSerialization.isValidJSONObject(value),
                   let canonical = try? JSONSerialization.data(withJSONObject: value, options: .sortedKeys) {
                    // 已落盘的响应使用稳定的参数顺序作为缓存键，线上 JSON 保持系统序列化器的顺序。
                    canonicalJSONCachePart = String(decoding: canonical, as: UTF8.self)
                }
                return XBSHTTPParams(jsonBody: value)
            }
            return XBSHTTPParams(value: value)
        }
        let tryCount = XBSValue.int(layers.value("tryCount")) ?? 1
        let cacheTime = XBSValue.double(layers.value("cacheTime"))
            ?? defaultCacheTime(for: config.actionID, sourceType: source.sourceType)
        let cacheKeySource = layers.value("cacheKey").flatMap(XBSValue.string).flatMap { $0.isEmpty ? nil : $0 }
            ?? url + (canonicalJSONCachePart ?? params?.unescapedString ?? "")

        return .fetch(XBSRequest(
            url: url,
            isPOST: isPOST,
            httpParams: params,
            headers: headers,
            requestParamsEncode: XBSValue.encoding(layers.value("requestParamsEncode")),
            responseEncode: XBSValue.encoding(layers.value("responseEncode")),
            responseFormatType: layers.value("responseFormatType").flatMap(XBSValue.string).flatMap { $0.isEmpty ? nil : $0 },
            responseDecryptType: layers.value("responseDecryptType").flatMap(XBSValue.string).flatMap { $0.isEmpty ? nil : $0 },
            forbidCookie: XBSValue.bool(layers.value("forbidCookie")),
            requestDelay: max(XBSValue.double(layers.value("requestDelay")) ?? 0, 0),
            tryCount: min(max(tryCount, 1), 5),
            cacheTime: max(cacheTime, 0),
            cacheKey: XBSDigest.md5(cacheKeySource),
            cachePolicy: XBSCachePolicy(rawValue: XBSValue.int(layers.value("cachePolicy")) ?? 0) ?? .normal,
            sendsRawBody: manualHTTP,
            webView: webView,
            acceptsHTTPErrorResponses: [1, 2].contains(XBSValue.int(layers.value("requestChannel")) ?? 0)
        ))
    }
}

/// 四层配置的查找顺序。
private struct XBSRequestLayers {
    let requestInfo: [String: Any]?
    let config: XBSActionConfig
    let source: XBSSource

    init(info: XBSRequestInfo, config: XBSActionConfig, source: XBSSource) {
        if case .dictionary(let dict) = info { requestInfo = dict } else { requestInfo = nil }
        self.config = config
        self.source = source
    }

    func value(_ key: String) -> Any? {
        if let value = requestInfo?[key], !(value is NSNull) { return value }
        if let value = config.setting(key) { return value.foundationValue }
        if let value = source.raw[key], value != .null { return value.foundationValue }
        return nil
    }

    /// 有 `webView` 这个键就走 WebView，值是什么都一样：`LPNetWork` 只判断键在不在，
    /// 书源里大量写 `'webView': ''`，也有 `webView: retryCount > 0` 这种算出 false 的，照样走 WebView。
    /// 只配 `sourceRegex` 不配 `webView` 的仍是普通请求。
    func webViewOptions() -> XBSWebViewOptions? {
        let present = requestInfo?["webView"] != nil || config.raw["webView"] != nil || config.moreKeys["webView"] != nil
            || source.raw["webView"] != nil
        guard present else { return nil }
        var sourceRegex = value("sourceRegex") as? String
        if let pattern = sourceRegex, pattern.count >= 2, pattern.hasPrefix("/"), pattern.hasSuffix("/") {
            sourceRegex = String(pattern.dropFirst().dropLast())
        }
        if sourceRegex?.isEmpty == true { sourceRegex = nil }
        let delay: TimeInterval
        switch value("webViewJsDelay") {
        case let number as NSNumber: delay = number.doubleValue
        case let text as String: delay = (text as NSString).doubleValue
        default: delay = sourceRegex == nil ? 1 : 3
        }
        return XBSWebViewOptions(
            script: (value("webViewJs") as? String).flatMap { $0.isEmpty ? nil : $0 },
            scriptDelay: max(delay, 0),
            sourceRegex: sourceRegex,
            sniff: sourceRegex != nil || XBSValue.bool(value("webViewSniff")),
            skipURLs: Self.urlList(value("webViewSkipUrls")),
            skipURLsUnless: Self.urlList(value("webViewSkipUrlsUnless")),
            contentRules: Self.contentRules(value("webViewContentRules"))
        )
    }

    /// 数组取其中的字符串；字符串按 `\n` 切开。不去空白（原版用 `rangeOfString:` 原样比较），空项永远不命中，直接丢掉。
    private static func urlList(_ value: Any?) -> [String] {
        let items: [String]
        switch value {
        case let array as [Any]: items = array.compactMap { $0 as? String }
        case let text as String: items = text.components(separatedBy: "\n")
        default: items = []
        }
        return items.filter { !$0.isEmpty }
    }

    private static func contentRules(_ value: Any?) -> String? {
        switch value {
        case nil:
            return XBSWebViewOptions.defaultContentRules
        case let text as String:
            return text.isEmpty ? nil : text
        case let object? where JSONSerialization.isValidJSONObject(object):
            return (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) }
        default:
            return XBSWebViewOptions.defaultContentRules
        }
    }
}

extension XBSHTTPParams {
    /// 字典按字段；字符串（哪怕长得像 JSON）原样。
    init?(value: Any) {
        switch value {
        case let dict as [String: Any]:
            self = .fields(XBSFormEncoding.flatten(dict))
        case let text as String:
            guard !text.isEmpty else { return nil }
            self = .text(text)
        case is NSNull:
            return nil
        default:
            self = .text(XBSRuleEvaluator.stringValue(value))
        }
    }

    /// JSON 请求体：字典、数组保留嵌套结构；字符串原样。
    init?(jsonBody value: Any) {
        guard value is [String: Any] || value is [Any] else {
            self.init(value: value)
            return
        }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value),
              let text = String(data: data, encoding: .utf8) else { return nil }
        self = .text(text)
    }

    /// 原始字符串或未转义的字段列表，用于手工请求体及缓存键。
    var unescapedString: String {
        switch self {
        case .text(let text): return text
        case .fields(let fields): return fields.map { "\($0.name)=\($0.value)" }.joined(separator: "&")
        }
    }
}

/// `getFullUrlByHost:url:`（`0x1000f15f0`）。请求地址与封面地址都走这里。
enum XBSURLResolver {
    static func fullURL(host: String, url: String) -> String {
        var host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasSuffix("/") { host.removeLast() }
        if url.lowercased().hasPrefix("http") { return url }
        if url.hasPrefix("://") {
            let scheme = host.range(of: "://").map { String(host[..<$0.lowerBound]) } ?? "http"
            return scheme + url
        }
        if url.hasPrefix("//") {
            return (host.lowercased().hasPrefix("https") ? "https:" : "http:") + url
        }
        return url.hasPrefix("/") ? host + url : host + "/" + url
    }
}

/// 百分号编码。
enum XBSPercentEncoding {
    /// `CFURLCreateStringByAddingPercentEscapes` 加上这组「合法但要转义」的字符后，只剩 ASCII 字母数字与 `-._~` 原样保留。
    private static let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)

    /// `%@keyWord` / `%@filter`（§5.2.4）：配了 `requestParamsEncode` 就按该字符集逐字节转义，
    /// 没配用 `getUrlEncode:`（UTF-8、`URLQueryAllowedCharacterSet`，`&`、`=` 等不转义）。
    static func placeholder(_ string: String, encoding: UInt) -> String {
        guard encoding != 0 else { return string.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? string }
        return escape(string, encoding: encoding) ?? string
    }

    /// 按字符集取字节后转义；该字符集表示不了这个字符串时返回 nil（原版 CF 函数此时也返回 nil）。
    static func escape(_ string: String, encoding: UInt) -> String? {
        guard let data = string.data(using: XBSTextDecoder.stringEncoding(encoding)) else { return nil }
        var result = ""
        result.reserveCapacity(data.count * 3)
        for byte in data {
            if unreserved.contains(byte) {
                result.append(Character(Unicode.Scalar(byte)))
            } else {
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }
}

/// AFNetworking 的表单编码：键排序，嵌套字典展开成 `a[b]`，数组成 `a[]`。
enum XBSFormEncoding {
    /// AFNetworking 不转义的字符：`URLQueryAllowed` 去掉 `:#[]@!$&'()*+,;=`。
    private static let allowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: ":#[]@!$&'()*+,;=")
        return set
    }()

    /// `AFQueryStringPairsFromKeyAndValue`：每层字典按键排序，数组保持原序。
    static func flatten(_ dict: [String: Any]) -> [XBSFormField] {
        var result: [XBSFormField] = []
        func visit(_ key: String, _ value: Any) {
            switch value {
            case let nested as [String: Any]:
                for (subKey, subValue) in nested.sorted(by: { $0.key < $1.key }) { visit("\(key)[\(subKey)]", subValue) }
            case let array as [Any]:
                for item in array { visit(key + "[]", item) }
            case is NSNull:
                result.append(XBSFormField(name: key, value: ""))
            default:
                result.append(XBSFormField(name: key, value: XBSRuleEvaluator.stringValue(value)))
            }
        }
        for (key, value) in dict.sorted(by: { $0.key < $1.key }) { visit(key, value) }
        return result
    }

    /// `a=1&b=2`。配了 `requestParamsEncode` 就按该字符集编码键和值（GBK 站点靠它收中文关键词）。
    static func query(_ fields: [XBSFormField], encoding: UInt) -> String {
        func encode(_ text: String) -> String {
            if encoding != 0, let escaped = XBSPercentEncoding.escape(text, encoding: encoding) { return escaped }
            return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
        }
        return fields.map { "\(encode($0.name))=\(encode($0.value))" }.joined(separator: "&")
    }
}

enum XBSDigest {
    static func md5(_ text: String) -> String {
        md5(Data(text.utf8))
    }

    static func md5(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// 配置值可能来自 JSON（`SourceScalar`）也可能来自脚本（JavaScriptCore 转出来的 Foundation 对象），统一在这里取。
enum XBSValue {
    static func string(_ value: Any) -> String? {
        switch value {
        case let text as String: return text
        case let number as NSNumber: return number.stringValue
        case is NSNull: return nil
        default: return nil
        }
    }

    /// 只返回有限值：书源里的 `1e400`、`"nan"` 一旦流到 `Int(_:)` / `UInt64(_:)` 就是进程崩溃。
    static func double(_ value: Any?) -> Double? {
        let number: Double?
        switch value {
        case let value as NSNumber: number = value.doubleValue
        case let text as String: number = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        default: number = nil
        }
        return number.flatMap { $0.isFinite ? $0 : nil }
    }

    /// 截断取整；超出 `Int` 范围按 nil 处理，不崩溃。
    static func int(_ value: Any?) -> Int? {
        guard let number = double(value)?.rounded(.towardZero),
              number >= -9.0e18, number <= 9.0e18 else { return nil }
        return Int(number)
    }

    /// `-[NSString boolValue]`：跳过前导空白和正负号、前导 0，首字符是 Y/y/T/t 或 1–9 为真。
    static func bool(_ value: Any?) -> Bool {
        switch value {
        case let number as NSNumber:
            return number.boolValue
        case let text as String:
            var scalars = Substring(text).drop { $0 == " " || $0 == "\t" || $0 == "\n" }
            if scalars.first == "+" || scalars.first == "-" { scalars = scalars.dropFirst() }
            scalars = scalars.drop { $0 == "0" }
            guard let first = scalars.first else { return false }
            return "YyTt123456789".contains(first)
        default:
            return false
        }
    }

    /// `NSStringEncoding` 数值，字符串或数字皆可。
    static func encoding(_ value: Any?) -> UInt {
        guard let number = double(value), number > 0, number < Double(UInt32.max) else { return 0 }
        return UInt(number)
    }

    /// 字典，或可解析为字典的 JSON 字符串。
    static func headers(_ value: Any) -> [String: String] {
        switch value {
        case let dict as [String: Any]:
            return dict.compactMapValues { $0 is NSNull ? nil : XBSRuleEvaluator.stringValue($0) }
        case let text as String:
            guard let data = text.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
            return headers(dict)
        default:
            return [:]
        }
    }

    /// 数组，或按 `\n` 切分的字符串；空项丢掉。
    static func lines(_ value: Any?) -> [String] {
        let items: [String]
        switch value {
        case let array as [Any]: items = array.compactMap(string)
        case let text as String: items = text.components(separatedBy: "\n")
        default: items = []
        }
        return items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}

extension SourceScalar {
    /// 交给脚本、与脚本返回值合并时用的 Foundation 形态。
    var foundationValue: Any {
        switch self {
        case .string(let value): return value
        case .int(let value): return NSNumber(value: value)
        case .double(let value): return NSNumber(value: value)
        case .bool(let value): return NSNumber(value: value)
        case .array(let values): return values.map(\.foundationValue)
        case .object(let dict): return dict.mapValues(\.foundationValue)
        case .null: return NSNull()
        }
    }
}
