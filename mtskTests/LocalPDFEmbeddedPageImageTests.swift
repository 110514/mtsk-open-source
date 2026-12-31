//
//  LocalPDFEmbeddedPageImageTests.swift
//  mtskTests
//
//  扫描页内嵌图直取：只认「整页可见内容就是一张 JPEG」的页面，其余一律回落整页渲染。
//  测试用最小 PDF 手写 DCT 流，避免依赖测试机上的 PDF 生成器是否把图片压成 JPEG。
//

import CoreGraphics
import Foundation
import PDFKit
import Testing
import UIKit
@testable import mtsk

@Suite("PDF embedded page image")
struct LocalPDFEmbeddedPageImageTests {
    // MARK: - 认下来的页面

    @Test func cleanScanPageIsExtracted() throws {
        let page = try page(content: "q 300 0 0 400 0 0 cm /Im0 Do Q")
        let extracted = try #require(LocalPDFEmbeddedPageImage.extract(from: page))
        #expect(extracted.userRect == CGRect(x: 0, y: 0, width: 300, height: 400))
        #expect(extracted.flipsVertically == false)
        #expect(extracted.pixelWidth == 60)
        #expect(extracted.pixelHeight == 80)
        #expect(LocalPDFEmbeddedPageImage.decode(extracted, maxPixelSize: 120)?.width == 60)
    }

    /// 放置矩阵 d 为负代表图片在页面上是翻过来的，绘制时要跟着翻。
    @Test func flippedPlacementIsReported() throws {
        let page = try page(content: "q 300 0 0 -400 0 400 cm /Im0 Do Q")
        let extracted = try #require(LocalPDFEmbeddedPageImage.extract(from: page))
        #expect(extracted.flipsVertically)
        #expect(extracted.userRect == CGRect(x: 0, y: 0, width: 300, height: 400))
    }

    /// 裁切到整页的矩形不算改变可见范围。
    @Test func fullPageClipIsAccepted() throws {
        let page = try page(content: "q 0 0 300 400 re W n 300 0 0 400 0 0 cm /Im0 Do Q")
        #expect(LocalPDFEmbeddedPageImage.extract(from: page) != nil)
    }

    /// OCR 文字层是不可见文字，不影响直取。
    @Test func invisibleTextIsAccepted() throws {
        let page = try page(content: "q 300 0 0 400 0 0 cm /Im0 Do Q BT /F1 24 Tf 3 Tr (HELLO) Tj ET")
        #expect(LocalPDFEmbeddedPageImage.extract(from: page) != nil)
    }

    // MARK: - 认不下来的页面

    @Test func smallerClipIsRejected() throws {
        let page = try page(content: "q 0 0 150 200 re W n 300 0 0 400 0 0 cm /Im0 Do Q")
        #expect(LocalPDFEmbeddedPageImage.extract(from: page) == nil)
    }

    @Test func additionalPaintingIsRejected() throws {
        let page = try page(content: "q 300 0 0 400 0 0 cm /Im0 Do Q q 0 0 100 100 re f Q")
        #expect(LocalPDFEmbeddedPageImage.extract(from: page) == nil)
    }

    @Test func secondImageIsRejected() throws {
        let page = try page(content: "q 300 0 0 400 0 0 cm /Im0 Do Q q 150 0 0 200 0 0 cm /Im0 Do Q")
        #expect(LocalPDFEmbeddedPageImage.extract(from: page) == nil)
    }

    @Test func visibleTextIsRejected() throws {
        let page = try page(content: "q 300 0 0 400 0 0 cm /Im0 Do Q BT /F1 24 Tf 0 Tr (HELLO) Tj ET")
        #expect(LocalPDFEmbeddedPageImage.extract(from: page) == nil)
    }

    @Test func maskedImageIsRejected() throws {
        let page = try page(content: "q 300 0 0 400 0 0 cm /Im0 Do Q", imageExtra: "/Mask [0 1 0 1 0 1]")
        #expect(LocalPDFEmbeddedPageImage.extract(from: page) == nil)
    }

    @Test func formXObjectIsRejected() throws {
        let form = "<< /Type /XObject /Subtype /Form /BBox [0 0 300 400] /Resources << >> /Length 0 >>\nstream\n\nendstream"
        let page = try page(content: "q /Fm0 Do Q", xobjects: "/Im0 4 0 R /Fm0 6 0 R", extraObjects: [form])
        #expect(LocalPDFEmbeddedPageImage.extract(from: page) == nil)
    }

