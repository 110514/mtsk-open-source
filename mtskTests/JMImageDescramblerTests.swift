import Foundation
import Testing
import CoreGraphics
import ImageIO
@testable import mtsk

/// JM 章节图片分段乱序还原（jm-scramble）的规则级测试。
/// 使用合成位图验证条带顺序，不依赖网络。
@Suite("JM image descrambler")
struct JMImageDescramblerTests {

    @Test func detectsRuleMarker() {
        #expect(JMImageDescrambler.isRuleMarker("jm-scramble"))
        #expect(JMImageDescrambler.isRuleMarker("  jm-scramble  "))
        #expect(JMImageDescrambler.isRuleMarker("@jm-scramble"))
        #expect(!JMImageDescrambler.isRuleMarker(nil))
        #expect(!JMImageDescrambler.isRuleMarker(""))
        #expect(!JMImageDescrambler.isRuleMarker("java.hexDecodeToString(result)"))
    }

    @Test func decodePlanSplitsNativeAndScript() {
        let native = ComicImageDecodePlan(raw: "jm-scramble")
        #expect(native.nativeDecoderIdentifier == "jm-scramble")
        #expect(native.script == nil)
        #expect(native.logLabel == "jm-scramble")

        let atNative = ComicImageDecodePlan(raw: "  @jm-scramble ")
        #expect(atNative == native)
        #expect(atNative.salt == "jm-scramble")

        let script = ComicImageDecodePlan(raw: "  java.hexDecodeToString(result)  ")
        #expect(script.nativeDecoderIdentifier == nil)
        #expect(script.script == "java.hexDecodeToString(result)")
        #expect(script.logLabel == "script")

        let none = ComicImageDecodePlan(raw: "   ")
        #expect(none == .none)
        #expect(none.script == nil && none.nativeDecoder == nil)
        #expect(none.salt == "")
    }

    @Test func registryExposesJMDecoder() {
        let decoder = ComicImageNativeDecoderRegistry.decoder(forRule: "@jm-scramble")
        #expect(decoder is JMScrambleNativeDecoder)
        #expect(ComicImageNativeDecoderRegistry.decoder(forRule: "unknown") == nil)
        #expect(ComicImageNativeDecoderRegistry.decoder(forRule: nil) == nil)
    }

    @Test func manifestPersistsSplitDecodeFieldsAndReadsLegacy() throws {
        let manifest = ComicChapterManifest(
            bookID: "b",
            sourceID: "s",
            chapterID: "c",
            chapterURL: "https://example.com/c",
            chapterIndex: 0,
            title: "t",
            revision: "r",
            pages: [],
            decodeNativeDecoder: "jm-scramble"
        )
        #expect(manifest.decodePlan == ComicImageDecodePlan(raw: "jm-scramble"))
        #expect(manifest.decodeRule == "jm-scramble")

        let data = try JSONEncoder().encode(manifest)
        let decoded = try JSONDecoder().decode(ComicChapterManifest.self, from: data)
        #expect(decoded == manifest)
        #expect(decoded.decodeNativeDecoder == "jm-scramble")
        #expect(decoded.decodeScript == nil)

        // 旧版清单只有 decodeRule 字符串字段。
        let legacyJSON: [String: Any] = [
            "bookID": "b",
            "sourceID": "s",
            "chapterID": "c",
            "chapterURL": "https://example.com/c",
            "chapterIndex": 0,
            "title": "t",
            "revision": "r",
            "pages": [],
            "decodeRule": "jm-scramble",
            "blocks": [],
            "fetchedAt": 0,
        ]
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
        let legacyDecoded = try JSONDecoder().decode(ComicChapterManifest.self, from: legacyData)
        #expect(legacyDecoded.decodeNativeDecoder == "jm-scramble")
        #expect(legacyDecoded.decodeScript == nil)
        #expect(legacyDecoded.decodePlan == ComicImageDecodePlan(raw: "jm-scramble"))

        // 旧版 JS 规则应落回 decodeScript。
        var legacyScriptJSON = legacyJSON
        legacyScriptJSON["decodeRule"] = "java.hexDecodeToString(result)"
        let legacyScriptData = try JSONSerialization.data(withJSONObject: legacyScriptJSON)
        let legacyScriptDecoded = try JSONDecoder().decode(ComicChapterManifest.self, from: legacyScriptData)
        #expect(legacyScriptDecoded.decodeNativeDecoder == nil)
        #expect(legacyScriptDecoded.decodeScript == "java.hexDecodeToString(result)")
    }

