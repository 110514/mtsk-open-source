//
//  ReaderContentFilter.swift
//  mtsk
//
//  阅读内容过滤：标点、字词、语句。
//
//  设计参照 Legado「替换净化」(ReplaceRule)：一条规则 = 查找内容 + 替换为 + 是否正则 + 是否启用，
//  按顺序依次执行；留空的「替换为」即删除。字段名与 Legado 规则 JSON 对齐，可直接导入。
//  标点过滤是在规则之后额外做的一步：把选中的标点字符整体删掉。
//
//  过滤发生在章节内容出库时（见 FetchChapterContentUseCase），缓存里仍是原文，
//  所以改规则只需要重新读取章节，不必重新下载。
//

import Foundation

// MARK: - 规则与配置

struct ReaderFilterBookScope: Codable, Hashable, Sendable {
    let key: String
    let title: String
    /// 旧版匹配文本（未做繁简归一）按同一本书算出的 key。只存在于运行期构造的范围，不编码进规则；
    /// 用于让升级前按繁体书名保存的「本书范围」规则继续命中。
    private var legacyKey: String? = nil

    private enum CodingKeys: String, CodingKey {
        case key
        case title
    }

    fileprivate init(key: String, title: String) {
        self.key = key
        self.title = title
        self.legacyKey = nil
    }

    init?(sourceID: String, context: [String: String]) {
        title = (context["bookName"] ?? context["name"] ?? context["title"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let author = normalizedBookMatchText(context["author"])
        if !title.isEmpty, !author.isEmpty {
            let currentKey = "book-" + ReaderContentFingerprint.make(for: [normalizedBookMatchText(title), author].joined(separator: "\u{1f}"))
            let legacyAuthor = Self.legacyMatchText(context["author"])
            let previousKey = "book-" + ReaderContentFingerprint.make(for: [Self.legacyMatchText(title), legacyAuthor].joined(separator: "\u{1f}"))
            key = currentKey
            legacyKey = previousKey == currentKey ? nil : previousKey
        } else if let url = context["bookUrl"], !url.isEmpty {
            key = "url-" + ReaderContentFingerprint.make(for: [sourceID, normalizedChapterURLMatchText(url)].joined(separator: "\u{1f}"))
            legacyKey = nil
        } else { return nil }
    }

    /// 规则的 bookScope 是否覆盖当前书籍范围（规则没有 bookScope 即全局规则）。
    func matches(ruleScope: ReaderFilterBookScope?) -> Bool {
        guard let ruleScope else { return true }
        if ruleScope.key == key { return true }
        if let legacyKey, ruleScope.key == legacyKey { return true }
        return false
    }

    static func == (lhs: ReaderFilterBookScope, rhs: ReaderFilterBookScope) -> Bool {
        lhs.key == rhs.key && lhs.title == rhs.title
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(key)
        hasher.combine(title)
    }

    /// 旧版 `normalizedBookMatchText`：繁简归一之前的实现，只用于兼容旧 key。
    private static func legacyMatchText(_ value: String?) -> String {
        guard let value else { return "" }
        return (value.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? value)
            .lowercased()
            .filter { character in
                character.isLetter || character.isNumber
            }
    }
}

struct ReaderFilterRule: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name = ""
    /// 查找内容：普通文本，或（isRegex 时）正则表达式。
    var pattern = ""
    /// 替换为；留空即删除匹配到的内容。正则模式下可用 `$1` 引用分组。
    var replacement = ""
    var bookScope: ReaderFilterBookScope?
    var isRegex = false
    var isEnabled = true
    /// 与 Legado 导入、导出的生效范围一致。
    var scopeTitle = false
    var scopeContent = true

    var usesUnsupportedScript: Bool {
        Self.isScript(pattern) || Self.isScript(replacement)
    }

    /// 删除匹配或只保留其中一个捕获组都不引入新文字。
    var isCleaningRule: Bool {
        if replacement.isEmpty { return true }
        guard isRegex, replacement.first == "$" else { return false }
        let groupNumber = replacement.utf8.dropFirst()
        return !groupNumber.isEmpty && groupNumber.allSatisfy { (48...57).contains($0) }
    }

    private static func isScript(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        let prefix = trimmed.prefix(4).lowercased()
        return (prefix == "@js:" && trimmed.count > 4) || prefix == "<js>"
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? pattern : trimmed
    }
}

struct ReaderFilterConfig: Codable, Equatable, Sendable {
    static let maxRuleCountPerScope = 600
    static let maxStoredRuleCount = 6_000
    static let maxPatternLength = 1_000

