import Foundation
import Testing
import CoreGraphics
import ImageIO
@testable import mtsk

/// 通用横向切片乱序规则（slice-scramble）的规则级测试。
/// 使用合成位图验证条带顺序，不依赖网络。
@Suite("Slice scramble image decoder")
struct SliceScrambleTests {
    private let roumanRule = "slice-scramble?when=/sr:1/&key=base64name&rows=md5tail%10+5"

    @Test func parsesRuleAndCanonicalizes() throws {
        let rule = try #require(SliceScrambleRule(raw: "  slice-scramble?when=/sr:1/&key=base64name&rows=md5tail%10+5  "))
        #expect(rule.canonical == roumanRule)
        #expect(rule.when == ["/sr:1/"])
        #expect(rule.key == .base64name)
        #expect(rule.rows == .md5Tail(modulus: 10, offset: 5))

        // 参数顺序不影响规范写法，默认 key=name。
        let reordered = try #require(SliceScrambleRule(raw: "slice-scramble?rows=md5tail%10+5&key=base64name&when=/sr:1/"))
        #expect(reordered.canonical == roumanRule)

        let fixed = try #require(SliceScrambleRule(raw: "slice-scramble?rows=8"))
        #expect(fixed.key == .name)
        #expect(fixed.when.isEmpty)
        #expect(fixed.canonical == "slice-scramble?key=name&rows=8")
        #expect(fixed.matches("https://example.com/any.webp"))
        #expect(fixed.rowCount(forURL: "https://example.com/any.webp") == 8)
    }

    @Test func rejectsMalformedRules() {
        #expect(SliceScrambleRule(raw: "slice-scramble") == nil)
        #expect(SliceScrambleRule(raw: "slice-scramble?key=base64name") == nil)
        #expect(SliceScrambleRule(raw: "slice-scramble?rows=0") == nil)
        #expect(SliceScrambleRule(raw: "slice-scramble?rows=abc") == nil)
        #expect(SliceScrambleRule(raw: "slice-scramble?rows=md5tail%0+5") == nil)
        #expect(SliceScrambleRule(raw: "slice-scramble?rows=md5tail%10+x") == nil)
        #expect(SliceScrambleRule(raw: "slice-scramble?rows=8&key=unknown") == nil)
        #expect(SliceScrambleRule(raw: "slice-scramble?rows=8&when=") == nil)
        #expect(SliceScrambleRule(raw: "slice-scramble?rows=8&unknown=1") == nil)
        #expect(SliceScrambleRule(raw: "jm-scramble") == nil)
    }

