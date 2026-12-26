import Foundation

/// A TXT catalogue is derived from the original in bounded blocks. Chapters
/// keep their own identity and refer to UTF-8 ranges in one file per revision.
struct LocalTXTChapterCatalog {
    static let currentCatalogVersion = 2
    static let legacyDefaultPattern = "^[\\t 　]*(第.{1,16}[章节回卷部]|Chapter[\\t ]+\\d+).{0,50}$"
    static let defaultPattern = LocalTXTChapterRuleSet.defaultRule.pattern
    static let maximumChapterBytes = 512 * 1_024
    private static let chapterUnits = 16_000
    private static let maximumChapters = 100_000

    struct ReadingAnchor {
        let line: String
        let prefix: String?
        let expectedOffset: Int
    }

    struct PreviewSummary: Equatable, Sendable {
        let chapters: [LocalBook.Chapter]
        let averageChapterChars: Int
    }

    let chapters: [LocalBook.Chapter]
    let sourceUTF16Length: Int
    let restoredAnchorOffset: Int?
    let firstHeadingUTF16Offset: Int?
    let appliedPattern: String?
    let appliedReplacement: String?
    let matchedRuleID: String?

    var previewSummary: PreviewSummary {
        guard !chapters.isEmpty else {
            return PreviewSummary(chapters: [], averageChapterChars: 0)
        }
        let start = chapters.first?.sourceUTF16Offset ?? 0
        let totalChars = max(0, sourceUTF16Length - start)
        return PreviewSummary(chapters: chapters, averageChapterChars: totalChars / chapters.count)
    }