    /// 旋转过的放置矩阵不换算，交给整页渲染。
    @Test func rotatedPlacementIsRejected() throws {
        let page = try page(content: "q 0 400 -300 0 300 0 cm /Im0 Do Q")
        #expect(LocalPDFEmbeddedPageImage.extract(from: page) == nil)
    }

    // MARK: - 绘制结果与整页渲染一致

    /// 直取路径和 Quartz 整页渲染必须画成同一张图：方向、缩放、翻转任何一处错了这里都会偏色。
    @Test func directRenderMatchesQuartzRender() throws {
        let jpeg = try #require(quadrantJPEG(width: 300, height: 400))
        let page = try page(content: "q 300 0 0 400 0 0 cm /Im0 Do Q",
                            pageWidth: 300, pageHeight: 400, imageWidth: 300, imageHeight: 400, jpeg: jpeg)
        let extracted = try #require(LocalPDFEmbeddedPageImage.extract(from: page))
        let size = CGSize(width: 300, height: 400)
        let direct = try #require(LocalPDFPageBitmap.draw(extracted, page: page, size: size, crop: .full))
        let rendered = try #require(LocalPDFPageBitmap.draw(page: page, size: size, crop: .full))
        for point in [CGPoint(x: 75, y: 100), CGPoint(x: 225, y: 100),
                      CGPoint(x: 75, y: 300), CGPoint(x: 225, y: 300)] {
            let directColor = try #require(pixel(direct, at: point))
            let renderedColor = try #require(pixel(rendered, at: point))
            #expect(abs(directColor.red - renderedColor.red) <= 32, "位置 \(point) 红通道不一致")
            #expect(abs(directColor.green - renderedColor.green) <= 32, "位置 \(point) 绿通道不一致")
            #expect(abs(directColor.blue - renderedColor.blue) <= 32, "位置 \(point) 蓝通道不一致")
        }
    }

    /// 翻转的放置矩阵同样要画成和整页渲染一致。
    @Test func flippedRenderMatchesQuartzRender() throws {
        let jpeg = try #require(quadrantJPEG(width: 300, height: 400))
        let page = try page(content: "q 300 0 0 -400 0 400 cm /Im0 Do Q",
                            pageWidth: 300, pageHeight: 400, imageWidth: 300, imageHeight: 400, jpeg: jpeg)
        let extracted = try #require(LocalPDFEmbeddedPageImage.extract(from: page))
        #expect(extracted.flipsVertically)
        let size = CGSize(width: 300, height: 400)
        let direct = try #require(LocalPDFPageBitmap.draw(extracted, page: page, size: size, crop: .full))
        let rendered = try #require(LocalPDFPageBitmap.draw(page: page, size: size, crop: .full))
        for point in [CGPoint(x: 75, y: 100), CGPoint(x: 225, y: 100),
                      CGPoint(x: 75, y: 300), CGPoint(x: 225, y: 300)] {
            let directColor = try #require(pixel(direct, at: point))
            let renderedColor = try #require(pixel(rendered, at: point))
            #expect(abs(directColor.red - renderedColor.red) <= 32, "位置 \(point) 红通道不一致")
            #expect(abs(directColor.green - renderedColor.green) <= 32, "位置 \(point) 绿通道不一致")
            #expect(abs(directColor.blue - renderedColor.blue) <= 32, "位置 \(point) 蓝通道不一致")
        }
    }

    /// 走完整渲染器：扫描页也要能按视口尺寸出图。
    @Test @MainActor func rendererRendersScannedPage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("scanned.pdf")
        try pageData(content: "q 300 0 0 400 0 0 cm /Im0 Do Q").write(to: url)

        let renderer = LocalPDFPageRenderer(url: url)
        let viewport = try #require(LocalPDFPageRenderer.Viewport(size: CGSize(width: 300, height: 400), scale: 1))
        let result = try await renderer.image(at: 0, viewport: viewport, trimMargins: false)
        #expect(result.image.size == CGSize(width: 300, height: 400))
        #expect(!result.reused)
    }
}

// MARK: - 最小 PDF

private func page(content: String,
                  imageExtra: String = "",
                  xobjects: String = "/Im0 4 0 R",
                  extraObjects: [String] = [],
                  pageWidth: CGFloat = 300,
                  pageHeight: CGFloat = 400,
                  imageWidth: Int = 60,
                  imageHeight: Int = 80,
                  jpeg: Data? = nil) throws -> CGPDFPage {
    let data = try pageData(content: content, imageExtra: imageExtra, xobjects: xobjects,
                            extraObjects: extraObjects, pageWidth: pageWidth, pageHeight: pageHeight,
                            imageWidth: imageWidth, imageHeight: imageHeight, jpeg: jpeg)
    let document = try #require(PDFDocument(data: data), "PDF 无法解析")
    return try #require(document.page(at: 0)?.pageRef, "PDF 页面无法读取")
}

