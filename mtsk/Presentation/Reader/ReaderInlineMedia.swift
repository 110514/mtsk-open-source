import Foundation
#if canImport(UIKit)
import UIKit
import CoreText
import ImageIO
import WebKit
import SwiftSoup

final class ReaderInlineMediaAttachment: NSObject, @unchecked Sendable {
    let dataURL: String
    let action: String
    let style: String
    let svg: String
    let naturalSize: CGSize
    let commentCount: String?
    let listedCommentCount: String?
    let bitmapData: Data?
    let alternativeText: String?
    init?(source: String) {
        if source.hasPrefix("data:image/jpeg;base64,") {
            let prefix = "data:image/jpeg;base64,"
            guard let comma = source.dropFirst(prefix.count).firstIndex(of: ","),
                  let optionsData = String(source[source.index(after: comma)...]).data(using: .utf8),
                  let options = try? JSONSerialization.jsonObject(with: optionsData) as? [String: String],
                  let action = options["click"],
                  action.hasPrefix("local-image:") || action.hasPrefix("local-pdf:") || action.hasPrefix("local-epub-media:"),
                  comma.utf16Offset(in: source) <= 24 * 1024 * 1024,
                  let bytes = Data(base64Encoded: String(source[source.index(source.startIndex, offsetBy: prefix.count)..<comma])),
                  bytes.count <= 16 * 1024 * 1024,
                  let image = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
                  let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
                  width.doubleValue > 0, height.doubleValue > 0 else { return nil }
            self.dataURL = String(source[..<comma]); self.action = action
            self.style = "full"; self.svg = ""; self.commentCount = nil; self.listedCommentCount = nil
            self.bitmapData = bytes; self.alternativeText = options["alt"]
            self.naturalSize = CGSize(width: width.doubleValue, height: height.doubleValue)
            return
        }
        bitmapData = nil
        guard let prefix = Self.svgDataPrefix(in: source),
              let comma = source.dropFirst(prefix.count).firstIndex(of: ",") else { return nil }
        let rawOptions = String(source[source.index(after: comma)...])
        guard let options = Self.parseOptions(rawOptions),
              let rawAction = (options["click"] as? String) ?? (options["js"] as? String) else { return nil }
        let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !action.isEmpty else { return nil }
        let rawDataURL = String(source[..<comma])
        let base64Payload = String(rawDataURL.dropFirst(prefix.count))
        let compactPayload = base64Payload.filter { !$0.isWhitespace && !$0.isNewline }
        guard rawDataURL.count <= 1_400_000,
              !compactPayload.isEmpty,
              let svgData = Data(base64Encoded: compactPayload, options: .ignoreUnknownCharacters),
              svgData.count <= 1_000_000, let svg = String(data: svgData, encoding: .utf8) else { return nil }
        if prefix.lowercased() == "data:;base64,", svg.range(of: "<svg", options: .caseInsensitive) == nil {
            return nil
        }
        dataURL = "data:image/svg+xml;base64,\(compactPayload)"
        self.svg = svg; self.action = action
        self.alternativeText = options["alt"] as? String
        style = options["style"] as? String ?? "text"
        let extractedCount = style.lowercased() == "text" ? Self.extractNumericCount(from: svg) : nil
        // Render all inline text-style numeric comment badges with the unified
        // native speech-bubble renderer instead of offscreen WebKit snapshots.
        commentCount = extractedCount
        listedCommentCount = extractedCount
        func dimension(_ name: String) -> CGFloat? {
            let expression = try? NSRegularExpression(pattern: "(?i)\\b\(name)\\s*=\\s*[\"']([0-9.]+)(?:px|pt)?[\"']")
            guard let match = expression?.firstMatch(in: svg, range: NSRange(location: 0, length: (svg as NSString).length)),
                  let number = Double((svg as NSString).substring(with: match.range(at: 1))), number > 0 else { return nil }
            return CGFloat(number)
        }
        let viewBoxPattern = try? NSRegularExpression(pattern: #"(?i)\bviewBox=["']\s*[-0-9.]+[ ,]+[-0-9.]+[ ,]+([0-9.]+)[ ,]+([0-9.]+)"#)
        let match = viewBoxPattern?.firstMatch(in: svg, range: NSRange(location: 0, length: (svg as NSString).length))
        let boxWidth = match.flatMap { Double((svg as NSString).substring(with: $0.range(at: 1))) }.map { CGFloat($0) }
        let boxHeight = match.flatMap { Double((svg as NSString).substring(with: $0.range(at: 2))) }.map { CGFloat($0) }
        naturalSize = CGSize(width: dimension("width") ?? max(1, boxWidth ?? 1080), height: dimension("height") ?? max(1, boxHeight ?? 1080))
    }

    private static let svgTextElementRegex = try! NSRegularExpression(pattern: #"(?is)<text\b[^>]*>(.*?)</text>"#)
    private static let innerTagRegex = try! NSRegularExpression(pattern: #"<[^>]+>"#)

    private static func svgDataPrefix(in source: String) -> String? {
        let lowercased = source.lowercased()
        let prefixes = [
            "data:image/svg+xml;base64,",
            "data:image/svg+xml;charset=utf-8;base64,",
            "data:;base64,"
        ]
        for prefix in prefixes where lowercased.hasPrefix(prefix) {
            return String(source.prefix(prefix.count))
        }
        return nil
    }

    private static func extractNumericCount(from svg: String) -> String? {
        let ns = svg as NSString
        for match in svgTextElementRegex.matches(in: svg, range: NSRange(location: 0, length: ns.length)) {
            let inner = ns.substring(with: match.range(at: 1))
            let plain = innerTagRegex.stringByReplacingMatches(
                in: inner,
                range: NSRange(location: 0, length: (inner as NSString).length),
                withTemplate: ""
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            if plain.range(of: #"^[0-9]{1,4}\+?$"#, options: .regularExpression) != nil {
                return plain
            }
        }
        return nil
    }

    private static func parseOptions(_ rawOptions: String) -> [String: Any]? {
        if let data = rawOptions.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return object
        }
        guard let unescaped = try? Entities.unescape(rawOptions),
              unescaped != rawOptions,
              let data = unescaped.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    func size(fontSize: CGFloat, maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        if let commentCount {
            let bodyHeight = ReaderInlineMedia.commentBubbleBodyHeight(forFontSize: fontSize)
            let tailHeight = ReaderInlineMedia.commentBubbleTailHeight(forBodyHeight: bodyHeight)
            let rawHeight = bodyHeight + tailHeight
            let countFont = ReaderInlineMedia.commentCountFont(forBodyHeight: bodyHeight)
            let textWidth = (commentCount as NSString).size(withAttributes: [.font: countFont]).width
            let horizontalPadding = max(5.2, bodyHeight * 0.38)
            let rawWidth = max(bodyHeight * 1.48, ceil(textWidth + horizontalPadding * 2))
            let scale = min(1, maxWidth / rawWidth, maxHeight / rawHeight)
            return CGSize(width: max(1, rawWidth * scale), height: max(1, rawHeight * scale))
        }
        if action.hasPrefix("local-epub-media:") {
            let safeWidth = max(1, maxWidth)
            let safeHeight = max(1, maxHeight)
            if bitmapData == nil && naturalSize.height <= 90 {
                return CGSize(width: safeWidth, height: min(naturalSize.height, safeHeight))
            }
            let availableHeight = max(1, safeHeight - fontSize * 2)
            let minVideoHeight = min(140, availableHeight)
            let maxMediaHeight = min(max(140, safeHeight * 0.52), availableHeight)
            let idealHeight = safeWidth * naturalSize.height / max(1, naturalSize.width)
            let cappedHeight = min(max(idealHeight, minVideoHeight), maxMediaHeight)
            return CGSize(width: safeWidth, height: max(1, cappedHeight))
        }
        let height = style.lowercased() == "full" ? maxWidth * naturalSize.height / naturalSize.width
            : fontSize * (style == "TEXT" ? 1.25 : 0.85)
        let scale = min(height / naturalSize.height, maxWidth / naturalSize.width, (bitmapData == nil ? maxHeight : max(1, maxHeight - fontSize * 2)) / naturalSize.height)
        return CGSize(width: max(1, naturalSize.width * scale), height: max(1, naturalSize.height * scale))
    }
}

@MainActor protocol ReaderInlineCustomMediaView: UIView {
    func stopInlineMediaPlayback()
}

typealias ReaderInlineMediaViewFactory = @MainActor (ReaderInlineMediaAttachment, CGRect, String) -> UIView?

enum ReaderInlineMedia {
    static func isControlTouch(_ touch: UITouch) -> Bool {
        var view = touch.view
        while let current = view {
            if current is UIControl { return true }
            view = current.superview
        }
        return false
    }
    static let attribute = NSAttributedString.Key("mtsk.reader.inline-media")
    static let runLayoutAttribute = NSAttributedString.Key("mtsk.reader.inline-media-layout")
    static let commentBubbleTailRatio: CGFloat = 0.16 / 1.16

    static func commentBubbleBodyHeight(forFontSize fontSize: CGFloat) -> CGFloat {
        min(max(fontSize * 0.72, 13), 20)
    }

    static func commentBubbleTailHeight(forBodyHeight bodyHeight: CGFloat) -> CGFloat {
        max(2.2, bodyHeight * 0.16)
    }

    static func commentCountFont(forBodyHeight bodyHeight: CGFloat) -> UIFont {
        .systemFont(ofSize: max(9.0, bodyHeight * 0.58), weight: .regular)
    }

    static func runLayout(
        for attachment: ReaderInlineMediaAttachment,
        font: UIFont? = nil,
        fontSize: CGFloat,
        maxWidth: CGFloat,
        maxHeight: CGFloat
    ) -> ReaderInlineMediaRunLayout {
        guard attachment.commentCount != nil else {
            let size = attachment.size(fontSize: fontSize, maxWidth: maxWidth, maxHeight: maxHeight)
            return ReaderInlineMediaRunLayout(leadingGap: 0, bubbleSize: size, ascent: size.height, descent: 0)
        }
        let rawLeadingGap = max(3.5, fontSize * 0.22)
        let availableWidth = max(1, maxWidth - rawLeadingGap)
        let bubbleSize = attachment.size(fontSize: fontSize, maxWidth: availableWidth, maxHeight: maxHeight)
        let leadingGap = max(0, min(rawLeadingGap, maxWidth - bubbleSize.width))
        let tailHeight = bubbleSize.height * commentBubbleTailRatio
        let bodyHeight = bubbleSize.height - tailHeight
        let ascender = font?.ascender ?? (fontSize * 0.86)
        let descender = font?.descender ?? (-fontSize * 0.14)
        let visualCenterY = (ascender + descender) * 0.5
        let ascent = max(1, visualCenterY + bodyHeight * 0.5)
        let descent = max(0, tailHeight + bodyHeight * 0.5 - visualCenterY)
        return ReaderInlineMediaRunLayout(leadingGap: leadingGap, bubbleSize: bubbleSize, ascent: ascent, descent: descent)
    }

    private static let paragraphTags = try! NSRegularExpression(pattern: #"(?i)</?(?:p|div|br|li|section|article)\b[^>]*>"#)
    private static let images = try! NSRegularExpression(pattern: "(?is)<(?:img|comment)\\b[^>]*>")
    private final class ParsedMedia: NSObject {
        let protectedHTML: String
        let attachments: [ReaderInlineMediaAttachment]
        init(protectedHTML: String, attachments: [ReaderInlineMediaAttachment]) {
            self.protectedHTML = protectedHTML
            self.attachments = attachments
        }
    }

    // NSCache is thread-safe. Parsed attachments are immutable; metrics/run
    // delegates are still built separately for each layout and font size.
    private static let parsedMediaCache: NSCache<NSString, ParsedMedia> = {
        let cache = NSCache<NSString, ParsedMedia>()
        cache.countLimit = 8
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    static let commentBubbleImageCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 128
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    static func clearParsedMediaCache() {
        parsedMediaCache.removeAllObjects()
        commentBubbleImageCache.removeAllObjects()
    }

    static func attachments(in html: String) -> [ReaderInlineMediaAttachment] {
        parsedMedia(in: html).attachments
    }

    private static func parsedMedia(in html: String) -> ParsedMedia {
        let key = html as NSString
        if let cached = parsedMediaCache.object(forKey: key) { return cached }
        let id = ReaderPerformance.begin("InlineMediaParse")
        defer { ReaderPerformance.end("InlineMediaParse", id: id) }
        let matches = images.matches(in: html, range: NSRange(location: 0, length: key.length))
        var attachments: [ReaderInlineMediaAttachment] = []
        var protectedRanges: [NSRange] = []
        for match in matches {
            let tag = key.substring(with: match.range)
            let attachment: ReaderInlineMediaAttachment?
            if tag.lowercased().hasPrefix("<comment") {
                attachment = nativeCommentAttachment(tag: tag)
            } else if let start = mediaPrefixRange(in: tag, includeBitmap: true),
                      let end = tag.range(of: "}", options: .backwards), end.upperBound > start.lowerBound {
                attachment = ReaderInlineMediaAttachment(source: String(tag[start.lowerBound..<end.upperBound]))
            } else {
                attachment = nil
            }
            if let attachment {
                attachments.append(attachment)
                protectedRanges.append(match.range)
            }
        }
        let protected = NSMutableString(string: html)
        for range in protectedRanges.reversed() { protected.replaceCharacters(in: range, with: "\u{fffc}") }
        let result = ParsedMedia(protectedHTML: protected as String, attachments: attachments)
        let mediaCost = attachments.reduce(0) { $0 + ($1.bitmapData?.count ?? 0) + $1.svg.utf8.count }
        parsedMediaCache.setObject(result, forKey: key, cost: key.length * 2 + protected.length * 2 + mediaCost)
        return result
    }

    private static func mediaPrefixRange(in text: String, includeBitmap: Bool) -> Range<String.Index>? {
        var prefixes = [
            "data:image/svg+xml;base64,",
            "data:image/svg+xml;charset=utf-8;base64,",
            "data:;base64,"
        ]
        if includeBitmap {
            prefixes.append("data:image/jpeg;base64,")
        }
        return prefixes.compactMap { text.range(of: $0, options: .caseInsensitive) }.min { $0.lowerBound < $1.lowerBound }
    }

    /// Apple-oriented sources expose paragraph comments as native tags,
    /// rather than img metadata. Preserve the action and decode HTML entities
    /// through the existing HTML library before entering the same reader flow.
    private static func nativeCommentAttachment(tag: String) -> ReaderInlineMediaAttachment? {
        guard let document = try? SwiftSoup.parseBodyFragment(tag),
              let element = try? document.select("comment").first(),
              let count = try? element.attr("count"),
              count.range(of: #"^[0-9]{1,8}\+?$"#, options: .regularExpression) != nil else { return nil }
        let rawAction = ((try? element.attr("onpress"))?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? ((try? element.attr("onclick"))?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        guard let action = rawAction else { return nil }
        let displayCount = (Int(count) ?? 0) > 999 ? "999+" : count
        let svg = "<svg xmlns='http://www.w3.org/2000/svg' width='48' height='28'><text>\(displayCount)</text></svg>"
        let metadata: [String: String] = [
            "click": action, "style": "text", "marker": "MTSKSourceComment:\(count)"
        ]
        guard let json = JSONSafeValue.string(from: metadata) else { return nil }
        return ReaderInlineMediaAttachment(source: "data:image/svg+xml;base64,\(Data(svg.utf8).base64EncodedString()),\(json)")
    }

    /// The canonical Android formatter strips custom comment tags and custom
    /// attributes like `onPress` on `<img>`. Convert the known Apple source's
    /// `<comment>` and `<img onPress>` tags to the supported img protocol before
    /// formatting, so pagination retains the action and its character slot.
    /// - Parameter includeInteractiveImages: also convert `<img onPress/onclick>`
    ///   tags. Native `<comment>` tags are converted for every source (the
    ///   conversion only fires on a numeric `count` plus an action, so plain
    ///   chapter HTML is untouched); interactive-image conversion stays
    ///   opt-in for the known aggregate sources, since ordinary chapter
    ///   images may carry click handlers that are not comment actions.
    static func preservingNativeComments(in html: String, includeInteractiveImages: Bool = true) -> String {
        let hasNativeComment = html.range(of: "<comment", options: .caseInsensitive) != nil
        let hasInteractiveImg = includeInteractiveImages
            && html.range(of: "<img", options: .caseInsensitive) != nil
            && (html.range(of: "onpress", options: .caseInsensitive) != nil
                || html.range(of: "onclick", options: .caseInsensitive) != nil)
        guard hasNativeComment || hasInteractiveImg else { return html }
        let result = NSMutableString(string: html)
        for match in images.matches(in: html, range: NSRange(location: 0, length: result.length)).reversed() {
            let tag = (html as NSString).substring(with: match.range)
            let lowered = tag.lowercased()
            if lowered.hasPrefix("<comment") {
                guard let media = nativeCommentAttachment(tag: tag), let count = media.commentCount,
                      let metadata = JSONSafeValue.string(from: [
                        "click": media.action, "style": media.style, "marker": "MTSKSourceComment:\(count)"
                      ]) else { continue }
                result.replaceCharacters(in: match.range, with: "<img src=\"\(media.dataURL),\(metadata)\">")
            } else if includeInteractiveImages, lowered.hasPrefix("<img"),
                      let replacement = preservedNativeInteractiveImageTag(tag) {
                result.replaceCharacters(in: match.range, with: replacement)
            }
        }
        return result as String
    }

    private static func preservedNativeInteractiveImageTag(_ tag: String) -> String? {
        guard tag.range(of: "onpress", options: .caseInsensitive) != nil
                || tag.range(of: "onclick", options: .caseInsensitive) != nil,
              let document = try? SwiftSoup.parseBodyFragment(tag),
              let element = try? document.select("img").first(),
              let rawSrc = (try? element.attr("src"))?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawSrc.isEmpty else { return nil }
        let rawAction = ((try? element.attr("onpress"))?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? ((try? element.attr("onclick"))?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        guard let action = rawAction else { return nil }
        if rawSrc.contains(",{"), rawSrc.hasSuffix("}") { return nil }
        let lowerSrc = rawSrc.lowercased()
        guard lowerSrc.hasPrefix("data:") || lowerSrc.hasPrefix("https://") || lowerSrc.hasPrefix("http://"),
              rawSrc.rangeOfCharacter(from: CharacterSet(charactersIn: "\"'<>{}\r\n")) == nil else {
            return nil
        }
        guard let metadata = JSONSafeValue.string(from: [
            "click": action, "style": "FULL"
        ]) else { return nil }
        return "<img src=\"\(rawSrc),\(metadata)\">"
    }
    struct ParagraphComment: Hashable {
        let excerpt: String
        let count: String
        let action: String
        var markup = ""
    }

    /// 正文里随段落返回的段评气泡（没有 ruleReview 的聚合源用这种方式），供段评面板列出。
    static func paragraphComments(in html: String) -> [ParagraphComment] {
        let key = html as NSString
        var result: [ParagraphComment] = []
        var previousEnd = 0
        for match in images.matches(in: html, range: NSRange(location: 0, length: key.length)) {
            defer { previousEnd = match.range.location + match.range.length }
            let tag = key.substring(with: match.range)
            let attachment: ReaderInlineMediaAttachment?
            if tag.lowercased().hasPrefix("<comment") {
                attachment = nativeCommentAttachment(tag: tag)
            } else if let start = mediaPrefixRange(in: tag, includeBitmap: false),
                      let end = tag.range(of: "}", options: .backwards), end.upperBound > start.lowerBound {
                attachment = ReaderInlineMediaAttachment(source: String(tag[start.lowerBound..<end.upperBound]))
            } else {
                attachment = nil
            }
            guard let attachment, let count = attachment.listedCommentCount else { continue }
            let before = key.substring(with: NSRange(location: previousEnd, length: match.range.location - previousEnd))
            let segmented = paragraphTags.stringByReplacingMatches(in: before, range: NSRange(before.startIndex..., in: before), withTemplate: "\n")
            let plain = segmented
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .components(separatedBy: .newlines).last?
                .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}"))) ?? ""
            let excerpt = plain.count > 40 ? "…" + plain.suffix(40) : plain
            result.append(ParagraphComment(excerpt: excerpt, count: count, action: attachment.action, markup: preservingNativeComments(in: tag)))
        }
        return result
    }

    /// Restore source-provided bubbles lost while cleaning markup only when their
    /// paragraph can be identified uniquely in both the source and the display text.
    static func restoringParagraphBubbles(in clean: String, from raw: String) -> String {
        guard raw != clean, !clean.isEmpty,
              raw.localizedCaseInsensitiveContains("<comment")
                || raw.localizedCaseInsensitiveContains("data:image/svg")
                || raw.localizedCaseInsensitiveContains("data:;base64,") else { return clean }
        let existing = Set(paragraphComments(in: clean).map(\.action))
        let comments = paragraphComments(in: raw).filter { !existing.contains($0.action) }
        guard !comments.isEmpty else { return clean }
        let byExcerpt = Dictionary(grouping: comments, by: \.excerpt)
        var lines = clean.components(separatedBy: "\n")
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}"))
        let excerpts = lines.map { line -> String in
            let text = line.trimmingCharacters(in: trimSet)
            return text.count > 40 ? "…" + text.suffix(40) : text
        }
        let counts = excerpts.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        for (index, excerpt) in excerpts.enumerated() where !excerpt.isEmpty && counts[excerpt] == 1 {
            guard let matched = byExcerpt[excerpt], matched.count == 1 else { continue }
            lines[index] += matched[0].markup
        }
        return lines.joined(separator: "\n")
    }

    static func protectingImages(in html: String) -> String {
        parsedMedia(in: html).protectedHTML
    }
    static func plainTitle(_ title: String) -> String {
        guard let range = mediaPrefixRange(in: title, includeBitmap: false) else { return title }
        return String(title[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolve visible text before choosing a title. The raw content title is
    /// kept separately for SVG/comment attachments and source compatibility.
    static func displayTitle(contentTitle: String, chapterTitle: String) -> String {
        let content = plainTitle(contentTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        if !content.isEmpty { return content }
        return plainTitle(chapterTitle).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func titleAttachment(_ title: String) -> ReaderInlineMediaAttachment? {
        guard let range = mediaPrefixRange(in: title, includeBitmap: false) else { return nil }
        return ReaderInlineMediaAttachment(source: String(title[range.lowerBound...]))
    }
    static func decorate(_ attributed: NSMutableAttributedString, html: String, fontSize: CGFloat, maxWidth: CGFloat, maxHeight: CGFloat, font: UIFont? = nil) {
        let media = attachments(in: html)
        let text = attributed.string as NSString
        var index = 0
        for offset in 0..<text.length where text.character(at: offset) == 0xfffc {
            guard index < media.count else { break }
            let attachment = media[index]; index += 1
            if attachment.style.lowercased() == "full" {
                let paragraphRange = text.paragraphRange(for: NSRange(location: offset, length: 1))
                if let style = attributed.attribute(.paragraphStyle, at: offset, effectiveRange: nil) as? NSParagraphStyle,
                   let copy = style.mutableCopy() as? NSMutableParagraphStyle {
                    copy.firstLineHeadIndent = 0
                    attributed.addAttribute(.paragraphStyle, value: copy, range: paragraphRange)
                }
            }
            let resolvedFont = font ?? (attributed.attribute(.font, at: offset, effectiveRange: nil) as? UIFont)
            let layout = runLayout(for: attachment, font: resolvedFont, fontSize: fontSize, maxWidth: maxWidth, maxHeight: maxHeight)
            let metrics = ReaderInlineMediaMetrics(layout: layout)
            var callbacks = CTRunDelegateCallbacks(version: kCTRunDelegateVersion1,
                dealloc: { Unmanaged<ReaderInlineMediaMetrics>.fromOpaque($0).release() },
                getAscent: { Unmanaged<ReaderInlineMediaMetrics>.fromOpaque($0).takeUnretainedValue().layout.ascent },
                getDescent: { Unmanaged<ReaderInlineMediaMetrics>.fromOpaque($0).takeUnretainedValue().layout.descent },
                getWidth: { Unmanaged<ReaderInlineMediaMetrics>.fromOpaque($0).takeUnretainedValue().layout.totalWidth })
            let pointer = Unmanaged.passRetained(metrics).toOpaque()
            guard let delegate = CTRunDelegateCreate(&callbacks, pointer) else {
                Unmanaged<ReaderInlineMediaMetrics>.fromOpaque(pointer).release(); continue
            }
            attributed.addAttributes([
                attribute: attachment,
                runLayoutAttribute: layout,
                NSAttributedString.Key(kCTRunDelegateAttributeName as String): delegate,
                .foregroundColor: UIColor.clear
            ], range: NSRange(location: offset, length: 1))
        }
    }
}

final class ReaderInlineMediaRunLayout: NSObject, @unchecked Sendable {
    let leadingGap: CGFloat
    let bubbleSize: CGSize
    let ascent: CGFloat
    let descent: CGFloat
    var totalWidth: CGFloat { leadingGap + bubbleSize.width }

    init(leadingGap: CGFloat, bubbleSize: CGSize, ascent: CGFloat, descent: CGFloat) {
        self.leadingGap = leadingGap
        self.bubbleSize = bubbleSize
        self.ascent = ascent
        self.descent = descent
    }
}

private final class ReaderInlineMediaMetrics {
    let layout: ReaderInlineMediaRunLayout
    init(layout: ReaderInlineMediaRunLayout) { self.layout = layout }
}

/// All numeric paragraph comment badges render natively using the reader's theme
/// with a compact speech-bubble outline. Other source images keep their SVG.
/// Each page owns only buttons and bitmaps, never its own WebView.
@MainActor final class ReaderInlineMediaButton: UIButton {
    var onAction: ((String) -> Void)?
    var commentColor: UIColor = .secondaryLabel {
        didSet {
            guard oldValue != commentColor else { return }
            renderedSize = .zero
            setNeedsLayout()
            if bounds.width > 0, bounds.height > 0, media?.commentCount != nil {
                renderIfNeeded()
            }
        }
    }
    var media: ReaderInlineMediaAttachment? {
        didSet {
            accessibilityIdentifier = media?.action.hasPrefix("local-") == true ? "reader.publication.media" : "reader.comment"
            accessibilityLabel = media?.alternativeText ?? media?.commentCount.map { "\($0)条评论" } ?? "评论"
            guard media?.dataURL != oldValue?.dataURL || media?.commentCount != oldValue?.commentCount else { return }
            generation += 1
            renderedSize = .zero
            setImage(nil, for: .normal)
            setNeedsLayout()
            if bounds.width > 0, bounds.height > 0, media?.commentCount != nil {
                renderIfNeeded()
            }
        }
    }
    private var renderedSize = CGSize.zero
    private var generation = 0
    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityLabel = "评论"
        accessibilityIdentifier = "reader.comment"
        imageView?.contentMode = .scaleAspectFit
        addTarget(self, action: #selector(activate), for: .touchUpInside)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard media?.commentCount != nil else { return super.point(inside: point, with: event) }
        let dx = max(0, (36 - bounds.width) / 2)
        let dy = max(0, (36 - bounds.height) / 2)
        return bounds.insetBy(dx: -dx, dy: -dy).contains(point)
    }
    override func layoutSubviews() { super.layoutSubviews(); renderIfNeeded() }
    override func didMoveToWindow() { super.didMoveToWindow(); renderIfNeeded() }
    private func renderIfNeeded() {
        guard let media, bounds.width > 0, bounds.height > 0,
              renderedSize != bounds.size else { return }
        if let count = media.commentCount {
            renderedSize = bounds.size
            generation += 1
            setImage(commentImage(count: count), for: .normal)
            return
        }
        if let bytes = media.bitmapData {
            renderedSize = bounds.size
            generation += 1
            let version = generation
            Task { [weak self] in
                let image = await Task.detached(priority: .userInitiated) { UIImage(data: bytes)?.preparingForDisplay() }.value
                guard let self, self.generation == version else { return }
                self.setImage(image, for: .normal)
            }
            return
        }
        guard let window else { return }
        renderedSize = bounds.size
        generation += 1
        let version = generation
        ReaderSVGImageRenderer.shared.image(media: media, size: bounds.size, in: window) { [weak self] image in
            guard let self, self.generation == version else { return }
            self.setImage(image, for: .normal)
        }
    }

    private func resolvedCommentStrokeColor() -> UIColor {
        commentColor.resolvedColor(with: traitCollection)
    }

    private func colorCacheKey(_ color: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return "\(Int((r * 255).rounded()))-\(Int((g * 255).rounded()))-\(Int((b * 255).rounded()))-\(Int((a * 255).rounded()))"
        }
        var w: CGFloat = 0
        if color.getWhite(&w, alpha: &a) {
            return "w\(Int((w * 255).rounded()))-\(Int((a * 255).rounded()))"
        }
        return "default"
    }

    private func commentImage(count: String) -> UIImage {
        let resolvedColor = resolvedCommentStrokeColor()
        let scale = max(1, traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale)
        let cacheKey = "\(count)|\(Int((bounds.width * 10).rounded()))x\(Int((bounds.height * 10).rounded()))|\(Int((scale * 10).rounded()))|\(colorCacheKey(resolvedColor))" as NSString
        if let cached = ReaderInlineMedia.commentBubbleImageCache.object(forKey: cacheKey) {
            return cached
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
            let width = bounds.width
            let height = bounds.height
            let strokeWidth: CGFloat = 1.0
            let inset = strokeWidth * 0.5 + 0.25
            let tailHeight = max(2.0, height * ReaderInlineMedia.commentBubbleTailRatio)

            let minX = inset
            let maxX = max(minX + 2, width - inset)
            let minY = inset
            let maxY = max(minY + 2, height - tailHeight - inset)
            let bodyHeight = maxY - minY
            let bodyWidth = maxX - minX
            let radius = min(bodyHeight * 0.46, bodyWidth * 0.34)

            // Bottom-left arc center and smooth rounded speech-bubble tail matching the reference style.
            let bottomLeftCenter = CGPoint(x: minX + radius, y: maxY - radius)
            let tailStartAngle: CGFloat = .pi * 0.68
            let tailLeftPoint = CGPoint(
                x: bottomLeftCenter.x + radius * cos(tailStartAngle),
                y: bottomLeftCenter.y + radius * sin(tailStartAngle)
            )
            let tailTipPoint = CGPoint(
                x: max(minX + 0.5, min(tailLeftPoint.x - bodyHeight * 0.04, minX + radius * 0.48)),
                y: height - inset
            )
            let tailRightX = min(maxX - radius, minX + radius + max(1.0, bodyHeight * 0.08))

            let path = UIBezierPath()
            path.move(to: CGPoint(x: minX + radius, y: minY))
            path.addLine(to: CGPoint(x: maxX - radius, y: minY))
            path.addArc(
                withCenter: CGPoint(x: maxX - radius, y: minY + radius),
                radius: radius,
                startAngle: -.pi / 2,
                endAngle: 0,
                clockwise: true
            )
            path.addLine(to: CGPoint(x: maxX, y: maxY - radius))
            path.addArc(
                withCenter: CGPoint(x: maxX - radius, y: maxY - radius),
                radius: radius,
                startAngle: 0,
                endAngle: .pi / 2,
                clockwise: true
            )
            path.addLine(to: CGPoint(x: tailRightX, y: maxY))
            path.addQuadCurve(
                to: tailTipPoint,
                controlPoint: CGPoint(
                    x: (tailRightX + tailTipPoint.x) * 0.48,
                    y: maxY + tailHeight * 0.42
                )
            )
            path.addQuadCurve(
                to: tailLeftPoint,
                controlPoint: CGPoint(
                    x: tailLeftPoint.x - bodyHeight * 0.02,
                    y: tailLeftPoint.y + tailHeight * 0.58
                )
            )
            path.addArc(
                withCenter: bottomLeftCenter,
                radius: radius,
                startAngle: tailStartAngle,
                endAngle: .pi,
                clockwise: true
            )
            path.addLine(to: CGPoint(x: minX, y: minY + radius))
            path.addArc(
                withCenter: CGPoint(x: minX + radius, y: minY + radius),
                radius: radius,
                startAngle: .pi,
                endAngle: -.pi / 2,
                clockwise: true
            )
            path.close()

            resolvedColor.setStroke()
            path.lineWidth = strokeWidth
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            path.stroke()

            let text = count as NSString
            let font = ReaderInlineMedia.commentCountFont(forBodyHeight: height - tailHeight)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: resolvedColor
            ]
            let textSize = text.size(withAttributes: attributes)
            text.draw(
                at: CGPoint(
                    x: (minX + maxX - textSize.width) / 2,
                    y: (minY + maxY - textSize.height) / 2
                ),
                withAttributes: attributes
            )
        }
        let imageCost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 4096
        ReaderInlineMedia.commentBubbleImageCache.setObject(image, forKey: cacheKey, cost: imageCost)
        return image
    }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.hasDifferentColorAppearance(comparedTo: traitCollection) == true {
            renderedSize = .zero
            setNeedsLayout()
        }
    }
    @objc private func activate() { if let media { onAction?(media.action) } }
}

/// Publication images are not controls: the shared reader must receive swipes that begin on them.
@MainActor final class ReaderPublicationMediaView: UIView {
    private let bitmap: ReaderInlineMediaButton
    init(bitmap: ReaderInlineMediaButton) {
        self.bitmap = bitmap
        super.init(frame: bitmap.frame)
        bitmap.frame = bounds
        bitmap.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        bitmap.isUserInteractionEnabled = false
        bitmap.accessibilityElementsHidden = true
        addSubview(bitmap)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = bitmap.accessibilityLabel
        accessibilityIdentifier = bitmap.accessibilityIdentifier
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(openOriginal)))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func accessibilityActivate() -> Bool { openOriginal(); return true }
    @objc private func openOriginal() {
        if let media = bitmap.media { bitmap.onAction?(media.action) }
    }
}

/// One local, script-disabled WebKit renderer, reused for SVG snapshots. The
/// source's other SVG images are preserved.
@MainActor final class ReaderSVGImageRenderer: NSObject, WKNavigationDelegate {
    static let shared = ReaderSVGImageRenderer()
    private struct Job { let key: String; let media: ReaderInlineMediaAttachment; let size: CGSize }
    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 96
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()
    private var pending: [Job] = []
    private var completions: [String: [(UIImage?) -> Void]] = [:]
    private var active: Job?
    private var activeNavigation: WKNavigation?
    private var generation = 0
    private var webView: WKWebView?
    private var idleTeardownTask: Task<Void, Never>?

    var hasActiveWebView: Bool {
        webView != nil
    }

    private func getOrCreateWebView() -> WKWebView {
        if let existing = webView {
            return existing
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        // The offscreen snapshot already uses the attachment's bounds. The window's
        // safe area would shrink short SVGs into the space below the status bar.
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.navigationDelegate = self; view.isOpaque = false; view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear; view.isUserInteractionEnabled = false
        webView = view
        return view
    }

    func image(media: ReaderInlineMediaAttachment, size: CGSize, in window: UIWindow?, completion: @escaping (UIImage?) -> Void) {
        idleTeardownTask?.cancel()
        idleTeardownTask = nil
        let key = ReaderContentFingerprint.make(for: media.dataURL) + "|\(Int(size.width * 2))x\(Int(size.height * 2))"
        if let image = cache.object(forKey: key as NSString) { completion(image); return }
        if completions[key] != nil { completions[key]?.append(completion); return }
        completions[key] = [completion]; pending.append(Job(key: key, media: media, size: size))
        let view = getOrCreateWebView()
        if view.superview == nil { window?.addSubview(view) }
        startNext()
    }
    private func startNext() {
        guard active == nil, !pending.isEmpty else { return }
        let job = pending.removeFirst(); active = job; generation += 1
        let version = generation
        let view = getOrCreateWebView()
        view.frame = CGRect(x: -job.size.width - 100, y: 0, width: job.size.width, height: job.size.height)
        let html = "<html><head><meta name='viewport' content='width=device-width,initial-scale=1'><meta http-equiv='Content-Security-Policy' content=\"default-src 'none'; img-src data:; style-src 'unsafe-inline'\"></head><body style='margin:0;background:transparent'><img style='width:100%;height:100%;object-fit:contain' src='\(job.media.dataURL)'></body></html>"
        activeNavigation = view.loadHTMLString(html, baseURL: nil)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if self.active?.key == job.key, self.generation == version { self.finish(nil) }
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let job = active, navigation === activeNavigation else { return }
        let version = generation
        let configuration = WKSnapshotConfiguration(); configuration.rect = CGRect(origin: .zero, size: job.size)
        webView.takeSnapshot(with: configuration) { [weak self] image, _ in
            guard let self, self.generation == version else { return }
            self.finish(image)
        }
    }
    private func finish(_ image: UIImage?) {
        guard let job = active else { return }
        if let image {
            let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? Int(job.size.width * job.size.height * 36)
            cache.setObject(image, forKey: job.key as NSString, cost: cost)
        }
        let callbacks = completions.removeValue(forKey: job.key) ?? []
        active = nil; activeNavigation = nil; webView?.stopLoading()
        callbacks.forEach { $0(image) }; startNext()
        if active == nil && pending.isEmpty {
            webView?.removeFromSuperview()
            scheduleIdleTeardown()
        }
    }

    func scheduleIdleTeardown(delay: TimeInterval = 30) {
        idleTeardownTask?.cancel()
        idleTeardownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            if self.active == nil && self.pending.isEmpty {
                self.teardownWebView()
            }
        }
    }

    func teardownWebView() {
        idleTeardownTask?.cancel()
        idleTeardownTask = nil
        active = nil
        activeNavigation = nil
        pending.removeAll()
        completions.removeAll()
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
    }

    func clearMemory() {
        cache.removeAllObjects()
        teardownWebView()
    }
}
#endif