    var punctuationEnabled = false
    /// 要删除的标点字符（直接把字符拼在一起）。
    var punctuation = ""
    var rules: [ReaderFilterRule] = []

    func rulesVisible(from book: ReaderFilterBookScope?) -> [ReaderFilterRule] {
        guard let book else { return rules }
        return rules.filter { book.matches(ruleScope: $0.bookScope) }
    }

    var isActive: Bool {
        (punctuationEnabled && !punctuation.isEmpty)
            || rules.contains { $0.isEnabled && $0.scopeContent && !$0.pattern.isEmpty }
    }
}

/// 常用标点预设：一项可含一对标点（如左右引号），勾选即同时过滤。
struct ReaderPunctuationPreset: Identifiable, Hashable, Sendable {
    let title: String
    let characters: String
    var id: String { title }

    static let all: [ReaderPunctuationPreset] = [
        .init(title: "逗号 ，", characters: "，"),
        .init(title: "句号 。", characters: "。"),
        .init(title: "顿号 、", characters: "、"),
        .init(title: "分号 ；", characters: "；"),
        .init(title: "冒号 ：", characters: "："),
        .init(title: "叹号 ！", characters: "！"),
        .init(title: "问号 ？", characters: "？"),
        .init(title: "双引号 “”", characters: "“”"),
        .init(title: "单引号 ‘’", characters: "‘’"),
        .init(title: "直角引号 「」", characters: "「」"),
        .init(title: "双层引号 『』", characters: "『』"),
        .init(title: "圆括号 （）", characters: "（）"),
        .init(title: "方括号 【】", characters: "【】"),
        .init(title: "书名号 《》", characters: "《》"),
        .init(title: "省略号 …", characters: "…"),
        .init(title: "破折号 —", characters: "—"),
        .init(title: "波浪线 ～", characters: "～"),
        .init(title: "间隔号 ·", characters: "·"),
        .init(title: "半角标点", characters: ",.!?;:()\"'")
    ]
}

// MARK: - 过滤器（不可变快照，可跨线程使用）

struct ReaderContentFilter: Sendable {
    private struct CompiledRule: @unchecked Sendable {
        let rule: ReaderFilterRule
        let regex: NSRegularExpression?
    }

    static let passthrough = ReaderContentFilter(config: ReaderFilterConfig())

    /// 单条正则规则处理一段正文的时间上限。用户写的或导入的正则可能灾难性回溯
    /// （如 `(a+)+$`，26 个字符就要数秒），不设上限会一直占着正文准备线程，
    /// 连带拖住同一线程池里的其它异步任务。超时的规则本次整条跳过，正文保持原样。
    /// 超时会停用规则，所以取 Android `ReplaceRule.getValidTimeoutMillisecond()` 的 3000 ms，
    /// 免得慢机上的长章节把正常规则误停。
    static let defaultRuleTimeout: TimeInterval = 3

    let config: ReaderFilterConfig
    private let compiled: [CompiledRule]
    private let globalRules: [CompiledRule]
    private var applicableRules: [CompiledRule]

    func forBook(_ book: ReaderFilterBookScope?) -> Self {
        var result = self
        result.applicableRules = book.map { scope in
            compiled.filter { scope.matches(ruleScope: $0.rule.bookScope) }
        } ?? globalRules
        return result
    }

    var hasTitleRules: Bool {
        applicableRules.contains { $0.rule.scopeTitle }
    }

    private let removableUnits: Set<unichar>
    private let ruleTimeout: TimeInterval
    /// 阅读用的共享快照打开：超时的规则像 Android ContentProcessor 一样被停用，
    /// 后续章节不再每章白等一次。编辑页预览与测试用的过滤器不改用户设置。
    private let disablesTimedOutRules: Bool

    var isActive: Bool { config.isActive }

