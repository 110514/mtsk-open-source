//
//  XBSRuleEvaluator.swift
//  mtsk
//
//  `-[DomModelParser valueForNode:withRule:...]` 与 `valueForKey:withNode:...`（白皮书 §8.2.3、§8.3、§8.4）。
//
//  节点可能是：`XBSHTMLDocument` / `XBSHTMLElement`（HTML），字典 / 数组 / 字符串（JSON 或文本）。
//  三种指令的语义不同，这是香色与 Legado 最大的分歧之一：
//  - `@path`：短路「或」。只在还没有结果时执行，前一个取到了值，后面的备选全部跳过；
//  - `@replace`：管道。只在已有结果时执行，加工上一步的结果；
//  - `@js`：终点管道。无条件执行。
//

import Foundation

struct XBSRuleErrorSample: Sendable, Equatable {
    let ruleKey: String
    let message: String
}

/// 单次 XBS 动作内的解析诊断采集器：记录列表规则命中节点数及首个字段级 JS 异常样本。
final class XBSParseDiagnosticsRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var rawListNodesCount = 0
    private var seenErrorKeys: Set<String> = []
    private var firstErrorSample: XBSRuleErrorSample?

    func recordListNodes(_ count: Int) {
        guard count > 0 else { return }
        lock.lock()
        rawListNodesCount += count
        lock.unlock()
    }

    func recordFieldError(ruleKey: String, message: String) {
        let cleaned = message
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard seenErrorKeys.insert(ruleKey).inserted else { return }
        if firstErrorSample == nil {
            firstErrorSample = XBSRuleErrorSample(ruleKey: ruleKey, message: String(cleaned.prefix(160)))
        }
    }

    var rawListNodes: Int {
        lock.lock()
        defer { lock.unlock() }
        return rawListNodesCount
    }

    var firstFieldError: XBSRuleErrorSample? {
        lock.lock()
        defer { lock.unlock() }
        return firstErrorSample
    }
}

/// 一次字段求值的上下文。`config` / `params` 原样交给脚本。
struct XBSRuleContext {
    let actionID: String
    let config: [String: Any]
    let params: [String: Any]
    /// 书源的 `removeHtmlRegex`；nil 用默认正则。
    let removeHtmlRegex: String?
    let js: XBSJSRunning?
    var diagnostics: XBSParseDiagnosticsRecorder? = nil
}

enum XBSRuleEvaluator {
    /// - Parameters:
    ///   - ruleKey: 字段名。`list` 取节点数组；`content` 在正文动作里走「raw + removeHtml」保留换行。
    ///   - removeHtml: 取 HTML 文本时是否去标签（`moreKeys.removeHtmlKeys` 里的字段为 false）。
    static func value(
        of rule: String,
        in node: Any,
        ruleKey: String,
        removeHtml: Bool,
        context: XBSRuleContext,
        preserveEmptyList: Bool = false
    ) throws -> Any? {
        let commands = XBSRuleDivider.divide(rule)
        guard !commands.isEmpty else { return nil }
        let isChapterContent = removeHtml && ruleKey == "content" && context.actionID == XBSActionID.chapterContent.rawValue

        var result: Any?
        for (index, command) in commands.enumerated() {
            // 空串、空数组等于没取到，让后面的备选 @path 有机会执行。
            if isEmpty(result) { result = nil }
            switch command {
            case .path(let path):
                guard result == nil else { continue }
                result = try valueForPath(path, in: node, ruleKey: ruleKey, removeHtml: removeHtml,
                                          isChapterContent: isChapterContent, context: context)
            case .replace(let expression):
                guard let current = result else { continue }
                result = replace(expression, current: stringValue(current))
            case .js(let body):
                guard let js = context.js else { continue }
                var arguments: [Any] = [context.config, context.params]
                if let current = result {
                    arguments.append(current)
                } else if index == 0 {
                    // 整条规则直接以 @js: 开头：第 3 个参数是当前节点。
                    arguments.append(node)
                }
                // 否则（前面的 @path 都没取到）不传第 3 个参数，脚本里 result 是 undefined，
                // 绝不能把整页 HTML 当成结果传进去。
                // 原版字段规则直接用 JSContext 求值，脚本抛错只得到 undefined，这个字段就是没取到；
                // 整个动作不因此失败（JSParser、requestInfo 走 `execute:…error:`，出错照常报）。
                do {
                    let effectiveBody = Self.repairingUnquotedChineseTabIdentifier(in: body)
                    result = try js.call(script: XBSJSFunction.source(for: effectiveBody), arguments: arguments)
                } catch let error as XBSJavaScriptError {
                    context.diagnostics?.recordFieldError(ruleKey: ruleKey, message: error.message)
                    result = nil
                }
            }
        }
        // 保留备选路径的原有优先级。只有段评需要区分实际空数组和规则没有命中。
        if preserveEmptyList, result is [Any] { return result }
        return isEmpty(result) ? nil : result
    }

