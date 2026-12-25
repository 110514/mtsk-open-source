//
//  JMImageDescrambler.swift
//  mtsk
//
//  禁漫天堂(JM)章节图片分段乱序还原。
//  站方对 photoId ≥ 220980 的章节图片按横向条带重排：
//   - 220980 ≤ id < 268850：rows = 10
//   - id ≥ 268850：modulus = (id ≥ 421926 ? 8 : 10)
//     n = md5(id + 去扩展名文件名) 最后一个十六进制字符的 ASCII 码 % modulus
//     rows = 2 * n + 2
//  还原时把图片按 rows 等分（余数 over 并入第 0 条），按站方顺序反向贴回。
//
//  本步骤在字节层执行（imageDecode 阶段），还原后的 JPEG 字节进入磁盘缓存，
//  后续显示解码与离线下载都直接拿到正常图片。GIF 与封面缩略图原样透传。
//

import Foundation
import CoreGraphics
import CryptoKit
import ImageIO

enum JMImageDescrambler {

    /// `ruleContent.imageDecode` 中使用这个标记即可开启原生还原。
    static let ruleMarker = "jm-scramble"

    /// 站方从该章节 id 起开始分段乱序。
    static let scrambleThreshold = 220980

    struct PhotoReference: Equatable {
        let photoID: String
        let fileName: String
    }

    static func isRuleMarker(_ rule: String?) -> Bool {
        ComicImageNativeDecoderRegistry.decoder(forRule: rule) is JMScrambleNativeDecoder
    }

    /// 从图片地址解析 `/media/photos/{photoID}/{fileName}`。
    static func photoReference(from urlString: String) -> PhotoReference? {
        guard let url = URL(string: urlString) else { return nil }
        let components = url.path.split(separator: "/").map(String.init)
        guard let photosIndex = components.firstIndex(of: "photos"),
              photosIndex >= 1,
              components[photosIndex - 1] == "media",
              photosIndex + 1 < components.count else {
            return nil
        }
        let photoID = components[photosIndex + 1]
        let fileName = components[photosIndex + 2]
        guard Int(photoID) != nil, !fileName.isEmpty else { return nil }
        if fileName.lowercased().hasSuffix("_3x4.jpg") { return nil }
        return PhotoReference(photoID: photoID, fileName: fileName)
    }

    /// 需要切分的条带数；0 表示不需要还原。
    static func rowCount(photoID: String, fileName: String) -> Int {
        guard let pid = Int(photoID), pid >= scrambleThreshold else { return 0 }
        if pid < 268850 { return 10 }
        let modulus = pid >= 421926 ? 8 : 10
        let baseName: String
        if let dot = fileName.lastIndex(of: ".") {
            baseName = String(fileName[..<dot])
        } else {
            baseName = fileName
        }
        let digest = Array(Insecure.MD5.hash(data: Data((photoID + baseName).utf8)))
        guard let lastByte = digest.last else { return 0 }
        let lastHexChar = String(lastByte, radix: 16).last ?? "0"
        let code = Int(lastHexChar.asciiValue ?? 48)
        return 2 * (code % modulus) + 2
    }

    /// 按图片地址判断并还原；不需要处理或处理失败时返回原始数据。
    static func descrambleIfNeeded(data: Data, imageURL: String) -> Data {
        guard let reference = photoReference(from: imageURL) else { return data }
        let rows = rowCount(photoID: reference.photoID, fileName: reference.fileName)
        guard rows > 1 else { return data }
        if isGIF(data) { return data }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return data
        }
        guard let output = descramble(image, rows: rows) else { return data }
        return encodeJPEG(output) ?? data
    }

    static func isGIF(_ data: Data) -> Bool {
        guard data.count >= 3 else { return false }
        let bytes = [UInt8](data.prefix(3))
        return bytes == [0x47, 0x49, 0x46] // "GIF"
    }

    /// 把已解出的位图按条带重排（顶部为第 0 行）。
    static func descramble(_ image: CGImage, rows: Int) -> CGImage? {
        let height = image.height
        let width = image.width
        guard rows > 1, width > 0, height >= rows else { return nil }
        let over = height % rows
        let bandHeight = height / rows
        guard bandHeight > 0 else { return nil }
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        for i in 0..<rows {
            var move = bandHeight
            var ySource = height - move * (i + 1) - over
            var yDest = move * i
            if i == 0 {
                move += over
            } else {
                yDest += over
            }
            if move <= 0 { continue }
            ySource = max(0, ySource)
            let crop = CGRect(x: 0, y: ySource, width: width, height: move)
            guard let band = image.cropping(to: crop) else { continue }
            // CGContext 原点在左下角，而 yDest 以顶部为 0。
            let drawRect = CGRect(x: 0, y: height - (yDest + move), width: width, height: move)
            context.draw(band, in: drawRect)
        }
        return context.makeImage()
    }

    static func encodeJPEG(_ image: CGImage, quality: CGFloat = 0.95) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