    static func readSampleText(
        from original: URL,
        maxBytes: Int = 512 * 1_024,
        forcedEncodingName: String? = nil
    ) throws -> String {
        let forced = forcedEncodingName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedForced = (forced?.isEmpty == false) ? forced : nil
        let source = try FileHandle(forReadingFrom: original)
        defer { try? source.close() }
        let fileSize = try source.seekToEnd()
        try source.seek(toOffset: 0)
        let sample = try source.read(upToCount: min(64 * 1_024, maxBytes)) ?? Data()
        if fileSize <= 64 * 1_024 {
            return try LocalTextEncodingDecoder.decodeText(sample, forcedEncodingName: normalizedForced)
        }
        func collect(using encoding: TextInput) throws -> String {
            var collected = ""
            try encoding.read(source, maxBytes: maxBytes) { chunk in
                collected += chunk
            }
            return collected.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        }
        if let normalizedForced {
            let input = try TextInput.forced(named: normalizedForced, sample: sample)
            do {
                let text = try collect(using: input)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw LocalBookImportError.invalid("使用 \(normalizedForced) 解码失败，请尝试切换其他文件编码。")
                }
                return text
            } catch is TextInput.DecodingFailure {
                throw LocalBookImportError.invalid("使用 \(normalizedForced) 解码失败，请尝试切换其他文件编码。")
            }
        }
        let input = try TextInput.detect(sample)
        do {
            let text = try collect(using: input)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw LocalTextEncodingDecoder.invalidTextError
            }
            return text
        } catch let failure as TextInput.DecodingFailure {
            guard input.bomBytes == 0, input.encoding == .utf8,
                  let encoding = LocalTextEncodingDecoder.guessLegacyStreamEncoding(failure.sample) else {
                throw LocalTextEncodingDecoder.invalidTextError
            }
            do {
                let text = try collect(using: TextInput(encoding: encoding, bomBytes: 0))
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw LocalTextEncodingDecoder.invalidTextError
                }
                return text
            } catch is TextInput.DecodingFailure {
                throw LocalTextEncodingDecoder.invalidTextError
            }
        }
    }

    static func detectRules(
        from original: URL,
        forcedEncodingName: String? = nil,
        rules: [LocalTXTChapterRule] = LocalTXTCustomRuleStore.effectiveRuleCatalog()
    ) throws -> [LocalTXTChapterRuleEvaluation] {
        let sample = try readSampleText(from: original, forcedEncodingName: forcedEncodingName)
        return LocalTXTChapterRuleDetector.evaluateAll(in: sample, rules: rules)
    }

    static func buildAutoWithSample(
        from original: URL,
        writingTo directory: URL? = nil,
        subdirectory: String = "",
        forcedEncodingName: String? = nil,
        rules: [LocalTXTChapterRule] = LocalTXTCustomRuleStore.effectiveRuleCatalog(),
        readingAnchor: ReadingAnchor? = nil
    ) throws -> (catalog: Self, sample: String) {
        let sample = try readSampleText(from: original, forcedEncodingName: forcedEncodingName)
        let catalog: Self
        if let best = LocalTXTChapterRuleDetector.detectBest(in: sample, rules: rules) {
            catalog = try buildCatalog(from: original, writingTo: directory, subdirectory: subdirectory,
                                       pattern: best.rule.pattern, replacement: best.rule.replacement,
                                       forcedEncodingName: forcedEncodingName,
                                       requireMatches: false, readingAnchor: readingAnchor,
                                       matchedRuleID: best.rule.id)
        } else {
            catalog = try buildCatalog(from: original, writingTo: directory, subdirectory: subdirectory,
                                       pattern: defaultPattern, replacement: "",
                                       forcedEncodingName: forcedEncodingName,
                                       requireMatches: false, readingAnchor: readingAnchor,
                                       matchedRuleID: nil)
        }
        return (catalog, sample)
    }

    static func build(from original: URL, writingTo directory: URL? = nil, subdirectory: String = "",
                      pattern: String = defaultPattern, replacement: String = "",
                      forcedEncodingName: String? = nil,
                      requireMatches: Bool = false, readingAnchor: ReadingAnchor? = nil,
                      legacyCompatibility: Bool = false) throws -> Self {
        try buildCatalog(from: original, writingTo: directory, subdirectory: subdirectory,
                         pattern: pattern, replacement: replacement,
                         forcedEncodingName: forcedEncodingName,
                         requireMatches: requireMatches, readingAnchor: readingAnchor,
                         matchedRuleID: legacyCompatibility ? nil : LocalTXTChapterRuleSet.matchingPreset(pattern: pattern, replacement: replacement)?.id,
                         legacyCompatibility: legacyCompatibility)
    }

    private static func buildCatalog(from original: URL, writingTo directory: URL? = nil, subdirectory: String = "",
                                     pattern: String, replacement: String,
                                     forcedEncodingName: String?,
                                     requireMatches: Bool, readingAnchor: ReadingAnchor?,
                                     matchedRuleID: String?,
                                     legacyCompatibility: Bool = false) throws -> Self {
        guard !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, pattern.utf16.count <= 1024 else {
            throw LocalBookImportError.invalid("请输入不超过 1024 字符的章节标题正则表达式。")
        }
        guard replacement.utf16.count <= 1024 else {
            throw LocalBookImportError.invalid("章节标题替换需不超过 1024 字符。")
        }
        let forced = forcedEncodingName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedForced = (forced?.isEmpty == false) ? forced : nil
        let heading: NSRegularExpression
        do { heading = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) }
        catch { throw LocalBookImportError.invalid("章节规则无效：\(error.localizedDescription)") }

        let source = try FileHandle(forReadingFrom: original)
        defer { try? source.close() }
        let isSmallFile = try source.seekToEnd() <= 64 * 1_024
        try source.seek(toOffset: 0)
        let sample = try source.read(upToCount: 64 * 1_024) ?? Data()
        let resources = directory.map {
            $0.appendingPathComponent("contents", isDirectory: true).appendingPathComponent(subdirectory, isDirectory: true)
        }
        if let resources {
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        }

        func read(using encoding: TextInput?) throws -> Self {
            var output: FileHandle?
            if let resources {
                let url = resources.appendingPathComponent(LocalBookFiles.txtChapterStorageName)
                try Data().write(to: url, options: .atomic)
                output = try FileHandle(forWritingTo: url)
            }
            defer { try? output?.close() }
            var writer = ChapterWriter(heading: heading, originalPattern: pattern, replacement: replacement,
                                       matchedRuleID: matchedRuleID, subdirectory: subdirectory,
                                       output: output, readingAnchor: readingAnchor,
                                       legacyCompatibility: legacyCompatibility)
            if let encoding {
                try encoding.read(source) { text in try writer.append(text) }
            } else {
                try writer.append(LocalTextEncodingDecoder.decodeText(sample, forcedEncodingName: normalizedForced))
            }
            let catalog = try writer.finish(requireMatches: requireMatches)
            try output?.close()
            output = nil
            return catalog
        }

        if isSmallFile { return try read(using: nil) }
        if let normalizedForced {
            let input = try TextInput.forced(named: normalizedForced, sample: sample)
            do {
                return try read(using: input)
            } catch is TextInput.DecodingFailure {
                throw LocalBookImportError.invalid("使用 \(normalizedForced) 解码失败，请尝试切换其他文件编码。")
            }
        }
        let input = try TextInput.detect(sample)
        do {
            return try read(using: input)
        } catch let failure as TextInput.DecodingFailure {
            // A legacy file can start with more than a sample of ASCII. Retry
            // from byte zero once, using the first block that ruled out UTF-8.
            guard input.bomBytes == 0, input.encoding == .utf8,
                  let encoding = LocalTextEncodingDecoder.guessLegacyStreamEncoding(failure.sample) else {
                throw LocalTextEncodingDecoder.invalidTextError
            }
            do { return try read(using: TextInput(encoding: encoding, bomBytes: 0)) }
            catch is TextInput.DecodingFailure { throw LocalTextEncodingDecoder.invalidTextError }
        }
    }

    private struct TextInput {
        struct DecodingFailure: Error {
            let sample: Data
        }

        let encoding: String.Encoding
        let bomBytes: Int

        static func forced(named name: String, sample: Data) throws -> Self {
            guard let encoding = LocalTextEncodingDecoder.encodingForStream(named: name) else {
                throw LocalBookImportError.invalid("不支持的文件编码：\(name)。")
            }
            return .init(encoding: encoding, bomBytes: LocalTextEncodingDecoder.bomLength(for: sample, encodingName: name))
        }

        static func detect(_ data: Data) throws -> Self {
            if data.starts(with: [0xFF, 0xFE, 0, 0]) { return .init(encoding: .utf32LittleEndian, bomBytes: 4) }
            if data.starts(with: [0, 0, 0xFE, 0xFF]) { return .init(encoding: .utf32BigEndian, bomBytes: 4) }
            if data.starts(with: [0xFF, 0xFE]) { return .init(encoding: .utf16LittleEndian, bomBytes: 2) }
            if data.starts(with: [0xFE, 0xFF]) { return .init(encoding: .utf16BigEndian, bomBytes: 2) }
            if data.starts(with: [0xEF, 0xBB, 0xBF]) { return .init(encoding: .utf8, bomBytes: 3) }
            if !data.isEmpty, !data.contains(0), decodeBlock(data, as: .utf8) != nil {
                return .init(encoding: .utf8, bomBytes: 0)
            }
            if data.contains(0) {
                for trim in 0...min(3, data.count - 1) {
                    guard let result = LocalTextEncodingDecoder.decode(data.dropLast(trim)),
                          let encoding = LocalTextEncodingDecoder.encodingForStream(named: result.encodingName) else { continue }
                    return .init(encoding: encoding, bomBytes: 0)
                }
            } else if let encoding = LocalTextEncodingDecoder.guessLegacyStreamEncoding(data) {
                return .init(encoding: encoding, bomBytes: 0)
            }
            throw LocalTextEncodingDecoder.invalidTextError
        }

        private static func decodeBlock(_ bytes: Data, as encoding: String.Encoding) -> (String, Int)? {
            // Every supported encoding uses at most four bytes per scalar.
            // Retain a possible unfinished scalar for the next disk read.
            for remainder in 0...min(3, bytes.count) {
                if let text = String(data: bytes.dropLast(remainder), encoding: encoding) {
                    return (text, remainder)
                }
            }
            return nil
        }

        func read(_ source: FileHandle, maxBytes: Int? = nil, append: (String) throws -> Void) throws {
            try source.seek(toOffset: UInt64(bomBytes))
            var remainder = Data()
            var totalRead = 0
            while try autoreleasepool(invoking: {
                try Task.checkCancellation()
                let chunkLimit: Int
                if let maxBytes {
                    let remaining = maxBytes - totalRead
                    guard remaining > 0 else { return false }
                    chunkLimit = min(128 * 1_024, remaining)
                } else {
                    chunkLimit = 128 * 1_024
                }
                guard let block = try source.read(upToCount: chunkLimit), !block.isEmpty else { return false }
                totalRead += block.count
                remainder.append(block)
                guard let (text, tailBytes) = Self.decodeBlock(remainder, as: encoding), !text.utf8.contains(0) else {
                    throw DecodingFailure(sample: remainder)
                }
                try append(text)
                remainder = Data(remainder.suffix(tailBytes))
                return true
            }) {
                // One pool per read bounds temporary NSString and NSData objects.
            }
            if maxBytes == nil {
                guard remainder.isEmpty else { throw DecodingFailure(sample: remainder) }
            }
        }
    }

    private struct ChapterWriter {
        let heading: NSRegularExpression
        let originalPattern: String
        let replacement: String
        let matchedRuleID: String?
        let subdirectory: String
        let output: FileHandle?
        let readingAnchor: ReadingAnchor?
        let legacyCompatibility: Bool
        private(set) var chapters: [LocalBook.Chapter] = []
        private var packedOffset: UInt64 = 0
        private var packedBuffer = Data()
        private var position = 0
        private var chapterStart = 0
        private var pendingLine = ""
        private var ongoingLongLine = false
        private var skipLineFeed = false
        private var matched = false
        private var firstHeadingOffset: Int?
        private var hasMatchedHeading = false
        private var consecutiveEmptyHeadings = 0
        private var pendingVolumeTitle: String?
        private var activeVolumeTitle: String?
        private var baseChapterTitle = "正文"
        private var continuationPart = 0
        private var title = "正文"
        private var paragraphs: [String] = []
        private var bodyUnits = 0
        private var bestAnchor: (offset: Int, confident: Bool)?

        private static let lineSeparators = CharacterSet(charactersIn: "\r\n")

        init(heading: NSRegularExpression, originalPattern: String, replacement: String,
             matchedRuleID: String?, subdirectory: String,
             output: FileHandle?, readingAnchor: ReadingAnchor?,
             legacyCompatibility: Bool = false) {
            self.heading = heading
            self.originalPattern = originalPattern
            self.replacement = replacement
            self.matchedRuleID = matchedRuleID
            self.subdirectory = subdirectory
            self.output = output
            self.readingAnchor = readingAnchor
            self.legacyCompatibility = legacyCompatibility
        }

        mutating func append(_ text: String) throws {
            let buffer = text as NSString
            let length = buffer.length
            var start = 0
            while start < length {
                if skipLineFeed {
                    skipLineFeed = false
                    if buffer.character(at: start) == 10 { start += 1; continue }
                }
                let remaining = NSRange(location: start, length: length - start)
                let end = buffer.rangeOfCharacter(from: Self.lineSeparators, options: [], range: remaining).location
                let lineEnd = end == NSNotFound ? length : end
                pendingLine += buffer.substring(with: NSRange(location: start, length: lineEnd - start))
                if end == NSNotFound {
                    if pendingLine.utf16.count >= LocalTXTChapterCatalog.chapterUnits * 2 {
                        try appendPendingLine(endsWithSeparator: false, incomplete: true)
                    }
                    break
                }
                try appendPendingLine(endsWithSeparator: true, incomplete: false)
                skipLineFeed = buffer.character(at: end) == 13
                start = end + 1
            }
        }

        mutating func finish(requireMatches: Bool) throws -> LocalTXTChapterCatalog {
            try appendPendingLine(endsWithSeparator: false, incomplete: false)
            try flush()
            guard !requireMatches || matched else { throw LocalBookImportError.invalid("未匹配到章节标题，请调整规则后预览。") }
            guard !chapters.isEmpty else { throw LocalBookImportError.invalid("TXT 没有可阅读的正文。") }
            try flushPackedBuffer()
            return .init(
                chapters: chapters,
                sourceUTF16Length: position,
                restoredAnchorOffset: bestAnchor?.offset,
                firstHeadingUTF16Offset: firstHeadingOffset,
                appliedPattern: matched ? originalPattern : nil,
                appliedReplacement: (matched && !replacement.isEmpty) ? replacement : nil,
                matchedRuleID: matched ? matchedRuleID : nil
            )
        }

        private mutating func appendPendingLine(endsWithSeparator: Bool, incomplete: Bool) throws {
            let line = pendingLine
            pendingLine = ""
            let raw = line as NSString
            let lineStart = position
            position += raw.length + (endsWithSeparator ? 1 : 0)
            recordAnchor(in: line, startingAt: lineStart)
            let isBlank = !line.unicodeScalars.contains {
                !CharacterSet.whitespaces.contains($0) && (legacyCompatibility || ($0 != "\u{FEFF}" && $0 != "\u{200B}"))
            }
            if !legacyCompatibility && isBlank {
                ongoingLongLine = incomplete
                return
            }
            let mayBeHeading = !ongoingLongLine && !incomplete && raw.length <= 256
            ongoingLongLine = incomplete
            if mayBeHeading, let value = try matchedHeadingTitle(for: line) {
                matched = true
                if firstHeadingOffset == nil { firstHeadingOffset = lineStart }
                if legacyCompatibility {
                    try flush()
                    chapterStart = lineStart
                    title = value
                    return
                }
                if paragraphs.isEmpty {
                    if hasMatchedHeading {
                        consecutiveEmptyHeadings += 1
                        if consecutiveEmptyHeadings == 1, LocalTXTChapterRuleDetector.isVolumeOnlyHeading(title) {
                            pendingVolumeTitle = title
                            activeVolumeTitle = title
                        } else if consecutiveEmptyHeadings >= 2 {
                            pendingVolumeTitle = nil
                            if chapters.isEmpty {
                                activeVolumeTitle = nil
                            }
                        }
                    } else if LocalTXTChapterRuleDetector.isVolumeOnlyHeading(value) {
                        activeVolumeTitle = value
                    }
                } else {
                    try flush()
                    consecutiveEmptyHeadings = 0
                    if LocalTXTChapterRuleDetector.isVolumeOnlyHeading(value) {
                        activeVolumeTitle = value
                    }
                }
                hasMatchedHeading = true
                chapterStart = lineStart
                continuationPart = 0
                if let volume = pendingVolumeTitle,
                   !LocalTXTChapterRuleDetector.isVolumeOnlyHeading(value),
                   !value.hasPrefix(volume) {
                    baseChapterTitle = "\(volume) · \(value)"
                    title = baseChapterTitle
                    pendingVolumeTitle = nil
                } else {
                    baseChapterTitle = value
                    title = value
                }
                return
            }
            if legacyCompatibility && isBlank { return }
            consecutiveEmptyHeadings = 0
            pendingVolumeTitle = nil
            if bodyUnits > LocalTXTChapterCatalog.chapterUnits { try startContinuation(at: lineStart) }

            var start = 0
            while start < raw.length {
                var end = min(start + LocalTXTChapterCatalog.chapterUnits, raw.length)
                if end < raw.length, (0xDC00...0xDFFF).contains(raw.character(at: end)) { end -= 1 }
                paragraphs.append(raw.substring(with: NSRange(location: start, length: end - start)))
                bodyUnits += end - start
                start = end
                if start < raw.length { try startContinuation(at: lineStart + start) }
            }
            if incomplete { try startContinuation(at: position) }
        }

        private mutating func recordAnchor(in line: String, startingAt start: Int) {
            guard let readingAnchor, !readingAnchor.line.isEmpty, line.contains(readingAnchor.line) else { return }
            let resolution = ReadAloudAnchor.locate(offset: readingAnchor.expectedOffset - start,
                                                    anchor: readingAnchor.line, prefix: readingAnchor.prefix, in: line)
            let offset = start + resolution.offset
            let confident = readingAnchor.prefix != nil && (resolution.confidence == .exact || resolution.confidence == .relocated)
            if let bestAnchor, bestAnchor.confident == confident {
                let expected = readingAnchor.expectedOffset
                guard abs(offset - expected) < abs(bestAnchor.offset - expected) else { return }
            } else if bestAnchor?.confident == true, !confident {
                return
            }
            bestAnchor = (offset, confident)
        }

        private func matchedHeadingTitle(for line: String) throws -> String? {
            if legacyCompatibility, originalPattern == LocalTXTChapterCatalog.legacyDefaultPattern {
                let trimmed = line.drop(while: { $0 == "\t" || $0 == " " || $0 == "　" })
                guard let first = trimmed.first, first == "第" || first == "c" || first == "C" else { return nil }
            }
            let candidate = legacyCompatibility ? line : LocalTXTChapterRuleDetector.normalizeHeadingCandidateLine(line)
            return try LocalTXTChapterRuleDetector.matchHeading(
                in: candidate,
                using: heading,
                replacement: replacement,
                normalizeTitle: !legacyCompatibility
            )
        }

        private mutating func startContinuation(at offset: Int) throws {
            try flush()
            chapterStart = offset
            if legacyCompatibility || !hasMatchedHeading || baseChapterTitle == "正文" {
                title = "正文 · \(chapters.count + 1)"
            } else {
                continuationPart += 1
                title = "\(baseChapterTitle)（续 \(continuationPart + 1)）"
            }
        }

        private mutating func flush() throws {
            guard !paragraphs.isEmpty else { return }
            try Task.checkCancellation()
            guard chapters.count < LocalTXTChapterCatalog.maximumChapters else {
                throw LocalBookImportError.invalid("TXT 目录超过 10 万章，请调整章节规则或拆分文件。")
            }
            let name = "chapter-\(chapters.count).html"
            var chapter = LocalBook.Chapter(path: subdirectory.isEmpty ? name : "\(subdirectory)/\(name)",
                                            title: title, sourceUTF16Offset: chapterStart,
                                            volumeTitle: activeVolumeTitle)
            if output != nil {
                let text = title + "\n" + paragraphs.joined(separator: "\n") + "\n"
                let bytes = text.utf8
                guard bytes.count <= LocalTXTChapterCatalog.maximumChapterBytes else {
                    throw LocalBookImportError.invalid("TXT 单章生成数据过大，请缩短章节标题替换规则。")
                }
                chapter.txtByteRange = .init(offset: packedOffset, length: bytes.count)
                packedOffset += UInt64(bytes.count)
                packedBuffer.append(contentsOf: bytes)
                if packedBuffer.count >= 512 * 1_024 { try flushPackedBuffer() }
            }
            chapters.append(chapter)
            paragraphs.removeAll(keepingCapacity: true)
            bodyUnits = 0
        }

        private mutating func flushPackedBuffer() throws {
            guard let output, !packedBuffer.isEmpty else { return }
            try output.write(contentsOf: packedBuffer)
            packedBuffer.removeAll(keepingCapacity: true)
        }
    }
}