/// 1 目录、2 页面树、3 页、4 内嵌 JPEG、5 内容流，附加对象从 6 开始。
private func pageData(content: String,
                      imageExtra: String = "",
                      xobjects: String = "/Im0 4 0 R",
                      extraObjects: [String] = [],
                      pageWidth: CGFloat = 300,
                      pageHeight: CGFloat = 400,
                      imageWidth: Int = 60,
                      imageHeight: Int = 80,
                      jpeg: Data? = nil) throws -> Data {
    let jpeg = try #require(jpeg ?? quadrantJPEG(width: imageWidth, height: imageHeight))
    var bodies: [Data] = []
    bodies.append(Data("<< /Type /Catalog /Pages 2 0 R >>".utf8))
    bodies.append(Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8))
    let pageEntry = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 \(pageWidth) \(pageHeight)]"
        + " /Resources << /XObject << \(xobjects) >> >> /Contents 5 0 R >>"
    bodies.append(Data(pageEntry.utf8))
    let imageHeader = "<< /Type /XObject /Subtype /Image /Width \(imageWidth) /Height \(imageHeight)"
        + " /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode \(imageExtra)"
        + " /Length \(jpeg.count) >>\nstream\n"
    var image = Data(imageHeader.utf8)
    image.append(jpeg)
    image.append(Data("\nendstream".utf8))
    bodies.append(image)
    let contentEntry = "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream"
    bodies.append(Data(contentEntry.utf8))
    for object in extraObjects { bodies.append(Data(object.utf8)) }

    var output = Data("%PDF-1.4\n".utf8)
    var offsets: [Int] = []
    for (index, body) in bodies.enumerated() {
        offsets.append(output.count)
        output.append(Data("\(index + 1) 0 obj\n".utf8))
        output.append(body)
        output.append(Data("\nendobj\n".utf8))
    }
    let xref = output.count
    output.append(Data("xref\n0 \(bodies.count + 1)\n".utf8))
    output.append(Data("0000000000 65535 f \n".utf8))
    for offset in offsets {
        output.append(Data(String(format: "%010d 00000 n \n", offset).utf8))
    }
    let trailer = "trailer\n<< /Size \(bodies.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
    output.append(Data(trailer.utf8))
    return output
}

/// 四象限纯色 JPEG，用来验证方向和缩放：左上红、右上绿、左下蓝、右下黄。
private func quadrantJPEG(width: Int, height: Int) -> Data? {
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    let halfWidth = CGFloat(width) / 2
    let halfHeight = CGFloat(height) / 2
    let quadrants: [(CGRect, CGColor)] = [
        (CGRect(x: 0, y: halfHeight, width: halfWidth, height: halfHeight), CGColor(red: 1, green: 0, blue: 0, alpha: 1)),
        (CGRect(x: halfWidth, y: halfHeight, width: halfWidth, height: halfHeight), CGColor(red: 0, green: 1, blue: 0, alpha: 1)),
        (CGRect(x: 0, y: 0, width: halfWidth, height: halfHeight), CGColor(red: 0, green: 0, blue: 1, alpha: 1)),
        (CGRect(x: halfWidth, y: 0, width: halfWidth, height: halfHeight), CGColor(red: 1, green: 1, blue: 0, alpha: 1)),
    ]
    for (rect, color) in quadrants {
        context.setFillColor(color)
        context.fill(rect)
    }
    guard let image = context.makeImage() else { return nil }
    return UIImage(cgImage: image).jpegData(compressionQuality: 0.95)
}

private struct SampledColor {
    let red: Int
    let green: Int
    let blue: Int
}

/// 按图片自身的行序（左上为原点）取一个像素。
private func pixel(_ image: CGImage, at point: CGPoint) -> SampledColor? {
    var bytes = [UInt8](repeating: 0, count: 4)
    var sampled: SampledColor?
    bytes.withUnsafeMutableBytes { buffer in
        guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                      bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        let flippedY = CGFloat(image.height) - point.y - 0.5
        context.translateBy(x: -point.x - 0.5, y: -flippedY)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        sampled = SampledColor(red: Int(buffer[0]), green: Int(buffer[1]), blue: Int(buffer[2]))
    }
    return sampled
}