    init(
        config: ReaderFilterConfig,
        ruleTimeout: TimeInterval = ReaderContentFilter.defaultRuleTimeout,
        disablesTimedOutRules: Bool = false
    ) {
        self.config = config
        self.ruleTimeout = ruleTimeout
        self.disablesTimedOutRules = disablesTimedOutRules
        let compiledRules = config.rules.prefix(ReaderFilterConfig.maxStoredRuleCount).compactMap { rule -> CompiledRule? in
            guard rule.isEnabled, rule.scopeContent || rule.scopeTitle, !rule.pattern.isEmpty,
                  rule.pattern.count <= ReaderFilterConfig.maxPatternLength,
                  !rule.usesUnsupportedScript else { return nil }
            guard rule.isRegex else { return CompiledRule(rule: rule, regex: nil) }
            // 非法正则直接跳过，不能因为一条坏规则让整章读不出来。
            guard let regex = try? NSRegularExpression(
                pattern: rule.pattern, options: [.dotMatchesLineSeparators]
            ) else { return nil }
            return CompiledRule(rule: rule, regex: regex)
        }
        let global = compiledRules.filter { $0.rule.bookScope == nil }
        compiled = compiledRules
        globalRules = global
        applicableRules = global
        if config.punctuationEnabled {
            // 只收 BMP 内的标点（逐 UTF-16 单元匹配）；换行永远不删。
            removableUnits = Set(config.punctuation.utf16.filter { $0 != 10 && $0 != 13 })
        } else {
            removableUnits = []
        }
    }

