//
//  LocalPDFPageBitmap.swift
//  mtsk
//
//  页面到像素的唯一实现。
//
//  漫画阅读器（LocalPDFPageRenderer）、图文阅读器的原版与切白边两种排版
//  （PDFPageMarginTrimmer / LocalBookPublicationReader）都走这里，页面尺寸、
//  绘制变换和裁白边探针只维护一份。扫描页优先取内嵌图，取不到再整页光栅化。
//

import CoreGraphics
import Foundation
import PDFKit
import UIKit

enum LocalPDFPageBitmap {
    /// 页面在 CropBox 与 MediaBox 交集内的尺寸，已按 /Rotate 换向。
    static func pageSize(_ page: CGPDFPage) -> CGSize? {
        let bounds = page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox))
        guard !bounds.isEmpty, bounds.width.isFinite, bounds.height.isFinite else { return nil }
        return page.rotationAngle % 180 == 0 ? bounds.size : CGSize(width: bounds.height, height: bounds.width)
    }

    /// 等比缩放进 box，向下取整，至少 1 像素。传 `areaLimit` 时再按像素面积上限收缩（视口渲染用）。
    static func fit(_ size: CGSize, into box: CGSize, areaLimit: CGFloat? = nil) -> CGSize {
        guard size.width > 0, size.height > 0, box.width > 0, box.height > 0,
              size.width.isFinite, size.height.isFinite, box.width.isFinite, box.height.isFinite else { return .zero }
        let scale = min(box.width / size.width, box.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        let budget = areaLimit.map { min(1, sqrt($0 / max(fitted.width * fitted.height, 1))) } ?? 1
        return CGSize(width: max(1, (fitted.width * budget).rounded(.down)),
                      height: max(1, (fitted.height * budget).rounded(.down)))
    }

    /// 把图片按原尺寸画进 8 位灰度缓冲（白底）；墨迹占比探针与墨迹包围盒共用这一份绘制。
    static func grayscalePixels(of image: CGImage) -> (pixels: [UInt8], width: Int, height: Int)? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 255, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.setFillColor(gray: 1.0, alpha: 1.0)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? (pixels, width, height) : nil
    }

    /// 渲染一页：扫描页先试内嵌图直取，失败回落整页光栅化。
    static func render(page: CGPDFPage, size: CGSize, crop: PDFPageMarginTrimmer.NormalizedCropRect) -> CGImage? {
        if let embedded = LocalPDFEmbeddedPageImage.extract(from: page),
           let bitmap = draw(embedded, page: page, size: size, crop: crop) {
            return bitmap
        }
        return draw(page: page, size: size, crop: crop)
    }

    /// 整页光栅化。探针和直取失败时的回落都走这里。
    static func draw(page: CGPDFPage, size: CGSize, crop: PDFPageMarginTrimmer.NormalizedCropRect) -> CGImage? {
        guard let (context, _) = makeContext(page: page, size: size, crop: crop) else { return nil }
        context.drawPDFPage(page)
        return context.makeImage()
    }

    /// 把内嵌图片按内容流里的放置矩阵画进同样的页面空间，几何和整页渲染保持一致。
    static func draw(_ embedded: LocalPDFEmbeddedPageImage.Extracted, page: CGPDFPage,
                     size: CGSize, crop: PDFPageMarginTrimmer.NormalizedCropRect) -> CGImage? {
        guard let (context, transform) = makeContext(page: page, size: size, crop: crop) else { return nil }
        let placed = embedded.userRect.applying(transform)
        let maxPixelSize = Int(max(placed.width, placed.height).rounded(.up))
        guard let image = LocalPDFEmbeddedPageImage.decode(embedded, maxPixelSize: maxPixelSize) else { return nil }
        let rect = embedded.userRect
        context.saveGState()
        if embedded.flipsVertically {
            context.translateBy(x: 0, y: rect.minY + rect.maxY)
            context.scaleBy(x: 1, y: -1)
        }
        context.draw(image, in: rect)
        context.restoreGState()
        return context.makeImage()
    }

    /// 整页图（图文阅读器「原版」排版用）：像素尺寸与 page.thumbnail 一致，只是改由共用绘制产出。
    static func pageImage(_ page: PDFPage, box: CGSize) -> UIImage {
        guard let pageRef = page.pageRef, let pageSize = pageSize(pageRef) else {
            return page.thumbnail(of: box, for: .cropBox)
        }
        guard let bitmap = render(page: pageRef, size: fit(pageSize, into: box), crop: .full) else {
            return page.thumbnail(of: box, for: .cropBox)
        }
        return UIImage(cgImage: bitmap)
    }

    /// 低分辨率探针上的墨迹包围盒，供裁白边使用。探针画法与正式渲染一致。
    static func detectCrop(page: CGPDFPage,
                           probeBox: CGSize = CGSize(width: 240, height: 320)) -> PDFPageMarginTrimmer.NormalizedCropRect {
        guard let pageSize = pageSize(page) else { return .full }
        let probe = fit(pageSize, into: probeBox)
        guard let bitmap = draw(page: page, size: probe, crop: .full) else { return .full }
        return PDFPageMarginTrimmer.detectNormalizedCropRect(in: bitmap)
    }

    private static func makeContext(page: CGPDFPage, size: CGSize,
                                    crop: PDFPageMarginTrimmer.NormalizedCropRect) -> (CGContext, CGAffineTransform)? {
        guard size.width >= 1, size.height >= 1,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let output = CGRect(origin: .zero, size: size)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(output)
        context.clip(to: output)
        // Crop detection uses top-left coordinates. Quartz draws into a lower-left coordinate space.
        let fullWidth = size.width / max(crop.width, 0.0001)
        let fullHeight = size.height / max(crop.height, 0.0001)
        let fullPage = CGRect(x: -crop.minX * fullWidth, y: -(1 - crop.maxY) * fullHeight,
                              width: fullWidth, height: fullHeight)
        let transform = page.getDrawingTransform(.cropBox, rect: fullPage, rotate: 0, preserveAspectRatio: true)
        context.concatenate(transform)
        return (context, transform)
    }
}
