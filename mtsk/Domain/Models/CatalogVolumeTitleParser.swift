import Foundation

/// Pure title helpers for recognizing standalone volume headings (used for
/// non-readable divider rows, flat EPUB volume pages, and legacy local TXT
/// `" · "` volume prefixes).
enum CatalogVolumeTitleParser {
    private static let maximumVolumeTitleLength = 44
    private static let sentenceEndingCharacters = CharacterSet(charactersIn: "。！？；”」’")
    private static let chapterMarkerRegex = try! NSRegularExpression(
        pattern: #"(?:第[ \t　]*[0-9０-９A-Za-z一二三四五六七八九十百千万亿零〇两\-－—·\.]{1,12}[ \t　]*[章节回话幕节]|(?:^|[ \t　:：·\-—])[0-9０-９]{1,5}[ \t　]*[章节回话幕节]|\b(?:chapter|section|episode)[ \t]+(?:[0-9]{1,5}|[ivxlcdm]{1,8})\b)"#,
        options: [.caseInsensitive]
    )
    private static let chineseNumberedVolumeRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:正文|VIP卷?)[ \t　:：·\-—]+)?第[ \t　]*[0-9０-９一二三四五六七八九十百千万亿零〇两壹贰叁肆伍陆柒捌玖拾佰仟]{1,12}[ \t　]*(?:卷(?:$|[ \t　:：·\-—、\|｜/【（(《「].{0,32}$|(?![轴子发曲烟尺帘筒毯])[^，。；“”"『』「」\r\n]{1,20}$)|[部篇册辑](?:$|[ \t　:：·\-—、\|｜/【（(《「].{0,32}$))"#,
        options: [.caseInsensitive]
    )
    private static let chineseInvertedVolumeRegex = try! NSRegularExpression(
        pattern: #"^(?:[卷部][ \t　]*[0-9０-９一二三四五六七八九十百千万零〇两]{1,8}|[上中下前后终外]卷|[上中下]部|[前中后终外新]篇)(?:$|[ \t　:：·\-—、\|｜/【（(《「].{0,32}$)"#
    )
    private static let chineseNamedVolumeRegex = try! NSRegularExpression(
        pattern: #"^(?:正文卷|VIP卷|公众卷|作品相关|番外卷|外传卷|相关设定|设定卷)(?:$|[ \t　:：·\-—、\|｜/].{0,24}$)"#,
        options: [.caseInsensitive]
    )
    private static let englishVolumeRegex = try! NSRegularExpression(
        pattern: #"^(?:volume|vol\.?|book|part|arc)[ \t]+(?:[0-9]{1,5}|[ivxlcdm]{1,8}|one|two|three|four|five|six|seven|eight|nine|ten)(?:$|[ \t]*[:：.\-—·/][ \t]*.{0,40}$)"#,
        options: [.caseInsensitive]
    )
    private static let flatEPUBModifiedVolumeRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:正文|VIP卷?)[ \t　:：·\-—]+)?第[ \t　]*[0-9０-９一二三四五六七八九十百千万亿零〇两壹贰叁肆伍陆柒捌玖拾佰仟]{1,12}[ \t　]*卷[的之中里内是有与和]"#,
        options: [.caseInsensitive]
    )
    private static let chineseOrdinalCaptureRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:正文|VIP卷?)[ \t　:：·\-—]+)?第[ \t　]*([0-9０-９一二三四五六七八九十百千万亿零〇两壹贰叁肆伍陆柒捌玖拾佰仟]{1,12})[ \t　]*[卷部篇册辑]"#,
        options: [.caseInsensitive]
    )
    private static let invertedOrdinalCaptureRegex = try! NSRegularExpression(
        pattern: #"^[卷部][ \t　]*([0-9０-９一二三四五六七八九十百千万零〇两]{1,8})"#
    )
    private static let englishOrdinalCaptureRegex = try! NSRegularExpression(
        pattern: #"^(?:volume|vol\.?|book|part|arc)[ \t]+([0-9]{1,5}|[ivxlcdm]{1,8}|one|two|three|four|five|six|seven|eight|nine|ten)\b"#,
        options: [.caseInsensitive]
    )

    /// Fast pre-filter avoiding regex scans on ordinary chapter titles (e.g. "第123章 标题").
    static func mightContainVolumeMarker(_ title: String) -> Bool {
        if title.contains("卷") || title.contains("部") || title.contains("篇")
            || title.contains("册") || title.contains("辑") || title.contains("作品相关")
            || title.contains("相关设定") {
            return true
        }
        let lower = title.lowercased()
        return lower.contains("vol") || lower.contains("book") || lower.contains("part") || lower.contains("arc")
    }

    static func containsChapterMarker(_ raw: String) -> Bool {
        let range = NSRange(raw.startIndex..., in: raw)
        return chapterMarkerRegex.firstMatch(in: raw, options: [], range: range) != nil
    }

    static func unwrapMatchingBrackets(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "　")))
        guard trimmed.count >= 3, let first = trimmed.first, let last = trimmed.last else { return trimmed }
        let pairs: [(Character, Character)] = [("【", "】"), ("[", "]"), ("（", "）"), ("(", ")"), ("《", "》"), ("「", "」"), ("『", "』")]
        for (open, close) in pairs where first == open && last == close {
            let inner = String(trimmed.dropFirst().dropLast())
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "　")))
            if !inner.isEmpty, !inner.contains(close) {
                return inner
            }
        }
        return trimmed
    }

    static func isStandaloneVolumeTitle(_ raw: String) -> Bool {
        guard mightContainVolumeMarker(raw) else { return false }
        let candidate = unwrapMatchingBrackets(raw)
        guard !candidate.isEmpty, candidate.count <= maximumVolumeTitleLength else { return false }
        if let last = candidate.unicodeScalars.last, sentenceEndingCharacters.contains(last) {
            return false
        }
        let clauseMarks = candidate.reduce(0) { $0 + (($1 == "，" || $1 == "。") ? 1 : 0) }
        guard clauseMarks <= 1 else { return false }
        if containsChapterMarker(candidate) {
            return false
        }
        let range = NSRange(candidate.startIndex..., in: candidate)
        return chineseNumberedVolumeRegex.firstMatch(in: candidate, options: [], range: range) != nil
            || chineseInvertedVolumeRegex.firstMatch(in: candidate, options: [], range: range) != nil
            || chineseNamedVolumeRegex.firstMatch(in: candidate, options: [], range: range) != nil
            || englishVolumeRegex.firstMatch(in: candidate, options: [], range: range) != nil
    }

    /// Stricter check for flat EPUB navigation entries whose titles carry real XHTML links,
    /// rejecting noun phrases like "第一卷的秘密" or "第一卷中" while keeping headings like
    /// "第一卷 起源", "第一卷：起源", "第一卷起源", and "Volume 1: Dawn".
    static func isFlatEPUBVolumePageTitle(_ raw: String) -> Bool {
        guard isStandaloneVolumeTitle(raw) else { return false }
        let candidate = unwrapMatchingBrackets(raw)
        let range = NSRange(candidate.startIndex..., in: candidate)
        if flatEPUBModifiedVolumeRegex.firstMatch(in: candidate, options: [], range: range) != nil {
            return false
        }
        return true
    }

    /// Extracts an ordinal number when present (Arabic, fullwidth, Chinese, Roman, or English 1–10)
    /// to check monotonic volume ordering when inferring flat EPUB sections.
    static func volumeOrdinal(from raw: String) -> Int? {
        guard mightContainVolumeMarker(raw) else { return nil }
        let candidate = unwrapMatchingBrackets(raw)
        let ns = candidate as NSString
        let range = NSRange(location: 0, length: ns.length)

        if let match = chineseOrdinalCaptureRegex.firstMatch(in: candidate, options: [], range: range)
            ?? invertedOrdinalCaptureRegex.firstMatch(in: candidate, options: [], range: range),
           match.numberOfRanges >= 2 {
            let token = ns.substring(with: match.range(at: 1))
            return parseNumericOrdinal(token)
        }
        if let match = englishOrdinalCaptureRegex.firstMatch(in: candidate, options: [], range: range),
           match.numberOfRanges >= 2 {
            let token = ns.substring(with: match.range(at: 1)).lowercased()
            if let value = Int(token) { return value }
            if let word = englishWordValue(token) { return word }
            return parseRomanNumeral(token)
        }
        return nil
    }

    private static func parseNumericOrdinal(_ raw: String) -> Int? {
        let normalizedASCII = String(raw.unicodeScalars.map { scalar -> Character in
            if scalar.value >= 0xFF10 && scalar.value <= 0xFF19,
               let ascii = UnicodeScalar(scalar.value - 0xFF10 + 0x30) {
                return Character(ascii)
            }
            return Character(scalar)
        })
        if let intValue = Int(normalizedASCII), intValue >= 0 {
            return intValue
        }
        let digits: [Character: Int] = [
            "零": 0, "〇": 0,
            "一": 1, "壹": 1,
            "二": 2, "两": 2, "贰": 2,
            "三": 3, "叁": 3,
            "四": 4, "肆": 4,
            "五": 5, "伍": 5,
            "六": 6, "陆": 6,
            "七": 7, "柒": 7,
            "八": 8, "捌": 8,
            "九": 9, "玖": 9
        ]
        let units: [Character: Int] = [
            "十": 10, "拾": 10,
            "百": 100, "佰": 100,
            "千": 1000, "仟": 1000,
            "万": 10_000
        ]
        var total = 0
        var section = 0
        var current = 0
        var sawAny = false
        for char in normalizedASCII {
            if let digit = digits[char] {
                current = digit
                sawAny = true
            } else if let unit = units[char] {
                sawAny = true
                if unit == 10_000 {
                    section = (section + current) * unit
                    total += section
                    section = 0
                    current = 0
                } else {
                    let multiplier = current == 0 ? 1 : current
                    section += multiplier * unit
                    current = 0
                }
            } else {
                return nil
            }
        }
        return sawAny ? (total + section + current) : nil
    }

    private static func englishWordValue(_ word: String) -> Int? {
        switch word {
        case "one": return 1
        case "two": return 2
        case "three": return 3
        case "four": return 4
        case "five": return 5
        case "six": return 6
        case "seven": return 7
        case "eight": return 8
        case "nine": return 9
        case "ten": return 10
        default: return nil
        }
    }

    private static func parseRomanNumeral(_ raw: String) -> Int? {
        let values: [Character: Int] = ["i": 1, "v": 5, "x": 10, "l": 50, "c": 100, "d": 500, "m": 1000]
        var total = 0
        var previous = 0
        for char in raw.reversed() {
            guard let value = values[char] else { return nil }
            if value < previous {
                total -= value
            } else {
                total += value
                previous = value
            }
        }
        return total > 0 ? total : nil
    }

    /// Legacy local TXT importer joined volume and first chapter with `" · "` before
    /// `ChapterItem.volumeTitle` metadata existed (`LocalTXTChapterCatalog`).
    static func extractLegacyLocalTXTVolumePrefix(_ raw: String) -> (volume: String, chapterTitle: String)? {
        guard mightContainVolumeMarker(raw), let separator = raw.range(of: " · ") else { return nil }
        let vol = unwrapMatchingBrackets(String(raw[..<separator.lowerBound]))
        let rest = String(raw[separator.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !vol.isEmpty, !rest.isEmpty, isStandaloneVolumeTitle(vol), !isStandaloneVolumeTitle(rest) else {
            return nil
        }
        return (vol, rest)
    }

    static func stripRedundantVolumePrefix(_ title: String, volumeTitle: String) -> String? {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVolume = volumeTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedVolume.isEmpty, trimmedTitle.hasPrefix(trimmedVolume), trimmedTitle.count > trimmedVolume.count else {
            return nil
        }
        let remainder = trimmedTitle.dropFirst(trimmedVolume.count)
        guard let first = remainder.first else { return nil }
        let allowedSeparators = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "　·•｜|/:：-—"))
        guard first.unicodeScalars.allSatisfy({ allowedSeparators.contains($0) }) else { return nil }
        let cleaned = String(remainder).trimmingCharacters(in: allowedSeparators)
        return cleaned.isEmpty ? nil : cleaned
    }
}
