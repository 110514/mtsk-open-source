//
//  SliceImageDescrambler.swift
//  mtsk
//
//  通用横向切片乱序还原（imageDecode: slice-scramble?...）。
//
//  部分站点会把章节图片按横向条带整体倒序重排，而且只对部分图片生效
//  （如肉漫屋：图片地址路径包含 `/sr:1/` 时乱序，`/sr:0/` 时正常）。
//  书源在 chapterContent.moreKeys.imageDecode（或 Legado 的 ruleContent.imageDecode）
//  写一条声明式规则即可启用，不需要为每个站点新增原生解码器：
//
//    slice-scramble?when=/sr:1/&key=base64name&rows=md5tail%10+5
//
//  参数：
//    when （可选）图片地址包含该子串时才还原，多个用逗号分隔；缺省对所有图片生效。
//    key  哈希输入：name（默认，去扩展名的文件名）| base64name（文件名去扩展名后
//         base64 解码，兼容 URL-safe 字母表）| path（URL 路径）| url（完整地址）。
//    rows 条带数：固定整数；或 `md5tail[%M][+N]` = md5(key) 末字节 % M + N
//         （M 缺省 256，N 缺省 0；肉漫屋为 md5tail%10+5，即末两字符十六进制 % 10 + 5）。
//
//  条带排布与禁漫一致：按 rows 等分，余数并入最底一条，再整体倒序贴回。
//  未命中 when、条带数 ≤ 1、高度不足、GIF 或解码失败时原样返回输入字节。
//

import Foundation
import CoreGraphics
import CryptoKit
import ImageIO

/// `imageDecode: slice-scramble?...` 的解析结果。
struct SliceScrambleRule: Equatable, Sendable {
    enum KeySource: String, Sendable {
        case name
        case base64name
        case path
        case url
    }

    enum Rows: Equatable, Sendable {
        case fixed(Int)
        /// md5 最后一个字节 % modulus + offset。
        case md5Tail(modulus: Int, offset: Int)
    }

    static let prefix = "slice-scramble"

    let when: [String]
    let key: KeySource
    let rows: Rows

    init?(raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let pieces = trimmed.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard pieces.count == 2,
              pieces[0].lowercased() == Self.prefix,
              let params = Self.parseQuery(String(pieces[1])) else {
            return nil
        }
        var when: [String] = []
        var key: KeySource = .name
        var rows: Rows?
        for (name, value) in params {
            switch name.lowercased() {
            case "when":
                let patterns = value
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                guard !patterns.isEmpty else { return nil }
                when = patterns
            case "key":
                guard let parsed = KeySource(rawValue: value.lowercased()) else { return nil }
                key = parsed
            case "rows":
                guard let parsed = Self.parseRows(value) else { return nil }
                rows = parsed
            default:
                return nil
            }
        }
        guard let rows else { return nil }
        self.when = when
        self.key = key
        self.rows = rows
    }

    /// 规范写法：注册表标识、清单落库与缓存盐都用它，保证等价写法得到同一结果。
    var canonical: String {
        var parts: [String] = []
        if !when.isEmpty {
            parts.append("when=" + when.joined(separator: ","))
        }
        parts.append("key=" + key.rawValue)
        switch rows {
        case .fixed(let count):
            parts.append("rows=\(count)")
        case .md5Tail(let modulus, let offset):
            parts.append(offset == 0 ? "rows=md5tail%\(modulus)" : "rows=md5tail%\(modulus)+\(offset)")
        }
        return Self.prefix + "?" + parts.joined(separator: "&")
    }

    /// 图片地址是否命中 `when`（缺省 `when` 时全部命中）。
    func matches(_ urlString: String) -> Bool {
        when.isEmpty || when.contains { urlString.contains($0) }
    }

