import Foundation
import PDFKit
import UIKit

/// One file-backed PDF document and one renderer per comic reading session.
/// The actor serializes PDFKit and Core Graphics access for both visible and adjacent pages.
actor LocalPDFPageRenderer {
    struct Viewport: Hashable, Sendable {
        let width: Int
        let height: Int

        init?(size: CGSize, scale: CGFloat) {
            let width = size.width * scale
            let height = size.height * scale
            guard width.isFinite, height.isFinite, width >= 1, height >= 1 else { return nil }
            // No output can exceed this edge, so larger viewport requests have the same ceiling.
            self.width = Int(min(width.rounded(.up), CGFloat(Self.edgeLimit)))
            self.height = Int(min(height.rounded(.up), CGFloat(Self.edgeLimit)))
        }

        private static let edgeLimit = 4096
        private static let areaLimit: CGFloat = 4 * 1024 * 1024

        func output(for page: CGSize) -> CGSize? {
            let fitted = LocalPDFPageBitmap.fit(page, into: CGSize(width: width, height: height), areaLimit: Self.areaLimit)
            return fitted == .zero ? nil : fitted
        }
    }

    private struct Key: Hashable {
        let page: Int
        let viewport: Viewport
        let trimMargins: Bool
    }

    private struct CachedPage {
        let image: UIImage
        let cost: Int
    }

    private let url: URL
    private var document: PDFDocument?
    private var cache: [Key: CachedPage] = [:]
    private var recent: [Key] = []
    private var cachedBytes = 0
    private let cacheLimit = 32 * 1024 * 1024

    init(url: URL) { self.url = url }

    func pageCount() throws -> Int { try open().pageCount }

    func catalog(bookID: String) throws -> [ChapterItem] {
        let document = try open()
        let items = LocalPDFCatalog.pages(bookID: bookID, pageCount: document.pageCount,
                                         outline: LocalPDFCatalog.outline(in: document))
        try Task.checkCancellation()
        return items
    }

    func image(at index: Int, viewport: Viewport, trimMargins: Bool) throws -> (image: UIImage, reused: Bool) {
        try Task.checkCancellation()
        let key = Key(page: index, viewport: viewport, trimMargins: trimMargins)
        if let page = cache[key] {
            touch(key)
            return (page.image, true)
        }

        let bitmap: CGImage = try autoreleasepool {
            let document = try open()
            guard (0..<document.pageCount).contains(index), let page = document.page(at: index)?.pageRef,
                  let pageSize = LocalPDFPageBitmap.pageSize(page) else {
                throw LocalBookImportError.invalid("PDF 页面无法读取。")
            }
            let crop = trimMargins ? LocalPDFPageBitmap.detectCrop(page: page) : PDFPageMarginTrimmer.NormalizedCropRect.full
            try Task.checkCancellation()
            let croppedSize = CGSize(width: pageSize.width * crop.width, height: pageSize.height * crop.height)
            guard let size = viewport.output(for: croppedSize),
                  let bitmap = LocalPDFPageBitmap.render(page: page, size: size, crop: crop) else {
                throw LocalBookImportError.invalid("PDF 页面无法展示。")
            }
            return bitmap
        }
        try Task.checkCancellation()
        let image = UIImage(cgImage: bitmap)
        let cost = bitmap.bytesPerRow * bitmap.height
        while let oldest = recent.first, recent.count >= 4 || cachedBytes + cost > cacheLimit {
            recent.removeFirst()
            if let removed = cache.removeValue(forKey: oldest) { cachedBytes -= removed.cost }
        }
        if cost <= cacheLimit {
            cache[key] = CachedPage(image: image, cost: cost)
            cachedBytes += cost
            touch(key)
        }
        return (image, false)
    }

    func clearCachedPages() {
        cache.removeAll()
        recent.removeAll()
        cachedBytes = 0
    }

    private func open() throws -> PDFDocument {
        try Task.checkCancellation()
        if let document { return document }
        guard let opened = PDFDocument(url: url), !opened.isLocked, opened.pageCount > 0 else {
            throw LocalBookImportError.invalid("PDF 无法打开，请重新导入。")
        }
        try Task.checkCancellation()
        document = opened
        return opened
    }

    private func touch(_ key: Key) {
        recent.removeAll { $0 == key }
        recent.append(key)
    }
}

/// The default PDF reader and the comic reader resolve outline destinations to the same original page numbers.
enum LocalPDFCatalog {
    struct OutlineRow: Sendable {
        let title: String
        let page: Int
    }

    static func pages(bookID: String, pageCount: Int, outline: [OutlineRow]) -> [ChapterItem] {
        let titles = Dictionary(outline.map { ($0.page, $0.title) }, uniquingKeysWith: { first, _ in first })
        return (0..<pageCount).map { page in
            ChapterItem(sourceID: "local", title: titles[page] ?? "第 \(page + 1) 页", url: "pdf-page-\(page)", bookUrl: bookID, index: page)
        }
    }

    static func outline(in document: PDFDocument) -> [OutlineRow] {
        var result: [OutlineRow] = []
        let pageCount = document.pageCount
        func visit(_ node: PDFOutline, depth: Int) {
            guard depth < 32, result.count < 10_000, !Task.isCancelled else { return }
            if let page = node.destination?.page {
                let index = document.index(for: page)
                if (0..<pageCount).contains(index) {
                    result.append(OutlineRow(title: node.label ?? "第 \(index + 1) 页", page: index))
                }
            }
            guard depth + 1 < 32 else { return }
            for index in 0..<min(node.numberOfChildren, 10_000) {
                guard result.count < 10_000, !Task.isCancelled else { break }
                if let child = node.child(at: index) { visit(child, depth: depth + 1) }
            }
        }
        if let root = document.outlineRoot { visit(root, depth: 0) }
        return result
    }
}
