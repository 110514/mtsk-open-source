//
//  XBSResponseParser.swift
//  mtsk
//
//  `-[DomModelParser getResponseInfoForResponse:config:userInfo:error:]`（白皮书 §8.1）：
//  1. `moreKeys.removeHtmlKeys` 是「保留 HTML」的字段名单（名字起反了，§11.3 第 10 条）；
//  2. 配了常规字段、`list` 或 `content`，就走 parse1：
//     - 有 `list`：对根节点取列表（不去 HTML），跳过 `skipCount` 个，逐项提取 23 个常规字段；列表规则取到字典就直接用它；
//     - 没有 `list`：对根节点提取 23 个常规字段和 `content`；
//     - `pageSize`：非目录、正文动作单页不足 `pageSize` 条，记 `more = NO`；其余动作 `maxPage` 缺省为 1；
//     - `nextPageUrl`：对根节点求值，非空就记下并标记 `autoRequestMore`；
//  3. 配了 `JSParser` 就交给它，入参是 parse1 的结果，没有字段规则时是原始响应。
//
//  去 HTML：字段提取时按名单决定（§8.3：`removeHtml` 为真取 `content`，否则取 `raw`）。
//  §11.3 第 9 条说 parse1 一律不去、留给 JSParser，与 §8 的二进制描述不一致，按 §8（见计划文档第 9 节）。
//  字符串字段（JSON 里带标签的值）的清洗在翻页合并之后做，见 `XBSActionFormatter`。
//

import Foundation

enum XBSResponseParser {
    static func parse(_ response: Any, config: XBSActionConfig, context: XBSRuleContext) throws -> Any? {
        if config.usesLegacyJavaScript {
            // processReceiveData: 将格式化后的响应传给回调。缺任一字段时直接校验这个响应。
            var result: Any? = response
            if config.raw["responseFunction"] != nil, config.raw["responseJavascript"] != nil {
                guard let js = context.js else { throw XBSRequestError.scriptUnavailable }
                result = try js.call(
                    script: config.rule("responseJavascript") ?? "",
                    arguments: [context.config, context.params, response],
                    legacyFunction: config.rule("responseFunction") ?? ""
                )
            }
            return try checkedLegacyResponse(result)
        }
        let keptHTML = keptHTMLKeys(config)
        var parsed: Any? = response
        if hasFieldRules(config) {
            parsed = try parse1(response, config: config, keptHTML: keptHTML, context: context)
        }
        // parse1 没取到（列表规则既不是字典也不是非空数组），JSParser 拿到的是原始响应：
        // `list: '|'` 的源靠它在脚本里自己解析整段文本（CoolDogMusicTest 这类）。
        guard var script = config.jsParser?.trimmingCharacters(in: .whitespacesAndNewlines), !script.isEmpty else {
            return parsed
        }
        if script.hasPrefix("@js:") { script.removeFirst(4) }
        guard let js = context.js else { throw XBSRequestError.scriptUnavailable }
        return try js.call(
            script: XBSJSFunction.source(for: script),
            arguments: [context.config, context.params, parsed ?? response]
        )
    }

    /// `moreKeys.removeHtmlKeys`：数组，或按换行分隔的字符串。
    static func keptHTMLKeys(_ config: XBSActionConfig) -> Set<String> {
        Set(XBSValue.lines(config.moreKeys["removeHtmlKeys"]?.foundationValue))
    }

    /// LPNetWork2 checkParserResponse: 在交给分页合并前拒绝空值或失败标记。
    private static func checkedLegacyResponse(_ value: Any?) throws -> Any {
        switch value {
        case let dict as [String: Any] where !dict.isEmpty:
            if let error = dict["error"] {
                throw XBSActionError.invalidResponse(XBSRuleEvaluator.stringValue(error))
            }
            if let success = dict["success"], !XBSValue.bool(success) { break }
            return dict
        case let text as String where !text.isEmpty: return text
        case let items as [Any] where !items.isEmpty: return items
        case let data as Data where !data.isEmpty: return data
        default: break
        }
        throw XBSActionError.invalidResponse("无内容3")
    }

    static func hasFieldRules(_ config: XBSActionConfig) -> Bool {
        config.rule("list") != nil || config.rule("content") != nil
            || XBSRuleKeys.normal.contains { config.rule($0) != nil }
    }