    /// `<img …>` 是行内图片标记，里面的 URL 含 `.`、`/` 等字符，任何规则都不能碰。
    private static let imageTag = try! NSRegularExpression(pattern: #"<img\b[^>]*>"#, options: [.caseInsensitive])

    fileprivate struct OffsetEdit: Equatable, Sendable {
        let range: NSRange
        let replacementLength: Int
    }

    struct FilteredTextResult: Equatable, Sendable {
        let text: String
        let anchors: [String: Int]
        fileprivate var edits: [[OffsetEdit]] = []

        init(text: String, anchors: [String: Int]) {
            self.text = text
            self.anchors = anchors
        }

        var hasEdits: Bool { !edits.isEmpty }

        func displayOffset(forSourceOffset offset: Int) -> Int {
            let mapped = edits.reduce(offset) { position, change in
                ReaderContentFilter.mapOffset(position, through: change)
            }
            return min(max(0, mapped), text.utf16.count)
        }

        func sourceOffset(forDisplayOffset offset: Int) -> Int {
            edits.reversed().reduce(min(max(0, offset), text.utf16.count)) { position, change in
                var delta = 0
                for edit in change {
                    let start = edit.range.location + delta
                    if position < start { break }
                    if position < start + edit.replacementLength { return edit.range.location }
                    delta += edit.replacementLength - edit.range.length
                }
                return position - delta
            }
        }

        func displayRange(forSourceRange range: NSRange) -> NSRange {
            let start = displayOffset(forSourceOffset: range.location)
            let end = displayOffset(forSourceOffset: NSMaxRange(range))
            return NSRange(location: start, length: max(0, end - start))
        }

        func sourceRange(forDisplayRange range: NSRange) -> NSRange {
            let start = sourceOffset(forDisplayOffset: range.location)
            let end = sourceOffset(forDisplayOffset: NSMaxRange(range))
            return NSRange(location: start, length: max(0, end - start))
        }

        func removing(utf16Range range: NSRange) -> FilteredTextResult {
            let totalLength = text.utf16.count
            guard range.location >= 0,
                  range.length > 0,
                  NSMaxRange(range) <= totalLength,
                  range.length < totalLength else {
                return self
            }
            let updatedText = (text as NSString).replacingCharacters(in: range, with: "")
            let edit = [OffsetEdit(range: range, replacementLength: 0)]
            var mappedAnchors = anchors
            if !mappedAnchors.isEmpty {
                ReaderContentFilter.mapUTF16Offsets(&mappedAnchors, through: edit, resultingLength: updatedText.utf16.count)
                let maxValidOffset = max(0, updatedText.utf16.count - 1)
                for (key, offset) in mappedAnchors {
                    mappedAnchors[key] = min(max(0, offset), maxValidOffset)
                }
            }
            var result = FilteredTextResult(text: updatedText, anchors: mappedAnchors)
            result.edits = edits + [edit]
            return result
        }
    }

    func apply(to text: String) -> String {
        applyReportingTimeouts(to: text).text
    }

    /// 过滤正文并同步将章节内 UTF-16 锚点映射为过滤后的显示偏移。
    func apply(to text: String, mappingAnchors anchors: [String: Int]) -> FilteredTextResult {
        guard isActive, !text.isEmpty else {
            return FilteredTextResult(text: text, anchors: anchors)
        }
        let mutable = NSMutableAttributedString(string: text)
        var mapped = anchors
        var edits: [[OffsetEdit]] = []
        _ = applyInPlace(to: mutable, mappingAnchors: &mapped) { edits.append($0) }
        var result = FilteredTextResult(text: mutable.string, anchors: mapped)
        result.edits = edits
        return result
    }

    /// 同 `apply(to:)`，另外返回本次因超时被跳过的规则（规则编辑页的试一试用）。
    func applyReportingTimeouts(to text: String) -> (text: String, timedOutRuleIDs: Set<UUID>) {
        guard isActive, !text.isEmpty else { return (text, []) }
        let mutable = NSMutableAttributedString(string: text)
        var emptyAnchors: [String: Int] = [:]
        let timedOut = applyInPlace(to: mutable, mappingAnchors: &emptyAnchors)
        return (mutable.string, timedOut)
    }

    func apply(to attributed: NSAttributedString) -> NSAttributedString {
        guard isActive, attributed.length > 0 else { return attributed }
        let mutable = NSMutableAttributedString(attributedString: attributed)
        applyInPlace(to: mutable)
        return mutable
    }

    /// 就地修改：同一套编辑同时作用于文字和它的属性（行内图片、样式），两条路径结果一致。
    @discardableResult
    func applyInPlace(to mutable: NSMutableAttributedString) -> Set<UUID> {
        var emptyAnchors: [String: Int] = [:]
        return applyInPlace(to: mutable, mappingAnchors: &emptyAnchors)
    }

    @discardableResult
    private func applyInPlace(
        to mutable: NSMutableAttributedString,
        mappingAnchors anchors: inout [String: Int],
        recordEdits: (([OffsetEdit]) -> Void)? = nil
    ) -> Set<UUID> {
        var timedOut: Set<UUID> = []
        for item in applicableRules where item.rule.scopeContent {
            guard let edits = applyRuleRecordingEdits(item, to: mutable) else {
                timedOut.insert(item.rule.id)
                continue
            }
            if !edits.isEmpty {
                recordEdits?(edits)
                Self.mapUTF16Offsets(&anchors, through: edits, resultingLength: mutable.length)
            }
        }
        if !removableUnits.isEmpty {
            let removedRanges = removePunctuation(from: mutable)
            if !removedRanges.isEmpty, recordEdits != nil || !anchors.isEmpty {
                let edits = removedRanges.map { OffsetEdit(range: $0, replacementLength: 0) }
                recordEdits?(edits)
                Self.mapUTF16Offsets(&anchors, through: edits, resultingLength: mutable.length)
            }
        }
        if !anchors.isEmpty {
            let maxValidOffset = max(0, mutable.length - 1)
            for (key, offset) in anchors {
                anchors[key] = min(max(0, offset), maxValidOffset)
            }
        }
        disableTimedOutRules(timedOut)
        return timedOut
    }

    private static func mapUTF16Offsets(
        _ anchors: inout [String: Int],
        through edits: [OffsetEdit],
        resultingLength: Int
    ) {
        for (key, offset) in anchors {
            anchors[key] = min(max(0, mapOffset(offset, through: edits)), resultingLength)
        }
    }

    /// Edits are in ascending order and their ranges refer to the text before that rule.
    private static func mapOffset(_ offset: Int, through edits: [OffsetEdit]) -> Int {
        var delta = 0
        for edit in edits {
            if offset < edit.range.location { break }
            if edit.range.length == 0, offset == edit.range.location { break }
            if offset < NSMaxRange(edit.range) { return edit.range.location + delta }
            delta += edit.replacementLength - edit.range.length
        }
        return offset + delta
    }

    /// One catalog pass skips a timed-out rule for the rest of the rows.
    func applyToTitle(_ title: String, skippingTimedOut timedOut: inout Set<UUID>) -> String {
        guard !title.isEmpty else { return title }
        let mutable = NSMutableAttributedString(string: title)
        var newTimeouts: Set<UUID> = []
        for item in applicableRules where item.rule.scopeTitle && !timedOut.contains(item.rule.id) {
            if !applyRule(item, to: mutable) { newTimeouts.insert(item.rule.id) }
        }
        timedOut.formUnion(newTimeouts)
        disableTimedOutRules(newTimeouts)
        let filtered = mutable.string
        return filtered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? title : filtered
    }

    private func disableTimedOutRules(_ ids: Set<UUID>) {
        if disablesTimedOutRules, !ids.isEmpty {
            Task { @MainActor in ReaderContentFilterStore.shared.disableRules(ids) }
        }
    }

    private func protectedRanges(in string: NSString) -> [NSRange] {
        guard string.range(of: "<img", options: .caseInsensitive).location != NSNotFound else { return [] }
        return Self.imageTag.matches(in: string as String, range: NSRange(location: 0, length: string.length))
            .map(\.range)
    }

    private func intersectsProtected(_ range: NSRange, _ protected: [NSRange]) -> Bool {
        if range.length == 0 {
            // 零宽匹配（如 `^` 插入前缀）落在 <img …> 标记内部也不能插字。
            return protected.contains { range.location > $0.location && range.location < NSMaxRange($0) }
        }
        return protected.contains { NSIntersectionRange($0, range).length > 0 }
    }

    /// - Returns: false 表示这条正则超时，本次未做任何修改。
    private func applyRule(_ item: CompiledRule, to mutable: NSMutableAttributedString) -> Bool {
        applyRuleRecordingEdits(item, to: mutable) != nil
    }

    /// - Returns: `nil` 表示这条正则超时（未修改正文）；否则返回正向不重叠编辑记录。
    private func applyRuleRecordingEdits(
        _ item: CompiledRule,
        to mutable: NSMutableAttributedString
    ) -> [OffsetEdit]? {
        let string = mutable.string as NSString
        guard string.length > 0 else { return [] }
        let protected = protectedRanges(in: string)
        var edits: [(range: NSRange, replacement: String)] = []

        if let regex = item.regex {
            let source = mutable.string
            let deadline = Date().addingTimeInterval(ruleTimeout)
            var timedOut = false
            // reportProgress 让匹配过程中也能回调，灾难性回溯时同样能按时停下。
            regex.enumerateMatches(
                in: source, options: [.reportProgress], range: NSRange(location: 0, length: string.length)
            ) { match, _, stop in
                if Date() >= deadline {
                    timedOut = true
                    stop.pointee = true
                    return
                }
                // 零宽匹配只在有替换内容时才有意义（Legado 的插入类规则，如 `^` → 缩进）。
                guard let match, match.range.length > 0 || !item.rule.replacement.isEmpty,
                      !intersectsProtected(match.range, protected) else { return }
                edits.append((match.range, regex.replacementString(
                    for: match, in: source, offset: 0, template: item.rule.replacement
                )))
            }
            if timedOut { return nil }
        } else {
            var searchRange = NSRange(location: 0, length: string.length)
            while searchRange.length > 0 {
                let found = string.range(of: item.rule.pattern, options: [], range: searchRange)
                guard found.location != NSNotFound, found.length > 0 else { break }
                if !intersectsProtected(found, protected) {
                    edits.append((found, item.rule.replacement))
                }
                let next = found.location + found.length
                searchRange = NSRange(location: next, length: string.length - next)
            }
        }

        // 从后往前替换，前面的范围不受影响。
        for edit in edits.reversed() {
            mutable.replaceCharacters(in: edit.range, with: edit.replacement)
        }
        return edits.map { OffsetEdit(range: $0.range, replacementLength: $0.replacement.utf16.count) }
    }

    @discardableResult
    private func removePunctuation(from mutable: NSMutableAttributedString) -> [NSRange] {
        let string = mutable.string as NSString
        guard string.length > 0 else { return [] }
        let protected = protectedRanges(in: string)
        var ranges: [NSRange] = []
        var index = 0
        var protectedIndex = 0
        let sortedProtected = protected.sorted { $0.location < $1.location }
        while index < string.length {
            while protectedIndex < sortedProtected.count,
                  NSMaxRange(sortedProtected[protectedIndex]) <= index {
                protectedIndex += 1
            }
            if protectedIndex < sortedProtected.count, sortedProtected[protectedIndex].location <= index {
                index = NSMaxRange(sortedProtected[protectedIndex])
                continue
            }
            if removableUnits.contains(string.character(at: index)) {
                if let last = ranges.last, NSMaxRange(last) == index {
                    ranges[ranges.count - 1].length += 1
                } else {
                    ranges.append(NSRange(location: index, length: 1))
                }
            }
            index += 1
        }
        for range in ranges.reversed() {
            mutable.deleteCharacters(in: range)
        }
        return ranges
    }
}

// MARK: - Legado 规则导入导出

enum ReaderFilterRuleCodec {
    struct ImportPreview: Identifiable, Hashable, Sendable {
        let id = UUID()
        let rules: [ReaderFilterRule]
        let unsupportedScriptCount: Int
        let invalidCount: Int

