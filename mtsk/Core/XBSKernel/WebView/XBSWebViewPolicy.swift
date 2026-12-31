//
//  XBSWebViewPolicy.swift
//  mtsk
//
//  `LPWebView` 里不依赖 WebKit 的那部分（白皮书第 6 章，细节以本地二进制为准，见计划 §9）：
//  网址放行与嗅探（`canLoadUrl:fromSniff:`）、POST 表单注入脚本、跳过名单折成的内容规则、执行结果转成响应字节。
//

import Foundation

/// 一次 WebView 请求要做的事，由 `XBSTransport` 从 `XBSRequest` 折算出来。
struct XBSWebViewRequest: Sendable, Equatable {
    /// GET 已拼好 `httpParams`；POST 是表单提交的目标。
    let url: String
    /// 非 nil 时先打开空白页，再用 `wkwebview_post` 提交这些字段。
    let postFields: [XBSFormField]?
    /// `accept-charset`：`requestParamsEncode` 没配或是 UTF-8（4）用 UTF-8，其余一律 GBK。
    let postCharset: String
    let headers: [String: String]
    let options: XBSWebViewOptions
    let forbidCookie: Bool
    let cookieOwnerKey: String?
}

/// 由 `XBSWebViewLoader` 实现；测试里换成桩。
protocol XBSWebViewLoading: Sendable {
    @MainActor func load(_ request: XBSWebViewRequest) async throws -> XBSWebViewResponse
}

struct XBSWebViewResponse: Sendable, Equatable {
    let data: Data
    let finalURL: String
    /// 首页触发 `didFailProvisionalNavigation` 后的 1 秒兜底结果：保留香色原版降级语义，
    /// 但传输层不得将可能为空壳的兜底页面写入长效磁盘缓存。
    var isProvisionalFailureFallback = false
}

enum XBSWebViewError: Error, Equatable, LocalizedError {
    /// 配了 `sourceRegex`，页面加载完（或 60 秒到）仍没有命中的网址。
    case sniffMissed
    /// `webViewJs` 的结果是 undefined，或执行出错。
    case noResult

    var errorDescription: String? {
        switch self {
        case .sniffMissed: return "WebView 没有嗅探到匹配 sourceRegex 的资源"
        case .noResult: return "WebView 脚本没有返回结果"
        }
    }
}

/// 一次请求从开始到交出结果的等待上限：到点不报超时，而是照常收尾（执行 `webViewJs`，或判嗅探未命中）。
enum XBSWebViewTiming {
    static let overall: TimeInterval = 60
    /// 首页加载失败（`didFailProvisionalNavigation`）后，隔这么久再收尾。
    static let afterProvisionalFailure: TimeInterval = 1
    /// 普通页（非嗅探）主文档 `DOMContentLoaded` 后的宽限秒数：第三方慢子资源拖住 `didFinish` 时，
    /// 宽限到期即按 `scriptDelay` 正常收尾，避免干等 60 秒总超时。
    static let afterDOMContentLoaded: TimeInterval = 3

    /// 普通页主文档就绪后的收尾等待：宽限 + 书源声明的 `scriptDelay`。
    static func domReadyFallbackDelay(scriptDelay: TimeInterval) -> TimeInterval {
        afterDOMContentLoaded + max(scriptDelay.isFinite ? scriptDelay : 0, 0)
    }
}

enum XBSWebViewURLDecision: Equatable {
    case allow
    case block
    /// 命中 `sourceRegex`：这个网址本身就是响应，页面不用再加载。
    case matched
}

/// `canLoadUrl:fromSniff:`。首页导航、子框架导航，以及嗅探池里的子资源都走这里。
struct XBSWebViewURLPolicy {
    let skipURLs: [String]
    let skipURLsUnless: [String]
    let sourceRegex: NSRegularExpression?

    init(options: XBSWebViewOptions) {
        skipURLs = options.skipURLs
        skipURLsUnless = options.skipURLsUnless
        sourceRegex = options.sourceRegex.flatMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    }

