//
//  LocalPDFEmbeddedPageImage.swift
//  mtsk
//
//  扫描页内嵌图直取。
//
//  扫描 PDF 的一页通常就是一张整页 JPEG。原来的路径是 Quartz 把整页光栅化：
//  按原始尺寸解码这张图，再按目标尺寸重采样一次。这里直接从内容流取出内嵌的
//  原始字节，交给 ImageIO 按目标尺寸做缩略图解码，少一次重采样，JPEG 还能走
//  缩放解码，省内存也省时间。
//
//  只接受「可见内容就是这一张图」的页面。内容流里除它以外出现任何别的可见绘制
//  （形状、分色、表单 XObject、可见文字）、内联图片、软掩码，或者出现裁到页面
//  里面去的裁切路径，都返回 nil 交给原路径，宁可慢一点也不画出不一样的页。
//

import CoreGraphics
import Foundation
import ImageIO

enum LocalPDFEmbeddedPageImage {
    /// 直取结果。data 是流里的原始字节，当前只接受 DCT（JPEG）。
    struct Extracted {
        let data: Data
        /// 图片在页面用户空间里的矩形，未叠加页面 /Rotate。
        let userRect: CGRect
        /// 图片相对页面是否上下翻转，由放置矩阵 d 的符号决定。
        let flipsVertically: Bool
        let pixelWidth: Int
        let pixelHeight: Int
    }

