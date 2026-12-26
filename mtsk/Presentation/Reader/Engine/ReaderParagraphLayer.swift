import Foundation

struct ReaderParagraphMark: Equatable, Sendable {
    let index: Int
    let end: Int
    let text: String

    static func resolve(in text: String, indexes: Set<Int>) async -> [Self] {
        make(in: text, indexes: indexes)
    }

    static func make(in text: String, indexes: Set<Int>) -> [Self] {
        guard let last = indexes.max(), last >= 0 else { return [] }
        let ns = text as NSString
        var result: [Self] = []
        var start = 0, index = 0
        while start < ns.length, index <= last {
            if Task.isCancelled { return [] }
            var next = 0, bodyEnd = 0
            ns.getLineStart(nil, end: &next, contentsEnd: &bodyEnd, for: NSRange(location: start, length: 0))
            guard next > start else { break }
            let line = NSRange(location: start, length: bodyEnd - start)
            start = next
            let first = ns.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, options: [], range: line)
            guard first.location != NSNotFound else { continue }
            defer { index += 1 }
            guard indexes.contains(index) else { continue }
            let end = NSMaxRange(ns.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, options: .backwards, range: line))
            result.append(Self(index: index, end: end, text: ns.substring(with: NSRange(location: first.location, length: end - first.location))))
        }
        return result
    }
}

/// 只在当前阅读会话保存。按章节和 UTF-16 绝对末端定位，异步计数不进入排版缓存。
@MainActor
final class ReaderParagraphLayer {
    let chapterID: String
    let sourceID: String
    let marks: [ReaderParagraphMark]
    let open: (ReaderParagraphMark) -> Void

    init(chapterID: String, sourceID: String, marks: [ReaderParagraphMark],
         open: @escaping (ReaderParagraphMark) -> Void) {
        self.chapterID = chapterID
        self.sourceID = sourceID
        self.marks = marks
        self.open = open
    }

    func visible(in range: NSRange) -> ArraySlice<ReaderParagraphMark> {
        // 只把段尾所在切片交给画布，恰好位于分页边界时只在上一页显示。
        func upperBound(_ offset: Int) -> Int {
            var low = 0, high = marks.count
            while low < high {
                let mid = low + (high - low) / 2
                if marks[mid].end <= offset { low = mid + 1 } else { high = mid }
            }
            return low
        }
        return marks[upperBound(range.location)..<upperBound(NSMaxRange(range))]
    }
}