    /// 晴天融合 XBS 书城 `detailUrl` 脚本遗漏了中文分类字面量引号（如 `encodeURIComponent(小说)` /
    /// `encodeURIComponent(听书)` / `encodeURIComponent(短剧)`），仅在该标识符未被脚本声明为变量时补回引号。
    static func repairingUnquotedChineseTabIdentifier(in body: String) -> String {
        guard body.contains("encodeURIComponent(") else { return body }
        var updated = body
        for tab in ["小说", "听书", "短剧", "漫画"] {
            guard updated.contains(tab) else { continue }
            let declared = updated.range(
                of: #"(?:(?:let|var|const|function)\b[^;\n]*\b"# + tab + #"\b|(?<![\w$])"# + tab + #"\s*=)"#,
                options: .regularExpression
            ) != nil
            guard !declared else { continue }
            let pattern = #"encodeURIComponent\(\s*"# + tab + #"\s*\)"#
            updated = updated.replacingOccurrences(
                of: pattern,
                with: "encodeURIComponent('\(tab)')",
                options: .regularExpression
            )
        }
        return updated
    }

    // MARK: - @path

    private static func valueForPath(
        _ path: String,
        in node: Any,
        ruleKey: String,
        removeHtml: Bool,
        isChapterContent: Bool,
        context: XBSRuleContext
    ) throws -> Any? {
        var node = node
        // 文本节点按规则长相懒转换：XPath 当 HTML 解析，其余尝试当 JSON（白皮书 §7.1）。
        if let text = node as? String {
            if path.isEmpty { return text }
            if path.hasPrefix("/") || path.hasPrefix("./") {
                guard let document = XBSHTMLDocument(html: text) else { return nil }
                node = document
            } else if let json = parseJSON(text) {
                node = json
            } else {
                return nil
            }
        }

        if node is XBSHTMLDocument || node is XBSHTMLElement {
            let elements: [XBSHTMLElement]
            if path.isEmpty {
                // 空路径直通当前节点；根文档取 `/` 的首元素。
                let element = (node as? XBSHTMLElement) ?? (node as? XBSHTMLDocument)?.rootElement
                elements = element.map { [$0] } ?? []
            } else if let document = node as? XBSHTMLDocument {
                elements = document.search(path)
            } else {
                elements = (node as! XBSHTMLElement).search(path)
            }
            guard !elements.isEmpty else { return nil }
            if ruleKey == "list" { return elements }
            let targetsRawText = isChapterContent && Self.explicitlyTargetsRawTextElement(path)
            let pieces = elements.compactMap { element -> String? in
                let piece: String
                if isChapterContent && !element.isAttribute && !(targetsRawText && element.isRawTextNode) {
                    // 正文：取原始 HTML 再去标签，<br> / <p> 才会变成换行；直接取 content 会挤成一团。
                    // `raw` 是 libxml2 序列化出来的，正文里的 `&` 一律写成 `&amp;`；去完标签还原，
                    // 否则嗅探到的媒体地址（`|` 规则直接交出整段文本）里的查询参数会被破坏。
                    // 仅当 XPath 显式指向 `<script>` / `<style>`（或其 `/text()`）时跳过 HTML 清洗，
                    // 避免 `xmlNodeDump` 产出的 `<![CDATA[...]]>` 被 `<[^>]*>` 清零，同时保留
                    // `//div//text()` / `//div/*` 屏蔽正文内嵌广告脚本的既有行为。
                    piece = XBSHTMLStripper.removeHtml(element.raw, regex: context.removeHtmlRegex)
                        .replacingOccurrences(of: "&amp;", with: "&")
                } else {
                    piece = removeHtml ? element.content : element.raw
                }
                return piece.isEmpty ? nil : piece
            }
            return pieces.joined(separator: "\n")
        }

        if path.isEmpty { return node }
        return XBSJSONPath.value(path, in: node)
    }