    /// 页面只有一个可见绘制且是整页图片时返回直取信息，否则返回 nil。
    static func extract(from page: CGPDFPage) -> Extracted? {
        let stream = CGPDFContentStreamCreateWithPage(page)
        guard let table = CGPDFOperatorTableCreate() else { return nil }
        let pageBox = page.getBoxRect(.cropBox)
        guard !pageBox.isEmpty else { return nil }
        let state = LocalPDFEmbeddedPageScan(stream: stream, pageBox: pageBox)
        withExtendedLifetime(stream) {
            CGPDFOperatorTableSetCallback(table, "cm", localPDFScanConcatMatrix)
            CGPDFOperatorTableSetCallback(table, "q", localPDFScanSaveState)
            CGPDFOperatorTableSetCallback(table, "Q", localPDFScanRestoreState)
            CGPDFOperatorTableSetCallback(table, "re", localPDFScanRectangle)
            CGPDFOperatorTableSetCallback(table, "m", localPDFScanComplexPath)
            CGPDFOperatorTableSetCallback(table, "l", localPDFScanComplexPath)
            CGPDFOperatorTableSetCallback(table, "c", localPDFScanComplexPath)
            CGPDFOperatorTableSetCallback(table, "v", localPDFScanComplexPath)
            CGPDFOperatorTableSetCallback(table, "y", localPDFScanComplexPath)
            CGPDFOperatorTableSetCallback(table, "W", localPDFScanClip)
            CGPDFOperatorTableSetCallback(table, "W*", localPDFScanClip)
            CGPDFOperatorTableSetCallback(table, "n", localPDFScanEndPath)
            CGPDFOperatorTableSetCallback(table, "f", localPDFScanFill)
            CGPDFOperatorTableSetCallback(table, "F", localPDFScanFill)
            CGPDFOperatorTableSetCallback(table, "f*", localPDFScanFill)
            CGPDFOperatorTableSetCallback(table, "S", localPDFScanStroke)
            CGPDFOperatorTableSetCallback(table, "s", localPDFScanStroke)
            CGPDFOperatorTableSetCallback(table, "B", localPDFScanFillAndStroke)
            CGPDFOperatorTableSetCallback(table, "B*", localPDFScanFillAndStroke)
            CGPDFOperatorTableSetCallback(table, "b", localPDFScanFillAndStroke)
            CGPDFOperatorTableSetCallback(table, "b*", localPDFScanFillAndStroke)
            CGPDFOperatorTableSetCallback(table, "sh", localPDFScanReject)
            CGPDFOperatorTableSetCallback(table, "Do", localPDFScanDrawObject)
            CGPDFOperatorTableSetCallback(table, "BI", localPDFScanReject)
            CGPDFOperatorTableSetCallback(table, "gs", localPDFScanGraphicsState)
            CGPDFOperatorTableSetCallback(table, "Tr", localPDFScanTextRenderingMode)
            CGPDFOperatorTableSetCallback(table, "Tj", localPDFScanShowText)
            CGPDFOperatorTableSetCallback(table, "TJ", localPDFScanShowText)
            CGPDFOperatorTableSetCallback(table, "'", localPDFScanShowText)
            CGPDFOperatorTableSetCallback(table, "\"", localPDFScanShowText)
            let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(state).toOpaque())
            _ = CGPDFScannerScan(scanner)
        }
        guard !state.rejected, state.imageCount == 1,
              let imageStream = state.imageStream, let matrix = state.imageMatrix else { return nil }
        return describe(imageStream, matrix: matrix)
    }

    /// 按目标尺寸解码内嵌字节。maxPixelSize 取图片在输出位图里的长边。
    static func decode(_ extracted: Extracted, maxPixelSize: Int) -> CGImage? {
        guard maxPixelSize > 0,
              let source = CGImageSourceCreateWithData(extracted.data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func describe(_ stream: CGPDFStreamRef, matrix: CGAffineTransform) -> Extracted? {
        guard let dictionary = CGPDFStreamGetDictionary(stream) else { return nil }
        var mask: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(dictionary, "SMask", &mask) { return nil }
        if CGPDFDictionaryGetDictionary(dictionary, "Mask", &mask) { return nil }
        var maskArray: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(dictionary, "Mask", &maskArray) { return nil }
        var decode: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(dictionary, "Decode", &decode) { return nil }
        var imageMask: CGPDFBoolean = 0
        if CGPDFDictionaryGetBoolean(dictionary, "ImageMask", &imageMask), imageMask != 0 { return nil }
        var width: CGPDFInteger = 0
        var height: CGPDFInteger = 0
        guard CGPDFDictionaryGetInteger(dictionary, "Width", &width),
              CGPDFDictionaryGetInteger(dictionary, "Height", &height),
              width > 0, height > 0 else { return nil }
        // 旋转或镜像过的放置矩阵不换算，直接回落整页渲染。
        guard abs(matrix.b) < 0.01, abs(matrix.c) < 0.01, matrix.a > 0 else { return nil }
        let userRect = CGRect(x: 0, y: 0, width: 1, height: 1).applying(matrix)
        guard userRect.width > 0.5, userRect.height > 0.5 else { return nil }
        var format = CGPDFDataFormat.raw
        guard let data = CGPDFStreamCopyData(stream, &format), format == .jpegEncoded else { return nil }
        return Extracted(data: data as Data, userRect: userRect, flipsVertically: matrix.d < 0,
                         pixelWidth: Int(width), pixelHeight: Int(height))
    }
}

/// 内容流扫描状态。回调是 C 函数指针，不能捕获上下文，所以全部状态放在这里。
private final class LocalPDFEmbeddedPageScan {
    enum PathShape {
        case empty
        case rectangle(CGRect)
        case complex
    }

    let stream: CGPDFContentStreamRef
    let pageBox: CGRect
    var matrix = CGAffineTransform.identity
    var matrixStack: [CGAffineTransform] = []
    var path = PathShape.empty
    var imageStream: CGPDFStreamRef?
    var imageMatrix: CGAffineTransform?
    var imageCount = 0
    var textRenderingMode = 0
    var rejected = false

    init(stream: CGPDFContentStreamRef, pageBox: CGRect) {
        self.stream = stream
        self.pageBox = pageBox
    }
}

private func localPDFScanState(_ info: UnsafeMutableRawPointer?) -> LocalPDFEmbeddedPageScan? {
    guard let info else { return nil }
    return Unmanaged<LocalPDFEmbeddedPageScan>.fromOpaque(info).takeUnretainedValue()
}

private let localPDFScanConcatMatrix: CGPDFOperatorCallback = { scanner, info in
    guard let state = localPDFScanState(info) else { return }
    var f: CGPDFReal = 0
    var e: CGPDFReal = 0
    var d: CGPDFReal = 0
    var c: CGPDFReal = 0
    var b: CGPDFReal = 0
    var a: CGPDFReal = 0
    guard CGPDFScannerPopNumber(scanner, &f), CGPDFScannerPopNumber(scanner, &e),
          CGPDFScannerPopNumber(scanner, &d), CGPDFScannerPopNumber(scanner, &c),
          CGPDFScannerPopNumber(scanner, &b), CGPDFScannerPopNumber(scanner, &a) else {
        state.rejected = true
        return
    }
    let concatenated = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
    state.matrix = concatenated.concatenating(state.matrix)
}

private let localPDFScanSaveState: CGPDFOperatorCallback = { _, info in
    guard let state = localPDFScanState(info) else { return }
    state.matrixStack.append(state.matrix)
}

private let localPDFScanRestoreState: CGPDFOperatorCallback = { _, info in
    guard let state = localPDFScanState(info) else { return }
    if let matrix = state.matrixStack.popLast() { state.matrix = matrix }
}

private let localPDFScanRectangle: CGPDFOperatorCallback = { scanner, info in
    guard let state = localPDFScanState(info) else { return }
    var height: CGPDFReal = 0
    var width: CGPDFReal = 0
    var y: CGPDFReal = 0
    var x: CGPDFReal = 0
    guard CGPDFScannerPopNumber(scanner, &height), CGPDFScannerPopNumber(scanner, &width),
          CGPDFScannerPopNumber(scanner, &y), CGPDFScannerPopNumber(scanner, &x) else {
        state.path = .complex
        return
    }
    if case .empty = state.path {
        // 路径按构造时的用户空间记录，之后再有 cm 也不该改变它的位置。
        let rectangle = CGRect(x: x, y: y, width: width, height: height).applying(state.matrix)
        state.path = .rectangle(rectangle)
    } else {
        state.path = .complex
    }
}

private let localPDFScanComplexPath: CGPDFOperatorCallback = { _, info in
    guard let state = localPDFScanState(info) else { return }
    state.path = .complex
}

private let localPDFScanClip: CGPDFOperatorCallback = { _, info in
    guard let state = localPDFScanState(info) else { return }
    switch state.path {
    case .empty:
        break
    case .complex:
        state.rejected = true
    case .rectangle(let clip):
        // 只接受不比页面小的矩形裁切；其余裁切会改变可见范围。
        let page = state.pageBox
        let tolerance: CGFloat = 0.5
        if clip.minX > page.minX + tolerance || clip.minY > page.minY + tolerance
            || clip.maxX < page.maxX - tolerance || clip.maxY < page.maxY - tolerance {
            state.rejected = true
        }
    }
}

private let localPDFScanEndPath: CGPDFOperatorCallback = { _, info in
    guard let state = localPDFScanState(info) else { return }
    state.path = .empty
}

private let localPDFScanFill: CGPDFOperatorCallback = { _, info in
    guard let state = localPDFScanState(info) else { return }
    if case .empty = state.path {} else { state.rejected = true }
    state.path = .empty
}

private let localPDFScanStroke: CGPDFOperatorCallback = { _, info in
    guard let state = localPDFScanState(info) else { return }
    if case .empty = state.path {} else { state.rejected = true }
    state.path = .empty
}

private let localPDFScanFillAndStroke: CGPDFOperatorCallback = { _, info in
    guard let state = localPDFScanState(info) else { return }
    if case .empty = state.path {} else { state.rejected = true }
    state.path = .empty
}

private let localPDFScanReject: CGPDFOperatorCallback = { _, info in
    localPDFScanState(info)?.rejected = true
}

private let localPDFScanDrawObject: CGPDFOperatorCallback = { scanner, info in
    guard let state = localPDFScanState(info) else { return }
    var name: UnsafePointer<Int8>?
    guard CGPDFScannerPopName(scanner, &name), let name,
          let object = CGPDFContentStreamGetResource(state.stream, "XObject", name) else {
        state.rejected = true
        return
    }
    var stream: CGPDFStreamRef?
    guard CGPDFObjectGetType(object) == .stream,
          withUnsafeMutablePointer(to: &stream, { CGPDFObjectGetValue(object, .stream, $0) }),
          let stream, let dictionary = CGPDFStreamGetDictionary(stream) else {
        state.rejected = true
        return
    }
    var subtype: UnsafePointer<Int8>?
    guard CGPDFDictionaryGetName(dictionary, "Subtype", &subtype), let subtype,
          String(cString: subtype) == "Image" else {
        // 表单 XObject 之类会画出图片以外的东西。
        state.rejected = true
        return
    }
    state.imageCount += 1
    guard state.imageCount == 1 else {
        state.rejected = true
        return
    }
    state.imageStream = stream
    state.imageMatrix = state.matrix
}

private let localPDFScanGraphicsState: CGPDFOperatorCallback = { scanner, info in
    guard let state = localPDFScanState(info) else { return }
    var name: UnsafePointer<Int8>?
    guard CGPDFScannerPopName(scanner, &name), let name,
          let object = CGPDFContentStreamGetResource(state.stream, "ExtGState", name) else {
        state.rejected = true
        return
    }
    var dictionary: CGPDFDictionaryRef?
    guard CGPDFObjectGetType(object) == .dictionary,
          withUnsafeMutablePointer(to: &dictionary, { CGPDFObjectGetValue(object, .dictionary, $0) }),
          let dictionary else {
        state.rejected = true
        return
    }
    // 透明度、软掩码或混合模式都会让直取结果和整页渲染不一样。
    var value: CGPDFReal = 0
    if CGPDFDictionaryGetNumber(dictionary, "ca", &value), value < 1 { state.rejected = true }
    if CGPDFDictionaryGetNumber(dictionary, "CA", &value), value < 1 { state.rejected = true }
    var softMask: CGPDFDictionaryRef?
    if CGPDFDictionaryGetDictionary(dictionary, "SMask", &softMask) { state.rejected = true }
    var blend: UnsafePointer<Int8>?
    if CGPDFDictionaryGetName(dictionary, "BM", &blend) { state.rejected = true }
}

private let localPDFScanTextRenderingMode: CGPDFOperatorCallback = { scanner, info in
    guard let state = localPDFScanState(info) else { return }
    var mode: CGPDFInteger = 0
    guard CGPDFScannerPopInteger(scanner, &mode) else {
        state.rejected = true
        return
    }
    state.textRenderingMode = Int(mode)
}

private let localPDFScanShowText: CGPDFOperatorCallback = { _, info in
    guard let state = localPDFScanState(info) else { return }
    // 3 = 不可见，OCR 文字层就是这个模式，不影响直取。
    if state.textRenderingMode != 3 { state.rejected = true }
}
