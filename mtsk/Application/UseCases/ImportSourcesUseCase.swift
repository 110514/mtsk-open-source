//
//  ImportSourcesUseCase.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import Foundation

struct ImportSourcesUseCase {
    private let validator: SourceValidator
    private let normalizer: SourceNormalizer
    private let repository: SourceRepositoryProtocol
    private let logger: AppLogger
    private let xbsDecoder: XBSDecoder
    /// 单文件 JS 书源（mainJs）的配置提取器。为 nil 时不识别 JS 文本，行为与此前一致。
    private let jsSourceExtractor: JSSourceConfigExtractor?
    /// 导入的 Legado 替换规则写进「内容过滤」：持久保存、可在设置里查看启停删除。为 nil 时用共享实例。
    private let contentFilterStore: ReaderContentFilterStore?
    /// 书源新增或覆盖写入落库后触发的缓存失效回调（由装配处清理对应 XBS 磁盘响应缓存）。
    private let onSourceMutated: (@MainActor (StoredSource) -> Void)?

    init(
        validator: SourceValidator,
        normalizer: SourceNormalizer,
        repository: SourceRepositoryProtocol,
        logger: AppLogger,
        xbsDecoder: XBSDecoder,
        jsSourceExtractor: JSSourceConfigExtractor? = nil,
        contentFilterStore: ReaderContentFilterStore? = nil,
        onSourceMutated: (@MainActor (StoredSource) -> Void)? = nil
    ) {
        self.validator = validator
        self.normalizer = normalizer
        self.repository = repository
        self.logger = logger
        self.xbsDecoder = xbsDecoder
        self.jsSourceExtractor = jsSourceExtractor
        self.contentFilterStore = contentFilterStore
        self.onSourceMutated = onSourceMutated
    }

    @MainActor
    func execute(rawJSON: String) async throws -> SourceImportReport {
        guard let data = rawJSON.data(using: .utf8) else { throw ReaderError.invalidJSON }
        return try await execute(rawData: data, fileExtension: "json")
    }