        var skippedCount: Int { unsupportedScriptCount + invalidCount }

        var skipMessages: [String] {
            var messages: [String] = []
            if unsupportedScriptCount > 0 {
                messages.append(String(localized: "跳过 \(unsupportedScriptCount) 条脚本规则。内容过滤仅支持文字和正则替换。"))
            }
            if invalidCount > 0 {
                messages.append(String(localized: "跳过 \(invalidCount) 条无效或超长规则。"))
            }
            return messages
        }

        /// 一次多选多份替换规则文件时合并成一个预览：规则拼接，跳过计数求和。
        static func merged(_ previews: [ImportPreview]) -> ImportPreview {
            ImportPreview(rules: previews.flatMap(\.rules),
                          unsupportedScriptCount: previews.reduce(0) { $0 + $1.unsupportedScriptCount },
                          invalidCount: previews.reduce(0) { $0 + $1.invalidCount })
        }
    }

    enum CodecError: LocalizedError {
        case unreadable
        case empty
        case fileTooLarge

        var errorDescription: String? {
            switch self {
            case .unreadable: return "无法识别的规则文件，需要 Legado 的替换规则 JSON。"
            case .empty: return "文件里没有可导入的规则。"
            case .fileTooLarge:
                return String(localized: "规则文件过大（上限 \(ReaderFilterRuleCodec.maxLocalFileBytes / 1_000_000) MB）。")
            }
        }
    }

