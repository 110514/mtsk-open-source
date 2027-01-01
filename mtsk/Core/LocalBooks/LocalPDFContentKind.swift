//
//  LocalPDFContentKind.swift
//  mtsk
//
//  PDF 内容判定：区分文字小说、扫描/图片漫画和不明确三类，供打开时选择阅读器。
//  只用两个信号——每页文字层长度和页内墨迹占比。扫描漫画多数没有文字层，
//  但 OCR 过的扫描件有，所以不能只看文字；文字页留白多，画页几乎铺满。
//  判定结果按书缓存，用户也可以通过 LocalBookReadingMode 手动覆盖；EPUB 的
//  「正文 / 漫画 / 原页」选择共用同一个模式类型。
//

import Foundation
import PDFKit
import UIKit

/// PDF 的内容类别。
enum LocalPDFContentKind: String, Sendable, Equatable {
    case text
    case comic
    case unknown
}

/// 每本书手动指定的打开方式；默认自动判定。PDF 与 EPUB 共用。
enum LocalBookReadingMode: String, CaseIterable, Sendable, Identifiable {
    case auto
    case text
    case comic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "自动识别"
        case .text: return "按正文打开"
        case .comic: return "漫画阅读"
        }
    }

    var symbolName: String {
        switch self {
        case .auto: return "wand.and.stars"
        case .text: return "text.alignleft"
        case .comic: return "book"
        }
    }

    private static let keyPrefix = "local.book.readingMode."

    /// 未设置时按自动判定，不写 UserDefaults。
    static func stored(bookID: String, defaults: UserDefaults = .standard) -> LocalBookReadingMode {
        guard let raw = defaults.string(forKey: keyPrefix + bookID),
              let mode = LocalBookReadingMode(rawValue: raw) else { return .auto }
        return mode
    }

    static func store(_ mode: LocalBookReadingMode, bookID: String, defaults: UserDefaults = .standard) {
        if mode == .auto {
            defaults.removeObject(forKey: keyPrefix + bookID)
        } else {
            defaults.set(mode.rawValue, forKey: keyPrefix + bookID)
        }
    }
}

/// 采样若干页，按文字层长度与墨迹占比给出保守结论。
enum LocalPDFContentKindDetector {
    struct Sample: Equatable, Sendable {
        let characters: Int
        let inkRatio: CGFloat
    }

    /// 缓存只存结论，版本变化或判定规则调整时递增。
    static let cacheKey = "local.pdf.contentKind.v1"
    static let sampleCount = 12
    /// 文字页：去掉首尾空白后的字符数下限。
    static let textCharacterMinimum = 300
    /// 画页：允许残留的少量文字（页码、拟声字注）。
    static let imageCharacterMaximum = 50
    /// 文字层达标页至少占这么多。
    static let textPageShare: CGFloat = 0.8
    /// 画页至少占这么多。
    static let comicPageShare: CGFloat = 0.7
    /// 灰度低于该值算墨迹（255 × 0.9）。
    static let inkLumaCutoff: UInt8 = 229
    /// 文字页墨迹占比上限；超过说明整页是画。
    static let textInkLimit: CGFloat = 0.30
    /// 画页墨迹占比下限。
    static let comicInkFloor: CGFloat = 0.40
    /// 探针最长边像素。
    static let probeLongestSide: CGFloat = 256
    /// 少于此页数不判定，交给默认阅读器。
    static let minimumPageCount = 2

    /// 打开文件判定；命中缓存直接返回，结论会写回缓存。
    static func detect(url: URL, bookID: String, defaults: UserDefaults = .standard) -> LocalPDFContentKind {
        if let cached = cachedKind(bookID: bookID, defaults: defaults) { return cached }
        guard let document = PDFDocument(url: url) else { return .unknown }
        let kind = detect(document: document)
        store(kind, bookID: bookID, defaults: defaults)
        return kind
    }

    static func cachedKind(bookID: String, defaults: UserDefaults = .standard) -> LocalPDFContentKind? {
        let cache = defaults.dictionary(forKey: cacheKey) as? [String: String] ?? [:]
        return cache[bookID].flatMap(LocalPDFContentKind.init(rawValue:))
    }

    static func store(_ kind: LocalPDFContentKind, bookID: String, defaults: UserDefaults = .standard) {
        var cache = defaults.dictionary(forKey: cacheKey) as? [String: String] ?? [:]
        cache[bookID] = kind.rawValue
        defaults.set(cache, forKey: cacheKey)
    }

    static func clearCache(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: cacheKey)
    }

    /// 采样页并判定；加密或过短的文档返回不明确。
    static func detect(document: PDFDocument) -> LocalPDFContentKind {
        guard !document.isLocked, document.pageCount >= minimumPageCount else { return .unknown }
        let indices = sampleIndices(pageCount: document.pageCount)
        var samples: [Sample] = []
        samples.reserveCapacity(indices.count)
        for index in indices {
            guard let page = document.page(at: index) else { continue }
            samples.append(Sample(characters: characterCount(page),
                                  inkRatio: inkRatio(of: page) ?? 0))
        }
        return classify(samples)
    }

    /// 均匀取样，首末页都在内（封面常常是整页图，不能只看卷首）。
    static func sampleIndices(pageCount: Int) -> [Int] {
        let count = min(sampleCount, pageCount)
        guard count > 1 else { return pageCount > 0 ? [0] : [] }
        return (0..<count).map { (pageCount - 1) * $0 / (count - 1) }
    }

    /// 纯判定：文字页达标且整体留白，判文字；画页达标，判漫画；其余不明确。
    static func classify(_ samples: [Sample]) -> LocalPDFContentKind {
        guard samples.count >= minimumPageCount else { return .unknown }
        let total = CGFloat(samples.count)
        let textPages = samples.filter { $0.characters >= textCharacterMinimum }.count
        if CGFloat(textPages) / total >= textPageShare,
           median(samples.map(\.inkRatio)) < textInkLimit {
            return .text
        }
        let comicPages = samples.filter {
            $0.characters < imageCharacterMaximum && $0.inkRatio >= comicInkFloor
        }.count
        if CGFloat(comicPages) / total >= comicPageShare {
            return .comic
        }
        return .unknown
    }

    static func median(_ values: [CGFloat]) -> CGFloat {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[(sorted.count - 1) / 2]
    }

    static func characterCount(_ page: PDFPage) -> Int {
        guard let text = page.string else { return 0 }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).count
    }

    /// 把页面画进 256 px 灰度探针，统计低于阈值的像素比例。
    /// 按页面比例请求尺寸，避免 PDFKit 用白边补齐导致占比被稀释。
    static func inkRatio(of page: PDFPage) -> CGFloat? {
        let bounds = probeBounds(page)
        guard bounds.width > 1, bounds.height > 1,
              let image = page.thumbnail(of: bounds, for: .cropBox).cgImage else { return nil }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              let probe = LocalPDFPageBitmap.grayscalePixels(of: image) else { return nil }
        let ink = probe.pixels.reduce(into: 0) { count, value in
            if value < inkLumaCutoff { count += 1 }
        }
        return CGFloat(ink) / CGFloat(width * height)
    }

    private static func probeBounds(_ page: PDFPage) -> CGSize {
        let box = page.bounds(for: .cropBox)
        var width = box.width, height = box.height
        guard width > 0, height > 0 else { return CGSize(width: probeLongestSide, height: probeLongestSide) }
        if page.rotation % 180 == 90 { swap(&width, &height) }
        let scale = probeLongestSide / max(width, height)
        return CGSize(width: max(1, (width * scale).rounded()),
                      height: max(1, (height * scale).rounded()))
    }
}