    @MainActor
    func execute(
        rawData: Data,
        fileExtension: String?,
        selectedInputAliases: Set<String>? = nil
    ) async throws -> SourceImportReport {
        let normalizedExtension = fileExtension?.lowercased()
        let jsonData = try await decodeImportPayload(rawData: rawData, fileExtension: normalizedExtension)
        let jsonObject = try JSONSerialization.jsonObject(with: jsonData)
        if let rules = ReaderFilterRuleCodec.previewImport(jsonObject: jsonObject) {
            return importReplacementRules(rules)
        }
        let object = try normalizeTopLevelObject(jsonObject)

        var imported = 0
        var updated = 0
        var failed = 0
        var reports: [SourceValidationReport] = []
        for (alias, sourceObject) in object {
            // Preview destinations can collide and change as preceding rows are saved.
            // Selection must follow the input row, not its provisional stored alias.
            if let selectedInputAliases, !selectedInputAliases.contains(alias) { continue }
            do {
                guard let sourceDictionary = sourceObject as? [String: Any] else {
                    throw ReaderError.invalidSource("顶层书源对象不是字典")
                }
                guard JSONSerialization.isValidJSONObject(sourceDictionary) else {
                    throw ReaderError.invalidSource("顶层书源对象不是合法 JSON 结构")
                }
                let editorSafe = normalizeEditorSafeSourceObject(sourceDictionary)
                if !editorSafe.errors.isEmpty {
                    reports.append(
                        SourceValidationReport(
                            sourceAlias: alias,
                            passed: false,
                            errors: editorSafe.errors,
                            warnings: editorSafe.warnings
                        )
                    )
                    failed += 1
                    logger.log("import source \(alias) blocked by editor-safe checks: \(editorSafe.errors.joined(separator: " | "))", category: "source")
                    continue
                }

                // 香色源补上官方缺省后再解码、存库：仓库每次读取都会按 raw_json 重新解码，
                // 存缺字段的原样字典会在读取时被静默丢弃。已能导入的书源补前补后完全一样。
                let importObject = XBSImportCompatibility.decodableCopy(of: editorSafe.sourceObject)
                let source = try LegadoSourceAdapter.decodeBookSource(from: importObject)
                let report = XBSImportCompatibility.reviewed(
                    validator.validate(alias: alias, source: source), sourceObject: importObject, source: source
                )
                let mergedWarnings = editorSafe.warnings + report.warnings
                let mergedReport = SourceValidationReport(
                    sourceAlias: report.sourceAlias,
                    passed: report.passed,
                    errors: report.errors,
                    warnings: mergedWarnings
                )
                reports.append(mergedReport)
                guard report.passed else {
                    failed += 1
                    continue
                }

                let identity = try await resolveImportIdentity(
                    preferredAlias: alias, sourceURL: source.sourceUrl,
                    xbsIdentity: XBSImportCompatibility.isXBSSourceObject(importObject) ? alias : nil
                )
                guard let prettyRaw = JSONSafeValue.data(from: importObject, options: [.prettyPrinted, .sortedKeys]) else {
                    throw ReaderError.invalidSource("顶层书源对象不是合法 JSON 结构")
                }
                let rawJSONString = String(decoding: prettyRaw, as: UTF8.self)
                let isNativeXBS = XBSImportCompatibility.isXBSSourceObject(importObject)
                if let existing = identity.existing,
                   Self.isImportUnchanged(
                       existing: existing,
                       source: source,
                       rawJSON: rawJSONString,
                       isNativeXBS: isNativeXBS
                   ) {
                    // 与 preview 共用同一谓词：有效配置未变则跳过写库，
                    // 不碰 updated_at，不计 updated，不触发无意义重验。
                    // resolveImportIdentity 已取回 existing，无新增查询。
                    logger.log("import source \(identity.alias) unchanged, skipped upsert", category: "source")
                    continue
                }

                let normalized = normalizer.normalize(alias: identity.alias, source: source)
                let stored = StoredSource(
                    alias: identity.alias,
                    rawJSON: rawJSONString,
                    importedAt: Date(),
                    updatedAt: Date(),
                    source: source,
                    normalized: normalized
                )

                let inserted = try await repository.upsert(stored)
                onSourceMutated?(stored)
                if inserted {
                    imported += 1
                } else {
                    updated += 1
                }
                logger.log("imported source \(identity.alias)", category: "source")
            } catch {
                let message = importFailureMessage(error)
                reports.append(
                    SourceValidationReport(
                        sourceAlias: alias,
                        passed: false,
                        errors: [message],
                        warnings: []
                    )
                )
                failed += 1
                logger.log("import source \(alias) failed: \(message)", category: "source")
            }
        }

        return SourceImportReport(
            importedCount: imported,
            updatedCount: updated,
            failedCount: failed,
            reports: reports
        )
    }