    private static let patternKeys = ["pattern", "regex", "replaceRegex", "sourceRegex"]
    static let maxLocalFileBytes = 16_000_000

    static func previewImport(fromFile url: URL) throws -> ImportPreview {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: maxLocalFileBytes + 1) ?? Data()
        guard data.count <= maxLocalFileBytes else { throw CodecError.fileTooLarge }
        return try previewImport(from: data)
    }

    static func previewImport(from data: Data) throws -> ImportPreview {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { throw CodecError.unreadable }
        guard let result = previewImport(jsonObject: object) else { throw CodecError.empty }
        return result
    }

    /// 规则数组、单条规则和 replaceRuleList 使用同一判定。无法识别时交回书源导入。
    static func previewImport(jsonObject: Any) -> ImportPreview? {
        let items: [Any]
        if let root = jsonObject as? [String: Any], let list = root["replaceRuleList"] as? [Any] {
            items = list
        } else {
            items = (jsonObject as? [Any]) ?? [jsonObject]
            guard items.contains(where: { item in
                guard let object = item as? [String: Any] else { return false }
                return patternKeys.contains { object[$0] != nil }
            }) else { return nil }
        }

        var rules: [ReaderFilterRule] = []
        var unsupportedScriptCount = 0
        var invalidCount = 0
        for item in items {
            guard let object = item as? [String: Any],
                  let pattern = text(patternKeys.lazy.compactMap({ object[$0] }).first),
                  !pattern.isEmpty, pattern.count <= ReaderFilterConfig.maxPatternLength else {
                invalidCount += 1
                continue
            }
            let rawReplacement = object["replacement"] ?? object["replace"] ?? object["replacementText"] ?? object["to"]
            let replacement = text(rawReplacement)
            guard rawReplacement == nil || rawReplacement is NSNull || replacement != nil else {
                invalidCount += 1
                continue
            }
            var scope: ReaderFilterBookScope?
            if let value = object["mtskBookScope"], !(value is NSNull) {
                guard let rawScope = value as? [String: Any], let key = rawScope["key"] as? String, !key.isEmpty,
                      let title = rawScope["title"] as? String else {
                    invalidCount += 1
                    continue
                }
                scope = ReaderFilterBookScope(key: key, title: title)
            }
            let rule = ReaderFilterRule(
                name: text(object["name"] ?? object["replaceSummary"] ?? object["summary"] ?? object["title"]) ?? "",
                pattern: pattern,
                replacement: replacement ?? "",
                bookScope: scope,
                isRegex: flag(object["isRegex"]) ?? true,
                isEnabled: flag(object["isEnabled"] ?? object["enabled"] ?? object["enable"]) ?? true,
                scopeTitle: flag(object["scopeTitle"]) ?? false,
                scopeContent: flag(object["scopeContent"]) ?? true
            )
            if rule.usesUnsupportedScript {
                unsupportedScriptCount += 1
            } else {
                rules.append(rule)
            }
        }
        return ImportPreview(rules: rules, unsupportedScriptCount: unsupportedScriptCount, invalidCount: invalidCount)
    }