    /// 该图片应切分的条带数；≤ 1 表示无需还原。
    func rowCount(forURL urlString: String) -> Int {
        switch rows {
        case .fixed(let count):
            return count
        case .md5Tail(let modulus, let offset):
            guard modulus > 0 else { return 0 }
            let digest = Array(Insecure.MD5.hash(data: Data(hashKey(forURL: urlString).utf8)))
            guard let last = digest.last else { return 0 }
            return Int(last) % modulus + offset
        }
    }

    /// 参与哈希的字符串，由 `key` 参数决定。
    func hashKey(forURL urlString: String) -> String {
        let url = URL(string: urlString)
        let path = url?.path ?? urlString
        switch key {
        case .url:
            return urlString
        case .path:
            return path
        case .name:
            return Self.fileStem(fromPath: path)
        case .base64name:
            let stem = Self.fileStem(fromPath: path)
            return Self.decodeBase64(stem) ?? stem
        }
    }

    /// 路径最后一段去掉最后一个扩展名（与站点脚本 `split('.').slice(0,-1).join('.')` 一致）。
    static func fileStem(fromPath path: String) -> String {
        let last = path.split(separator: "/").last.map(String.init) ?? ""
        guard let dot = last.lastIndex(of: ".") else { return last }
        return String(last[..<dot])
    }

    /// 容错 base64 解码（URL-safe 字母表、缺省补位）。
    static func decodeBase64(_ raw: String) -> String? {
        var text = raw
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            .filter { !$0.isWhitespace }
        guard !text.isEmpty else { return nil }
        let remainder = text.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            text += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: text) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func parseQuery(_ query: String) -> [(String, String)]? {
        guard !query.isEmpty else { return nil }
        var pairs: [(String, String)] = []
        for item in query.split(separator: "&", omittingEmptySubsequences: true) {
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return nil }
            let name = pair[0].trimmingCharacters(in: .whitespaces)
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty else { return nil }
            pairs.append((name, value))
        }
        return pairs.isEmpty ? nil : pairs
    }

    private static func parseRows(_ raw: String) -> Rows? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let fixed = Int(value) {
            return fixed > 0 ? .fixed(fixed) : nil
        }
        guard value.hasPrefix("md5tail") else { return nil }
        var rest = value.dropFirst("md5tail".count)[...]
        var modulus = 256
        var offset = 0
        if rest.hasPrefix("%") {
            rest = rest.dropFirst()
            let digits = rest.prefix { $0.isNumber }
            guard !digits.isEmpty, let parsed = Int(digits), parsed > 0 else { return nil }
            modulus = parsed
            rest = rest.dropFirst(digits.count)
        }
        if rest.hasPrefix("+") {
            rest = rest.dropFirst()
            let digits = rest.prefix { $0.isNumber }
            guard !digits.isEmpty, let parsed = Int(digits), parsed >= 0 else { return nil }
            offset = parsed
            rest = rest.dropFirst(digits.count)
        }
        guard rest.isEmpty else { return nil }
        return .md5Tail(modulus: modulus, offset: offset)
    }
}

/// 通用 `slice-scramble` 原生解码器：按规则命中地址、计算条带数并还原。
struct SliceScrambleNativeDecoder: ComicImageNativeDecoder {
    let rule: SliceScrambleRule

    var identifier: String { rule.canonical }

    func decode(_ data: Data, imageURL: String) -> Data {
        guard rule.matches(imageURL) else { return data }
        let rows = rule.rowCount(forURL: imageURL)
        guard rows > 1 else { return data }
        return BandScrambleImageProcessor.descrambleIfNeeded(data: data, rows: rows)
    }
}

/// 横向条带倒序还原的位图实现，禁漫（JMImageDescrambler）与通用规则共用。
enum BandScrambleImageProcessor {
    /// 按条带数还原图片字节；GIF、无法解码或尺寸不足时原样返回输入。
    static func descrambleIfNeeded(data: Data, rows: Int) -> Data {
        guard rows > 1, !isGIF(data) else { return data }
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
    /// 源图最底一条吸收 `height % rows` 余数，贴到顶部后其余条带依次向上顺延。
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
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return output as Data
    }
}