    @MainActor
    func previewImport(rawData: Data, fileExtension: String?) async throws -> SourceImportPreview {
        let normalizedExtension = fileExtension?.lowercased()
        let jsonData = try await decodeImportPayload(rawData: rawData, fileExtension: normalizedExtension)
        let jsonObject = try JSONSerialization.jsonObject(with: jsonData)
        if let rules = ReaderFilterRuleCodec.previewImport(jsonObject: jsonObject) {
            return SourceImportPreview(items: [], skipped: [], replacementRules: rules)
        }
        let object = try normalizeTopLevelObject(jsonObject)

        var items: [SourceImportPreview.Item] = []
        var skipped: [SourceImportPreview.Skipped] = []
        func skip(_ alias: String, _ reason: String) {
            logger.log("preview import skipped \(alias): \(reason)", category: "source")
            skipped.append(SourceImportPreview.Skipped(alias: alias, reason: reason))
        }
        var itemSequence = 0
        for (alias, sourceObject) in object {
            guard let sourceDictionary = sourceObject as? [String: Any] else {
                skip(alias, "top-level source is not dictionary")
                continue
            }
            guard JSONSerialization.isValidJSONObject(sourceDictionary) else {
                skip(alias, "source is not valid JSON object")
                continue
            }
            let editorSafe = normalizeEditorSafeSourceObject(sourceDictionary)
            guard editorSafe.errors.isEmpty else {
                skip(alias, editorSafe.errors.joined(separator: " | "))
                continue
            }

            do {
                let importObject = XBSImportCompatibility.decodableCopy(of: editorSafe.sourceObject)
                let source = try LegadoSourceAdapter.decodeBookSource(from: importObject)
                let validation = XBSImportCompatibility.reviewed(
                    validator.validate(alias: alias, source: source), sourceObject: importObject, source: source
                )
                guard validation.passed else {
                    skip(alias, validation.errors.joined(separator: " | "))
                    continue
                }
                let identity = try await resolveImportIdentity(
                    preferredAlias: alias, sourceURL: source.sourceUrl,
                    xbsIdentity: XBSImportCompatibility.isXBSSourceObject(importObject) ? alias : nil
                )
                let existing = identity.existing
                let isNativeXBS = XBSImportCompatibility.isXBSSourceObject(importObject)
                let rawJSONString = JSONSafeValue.data(from: importObject, options: [.prettyPrinted, .sortedKeys])
                    .map { String(decoding: $0, as: UTF8.self) } ?? ""
                let status: SourceImportPreview.Item.Status
                if let existing {
                    status = Self.isImportUnchanged(
                        existing: existing,
                        source: source,
                        rawJSON: rawJSONString,
                        isNativeXBS: isNativeXBS
                    ) ? .unchanged : .update
                } else {
                    status = .new
                }
                itemSequence += 1
                items.append(
                    SourceImportPreview.Item(
                        id: "\(itemSequence)|\(identity.alias)|\(source.sourceUrl)",
                        alias: identity.alias,
                        sourceName: source.sourceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? identity.alias : source.sourceName,
                        sourceUrl: source.sourceUrl,
                        status: status,
                        inputAlias: alias,
                        format: XBSImportCompatibility.isXBSSourceObject(importObject)
                            ? .xiangse
                            : SourceFormat(ruleEngine: nil, mainJs: source.legadoSource?.mainJs)
                    )
                )
            } catch {
                skip(alias, importFailureMessage(error))
            }
        }

        let sortedItems = items.sorted { lhs, rhs in
            if lhs.status != rhs.status {
                return importPreviewStatusRank(lhs.status) < importPreviewStatusRank(rhs.status)
            }
            return lhs.sourceName.localizedStandardCompare(rhs.sourceName) == .orderedAscending
        }
        return SourceImportPreview(items: sortedItems, skipped: skipped.sorted { $0.alias < $1.alias })
    }

    private static func isImportUnchanged(
        existing: StoredSource,
        source: BookSource,
        rawJSON: String,
        isNativeXBS: Bool
    ) -> Bool {
        guard BookSourceImportComparator.isEquivalent(existing.source, source) else {
            return false
        }
        if isNativeXBS {
            return existing.rawJSON == rawJSON
        }
        return true
    }

    @MainActor
    private func decodeImportPayload(rawData: Data, fileExtension: String?) async throws -> Data {
        // 别人分享来的文件名大小写不一（`书源.XBS`）。
        if fileExtension?.lowercased() == "xbs" {
            let decoded = try xbsDecoder.decode(rawData)
            guard (try? JSONSerialization.jsonObject(with: decoded)) != nil else {
                throw ReaderError.invalidXBS
            }
            logger.log("xbs decode success", category: "source")
            return decoded
        }

        if let jsonObject = try? JSONSerialization.jsonObject(with: rawData),
           JSONSerialization.isValidJSONObject(jsonObject) {
            return rawData
        }

        // JSONSerialization 只认 UTF-8/16/32。国内流传的书源文件不少是 GBK 存的，
        // 先按 GB18030（GBK 的超集）兜底，再考虑 xbs；否则 .txt 等扩展名的 GBK 书源
        // 会被当成 xbs 去解，报出误导性的「xbs 无效」。
        if let gbJSON = Self.gb18030JSONData(from: rawData) {
            logger.log("source import decoded as GB18030", category: "source")
            return gbJSON
        }

        // 单文件 JS 书源（Android JsSourceConfig.extract）：不是 JSON 的 UTF-8 文本。
        // 能被 xbs 解出 JSON 的数据照旧走 xbs，只有 xbs 解不开才当脚本处理。
        let mayBeXBS = fileExtension != nil && fileExtension != "json"
        if let jsSourceExtractor,
           let script = JSSourceConfigExtractor.scriptCandidate(from: rawData),
           !(mayBeXBS && xbsDecodesToJSON(rawData)) {
            // 上限按原始载荷算；scriptCandidate 已 trim，只看 trim 后的文本会放过被空白撑大的载荷。
            try JSSourceConfigExtractor.validatePayloadSize(rawData.count)
            let extraction = try await jsSourceExtractor.extract(script: script)
            guard let data = JSONSafeValue.data(from: extraction.sourceObject, options: [.sortedKeys]) else {
                throw ReaderError.invalidSource("JS书源对象不是合法 JSON 结构")
            }
            logger.log("js source extracted from script", category: "source")
            return data
        }

        if let fileExtension, fileExtension != "json" {
            let decoded = try xbsDecoder.decode(rawData)
            guard (try? JSONSerialization.jsonObject(with: decoded)) != nil else {
                throw ReaderError.invalidXBS
            }
            return decoded
        }

        throw ReaderError.invalidJSON
    }

