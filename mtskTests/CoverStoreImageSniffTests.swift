import Foundation
import XCTest
@testable import mtsk

/// 封面缓存放行规则：Content-Type 不是 image/* 时按文件头判断是否真的是图片。
final class CoverStoreImageSniffTests: XCTestCase {
    func testRecognizesCommonImageSignatures() {
        XCTAssertTrue(CoverStore.looksLikeImageData(Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]))) // JPEG
        XCTAssertTrue(CoverStore.looksLikeImageData(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A]))) // PNG
        XCTAssertTrue(CoverStore.looksLikeImageData(Data(Array("GIF89a".utf8)))) // GIF
        XCTAssertTrue(CoverStore.looksLikeImageData(Data([0x42, 0x4D, 0x36, 0x00]))) // BMP
        var webp = Data(Array("RIFF".utf8))
        webp.append(contentsOf: [0x24, 0x00, 0x00, 0x00])
        webp.append(contentsOf: Array("WEBPVP8 ".utf8))
        XCTAssertTrue(CoverStore.looksLikeImageData(webp))
        var heic = Data([0x00, 0x00, 0x00, 0x18])
        heic.append(contentsOf: Array("ftypheic".utf8))
        XCTAssertTrue(CoverStore.looksLikeImageData(heic))
    }

    func testRejectsNonImageBodies() {
        XCTAssertFalse(CoverStore.looksLikeImageData(Data()))
        XCTAssertFalse(CoverStore.looksLikeImageData(Data([0xFF, 0xD8])))
        XCTAssertFalse(CoverStore.looksLikeImageData(Data("<html><body>403</body></html>".utf8)))
        XCTAssertFalse(CoverStore.looksLikeImageData(Data("{\"error\":\"forbidden\"}".utf8)))
        // RIFF 但不是 WEBP（例如 WAV）不放行
        var wav = Data(Array("RIFF".utf8))
        wav.append(contentsOf: [0x24, 0x00, 0x00, 0x00])
        wav.append(contentsOf: Array("WAVEfmt ".utf8))
        XCTAssertFalse(CoverStore.looksLikeImageData(wav))
    }
}