    @Test func rowCountMatchesSiteScript() throws {
        let rule = try #require(SliceScrambleRule(raw: roumanRule))
        // 实测章节图片：条带数 = md5(base64 解码后的 s3 路径) 末字节 % 10 + 5。
        let expectedRows: [(file: String, rows: Int)] = [
            ("00006", 6), ("00007", 12), ("00008", 8), ("00009", 8),
            ("00010", 11), ("00011", 6), ("00012", 14), ("00019", 7),
        ]
        for item in expectedRows {
            let url = Self.roumanURL(fileStem: item.file, sr: 1)
            #expect(rule.matches(url))
            #expect(rule.rowCount(forURL: url) == item.rows, "file \(item.file)")
        }
        #expect(rule.hashKey(forURL: Self.roumanURL(fileStem: "00006", sr: 1))
            == "s3://rouman/images/cmizgttnu000us6x6ubhltbva/18c/1236488/00006.webp")
    }

    @Test func triggerSkipsUnscrambledImages() throws {
        let rule = try #require(SliceScrambleRule(raw: roumanRule))
        #expect(!rule.matches(Self.roumanURL(fileStem: "00002", sr: 0)))
        #expect(rule.matches(Self.roumanURL(fileStem: "00006", sr: 1)))

        let payload = Data([0x01, 0x02, 0x03, 0x04])
        let decoder = SliceScrambleNativeDecoder(rule: rule)
        #expect(decoder.decode(payload, imageURL: Self.roumanURL(fileStem: "00002", sr: 0)) == payload)
        #expect(decoder.decode(payload, imageURL: "https://example.com/cover.jpg") == payload)
    }

    @Test func registryAndDecodePlanUseFullRule() {
        let decoder = ComicImageNativeDecoderRegistry.decoder(forRule: "@" + roumanRule)
        #expect(decoder is SliceScrambleNativeDecoder)
        #expect(decoder?.identifier == roumanRule)
        #expect(ComicImageNativeDecoderRegistry.decoder(forRule: "slice-scramble?rows=abc") == nil)

        let plan = ComicImageDecodePlan(raw: roumanRule)
        #expect(plan.nativeDecoderIdentifier == roumanRule)
        #expect(plan.script == nil)
        #expect(plan.salt == roumanRule)
        #expect(plan.nativeDecoder is SliceScrambleNativeDecoder)
        #expect(ComicImageDecodePlan(raw: "@" + roumanRule) == plan)
    }

    @Test func manifestPersistsParameterizedNativeRule() throws {
        let manifest = ComicChapterManifest(
            bookID: "b",
            sourceID: "s",
            chapterID: "c",
            chapterURL: "https://example.com/c",
            chapterIndex: 0,
            title: "t",
            revision: "r",
            pages: [],
            decodeNativeDecoder: roumanRule
        )
        #expect(manifest.decodePlan == ComicImageDecodePlan(raw: roumanRule))
        #expect(manifest.decodeScript == nil)

        let data = try JSONEncoder().encode(manifest)
        let decoded = try JSONDecoder().decode(ComicChapterManifest.self, from: data)
        #expect(decoded.decodeNativeDecoder == roumanRule)
        #expect(decoded.decodePlan == manifest.decodePlan)

        // 旧版清单只有 decodeRule 字段时，也应按完整规则还原为原生解码。
        let legacyJSON: [String: Any] = [
            "bookID": "b",
            "sourceID": "s",
            "chapterID": "c",
            "chapterURL": "https://example.com/c",
            "chapterIndex": 0,
            "title": "t",
            "revision": "r",
            "pages": [],
            "decodeRule": roumanRule,
            "blocks": [],
            "fetchedAt": 0,
        ]
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
        let legacy = try JSONDecoder().decode(ComicChapterManifest.self, from: legacyData)
        #expect(legacy.decodeNativeDecoder == roumanRule)
        #expect(legacy.decodeScript == nil)
    }

    @Test func descrambleRestoresBandOrderWithoutRemainder() throws {
        let rows = 4
        let source = try #require(makeGradientImage(width: 8, height: 40))
        let scrambled = try #require(BandScrambleImageProcessor.descramble(source, rows: rows))
        let restored = try #require(BandScrambleImageProcessor.descramble(scrambled, rows: rows))
        #expect(try pixelBytes(of: restored) == pixelBytes(of: source))
    }

    @Test func descrambleMovesBottomRemainderBandToTop() throws {
        let rows = 4
        let height = 39 // 每带 9 行，余数 3 并入输入的最底一条（12 行）
        let width = 8
        let source = try #require(makeGradientImage(width: width, height: height))
        let output = try #require(BandScrambleImageProcessor.descramble(source, rows: rows))
        let inputRows = try topRowIntensities(of: source)
        let outputRows = try topRowIntensities(of: output)
        let expected = Array(inputRows[27..<39]) + Array(inputRows[18..<27])
            + Array(inputRows[9..<18]) + Array(inputRows[0..<9])
        #expect(outputRows.count == expected.count)
        for (actual, want) in zip(outputRows, expected) {
            #expect(abs(actual - want) <= 2)
        }
    }

    @Test func descrambleLeavesGIFUntouched() {
        let gif = Data([0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x00, 0x00])
        let output = BandScrambleImageProcessor.descrambleIfNeeded(data: gif, rows: 6)
        #expect(output == gif)
    }

    // MARK: - Helpers

    private static func roumanURL(fileStem: String, sr: Int) -> String {
        // 原始文件名即 s3 路径的 base64（标准字母表，去掉补位）。
        let s3Path = "s3://rouman/images/cmizgttnu000us6x6ubhltbva/18c/1236488/\(fileStem).webp"
        let encoded = Data(s3Path.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "https://v2.towm85.xyz/m/K0-AXFF_9diSxOWEm-SbYIooldKOcLJKhj7MKnTWKCw/wm:0/sr:\(sr)/\(encoded).webp"
    }

    private func makeGradientImage(width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        // 每一行一个不同灰度，便于比较行顺序。
        for y in 0..<height {
            let value = CGFloat(y) / CGFloat(max(height - 1, 1))
            context.setFillColor(CGColor(colorSpace: colorSpace, components: [value, value, value, 1])!)
            context.fill(CGRect(x: 0, y: y, width: width, height: 1))
        }
        return context.makeImage()
    }

    private func topRowIntensities(of image: CGImage) throws -> [Int] {
        let width = image.width
        let height = image.height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        try buffer.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                throw NSError(domain: "SliceScrambleTests", code: 1)
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        // CGBitmapContext 内存第 0 行对应图像顶部。
        return (0..<height).map { row in
            Int(buffer[(row * width + width / 2) * 4])
        }
    }

    private func pixelBytes(of image: CGImage) throws -> [UInt8] {
        let width = image.width
        let height = image.height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        try buffer.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                throw NSError(domain: "SliceScrambleTests", code: 1)
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return buffer
    }
}
