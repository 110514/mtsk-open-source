//
//  PDFPageMarginTrimmer.swift
//  mtsk
//
//  Automatic whitespace margin detection and high-resolution cropped rendering
//  for PDF pages using PDFKit + CoreGraphics.
//

import CoreGraphics
import Foundation
import PDFKit
#if canImport(UIKit)
import UIKit

public enum LocalPDFDisplayMode: Int, CaseIterable, Identifiable, Sendable {
    case original = 0
    case trimmed = 1
    case reflow = 2

    public var id: Int { rawValue }

    var title: String {
        switch self {
        case .original: return "原版"
        case .trimmed: return "切白边"
        case .reflow: return "文本重排"
        }
    }

    var systemImage: String {
        switch self {
        case .original: return "doc.richtext"
        case .trimmed: return "crop"
        case .reflow: return "text.alignleft"
        }
    }
}

enum PDFPageMarginTrimmer {
    /// Normalized ink bounding box in image coordinates (`0...1`, origin top-left).
    struct NormalizedCropRect: Equatable, Sendable {
        let minX: CGFloat
        let minY: CGFloat
        let maxX: CGFloat
        let maxY: CGFloat

        static let full = NormalizedCropRect(minX: 0, minY: 0, maxX: 1, maxY: 1)

        var width: CGFloat { max(0, maxX - minX) }
        var height: CGFloat { max(0, maxY - minY) }

        func union(_ other: NormalizedCropRect) -> NormalizedCropRect {
            NormalizedCropRect(
                minX: min(minX, other.minX),
                minY: min(minY, other.minY),
                maxX: max(maxX, other.maxX),
                maxY: max(maxY, other.maxY)
            )
        }
    }

    /// Scans a `CGImage` into an 8-bit grayscale buffer and returns the normalized non-white ink bounding box.
    static func detectNormalizedCropRect(
        in cgImage: CGImage,
        paddingFraction: CGFloat = 0.025,
        whiteThreshold: UInt8 = 244
    ) -> NormalizedCropRect {
        let width = cgImage.width
        let height = cgImage.height
        guard width >= 16, height >= 16,
              let probe = LocalPDFPageBitmap.grayscalePixels(of: cgImage) else { return .full }
        let pixels = probe.pixels

        // Require a minimal number of dark pixels per row/column to ignore 1px scan dust.
        let minDarkPerRow = max(1, width / 200)
        let minDarkPerCol = max(1, height / 200)

        var rowDark = [Int](repeating: 0, count: height)
        var colDark = [Int](repeating: 0, count: width)
        var totalDark = 0

        for y in 0..<height {
            let rowStart = y * width
            for x in 0..<width {
                if pixels[rowStart + x] < whiteThreshold {
                    rowDark[y] += 1
                    colDark[x] += 1
                    totalDark += 1
                }
            }
        }

        // Blank page or dark-background scanned page (>85% non-white): keep full page.
        let totalPixels = width * height
        guard totalDark > 0, Double(totalDark) / Double(totalPixels) < 0.85 else {
            return .full
        }

        guard let top = rowDark.firstIndex(where: { $0 >= minDarkPerRow }) ?? rowDark.firstIndex(where: { $0 > 0 }),
              let bottom = rowDark.lastIndex(where: { $0 >= minDarkPerRow }) ?? rowDark.lastIndex(where: { $0 > 0 }),
              let left = colDark.firstIndex(where: { $0 >= minDarkPerCol }) ?? colDark.firstIndex(where: { $0 > 0 }),
              let right = colDark.lastIndex(where: { $0 >= minDarkPerCol }) ?? colDark.lastIndex(where: { $0 > 0 }),
              bottom > top, right > left else {
            return .full
        }

        let rawMinX = CGFloat(left) / CGFloat(width)
        let rawMaxX = CGFloat(right + 1) / CGFloat(width)
        let rawMinY = CGFloat(top) / CGFloat(height)
        let rawMaxY = CGFloat(bottom + 1) / CGFloat(height)

        let rawWidth = rawMaxX - rawMinX
        let rawHeight = rawMaxY - rawMinY
        // Guard against cropping down to a tiny page number or stray artifact.
        guard rawWidth >= 0.22, rawHeight >= 0.15 else {
            return .full
        }

        let padded = NormalizedCropRect(
            minX: max(0, rawMinX - paddingFraction),
            minY: max(0, rawMinY - paddingFraction),
            maxX: min(1, rawMaxX + paddingFraction),
            maxY: min(1, rawMaxY + paddingFraction)
        )
        return padded
    }

    /// Renders a high-resolution JPEG-ready `UIImage` cropped to the detected ink bounds.
    /// 走和漫画阅读器同一套页面绘制，扫描页因此也能用上内嵌图直取。
    static func renderTrimmedImage(
        for page: PDFPage,
        baseSize: CGSize = CGSize(width: 2200, height: 2900),
        cropRect: NormalizedCropRect? = nil
    ) -> UIImage {
        guard let pageRef = page.pageRef,
              let pageSize = LocalPDFPageBitmap.pageSize(pageRef) else {
            return page.thumbnail(of: baseSize, for: .cropBox)
        }
        let normalized = cropRect ?? LocalPDFPageBitmap.detectCrop(page: pageRef)
        // Keep the pixel size the previous thumbnail-then-crop path produced, so downstream layout is unchanged.
        let full = LocalPDFPageBitmap.fit(pageSize, into: baseSize)
        let cropped = CGSize(width: max(1, (full.width * normalized.width).rounded(.down)),
                             height: max(1, (full.height * normalized.height).rounded(.down)))
        guard normalized != .full, cropped.width >= 64, cropped.height >= 64,
              let bitmap = LocalPDFPageBitmap.render(page: pageRef, size: cropped, crop: normalized) else {
            return page.thumbnail(of: baseSize, for: .cropBox)
        }
        return UIImage(cgImage: bitmap)
    }
}
#endif