    private static func text(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        return (value as? NSNumber)?.stringValue
    }

    private static func flag(_ value: Any?) -> Bool? {
        if let number = value as? NSNumber { return number.boolValue }
        switch (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1", "yes", "on": return true
        case "false", "0", "no", "off": return false
        default: return nil
        }
    }

    /// 导出为 Legado 可读的数组，字段名一致。
    static func exportRules(_ rules: [ReaderFilterRule]) throws -> Data {
        let payload: [[String: Any]] = rules.enumerated().map { index, rule in
            var entry: [String: Any] = [
                "id": Int(Date().timeIntervalSince1970 * 1000) + index,
                "name": rule.displayName,
                "pattern": rule.pattern,
                "replacement": rule.replacement,
                "isRegex": rule.isRegex,
                "isEnabled": rule.isEnabled,
                "scopeTitle": rule.scopeTitle,
                "scopeContent": rule.scopeContent,
                "order": index
            ]
            if let scope = rule.bookScope { entry["mtskBookScope"] = ["key": scope.key, "title": scope.title] }
            return entry
        }
        return try JSONSerialization.data(
            withJSONObject: payload, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
    }
}

// MARK: - 存储

/// 线程安全的当前过滤器快照：章节抓取用例在任意线程读它，不必跳到主线程。
/// 首次访问时自己从 UserDefaults 读配置，所以即使设置页还没打开过，过滤也已生效。
final class ReaderContentFilterSnapshot: @unchecked Sendable {
    static let shared = ReaderContentFilterSnapshot()
    static let defaultsKey = "reader.contentFilter.v1"

    private let lock = NSLock()
    private var filter: ReaderContentFilter
    private var revision = 0

    private init() {
        filter = ReaderContentFilter(config: Self.loadConfig(from: .standard), disablesTimedOutRules: true)
    }

    static func loadConfig(from defaults: UserDefaults) -> ReaderFilterConfig {
        var config = defaults.data(forKey: defaultsKey)
            .flatMap { try? JSONDecoder().decode(ReaderFilterConfig.self, from: $0) }
            ?? ReaderFilterConfig()
        config.disableUnsupportedScriptRules()
        return config
    }

    var currentFilter: ReaderContentFilter {
        lock.lock(); defer { lock.unlock() }
        return filter
    }

    var snapshot: (filter: ReaderContentFilter, revision: Int) {
        lock.lock(); defer { lock.unlock() }
        return (filter, revision)
    }

    var currentRevision: Int {
        lock.lock(); defer { lock.unlock() }
        return revision
    }

    func publish(_ config: ReaderFilterConfig) {
        lock.lock()
        filter = ReaderContentFilter(config: config, disablesTimedOutRules: true)
        revision += 1
        lock.unlock()
    }
}

/// 设置页使用的可观察配置。写入时同步更新线程安全快照，
/// 章节缓存键里带 `ReaderContentFilterSnapshot.shared.currentRevision`，旧的过滤结果就不会被复用。
@MainActor
final class ReaderContentFilterStore: ObservableObject {
    static let shared = ReaderContentFilterStore()

    @Published private(set) var config: ReaderFilterConfig
    private let defaults: UserDefaults
    private let publishesToSnapshot: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        publishesToSnapshot = defaults === UserDefaults.standard
        config = ReaderContentFilterSnapshot.loadConfig(from: defaults)
    }

    struct ImportResult {
        let addedCount: Int
        let duplicateCount: Int
        let overLimitCount: Int

        var messages: [String] {
            var messages = [String(localized: "已导入 \(addedCount) 条正文过滤规则。")]
            if duplicateCount > 0 { messages.append(String(localized: "跳过 \(duplicateCount) 条重复规则。")) }
            if overLimitCount > 0 { messages.append(String(localized: "\(overLimitCount) 条规则超过上限，未导入。")) }
            return messages
        }
    }

