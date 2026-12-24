import Foundation

struct LocalTXTChapterRule: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let example: String
    let pattern: String
    let replacement: String
    let priority: Double
    let isAutoDetectable: Bool
    let accessibilityID: String?

    init(
        id: String,
        name: String,
        example: String,
        pattern: String,
        replacement: String = "",
        priority: Double,
        isAutoDetectable: Bool = true,
        accessibilityID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.example = example
        self.pattern = pattern
        self.replacement = replacement
        self.priority = priority
        self.isAutoDetectable = isAutoDetectable
        self.accessibilityID = accessibilityID
    }
}

struct LocalTXTChapterRuleEvaluation: Identifiable, Equatable, Sendable {
    let rule: LocalTXTChapterRule
    var id: String { rule.id }
    let effectiveChapterCount: Int
    let averageBodyChars: Int
    let score: Double
}

enum LocalTXTChapterRuleSet {
    static let defaultRule = LocalTXTChapterRule(
        id: "builtin.standard.default",
        name: "通用中英文章节（推荐）",
        example: "第一章 初遇 / 序章 往事 / 番外一 / Chapter 1: Beginning",
        pattern: #"^[ \t　]*(?:(?:正文|VIP卷?|最新章节)[ \t　:：·\-—]+)?(?:第[ \t　]*[0-9０-９一二三四五六七八九十百千万亿零〇两壹贰叁肆伍陆柒捌玖拾佰仟]{1,12}[ \t　]*[章节回卷部集篇话幕折册编辑](?:[ \t　:：·\-—、].{0,50}|[^，。；“”"『』「」\r\n]{0,36})?|(?:序章|序言|序幕|楔子|引子|前言|前传|后记|尾声|终章|终幕|大结局|番外|外传|感言|上架感言|完本感言|新书感言)(?:[ \t　:：·\-—、0-9０-９一二三四五六七八九十百千万零〇两(（\[【《].{0,40})?|Chapter[ \t]+(?:[0-9]{1,5}|[IVXLCDM]{1,8})(?:[ \t]*[:：.\-—·]?[ \t]+.{0,50}|[ \t]*))$"#,
        priority: 1.0
    )