    @MainActor
    private func xbsDecodesToJSON(_ rawData: Data) -> Bool {
        guard let decoded = try? xbsDecoder.decode(rawData) else { return false }
        return (try? JSONSerialization.jsonObject(with: decoded)) != nil
    }

    /// UTF-8 无效时才按 GB18030 解码；解码结果必须是合法 JSON，才转成 UTF-8 交给后续流程。
    static func gb18030JSONData(from rawData: Data) -> Data? {
        guard String(data: rawData, encoding: .utf8) == nil else { return nil }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        guard let text = String(data: rawData, encoding: gb18030),
              let utf8 = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: utf8),
              JSONSerialization.isValidJSONObject(object) else { return nil }
        return utf8
    }

    @MainActor
    private func importReplacementRules(_ preview: ReaderFilterRuleCodec.ImportPreview) -> SourceImportReport {
        let result = (contentFilterStore ?? .shared).importRules(preview.rules)
        let failed = preview.skippedCount + result.overLimitCount
        logger.log("imported replace rules count=\(result.addedCount) duplicate=\(result.duplicateCount) skipped=\(failed)", category: "source")
        return SourceImportReport(
            importedCount: result.addedCount,
            updatedCount: 0,
            failedCount: failed,
            reports: [
                SourceValidationReport(
                    sourceAlias: "replaceRule.json",
                    passed: result.addedCount > 0 || failed == 0,
                    errors: [],
                    warnings: preview.skipMessages + result.messages
                )
            ]
        )
    }

    @MainActor
    private func normalizeTopLevelObject(_ jsonObject: Any) throws -> [String: Any] {
        if let root = jsonObject as? [String: Any],
           let sourceModelList = root["sourceModelList"] {
            if let list = sourceModelList as? [Any] {
                logger.log("batch sourceModelList(array) import size=\(list.count)", category: "source")
                return try normalizeArraySources(list)
            }
            if let dictionary = sourceModelList as? [String: Any] {
                logger.log("batch sourceModelList(dict) import size=\(dictionary.count)", category: "source")
                return try normalizeEnvelopeSources(dictionary)
            }
            throw ReaderError.invalidSource("sourceModelList 必须是数组或字典")
        }

        if let envelope = jsonObject as? [String: Any], isSourceObject(envelope) == false {
            return try normalizeEnvelopeSources(envelope)
        }

        if let sourceList = jsonObject as? [Any] {
            logger.log("batch source array import size=\(sourceList.count)", category: "source")
            return try normalizeArraySources(sourceList)
        }

        if let sourceObject = jsonObject as? [String: Any], isSourceObject(sourceObject) {
            let alias = try inferAlias(from: sourceObject)
            logger.log("single source object imported as alias \(alias)", category: "source")
            return [alias: sourceObject]
        }

        logger.log("top-level object is neither envelope nor source object", category: "source")
        throw ReaderError.invalidSource("顶层结构必须是书源对象或别名到书源对象的映射")
    }

    private struct ImportIdentityResolution {
        let alias: String
        let existing: StoredSource?
    }

    private func resolveImportIdentity(
        preferredAlias: String,
        sourceURL: String,
        xbsIdentity: String? = nil
    ) async throws -> ImportIdentityResolution {
        if let name = xbsIdentity?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return try await resolveXBSImportIdentity(name: name)
        }
        let trimmedURL = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        // 按网址认身份只在 Legado 源之间成立；同网址的香色源是另一本书源，不能被当成「已有」覆盖。
        if let existingByURL = try await repository.fetchSource(bookSourceUrl: trimmedURL),
           !SourceRuntimeEngine.isNativeXiangse(existingByURL.normalized.ruleEngine) {
            return ImportIdentityResolution(alias: existingByURL.alias, existing: existingByURL)
        }

        let preferred = preferredAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseAlias = preferred.isEmpty ? trimmedURL : preferred
        var candidate = baseAlias
        var suffix = 2
        while let existingByAlias = try await repository.fetchSource(alias: candidate) {
            let existingURL = existingByAlias.source.sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            if existingURL == trimmedURL, !SourceRuntimeEngine.isNativeXiangse(existingByAlias.normalized.ruleEngine) {
                return ImportIdentityResolution(alias: existingByAlias.alias, existing: existingByAlias)
            }
            candidate = "\(baseAlias)#\(suffix)"
            suffix += 1
        }
        return ImportIdentityResolution(alias: candidate, existing: nil)
    }

    /// 香色以名字为全局唯一主键（白皮书 §3.1）：同名即同一书源，不同名即使是同一站点也是不同书源。
    /// 按网址认身份会让同站的多个香色源互相覆盖（1084 源实测有 287 个源因此被覆盖）。
    /// 名字取容器的键（`sourceModelList.xbs` 是「sourceName → 书源」，单个书源取 sourceName），
    /// 不另取 `sourceName` 字段：已导入书源的 alias 不会因此改变，书架上按 alias 关联的书不会断开。
    /// 同名的 Legado 书源不覆盖，改用 `名字#2` 这样的别名。
    private func resolveXBSImportIdentity(name: String) async throws -> ImportIdentityResolution {
        var candidate = name
        var suffix = 2
        while let existing = try await repository.fetchSource(alias: candidate) {
            if SourceRuntimeEngine.isNativeXiangse(existing.normalized.ruleEngine) {
                return ImportIdentityResolution(alias: existing.alias, existing: existing)
            }
            candidate = "\(name)#\(suffix)"
            suffix += 1
        }
        return ImportIdentityResolution(alias: candidate, existing: nil)
    }

    @MainActor
    private func normalizeEnvelopeSources(_ envelope: [String: Any]) throws -> [String: Any] {
        var normalized: [String: Any] = [:]
        for (alias, value) in envelope {
            guard let sourceObject = value as? [String: Any] else {
                logger.log("top-level envelope invalid at alias \(alias)", category: "source")
                throw ReaderError.invalidSource("别名 \(alias) 对应的书源对象不是字典")
            }
            normalized[alias] = sourceObject
        }
        if normalized.isEmpty {
            throw ReaderError.invalidSource("批量导入为空")
        }
        return normalized
    }

    /// 香色书源不一定有 searchBook（只发现、只书单的源），有任意一个香色动作就算单个书源。
    private func isSourceObject(_ object: [String: Any]) -> Bool {
        (object["sourceName"] != nil && object["sourceUrl"] != nil && object["searchBook"] != nil)
            || XBSImportCompatibility.isXBSSourceObject(object)
            || LegadoSourceAdapter.isLegadoSourceObject(object)
    }

    private func inferAlias(from sourceObject: [String: Any]) throws -> String {
        if let alias = sourceObject["sourceName"] as? String,
           alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            return alias
        }
        if let alias = sourceObject["bookSourceName"] as? String,
           alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            return alias
        }
        throw ReaderError.invalidSource("单个书源对象缺少 sourceName，无法自动补 alias")
    }

    private func normalizeArraySources(_ list: [Any]) throws -> [String: Any] {
        var normalized: [String: Any] = [:]
        var aliasCount: [String: Int] = [:]

        for (index, item) in list.enumerated() {
            guard let sourceObject = item as? [String: Any] else {
                throw ReaderError.invalidSource("批量导入第 \(index + 1) 项不是书源对象")
            }
            var alias = try inferAlias(from: sourceObject)
            let current = aliasCount[alias, default: 0]
            aliasCount[alias] = current + 1
            if current > 0 {
                alias = "\(alias)#\(current + 1)"
            }
            normalized[alias] = sourceObject
        }

        if normalized.isEmpty {
            throw ReaderError.invalidSource("批量导入为空")
        }
        return normalized
    }

    private func importFailureMessage(_ error: Error) -> String {
        if let readerError = error as? ReaderError {
            return readerError.errorDescription ?? "书源导入失败"
        }
        if let decodingError = error as? DecodingError {
            return readableDecodingError(decodingError)
        }
        return error.localizedDescription
    }

    private func readableDecodingError(_ error: DecodingError) -> String {
        switch error {
        case .typeMismatch(_, let context):
            return "字段类型不匹配：\(prettyCodingPath(context.codingPath))"
        case .valueNotFound(_, let context):
            return "字段值缺失：\(prettyCodingPath(context.codingPath))"
        case .keyNotFound(let key, let context):
            let path = prettyCodingPath(context.codingPath + [key])
            return "缺少字段：\(path)"
        case .dataCorrupted(let context):
            return "数据损坏：\(prettyCodingPath(context.codingPath))"
        @unknown default:
            return "书源格式不兼容"
        }
    }

    private func prettyCodingPath(_ path: [CodingKey]) -> String {
        let names = path.map(\.stringValue).filter { !$0.isEmpty }
        return names.isEmpty ? "根节点" : names.joined(separator: ".")
    }

    private struct EditorSafeNormalizationResult {
        var sourceObject: [String: Any]
        var errors: [String]
        var warnings: [String]
    }

    private func normalizeEditorSafeSourceObject(_ sourceObject: [String: Any]) -> EditorSafeNormalizationResult {
        var normalized = sourceObject
        var errors: [String] = []
        var warnings: [String] = []

        // 同时覆盖脚本文本与 JSON 内嵌 mainJs，段评和回复按脚本实际声明启用。
        if let mainJs = sourceObject["mainJs"] as? String,
           !mainJs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            warnings.append("JS 单文件书源（mainJs）支持搜索、发现、详情、目录和正文。批量下载、段评及回复取决于书源配置。")
        }

        if let weight = sourceObject["weight"], !(weight is String) {
            if let normalizedWeight = normalizeWeightToString(weight) {
                normalized["weight"] = normalizedWeight
                warnings.append("editor-safe：weight 已自动归一化为字符串 \"\(normalizedWeight)\"")
            } else {
                errors.append("editor-safe：weight 类型不受支持，仅支持字符串/数字/布尔")
            }
        }

        if let bookWorld = sourceObject["bookWorld"] {
            guard let dictionary = bookWorld as? [String: Any] else {
                errors.append("editor-safe：bookWorld 必须是对象结构")
                return EditorSafeNormalizationResult(sourceObject: normalized, errors: errors, warnings: warnings)
            }
            if dictionary.keys.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "categories" }) {
                errors.append("editor-safe：bookWorld 不允许包含 categories 键")
            }
        }

        return EditorSafeNormalizationResult(sourceObject: normalized, errors: errors, warnings: warnings)
    }

    private func normalizeWeightToString(_ value: Any) -> String? {
        switch value {
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let intValue as Int:
            return String(intValue)
        case let int64Value as Int64:
            return String(int64Value)
        case let doubleValue as Double:
            guard doubleValue.isFinite else { return nil }
            if floor(doubleValue) == doubleValue, let integer = Int(exactly: doubleValue) {
                return String(integer)
            }
            return String(doubleValue)
        case let boolValue as Bool:
            return boolValue ? "1" : "0"
        case let number as NSNumber:
            let numericType = String(cString: number.objCType)
            if numericType == "c" {
                return number.boolValue ? "1" : "0"
            }
            let doubleValue = number.doubleValue
            // 超出 Int 的整数值（如 `1e100`）直接 Int(_:) 会让进程崩溃，交给 stringValue。
            if floor(doubleValue) == doubleValue, let integer = Int(exactly: doubleValue) {
                return String(integer)
            }
            return number.stringValue
        default:
            return nil
        }
    }

    private func importPreviewStatusRank(_ status: SourceImportPreview.Item.Status) -> Int {
        switch status {
        case .new:
            return 0
        case .update:
            return 1
        case .unchanged:
            return 2
        }
    }
}