    private struct ImportKey: Hashable {
        let pattern: String
        let replacement: String
        let isRegex: Bool
        let bookScope: String?
        let scopeTitle: Bool
        let scopeContent: Bool

        init(_ rule: ReaderFilterRule) {
            pattern = rule.pattern
            replacement = rule.replacement
            isRegex = rule.isRegex
            bookScope = rule.bookScope?.key
            scopeTitle = rule.scopeTitle
            scopeContent = rule.scopeContent
        }
    }

    func importRules(_ rules: [ReaderFilterRule]) -> ImportResult {
        var seen = Set(config.rules.map(ImportKey.init))
        let fresh = rules.filter { seen.insert(ImportKey($0)).inserted }
        var limits = RuleCapacity(rules: config.rules)
        let added = fresh.filter { limits.reserveSlot(for: $0) }
        update { $0.rules.append(contentsOf: added) }
        return ImportResult(
            addedCount: added.count,
            duplicateCount: rules.count - fresh.count,
            overLimitCount: fresh.count - added.count
        )
    }

    /// 规则因超时被自动停用后发出；userInfo["names"] 是被停用规则的显示名，界面据此提示用户。
    static let didAutoDisableRulesNotification = Notification.Name("mtsk.readerContentFilter.didAutoDisableRules")

    private struct RuleCapacity {
        private var counts: [String?: Int] = [:]
        private var total: Int

        init(rules: [ReaderFilterRule], excluding id: UUID? = nil) {
            total = 0
            for rule in rules where rule.id != id {
                counts[rule.bookScope?.key, default: 0] += 1
                total += 1
            }
        }

        mutating func reserveSlot(for rule: ReaderFilterRule) -> Bool {
            let key = rule.bookScope?.key
            guard total < ReaderFilterConfig.maxStoredRuleCount,
                  counts[key, default: 0] < ReaderFilterConfig.maxRuleCountPerScope else { return false }
            counts[key, default: 0] += 1
            total += 1
            return true
        }
    }

    @discardableResult
    func save(_ rule: ReaderFilterRule) -> Bool {
        var limits = RuleCapacity(rules: config.rules, excluding: rule.id)
        guard limits.reserveSlot(for: rule) else { return false }
        return update { config in
            if let index = config.rules.firstIndex(where: { $0.id == rule.id }) {
                config.rules[index] = rule
            } else {
                config.rules.append(rule)
            }
        }
    }

    /// 正文处理时超时的规则：停用并保存（与 Android 一致），设置页里能看到并重新打开。
    /// 停用是静默改用户设置，必须告诉用户，否则只会觉得「过滤不起作用了」。
    func disableRules(_ ids: Set<UUID>) {
        let names = config.rules.filter { ids.contains($0.id) && $0.isEnabled }.map(\.displayName)
        let changed = update { config in
            for index in config.rules.indices where ids.contains(config.rules[index].id) {
                config.rules[index].isEnabled = false
            }
        }
        guard changed, !names.isEmpty else { return }
        NotificationCenter.default.post(name: Self.didAutoDisableRulesNotification, object: self, userInfo: ["names": names])
    }

    /// 自动停用的提示文案。
    static func autoDisabledMessage(names: [String]) -> String {
        let place = "可在 阅读设置 → 更多 → 过滤 中重新打开"
        if names.count == 1, let name = names.first {
            let shown = name.count > 20 ? String(name.prefix(20)) + "…" : name
            return "过滤规则「\(shown)」匹配太慢，已停用，\(place)"
        }
        return "\(names.count) 条过滤规则匹配太慢，已停用，\(place)"
    }

    /// 修改配置。只有真的变了才返回 true，调用方据此决定是否重载章节。
    @discardableResult
    func update(_ transform: (inout ReaderFilterConfig) -> Void) -> Bool {
        var next = config
        transform(&next)
        guard next.rules.count <= ReaderFilterConfig.maxStoredRuleCount else { return false }
        next.disableUnsupportedScriptRules()
        guard next != config else { return false }
        config = next
        if let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: ReaderContentFilterSnapshot.defaultsKey)
        }
        if publishesToSnapshot { ReaderContentFilterSnapshot.shared.publish(next) }
        return true
    }
}

private extension ReaderFilterConfig {
    mutating func disableUnsupportedScriptRules() {
        for index in rules.indices where rules[index].isEnabled && rules[index].usesUnsupportedScript {
            rules[index].isEnabled = false
        }
    }
}