    /// 两份名单不叠加：有 `skipURLs` 时 `skipURLsUnless` 不起作用；只有白名单时，白名单放行的网址直接放行，不再嗅探。
    func decide(_ url: String) -> XBSWebViewURLDecision {
        guard !url.isEmpty else { return .block }
        if !skipURLs.isEmpty {
            if skipURLs.contains(where: { url.contains($0) }) { return .block }
        } else if !skipURLsUnless.isEmpty {
            return skipURLsUnless.contains(where: { url.contains($0) }) ? .allow : .block
        }
        if let sourceRegex, sourceRegex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil {
            return .matched
        }
        return .allow
    }
}

enum XBSWebViewScripts {
    /// `LPWebView` 内置的 `wkwebview_post`，原样照抄。
    static let postFunction = #"function wkwebview_post(path, charset, params) {var method = "POST";var form = document.createElement("form");form.setAttribute("method", method);form.setAttribute("action", path);form.setAttribute("accept-charset", charset);for(var key in params){    if (params.hasOwnProperty(key)) {        var hiddenFild = document.createElement("input");        hiddenFild.setAttribute("type", "hidden");        hiddenFild.setAttribute("name", key);        hiddenFild.setAttribute("value", params[key]);    }    form.appendChild(hiddenFild);}document.body.appendChild(form);form.submit();}"#