    private static func parse1(
        _ response: Any,
        config: XBSActionConfig,
        keptHTML: Set<String>,
        context: XBSRuleContext
    ) throws -> [String: Any]? {
        var result: [String: Any]
        if let listRule = config.rule("list") {
            switch try XBSRuleEvaluator.value(of: listRule, in: response, ruleKey: "list", removeHtml: false,
                                              context: context, preserveEmptyList: config.isParagraphList) {
            case let dict as [String: Any]:
                if let list = dict["list"] as? [Any] {
                    context.diagnostics?.recordListNodes(list.count)
                }
                result = dict
            case let array as [Any] where !array.isEmpty || config.isParagraphList:
                // `parse2:`（0x1000ca854）只在 skipCount 小于条数时才跳过；不小于就整表保留，不是清空。
                let skipCount = XBSValue.int(config.moreKeys["skipCount"]?.foundationValue) ?? 0
                let skip = skipCount > 0 && skipCount < array.count ? skipCount : 0
                let kept = array.dropFirst(skip)
                context.diagnostics?.recordListNodes(kept.count)
                // `parseNormalNode:` 一个字段都没取到时返回空，`parse2:` 不把它放进列表（表格里的空格子、装饰行就这样被跳过）。
                result = ["list": try kept.compactMap { node -> [String: Any]? in
                    let item = try fields(of: node, config: config, keptHTML: keptHTML, includeContent: config.isParagraphList, context: context)
                    return item.isEmpty ? nil : item
                }]
            default:
                // `parse2:` 失败：只剩可选的 `success` 规则能判成功，否则 parse1 没有结果。
                guard let rule = config.rule("success"),
                      try XBSRuleEvaluator.value(of: rule, in: response, ruleKey: "success",
                                                 removeHtml: !keptHTML.contains("success"), context: context) != nil else {
                    return nil
                }
                return ["success": true]
            }
        } else {
            result = try fields(of: response, config: config, keptHTML: keptHTML, includeContent: true, context: context)
        }
        // 列表规则自己给出的 `success`（如 false）保留，交给流水线按 `checkParserResponse` 判失败。
        if result["success"] == nil { result["success"] = true }

        // 以二进制为准（白皮书写的是不足一页记 maxPage = 1，见计划 §9）：
        // - 配了 `pageSize` 的列表动作：单页不足 `pageSize` 条记 `more = NO`；
        // - 目录、正文和没配 `pageSize` 的动作：`maxPage` 取 `moreKeys.maxPage`，没配就是 1。
        //   所以没配 `maxPage` 的正文、目录不会顺着 `nextPageUrl` 往下翻（不少源的「下一页」其实指向下一章）。
        if config.actionID != .chapterList, config.actionID != .chapterContent,
           let pageSize = config.moreKeys["pageSize"]?.foundationValue {
            if let list = result["list"] as? [Any], list.count < (XBSValue.int(pageSize) ?? 0) {
                result["more"] = false
            }
        } else {
            result["maxPage"] = config.moreKeys["maxPage"]?.foundationValue ?? 1
        }

        if let rule = config.rule("nextPageUrl"),
           let value = try XBSRuleEvaluator.value(of: rule, in: response, ruleKey: "nextPageUrl", removeHtml: false, context: context) {
            var next = XBSRuleEvaluator.stringValue(value).trimmingCharacters(in: .whitespacesAndNewlines)
            // 取到多个值（换行分隔）只用第一个；`@js:` 规则自己负责返回值。
            if next.contains("\n"), !rule.contains("@js:") {
                next = next.components(separatedBy: "\n").first ?? next
            }
            if !next.isEmpty {
                result["nextPageUrl"] = next
                result["autoRequestMore"] = true
            }
        }

        // 目录另把顶层的 `updateTime` 对根节点求一次（去 HTML，非字符串取 description）：
        // 白皮书没写，二进制 `parse1:` 有；分组目录的 JSParser 靠 `result.updateTime` 拿各组名（奈落影院这类）。
        if config.actionID == .chapterList, let rule = config.rule("updateTime"),
           let value = try XBSRuleEvaluator.value(of: rule, in: response, ruleKey: "updateTime", removeHtml: true, context: context) {
            result["updateTime"] = value as? String ?? String(describing: value as AnyObject)
        }
        return result
    }

    /// `parseNormalNode:`：只认 23 个常规字段（自定义键不求值，§8.1.1），无列表时再加 `content`。
    private static func fields(
        of node: Any,
        config: XBSActionConfig,
        keptHTML: Set<String>,
        includeContent: Bool,
        context: XBSRuleContext
    ) throws -> [String: Any] {
        var item: [String: Any] = [:]
        let keys = includeContent ? XBSRuleKeys.normal + ["content"] : XBSRuleKeys.normal
        for key in keys {
            guard let rule = config.rule(key) else { continue }
            if let value = try XBSRuleEvaluator.value(of: rule, in: node, ruleKey: key,
                                                      removeHtml: !keptHTML.contains(key), context: context) {
                item[key] = value
            }
        }
        return item
    }
}