    static let presets: [LocalTXTChapterRule] = [
        defaultRule,
        LocalTXTChapterRule(
            id: "builtin.bracketed.cn",
            name: "括号 / 书名号章节",
            example: "【第一章 初遇】 / 《第三回》 / （序章）",
            pattern: #"^[ \t　]*[【\[《（(〔「『][ \t　]*(?:第[ \t　]*[0-9０-９一二三四五六七八九十百千万亿零〇两]{1,12}[ \t　]*[章节回卷部集篇话幕折册编辑]|[0-9０-９]{1,5}|[一二三四五六七八九十百千万零〇两]{1,8}|序章|序言|楔子|引子|尾声|后记|终章|番外|外传)[^】\]》）)〕」』\r\n]{0,40}[】\]》）)〕」』](?:[ \t　:：·\-—].{0,40})?$"#,
            priority: 0.95
        ),
        LocalTXTChapterRule(
            id: "builtin.english.book",
            name: "英文书籍章节",
            example: "Chapter XII / Part 2 / Prologue / Epilogue",
            pattern: #"^[ \t　]*(?:(?:chapter|ch\.?|part|book|vol(?:ume)?\.?|section|act|appendix)[ \t]+(?:[0-9]{1,5}|[ivxlcdm]{1,8}|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|[a-z](?=$|[ \t:：.\-—]))|(?:prologue|epilogue|preface|foreword|introduction|prelude|interlude|afterword))(?:[ \t]*[:：.\-—·]?[ \t]+.{0,60}|[ \t]*)$"#,
            priority: 0.95
        ),
        LocalTXTChapterRule(
            id: "builtin.japanese.ln",
            name: "轻小说 / 日文话数",
            example: "第1話 / プロローグ / 幕間 / あとがき",
            pattern: #"^[ \t　]*(?:第[ \t　]*[0-9０-９一二三四五六七八九十百千零〇]{1,10}[ \t　]*[話幕章節部編篇]|プロローグ|エピローグ|インタールード|幕間|序話|終話|閑話|番外編|あとがき)(?:[ \t　:：·\-—「『【].{0,50}|[^。、「」\r\n]{0,36})?$"#,
            priority: 0.95
        ),
        LocalTXTChapterRule(
            id: "builtin.markdown.heading",
            name: "Markdown 标题",
            example: "# 第一章 / ## 节标题",
            pattern: #"^[ \t　]*#{1,4}[ \t]+[^\r\n]{1,60}$"#,
            priority: 0.90
        ),
        LocalTXTChapterRule(
            id: "builtin.flexible.cn",
            name: "扩展中文章节（含卷一 / 第1-2章）",
            example: "卷一 青云 / 第1-2章 / 章三",
            pattern: #"^[ \t　]*(?:第[ \t　]*[0-9０-９A-Za-z一二三四五六七八九十百千万亿零〇两\-－—·\.]{1,12}[ \t　]*[章节回卷部集篇话幕折](?:[ \t　:：·\-—、].{0,45}|[^，。；“”"\r\n]{0,32})?|[卷部章回集][ \t　]*[0-9０-９一二三四五六七八九十百千万零〇两]{1,8}(?:[ \t　:：·\-—、].{0,45}|$))$"#,
            priority: 0.85
        ),
        LocalTXTChapterRule(
            id: "builtin.symbol.heading",
            name: "特殊符号分节",
            example: "◆ 第一章 / === 序幕 ===",
            pattern: #"^[ \t　]*(?:[◆◇●○★☆■□▲△▼▽◎※✦✧❖]+[ \t　、.:：\-—]*[^，。；\r\n]{1,40}|(?:={3,}|\*{3,}|-{3,})[ \t　]*[^=*\-，。；\r\n]{1,40}[ \t　]*(?:={3,}|\*{3,}|-{3,}))$"#,
            priority: 0.80
        ),
        LocalTXTChapterRule(
            id: "builtin.cn.numeric",
            name: "中文数字序号",
            example: "一、标题 / （三）标题",
            pattern: #"^[ \t　]*(?:[（(][一二三四五六七八九十百千万零〇两]{1,8}[）)][ \t　:：·\-—、.]*[^，。；\r\n]{0,40}|[一二三四五六七八九十百千万零〇两]{1,8}[、.．:：][ \t　]*[^，。；\r\n]{0,40})$"#,
            priority: 0.72
        ),
        LocalTXTChapterRule(
            id: "builtin.numeric.prefix",
            name: "数字序号，如 1. 标题",
            example: "1. 标题 / 001 标题 / 12、标题",
            pattern: #"^[ \t　]*(?:[0-9０-９]{1,5}[.、．:：\-—][ \t　]*[^，。；\r\n]{1,45}|[0-9０-９]{1,5}[ \t　]+[^，。；0-9０-９\r\n][^，。；\r\n]{0,44})$"#,
            priority: 0.68,
            accessibilityID: "local.catalog.preset.numbered"
        )
    ]

    static func matchingPreset(pattern: String, replacement: String = "") -> LocalTXTChapterRule? {
        presets.first { $0.pattern == pattern && $0.replacement == replacement }
    }
}

enum LocalTXTChapterRuleDetector {
    static let minimumDetectionScore = 0.28

