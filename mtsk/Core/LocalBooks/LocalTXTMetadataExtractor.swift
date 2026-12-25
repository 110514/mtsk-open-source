import Foundation

struct LocalTXTExtractedMetadata: Equatable, Sendable {
    let title: String
    let author: String
    let introduction: String?
}

enum LocalTXTMetadataExtractor {
    private static let maximumHeaderCharacters = 6_000
    private static let maximumHeaderLines = 60
    private static let maximumIntroCharacters = 1_200
    private static let minimumIntroCharacters = 6

    private static let knownTagWords: [String] = [
        "完结", "全本", "精校", "校对", "无删减", "TXT", "全集", "未删节", "番外",
        "连载", "VIP", "精排", "完整版", "出版", "合集", "长篇", "短篇", "耽美",
        "言情", "玄幻", "仙侠", "科幻", "都市", "悬疑", "武侠", "历史", "轻小说",
        "同人", "现代", "古代"
    ]

    private static let duplicateParenSuffixRegex = try? NSRegularExpression(
        pattern: #"[ \t　]*[（(]\d{1,3}[）)]$"#
    )
    private static let filenameAuthorRegex = try? NSRegularExpression(
        pattern: #"^(.+?)(?:[ \t　_\-—]*作者[ \t　]*[:：][ \t　]*|(?:[ \t　_\-—]+|(?<=[》】\)）]))(?:作者[ \t　]+|著[ \t　]*[:：][ \t　]*))([^\s()（）\[\]【】《》]{1,24})(?:[ \t　]+\d{1,2})?$"#,
        options: [.caseInsensitive]
    )
    private static let filenameBracketAuthorRegex = try? NSRegularExpression(
        pattern: #"^(.+?)[ \t　]*[（(\[【](?:作者[ \t　:：]*([^\s()（）\[\]【】《》]{1,24})|([^\s()（）\[\]【】《》]{1,16})[ \t　]*著)[）)\]】](?:[ \t　]+\d{1,2})?$"#,
        options: [.caseInsensitive]
    )
    private static let filenameByAuthorRegex = try? NSRegularExpression(
        pattern: #"^(.+?)(?:[ \t　_\-—]+|(?<=[》】\)）]))by[ \t　:：]+([^\s()（）\[\]【】《》]{1,24})(?:[ \t　]+\d{1,2})?$"#,
        options: [.caseInsensitive]
    )
    private static let filenameSuffixZhuAuthorRegex = try? NSRegularExpression(
        pattern: #"^(.+?)[ \t　_\-—]+([^\s()（）\[\]【】《》]{2,16})[ \t　]*著(?:[ \t　]+\d{1,2})?$"#
    )
    private static let leadingBracketRegex = try? NSRegularExpression(
        pattern: #"^[【\[]([^】\]]{1,20})[】\]][ \t　]*(.+)$"#
    )
    private static let bracketNoiseRegex = try? NSRegularExpression(
        pattern: #"[（(\[【][^）)\]\】]{0,20}(?:完结|全本|精校|校对|无删减|未删节|完整版|全集|TXT|番外|精排|连载|出版|合集)[^）)\]\】]{0,20}[）)\]】]"#,
        options: [.caseInsensitive]
    )
    private static let trailingNoiseRegex = try? NSRegularExpression(
        pattern: #"(?:[ \t　_\-—]+(?:已完结|完结|全本精校版?|全本|精校版?|校对版?|无删减版?|完整版|全集|TXT下载|TXT|番外全))+(?:[ \t　]+\d{1,2})?$"#,
        options: [.caseInsensitive]
    )
    private static let guillemetTitleRegex = try? NSRegularExpression(
        pattern: #"^《([^《》]{1,60})》(.*)$"#
    )
    private static let pureStatusSuffixRegex = try? NSRegularExpression(
        pattern: #"^(?:(?:[ \t　_\-—·]*(?:已完结|完结|全本|精校版?|校对版?|无删减版?|未删节版?|完整版|全集|TXT下载|TXT|番外全|番外|精排|合集))+(?:[ \t　]+\d{1,2})?)?$"#,
        options: [.caseInsensitive]
    )
    private static let textAuthorRegex = try? NSRegularExpression(
        pattern: #"^[ \t　]*(?:作者|著|文[ \t　]*/|Author|By)[ \t　:：/]+(.{1,60})$"#,
        options: [.caseInsensitive]
    )
    private static let inlineTitleAuthorRegex = try? NSRegularExpression(
        pattern: #"^[^，。！？]{1,40}?(?:[ \t　]+|[》】\)）])[ \t　]*(?:作者|著)[ \t　]*[:：][ \t　]*(.{1,60})$"#
    )
    private static let authorTrailingCutoffRegex = try? NSRegularExpression(
        pattern: #"(?:[ \t　]*(?:状态|字数|分类|类型|来源|更新时间)[ \t　]*[:：]|[|｜]).*$"#
    )
    private static let introMarkerRegex = try? NSRegularExpression(
        pattern: #"^[ \t　]*(?:内容简介|作品简介|本书简介|书籍简介|内容大纲|内容介绍|文案|简介|Synopsis|Description)[ \t　:：]*(.*)$"#,
        options: [.caseInsensitive]
    )
    private static let introStopRegex = try? NSRegularExpression(
        pattern: #"^[ \t　]*(?:目录|正文|标签[:：]|分类[:：]|来源[:：]|声明[:：]|版权[:：]|本书由|本书来自|更多电子书|更多精校|整理附[:：]|搜索关键字[:：]|={3,}|-{3,})"#,
        options: [.caseInsensitive]
    )
    private static let defaultHeadingRegex = try? NSRegularExpression(
        pattern: LocalTXTChapterRuleSet.defaultRule.pattern,
        options: [.caseInsensitive]
    )

