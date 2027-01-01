import Foundation
import Testing
@testable import mtsk

@Suite("MOBI publication")
struct MOBIPublicationTests {
    @Test func readsImagesInRecordOrderAndSkipsTextRecords() throws {
        let jpeg = MOBIFixture.jpeg(width: 800, height: 1200, fill: 0x11)
        let png = MOBIFixture.png(width: 800, height: 1200, fill: 0x22)
        let url = try MOBIFixture.assemble(payloads: [Array("TEXT-RECORD".utf8), jpeg, png], title: "合成漫画")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        #expect(MOBIPublication.isMOBIFile(at: url))
        let info = try MOBIPublication.read(at: url)
        #expect(info.title == "合成漫画")
        #expect(info.pages.map(\.record) == [2, 3])
        #expect(info.pages.map(\.format) == [.jpeg, .png])
        #expect(try Array(MOBIPublication.imageData(at: url, page: info.pages[0])) == jpeg)
        #expect(try Array(MOBIPublication.imageData(at: url, page: info.pages[1])) == png)
    }

    /// Amazon 与 Calibre 产的漫画常在图片记录末尾附一张 168x240 的封面缩略图，不能被当成最后一页。
    @Test func dropsTrailingCoverThumbnail() throws {
        let pages = (0..<5).map { _ in MOBIFixture.png(width: 800, height: 1200, fill: 0x33) }
        let url = try MOBIFixture.assemble(payloads: pages + [MOBIFixture.png(width: 168, height: 240, fill: 0x44)],
                                          title: "缩略图")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let info = try MOBIPublication.read(at: url)
        #expect(info.pages.count == 5)
    }

    /// 页数太少时不猜：没有中位数可比，原样返回。
    @Test func keepsEveryPageWhenThereIsNoComparableMedian() throws {
        let url = try MOBIFixture.assemble(payloads: [MOBIFixture.jpeg(width: 800, height: 1200, fill: 0x55),
                                                     MOBIFixture.png(width: 168, height: 240, fill: 0x66)], title: "两页")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        #expect(try MOBIPublication.read(at: url).pages.count == 2)
    }

    @Test func rejectsFilesWithoutPalmHeader() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mobi-junk-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("junk.azw3")
        try Data("不是 PDB 的文本".utf8).write(to: url)

        #expect(!MOBIPublication.isMOBIFile(at: url))
        #expect(throws: MOBIPublicationError.self) { try MOBIPublication.read(at: url) }
    }
}