    private static let maximumCandidateLineLength = 120
    private static let shortChapterThreshold = 80
    private static let sentenceEndingCharacters = CharacterSet(charactersIn: "。，；”」’")
    private static let collapseWhitespaceRegex = try? NSRegularExpression(pattern: #"[ \t\u00A0　]+"#)
    private static let volumeContainerRegex = try? NSRegularExpression(
        pattern: #"^(?:(?:正文|VIP卷?)[ \t　:：·\-—]+)?(?:第[ \t　]*[0-9０-９一二三四五六七八九十百千万亿零〇两壹贰叁肆伍陆柒捌玖拾佰仟]{1,12}[ \t　]*[卷部篇册辑]|[卷部][ \t　]*[0-9０-９一二三四五六七八九十百千万零〇两]{1,8}|(?:volume|vol\.?|book|part)[ \t]+(?:[0-9]{1,5}|[ivxlcdm]{1,8}|one|two|three|four|five|six|seven|eight|nine|ten)(?:$|[ \t　:：·\-—]))"#,
        options: [.caseInsensitive]
    )
    private static let chapterMarkerRegex = try? NSRegularExpression(
        pattern: #"(?:[章节回话幕]|chapter|section)"#,
        options: [.caseInsensitive]
    )

    static func normalizeHeadingCandidateLine(_ line: String) -> String {
        var result = line
        while let first = result.unicodeScalars.first, first == "\u{FEFF}" || first == "\u{200B}" {
            result.removeFirst()
        }
        if result.contains("\u{00A0}") {
            result = result.replacingOccurrences(of: "\u{00A0}", with: " ")
        }
        return result
    }

    static func normalizeHeadingTitle(_ title: String) -> String {
        let cleaned = normalizeHeadingCandidateLine(title)
            .replacingOccurrences(of: "\u{200B}", with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "　")))
        guard !cleaned.isEmpty else { return cleaned }
        guard let regex = collapseWhitespaceRegex else { return cleaned }
        let range = NSRange(cleaned.startIndex..., in: cleaned)
        return regex.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: " ")
    }

    static func isVolumeOnlyHeading(_ title: String) -> Bool {
        let trimmed = normalizeHeadingTitle(title)
        guard !trimmed.isEmpty,
              let volumeRegex = volumeContainerRegex,
              let chapterRegex = chapterMarkerRegex else { return false }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        guard volumeRegex.firstMatch(in: trimmed, options: [], range: range) != nil else { return false }
        return chapterRegex.firstMatch(in: trimmed, options: [], range: range) == nil
    }

    static func evaluateAll(
        in sampleText: String,
        rules: [LocalTXTChapterRule] = LocalTXTChapterRuleSet.presets
    ) -> [LocalTXTChapterRuleEvaluation] {
        let lines = extractSampleLines(from: sampleText)
        let totalNonWhitespace = lines.reduce(0) { $0 + $1.nonWhitespaceCount }
        guard totalNonWhitespace > 0 else { return [] }

        return rules.compactMap { rule in
            evaluate(rule: rule, lines: lines, totalNonWhitespace: totalNonWhitespace)
        }
        .sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.rule.priority > rhs.rule.priority
        }
    }

    static func detectBest(
        in sampleText: String,
        rules: [LocalTXTChapterRule] = LocalTXTChapterRuleSet.presets
    ) -> LocalTXTChapterRuleEvaluation? {
        let candidates = rules.filter(\.isAutoDetectable)
        guard let best = evaluateAll(in: sampleText, rules: candidates).first,
              best.score >= minimumDetectionScore else { return nil }
        return best
    }

    private struct SampleLine {
        let normalized: String
        let nonWhitespaceCount: Int
    }

    private static func extractSampleLines(from text: String) -> [SampleLine] {
        var result: [SampleLine] = []
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for raw in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let candidate = normalizeHeadingCandidateLine(String(raw))
            let count = candidate.unicodeScalars.reduce(0) { partial, scalar in
                if CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar == "\u{FEFF}" || scalar == "\u{200B}" {
                    return partial
                }
                return partial + 1
            }
            if count > 0 {
                result.append(SampleLine(normalized: candidate, nonWhitespaceCount: count))
            }
        }
        return result
    }

    static func matchHeading(
        in line: String,
        using regex: NSRegularExpression,
        replacement: String,
        timeout: TimeInterval = 0.1,
        normalizeTitle: Bool = true
    ) throws -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        var found: NSTextCheckingResult?
        var timedOut = false
        regex.enumerateMatches(in: line, options: [.reportProgress], range: NSRange(line.startIndex..., in: line)) { match, _, stop in
            if Task.isCancelled || Date() >= deadline {
                timedOut = true
                stop.pointee = true
            } else if let match, match.range.length > 0 {
                found = match
                stop.pointee = true
            }
        }
        try Task.checkCancellation()
        guard !timedOut else {
            throw LocalBookImportError.invalid("章节规则匹配超时，请简化正则表达式。")
        }
        guard let found else { return nil }
        if !normalizeTitle {
            let originalTitle = line.trimmingCharacters(in: .whitespaces)
            guard !replacement.isEmpty else { return originalTitle }
            let value = regex.replacementString(for: found, in: line, offset: 0, template: replacement)
            let replaced = (line as NSString).replacingCharacters(in: found.range, with: value)
                .trimmingCharacters(in: .whitespacesAndNewlines).nonEmptySingleLine
            return replaced ?? originalTitle
        }
        let originalTitle = normalizeHeadingTitle(line)
        guard !replacement.isEmpty else { return originalTitle }
        let value = regex.replacementString(for: found, in: line, offset: 0, template: replacement)
        let replaced = normalizeHeadingTitle((line as NSString).replacingCharacters(in: found.range, with: value))
        return replaced.isEmpty ? originalTitle : replaced
    }

    private static func evaluate(
        rule: LocalTXTChapterRule,
        lines: [SampleLine],
        totalNonWhitespace: Int
    ) -> LocalTXTChapterRuleEvaluation? {
        guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]) else {
            return nil
        }

        var activeTitle: String?
        var activeBodyChars = 0
        var chapterBodyLengths: [Int] = []
        var effectiveTitles: [String] = []

        func finalizeActiveIfHasBody() {
            guard let title = activeTitle, activeBodyChars > 0 else { return }
            chapterBodyLengths.append(activeBodyChars)
            effectiveTitles.append(title)
            activeTitle = nil
            activeBodyChars = 0
        }

        for line in lines {
            let canMatch = line.normalized.utf16.count <= maximumCandidateLineLength
            let headingTitle: String?
            if canMatch {
                do {
                    headingTitle = try matchHeading(in: line.normalized, using: regex, replacement: rule.replacement, timeout: 0.05)
                } catch {
                    return nil
                }
            } else {
                headingTitle = nil
            }
            if let title = headingTitle {
                finalizeActiveIfHasBody()
                activeTitle = title
                activeBodyChars = 0
            } else if activeTitle != nil {
                activeBodyChars += line.nonWhitespaceCount
            }
        }
        finalizeActiveIfHasBody()

        let effectiveCount = chapterBodyLengths.count
        guard effectiveCount > 0 else {
            return LocalTXTChapterRuleEvaluation(
                rule: rule,
                effectiveChapterCount: 0,
                averageBodyChars: 0,
                score: 0
            )
        }

        let coveredBodyChars = chapterBodyLengths.reduce(0, +)
        let averageBodyChars = coveredBodyChars / effectiveCount
        let shortCount = chapterBodyLengths.filter { $0 < shortChapterThreshold }.count
        let shortRatio = Double(shortCount) / Double(effectiveCount)
        let cleanCount = effectiveTitles.filter(isCleanTitle).count
        let titleCleanliness = Double(cleanCount) / Double(effectiveCount)
        let coverage = Double(coveredBodyChars) / Double(max(totalNonWhitespace, 1))

        let rejected: Bool
        if effectiveCount == 1 {
            rejected = !(totalNonWhitespace <= 20_000 && rule.priority >= 0.90 && averageBodyChars >= shortChapterThreshold)
        } else if effectiveCount >= 3 && averageBodyChars < 100 {
            rejected = true
        } else if effectiveCount >= 4 && shortRatio > 0.55 {
            rejected = true
        } else {
            rejected = false
        }

        let score: Double
        if rejected {
            score = 0
        } else {
            let countScore = min(log2(Double(effectiveCount) + 1) / 5.0, 1.0)
            let lengthScore: Double
            switch averageBodyChars {
            case 300...25_000: lengthScore = 1.0
            case 150..<300: lengthScore = 0.65
            case 100..<150: lengthScore = 0.35
            case 25_001...60_000: lengthScore = 0.70
            case let value where value > 60_000: lengthScore = 0.40
            default: lengthScore = 0.15
            }
            let shortPenalty = max(0.2, 1.0 - shortRatio * 1.1)
            let cleanScore = 0.4 + 0.6 * titleCleanliness
            let coverageScore = 0.5 + 0.5 * min(max(coverage, 0), 1)
            score = (0.30 * countScore + 0.30 * lengthScore + 0.20 * cleanScore + 0.20 * coverageScore)
                * shortPenalty
                * rule.priority
        }

        return LocalTXTChapterRuleEvaluation(
            rule: rule,
            effectiveChapterCount: effectiveCount,
            averageBodyChars: averageBodyChars,
            score: score
        )
    }

    private static func isCleanTitle(_ title: String) -> Bool {
        guard title.count <= 48 else { return false }
        if let last = title.unicodeScalars.last, sentenceEndingCharacters.contains(last) {
            return false
        }
        let clauseMarks = title.reduce(0) { partial, character in
            (character == "，" || character == "。") ? partial + 1 : partial
        }
        return clauseMarks <= 1
    }
}