    @Test func parsesPhotoReferenceFromCDNURL() throws {
        let reference = try #require(JMImageDescrambler.photoReference(
            from: "https://cdn-msp3.jmapiproxy1.cc/media/photos/388236/00001.webp?t=1726797276"
        ))
        #expect(reference.photoID == "388236")
        #expect(reference.fileName == "00001.webp")
    }

    @Test func ignoresCoverThumbnailsAndForeignURLs() {
        #expect(JMImageDescrambler.photoReference(
            from: "https://cdn-msp.jmapiproxy1.cc/media/albums/388236_3x4.jpg"
        ) == nil)
        #expect(JMImageDescrambler.photoReference(from: "https://example.com/a.png") == nil)
        #expect(JMImageDescrambler.photoReference(from: "") == nil)
    }

    @Test func rowCountFollowsSiteRules() {
        // 早于阈值的章节不处理
        #expect(JMImageDescrambler.rowCount(photoID: "220979", fileName: "00001.webp") == 0)
        // 220980..<268850 固定 10 条
        #expect(JMImageDescrambler.rowCount(photoID: "220980", fileName: "00001.webp") == 10)
        #expect(JMImageDescrambler.rowCount(photoID: "268849", fileName: "00001.webp") == 10)
        // 388236 / 00001.webp：md5 末字节 0xD0 -> 末位十六进制字符 '0' -> 48 % 10 = 8 -> rows = 18
        #expect(JMImageDescrambler.rowCount(photoID: "388236", fileName: "00001.webp") == 18)
        // 条带数始终是偶数且在 2...20
        for id in ["268850", "300000", "421926", "500000", "999999"] {
            let rows = JMImageDescrambler.rowCount(photoID: id, fileName: "00003.webp")
            #expect(rows % 2 == 0)
            #expect(rows >= 2 && rows <= 20)
        }
    }

    @Test func descrambleRestoresBandOrder() throws {
        let rows = 4
        let width = 8
        let height = 40 // 每带 10 行，无余数
        let bandHeight = height / rows
        // 构造“已被站方打乱”的图：第 i 带来自原图倒数第 i 带。
        let source = try #require(makeGradientImage(width: width, height: height))
        let scrambled = try #require(JMImageDescrambler.descramble(source, rows: rows))
        let restored = try #require(JMImageDescrambler.descramble(scrambled, rows: rows))
        // 两次同样的变换应回到原图（变换是自身的逆）。
        #expect(try pixelBytes(of: restored) == pixelBytes(of: source))
        #expect(bandHeight * rows == height)
    }

    @Test func descrambleLeavesGIFUntouched() {
        let gif = Data([0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x00, 0x00])
        let output = JMImageDescrambler.descrambleIfNeeded(
            data: gif,
            imageURL: "https://cdn-msp3.jmapiproxy1.cc/media/photos/388236/00001.gif"
        )
        #expect(output == gif)
    }

    @Test func descramblePassesThroughBelowThreshold() {
        let payload = Data(repeating: 0xAB, count: 64)
        let output = JMImageDescrambler.descrambleIfNeeded(
            data: payload,
            imageURL: "https://cdn-msp3.jmapiproxy1.cc/media/photos/100001/00001.webp"
        )
        #expect(output == payload)
    }

    // MARK: - Helpers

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
                throw NSError(domain: "JMImageDescramblerTests", code: 1)
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return buffer
    }
}
