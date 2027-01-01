//
//  ComicImageDecoder.swift
//  mtsk
//
//  PR-3：图片两级解码。
//  1) 字节变换：执行书源 imageDecode 脚本（复用 LegadoImageDecoder/JS 基础设施）；
//     无脚本时原样透传。
//  2) 显示解码：ImageIO 按目标尺寸生成缩略图（大图/长图下采样，保宽高比）。
//  两者绝不混淆：前者解“书源加密”，后者解“显示尺寸”。
//

import Foundation
import ImageIO
import ObjectiveC
import UIKit

/// 字节变换缝（生产走 Legado JS 解码，测试用 stub）。
protocol ComicImageBytesDecoding: Sendable {
    func decode(
        data: Data,
        script: String?,
        source: LegadoBookSource?,
        src: String,
        book: [String: String],
        chapter: [String: String],
        baseURL: String
    ) async -> Data?
}

struct LegadoScriptImageDecoder: ComicImageBytesDecoding {
    let decoder: LegadoImageDecoder

    func decode(
        data: Data,
        script: String?,
        source: LegadoBookSource?,
        src: String,
        book: [String: String],
        chapter: [String: String],
        baseURL: String
    ) async -> Data? {
        // 非 Legado 系书源无脚本执行上下文：跳过变换，按原文加载。
        guard let source else { return data }
        return await decoder.decodeContentImageData(
            source: source,
            script: script,
            src: src,
            data: data,
            book: book,
            chapter: chapter,
            baseURL: baseURL
        )
    }
}

enum ComicImageDecoder {
    // A thumbnail retains its encoded dimensions for native reader layout, even after a cache hit.
    nonisolated(unsafe) private static var sourceSizeKey: UInt8 = 0

    static func sourceSize(of image: UIImage) -> CGSize {
        (objc_getAssociatedObject(image, &sourceSizeKey) as? NSValue)?.cgSizeValue ?? image.size
    }

    #if DEBUG
    nonisolated(unsafe) static var onImageSourceCreated: (() -> Void)?
    #endif

    enum DecodedResult: Equatable {
        case valid(UIImage)
        case invalidData
        case decodeFailed
    }

    /// 单次解析 CGImageSource：校验有效性并直接产出显示用缩略图，避免同一份 Data 解析两次。
    static func decodeDisplayImage(
        from data: Data,
        maxPixelDimension: CGFloat
    ) -> DecodedResult {
        #if DEBUG
        onImageSourceCreated?()
        #endif
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else {
            return .invalidData
        }
        let clamped = max(Int(maxPixelDimension), 1)
        var maxPixelSize = clamped
        var sourceSize: CGSize?

        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
           let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
           width > 0, height > 0 {
            let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let size = (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
            sourceSize = size
            let aspectRatio = size.height / size.width
            if aspectRatio > 2.5 {
                let targetHeight = CGFloat(clamped) * aspectRatio
                maxPixelSize = max(Int(min(targetHeight, 8192)), clamped)
            }
        }

        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return .decodeFailed
        }
        let image = UIImage(cgImage: cgImage)
        if let sourceSize, sourceSize != image.size {
            objc_setAssociatedObject(image, &sourceSizeKey, NSValue(cgSize: sourceSize), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        return .valid(image)
    }

    /// 校验字节是否为可识别的图片格式（CGImageSource 可打开且含帧）。
    static func isValidImageData(_ data: Data) -> Bool {
        #if DEBUG
        onImageSourceCreated?()
        #endif
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else {
            return false
        }
        return true
    }

    /// 按目标尺寸生成显示用缩略图。最长边钳制到 maxPixelDimension，
    /// 长条漫画（高宽比 > 2.5）按宽度比例放大最长边限制，避免横向被压糊。
    static func displayImage(from data: Data, maxPixelDimension: CGFloat) -> UIImage? {
        if case .valid(let image) = decodeDisplayImage(from: data, maxPixelDimension: maxPixelDimension) {
            return image
        }
        return nil
    }

    /// 内存代价估算（像素数），供 NSCache cost 使用。
    static func memoryCost(of image: UIImage) -> Int {
        let pixels = Int(image.size.width * image.scale) * Int(image.size.height * image.scale)
        return max(pixels * 4, 1)
    }
}