    /// 判断 XPath 是否显式选中 `<script>` / `<style>` 元素（或其 `/text()` 节点）。
    /// 剥离 `[...]` 谓词（尊重引号与嵌套括号）后再检查各 `|` 分支的最终节点名，
    /// 既避免谓词里的 `self::script` 或 URL `/` 误判，也不影响 `//div//text()` / `//div/*` 过滤内嵌脚本。
    static func explicitlyTargetsRawTextElement(_ path: String) -> Bool {
        var stripped = ""
        stripped.reserveCapacity(path.count)
        var quote: Character?
        var bracketDepth = 0
        for ch in path {
            if let activeQuote = quote {
                if ch == activeQuote { quote = nil }
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                continue
            }
            if ch == "[" {
                bracketDepth += 1
                continue
            }
            if ch == "]" {
                if bracketDepth > 0 { bracketDepth -= 1 }
                continue
            }
            if bracketDepth == 0 {
                stripped.append(ch)
            }
        }
        let parens = CharacterSet(charactersIn: "()")
        return stripped.split(separator: "|").contains { branch in
            var steps = branch.split(separator: "/")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.trimmingCharacters(in: parens).isEmpty }
            if let last = steps.last, last.hasPrefix("text()"),
               last.dropFirst(6).allSatisfy({ $0 == ")" }) {
                steps.removeLast()
            }
            guard let last = steps.last?.trimmingCharacters(in: parens), !last.isEmpty else { return false }
            let nodeName = last.split(separator: ":").last.map(String.init) ?? last
            return nodeName == "script" || nodeName == "style"
        }
    }

    // MARK: - @replace

    /// `替换内容@replace:正则`：把匹配正则的部分换成替换内容；`@replace:正则` 即替换内容为空，删除匹配。
    /// 表达式里的 `%@result` 先换成当前结果；不含 `@replace:` 的表达式（纯模板）直接作为新结果。
    static func replace(_ expression: String, current: String) -> String {
        let expanded = expression.replacingOccurrences(of: "%@result", with: current)
        guard let marker = expanded.range(of: "@replace:") else { return expanded }
        let replacement = String(expanded[..<marker.lowerBound])
        let pattern = String(expanded[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty,
              let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return current }
        return regex.stringByReplacingMatches(
            in: current, range: NSRange(current.startIndex..., in: current),
            withTemplate: NSRegularExpression.escapedTemplate(for: replacement)
        )
    }

    // MARK: - 工具

    /// `parseObjectToString:`：字符串原样，数字转文本，字典 / 数组转 JSON，HTML 节点取文本。
    static func stringValue(_ value: Any) -> String {
        switch value {
        case let text as String: return text
        case let number as NSNumber: return number.stringValue
        case let element as XBSHTMLElement: return element.content
        case let elements as [XBSHTMLElement]: return elements.map(\.content).joined(separator: "\n")
        case let data as Data: return XBSTextDecoder.decode(data) ?? ""
        default:
            if JSONSerialization.isValidJSONObject(value),
               let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
               let text = String(data: data, encoding: .utf8) {
                return text
            }
            return "\(value)"
        }
    }

    private static func isEmpty(_ value: Any?) -> Bool {
        switch value {
        case nil: return true
        case let text as String: return text.isEmpty
        case let array as [Any]: return array.isEmpty
        case is NSNull: return true
        default: return false
        }
    }

    private static func parseJSON(_ text: String) -> Any? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("["), let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }
}

/// 双轨 JSONPath（白皮书 §8.4）。
enum XBSJSONPath {
    /// - `$` 开头：标准 JSONPath（0-based），复用 Jayway 语义的 `JSONPathParser`；
    /// - 否则：香色的 `/` 路径。正数下标 1-based（`[1]` 是第一个），负数从末尾数，
    ///   `[0]` 或越界回退到第一个；对数组直接取字段名，则逐个元素取该字段。
    static func value(_ path: String, in node: Any) -> Any? {
        guard !path.isEmpty else { return node }
        if path.hasPrefix("$") { return JSONPathParser().read(at: path, in: node) }
        // `a/b| a/c`：和 XPath 的联合一样写，作者的意思是「哪个有取哪个」（语料里 B 站 base_url/baseUrl、长佩 desc）。
        // 只认每段都是普通路径的写法，模板、脚本表达式不动。
        let alternatives = path.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        if alternatives.count > 1,
           alternatives.allSatisfy({ !$0.isEmpty && !$0.contains("{") && !$0.contains("(") && !$0.contains(" ") }) {
            for alternative in alternatives {
                if let found = value(alternative, in: node), !((found as? String)?.isEmpty ?? false) { return found }
            }
            return nil
        }

        var current: Any? = node
        for segment in path.components(separatedBy: "/") where !segment.isEmpty {
            guard let value = current else { return nil }
            let parts = segment.components(separatedBy: "[")
            let key = parts[0]
            if !key.isEmpty {
                if let array = value as? [Any] {
                    let mapped = array.compactMap { ($0 as? [String: Any])?[key] }
                    current = mapped.isEmpty ? nil : mapped
                } else {
                    current = (value as? [String: Any])?[key]
                }
            }
            for indexPart in parts.dropFirst() {
                guard let array = current as? [Any], !array.isEmpty else { current = nil; break }
                let index = Int(indexPart.replacingOccurrences(of: "]", with: "").trimmingCharacters(in: .whitespaces)) ?? 0
                if index >= 1 {
                    current = index <= array.count ? array[index - 1] : array[0]
                } else if index < 0 {
                    let target = array.count + index
                    current = target >= 0 ? array[target] : array[0]
                } else {
                    current = array[0]
                }
            }
        }
        if current is NSNull { return nil }
        return current
    }
}