    static func extract(
        filenameTitle: String,
        sampleText: String,
        firstChapterUTF16Offset: Int? = nil
    ) -> LocalTXTExtractedMetadata {
        let filenameResult = parseFilename(filenameTitle)
        let headerResult = parseHeader(sampleText: sampleText, firstChapterUTF16Offset: firstChapterUTF16Offset)
        return LocalTXTExtractedMetadata(
            title: filenameResult.title,
            author: headerResult.author ?? filenameResult.author ?? "",
            introduction: headerResult.introduction
        )
    }

    private static let nonAuthorZhuSuffixes: Set<Character> = ["名", "原", "巨", "专"]

    private static func parseFilename(_ rawTitle: String) -> (title: String, author: String?) {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (trimmed, nil) }

        var working = removingMatches(of: duplicateParenSuffixRegex, in: trimmed)
        working = removingMatches(of: bracketNoiseRegex, in: working)
        working = removingMatches(of: trailingNoiseRegex, in: working)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let extracted = extractFilenameAuthor(from: working)
        working = extracted.author != nil
            ? removingMatches(of: trailingNoiseRegex, in: extracted.title)
            : extracted.title
        working = working
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "_-—·　")))

        if let match = firstMatch(guillemetTitleRegex, in: working), match.numberOfRanges >= 3 {
            let inner = substring(of: working, range: match.range(at: 1))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = substring(of: working, range: match.range(at: 2))
            if !inner.isEmpty, firstMatch(pureStatusSuffixRegex, in: suffix) != nil {
                working = inner
            }
        }

        return (working.isEmpty ? trimmed : working, extracted.author)
    }

    private static func extractFilenameAuthor(from text: String) -> (title: String, author: String?) {
        let trailingRules: [(NSRegularExpression?, (String, String) -> Bool)] = [
            (filenameAuthorRegex, { _, _ in true }),
            (filenameBracketAuthorRegex, { _, _ in true }),
            (filenameByAuthorRegex, { title, _ in shouldSplitByAuthorTitle(title) }),
            (filenameSuffixZhuAuthorRegex, { _, author in
                author.last.map { !nonAuthorZhuSuffixes.contains($0) } ?? false
            })
        ]
        for (regex, accepts) in trailingRules {
            guard let match = firstMatch(regex, in: text), match.numberOfRanges >= 3 else { continue }
            let title = substring(of: text, range: match.range(at: 1))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let rawAuthor: String
            if match.numberOfRanges >= 4 {
                let first = substring(of: text, range: match.range(at: 2))
                rawAuthor = first.isEmpty ? substring(of: text, range: match.range(at: 3)) : first
            } else {
                rawAuthor = substring(of: text, range: match.range(at: 2))
            }
            let author = rawAuthor.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty, !author.isEmpty, accepts(title, author) {
                return (title, author)
            }
        }
        if let match = firstMatch(leadingBracketRegex, in: text), match.numberOfRanges >= 3 {
            let bracketText = substring(of: text, range: match.range(at: 1))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let remainder = substring(of: text, range: match.range(at: 2))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !bracketText.isEmpty, !remainder.isEmpty, !isTagWord(bracketText) {
                return (remainder, bracketText)
            }
        }
        return (text, nil)
    }

    private static func parseHeader(
        sampleText: String,
        firstChapterUTF16Offset: Int?
    ) -> (author: String?, introduction: String?) {
        guard !sampleText.isEmpty else { return (nil, nil) }

        if let offset = firstChapterUTF16Offset, offset == 0 {
            return (nil, nil)
        }
        let nsText = sampleText as NSString
        var headerLimit = min(nsText.length, maximumHeaderCharacters)
        if let offset = firstChapterUTF16Offset, offset > 0 {
            headerLimit = min(headerLimit, offset)
        }
        let usesDefaultHeadingStop = firstChapterUTF16Offset == nil
        let header = nsText.substring(with: NSRange(location: 0, length: headerLimit))
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var nonEmptyLines: [String] = []
        nonEmptyLines.reserveCapacity(min(maximumHeaderLines, 32))
        for raw in header.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = LocalTXTChapterRuleDetector.normalizeHeadingCandidateLine(String(raw))
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "　")))
            guard !line.isEmpty else { continue }
            nonEmptyLines.append(line)
            if nonEmptyLines.count >= maximumHeaderLines { break }
        }

        var author: String?
        var introParagraphs: [String] = []
        var introLength = 0
        var inIntro = false

        for line in nonEmptyLines {
            if usesDefaultHeadingStop, isDefaultHeading(line) {
                break
            }
            if inIntro {
                if firstMatch(introStopRegex, in: line) != nil {
                    inIntro = false
                    continue
                }
                if let extracted = extractAuthor(from: line, allowInlineTitle: false) {
                    inIntro = false
                    if author == nil { author = extracted }
                    continue
                }
                let remaining = maximumIntroCharacters - introLength
                guard remaining > 0 else { break }
                let clipped = line.count > remaining ? String(line.prefix(remaining)) : line
                introParagraphs.append(clipped)
                introLength += clipped.count
                continue
            }

            if author == nil, let extracted = extractAuthor(from: line) {
                author = extracted
                continue
            }

            if introParagraphs.isEmpty, let match = firstMatch(introMarkerRegex, in: line), match.numberOfRanges >= 2 {
                inIntro = true
                let inline = substring(of: line, range: match.range(at: 1))
                    .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ":：　")))
                if !inline.isEmpty {
                    let clipped = inline.count > maximumIntroCharacters ? String(inline.prefix(maximumIntroCharacters)) : inline
                    introParagraphs.append(clipped)
                    introLength += clipped.count
                }
            }
        }

        let joinedIntro = introParagraphs.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let introduction = joinedIntro.count >= minimumIntroCharacters ? joinedIntro : nil
        return (author, introduction)
    }

    private static func extractAuthor(from line: String, allowInlineTitle: Bool = true) -> String? {
        let match = firstMatch(textAuthorRegex, in: line)
            ?? (allowInlineTitle ? firstMatch(inlineTitleAuthorRegex, in: line) : nil)
        guard let match, match.numberOfRanges >= 2 else { return nil }
        var candidate = removingMatches(of: authorTrailingCutoffRegex, in: substring(of: line, range: match.range(at: 1)))
        candidate = candidate.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "：:　")))
        guard (1...30).contains(candidate.count), !candidate.contains("。") else { return nil }
        return candidate
    }

    private static func removingMatches(of regex: NSRegularExpression?, in text: String) -> String {
        guard let regex else { return text }
        return regex.stringByReplacingMatches(
            in: text,
            options: [],
            range: NSRange(text.startIndex..., in: text),
            withTemplate: ""
        )
    }

    private static func shouldSplitByAuthorTitle(_ title: String) -> Bool {
        if let last = title.last, "》】)）".contains(last) {
            return true
        }
        return title.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
    }

    private static func isTagWord(_ text: String) -> Bool {
        let upper = text.uppercased()
        return knownTagWords.contains { upper.contains($0.uppercased()) }
    }

    private static func isDefaultHeading(_ line: String) -> Bool {
        guard line.utf16.count <= 120, let regex = defaultHeadingRegex else { return false }
        let range = NSRange(line.startIndex..., in: line)
        return (regex.firstMatch(in: line, options: [], range: range)?.range.length ?? 0) > 0
    }

    private static func firstMatch(_ regex: NSRegularExpression?, in text: String) -> NSTextCheckingResult? {
        guard let regex else { return nil }
        return regex.firstMatch(in: text, options: [], range: NSRange(text.startIndex..., in: text))
    }

    private static func substring(of text: String, range: NSRange) -> String {
        guard range.location != NSNotFound, let swiftRange = Range(range, in: text) else { return "" }
        return String(text[swiftRange])
    }
}