    /// `%@wkwebview_post("%@", "%@", %@)`。字段按名字合成一个对象，同名的后者覆盖前者（与 JS 对象字面量一致）。
    static func post(url: String, charset: String, fields: [XBSFormField]) -> String {
        var params: [String: String] = [:]
        for field in fields { params[field.name] = field.value }
        let json = (try? JSONSerialization.data(withJSONObject: params, options: [.sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return postFunction + "wkwebview_post(\(literal(url)), \(literal(charset)), \(json))"
    }

    /// 嗅探池用：把页面发起的子资源网址报回原生。原版在 WebKit 底层拦截 http/https，系统接口不允许，
    /// 这里在页面里补齐几条常见路径：资源计时、XHR、fetch，以及媒体元素和 iframe 的 `src`。
    static func resourceReporter(handler: String) -> String {
        #"""
        (function() {
          if (window.__xbsResourceReporter) return;
          window.__xbsResourceReporter = true;
          function report(url) {
            if (!url) return;
            try { url = new URL(String(url), document.baseURI).href; } catch (_) { url = String(url); }
            try { window.webkit.messageHandlers[\#(literal(handler))].postMessage(url); } catch (_) {}
          }
          try {
            new PerformanceObserver(function(list) {
              list.getEntries().forEach(function(entry) { report(entry.name); });
            }).observe({ type: 'resource', buffered: true });
          } catch (_) {}
          try {
            var open = XMLHttpRequest.prototype.open;
            XMLHttpRequest.prototype.open = function(method, url) { report(url); return open.apply(this, arguments); };
          } catch (_) {}
          try {
            var nativeFetch = window.fetch;
            if (nativeFetch) {
              window.fetch = function(input) {
                report(typeof input === 'string' ? input : input && input.url);
                return nativeFetch.apply(this, arguments);
              };
            }
          } catch (_) {}
          function hookSrc(proto) {
            try {
              var desc = Object.getOwnPropertyDescriptor(proto, 'src');
              if (!desc || !desc.set) return;
              Object.defineProperty(proto, 'src', {
                configurable: true, enumerable: desc.enumerable, get: desc.get,
                set: function(value) { report(value); return desc.set.call(this, value); }
              });
            } catch (_) {}
          }
          if (window.HTMLMediaElement) hookSrc(HTMLMediaElement.prototype);
          if (window.HTMLSourceElement) hookSrc(HTMLSourceElement.prototype);
          if (window.HTMLIFrameElement) hookSrc(HTMLIFrameElement.prototype);
          try {
            var setAttribute = Element.prototype.setAttribute;
            Element.prototype.setAttribute = function(name, value) {
              if (String(name).toLowerCase() === 'src') report(value);
              return setAttribute.apply(this, arguments);
            };
          } catch (_) {}
          function scan() {
            try {
              document.querySelectorAll('video,audio,source,iframe,embed').forEach(function(node) {
                report(node.currentSrc || node.src || node.getAttribute('src'));
              });
            } catch (_) {}
          }
          document.addEventListener('DOMContentLoaded', scan);
          setInterval(scan, 500);
        })();
        """#
    }

    /// 普通页（非嗅探）在主文档解析完毕（`WKUserScriptInjectionTime.atDocumentEnd`）时回传一次就绪信号。
    static func domReadyReporter(handler: String) -> String {
        "try{window.webkit.messageHandlers[\(literal(handler))].postMessage(1);}catch(_){}"
    }

    private static func literal(_ text: String) -> String {
        (try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes]))
            .map { String(String(decoding: $0, as: UTF8.self).dropFirst().dropLast()) } ?? "\"\""
    }
}

enum XBSWebViewContentRules {
    /// 组装一次 WebView 请求需要装载的全部 `WKContentRuleList` JSON：
    /// - 书源显式/默认 `contentRules` 照常装载；
    /// - 黑名单 `skipURLs` 在普通页与嗅探页都拦截子资源，避免慢/被墙的广告统计脚本拖死 `didFinish`；
    /// - 白名单 `skipURLsUnless` 仅在嗅探模式生效，避免误拦普通页面自身脚本或文档。
    static func compiledRules(for options: XBSWebViewOptions) -> [String] {
        var rules: [String] = []
        if let contentRules = options.contentRules { rules.append(contentRules) }
        if let skip = skipRules(
            skipURLs: options.skipURLs,
            skipURLsUnless: options.sniff ? options.skipURLsUnless : []
        ) {
            rules.append(skip)
        }
        return rules
    }

    /// 把跳过名单折成内容规则交给 WebKit 拦截子资源。
    /// 规则的 `url-filter` 只认 ASCII，非 ASCII 的项（网址里本来就是百分号编码，原版也匹配不到）不进规则。
    static func skipRules(skipURLs: [String], skipURLsUnless: [String]) -> String? {
        func filter(_ item: String) -> [String: Any]? {
            guard item.allSatisfy(\.isASCII) else { return nil }
            return ["url-filter": escape(item), "url-filter-is-case-sensitive": true]
        }
        var rules: [[String: Any]] = []
        if !skipURLs.isEmpty {
            rules = skipURLs.compactMap(filter).map { ["trigger": $0, "action": ["type": "block"]] }
        } else if !skipURLsUnless.isEmpty {
            rules = [["trigger": ["url-filter": ".*"], "action": ["type": "block"]]]
                + skipURLsUnless.compactMap(filter).map { ["trigger": $0, "action": ["type": "ignore-previous-rules"]] }
        }
        guard !rules.isEmpty, let data = try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func escape(_ text: String) -> String {
        var result = ""
        for character in text {
            if "\\.*+?^$[](){}|".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }
}

enum XBSWebViewResult {
    /// `onCallBack:`：字符串按 UTF-8，数组和字典序列化成 JSON，其余取 `description`（JS 的 null 是 `<null>`）。
    /// undefined 在 WebKit 里是 nil，原版拿到空数据算失败。
    static func data(from value: Any?) throws -> Data {
        switch value {
        case nil:
            throw XBSWebViewError.noResult
        case let text as String:
            return Data(text.utf8)
        case let data as Data:
            return data
        case let object? where (object is [Any] || object is [String: Any]) && JSONSerialization.isValidJSONObject(object):
            return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        case let object?:
            return Data(String(describing: object as AnyObject).utf8)
        }
    }
}
