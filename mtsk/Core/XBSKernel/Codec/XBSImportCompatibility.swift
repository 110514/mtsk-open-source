//
//  XBSImportCompatibility.swift
//  mtsk
//
//  现有导入链路（`BookSource` 的解码 + `SourceValidator`）对香色书源比 StandarReader 严格，
//  下面这些在官方 App 里能导入的书源会被整条拒绝：
//    1. 没有 `weight`（官方缺省补 1）；
//    2. `weight <= 0`（官方归一为 1；校验器要求 1...9999）；
//    3. 缺 searchBook / bookDetail / chapterList / chapterContent 任意一个（官方所有动作都按需配置）；
//    4. 动作字典里没写 `actionID`（官方按键名确定动作）；
//    5. 没有 searchBook 时不被认作单个书源（只发现、只书单的书源）。
//
//  补过的字典同时用于解码校验和存库：仓库每次读取都按 raw_json 重新解码 `BookSource`，
//  解码失败的行会被静默丢弃，所以库里必须存补全后的字典。
//  已经能导入的书源补前补后完全一样，所以这里只放行原来被拒的书源，不改变任何现有书源的行为。
//

import Foundation

enum XBSImportCompatibility {
    static let supportedKernelVersion = "2.56.1"
    /// 当前 `BookSource` 解码要求必须存在的 4 个动作。
    static let requiredActions: [XBSActionID] = [.searchBook, .bookDetail, .chapterList, .chapterContent]

    /// 原生香色书源字典：`sourceName`、`sourceUrl` 是字符串，至少有一个香色动作，且不是 Legado 书源。
    static func isXBSSourceObject(_ object: [String: Any]) -> Bool {
        guard object["sourceName"] is String, object["sourceUrl"] is String,
              !LegadoSourceAdapter.isLegadoSourceObject(object) else { return false }
        return XBSActionID.allCases.contains { $0 != .paraCount && object[$0.rawValue] != nil }
    }

    /// 交给 `LegadoSourceAdapter.decodeBookSource` 前的副本：只补官方缺省、不改已有的值。
    /// 不是香色书源时原样返回。
    static func decodableCopy(of object: [String: Any]) -> [String: Any] {
        guard isXBSSourceObject(object) else { return object }
        var copy = object
        if weightValue(object["weight"]).map({ $0 <= 0 }) ?? true {
            copy["weight"] = "1"
        }
        for action in requiredActions {
            var config = object[action.rawValue] as? [String: Any] ?? [:]
            if (config["actionID"] as? String)?.isEmpty ?? true {
                config["actionID"] = action.rawValue
            }
            copy[action.rawValue] = config
        }
        // 香色模型用 stringValue 读 sourceType，导出里可能是数字（2 漫画 / 4 视频）或
        // image/manga 这类别名；BookSource 解码只收字符串，不归一会导致整条导入失败，
        // 或入库时被 SourceNormalizer 降级成文本源。
        if let rawType = object["sourceType"], let canonical = normalizedSourceType(rawType) {
            copy["sourceType"] = canonical
        }
        return copy
    }

    /// 规范串 text/audio/comic/file/video 及已知别名（含 Android 数字串）归一为规范串；
    /// 未知字符串原样保留，交给校验器提示。
    static func normalizedSourceType(_ value: Any) -> String? {
        switch value {
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            switch trimmed.lowercased() {
            case "text", "0": return BookSourceKind.text.stringValue
            case "audio", "1": return BookSourceKind.audio.stringValue
            case "comic", "image", "manga", "picture", "2": return BookSourceKind.comic.stringValue
            case "file", "3": return BookSourceKind.file.stringValue
            case "video", "4": return BookSourceKind.video.stringValue
            default: return trimmed
            }
        case let number as NSNumber:
            guard let intValue = Int(exactly: number.doubleValue) else { return nil }
            return BookSourceKind(intValue: intValue).stringValue
        default:
            return nil
        }
    }

    /// 现有校验器（冻结）对香色源有几处误判，导入器在这里复核，其余错误原样保留：
    /// - 「requestInfo 包含 headers:/data:/method:」：它把文本转小写后找子串，香色自己的
    ///   `httpHeaders:`、`httpParams:` 也会命中（1084 源实测有约 210 个源因此被拒）。
    ///   只有出现独立的同名键（前面不是字母、数字、下划线）才保留这条错误；
    /// - 「weight 必须在 1...9999」且 weight > 9999：官方只在编辑器里限制上限，导入时不限。
    /// - 可执行的旧式 JS 动作用命名函数发请求，该动作的 requestInfo 不参与执行。
    static func reviewed(_ report: SourceValidationReport, sourceObject: [String: Any], source: BookSource) -> SourceValidationReport {
        guard isXBSSourceObject(sourceObject) else { return report }
        let actions: [(XBSActionID, SourceAction)] = [
            (.searchBook, source.searchBook), (.bookDetail, source.bookDetail),
            (.chapterList, source.chapterList), (.chapterContent, source.chapterContent)
        ]
        let ignoredFields = actions.compactMap { id, action in
            action.legacyJavaScriptAction(id)?.hasLegacyJavaScriptRequest == true ? "\(id.rawValue).requestInfo " : nil
        }
        func isIgnored(_ message: String) -> Bool { ignoredFields.contains { message.hasPrefix($0) } }
        var errors = report.errors.filter { !isIgnored($0) && keepsError($0, in: sourceObject) }
        if let required = sourceObject["miniAppVersion"] as? String,
           XBSSourceMigrator.compareVersions(required, supportedKernelVersion) == .orderedDescending {
            errors.append("此书源需要香色内核 \(required)，当前支持 \(supportedKernelVersion)")
        }
        let warnings = report.warnings.filter { !isIgnored($0) }
        guard errors != report.errors || warnings != report.warnings else { return report }
        return SourceValidationReport(
            sourceAlias: report.sourceAlias, passed: errors.isEmpty, errors: errors, warnings: warnings
        )
    }

    private static let legacyOptionError = try! NSRegularExpression(
        pattern: #"^(\w+)\.requestInfo 包含 (headers|data|method):"#
    )

    private static func keepsError(_ error: String, in object: [String: Any]) -> Bool {
        if error.hasPrefix("weight 必须在 1...9999") {
            return !(weightValue(object["weight"]).map { $0 > 9999 } ?? false)
        }
        let range = NSRange(error.startIndex..., in: error)
        guard let match = legacyOptionError.firstMatch(in: error, range: range),
              let actionRange = Range(match.range(at: 1), in: error),
              let keyRange = Range(match.range(at: 2), in: error) else { return true }
        let action = object[String(error[actionRange])] as? [String: Any]
        guard let requestInfo = action?["requestInfo"] as? String else { return true }
        return containsStandaloneKey(String(error[keyRange]), in: requestInfo)
    }

    /// `headers:`、`"headers":`、`'headers':` 算；`httpHeaders:` 不算。
    static func containsStandaloneKey(_ key: String, in text: String) -> Bool {
        let pattern = #"(?<![A-Za-z0-9_$])["']?"# + NSRegularExpression.escapedPattern(for: key) + #"["']?\s*:"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return true }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// 字符串、数字、布尔都按 `integerValue` 读；读不出来视为缺省。
    private static func weightValue(_ value: Any?) -> Int? {
        switch value {
        case let text as String:
            return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
        case let number as NSNumber:
            return number.intValue
        default:
            return nil
        }
    }
}
