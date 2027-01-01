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
//  还原时把图片按 rows 等分（余数并入第 0 条），按站方顺序反向贴回。
//
//  本步骤在字节层执行（imageDecode 阶段），还原后的 JPEG 字节进入磁盘缓存，
//  后续显示解码与离线下载都直接拿到正常图片。GIF 与封面缩略图原样透传。
//  位图条带重排由 BandScrambleImageProcessor 共用实现。
//

import Foundation
import CoreGraphics
import CryptoKit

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
        return BandScrambleImageProcessor.descrambleIfNeeded(data: data, rows: rows)
    }

    static func isGIF(_ data: Data) -> Bool {
        BandScrambleImageProcessor.isGIF(data)
    }

    /// 把已解出的位图按条带重排（顶部为第 0 行）。
    static func descramble(_ image: CGImage, rows: Int) -> CGImage? {
        BandScrambleImageProcessor.descramble(image, rows: rows)
    }

    static func encodeJPEG(_ image: CGImage, quality: CGFloat = 0.95) -> Data? {
        BandScrambleImageProcessor.encodeJPEG(image, quality: quality)
    }
}
