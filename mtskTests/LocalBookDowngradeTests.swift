import Foundation
import Testing
@testable import mtsk

/// 新版本写过 MOBI/AZW3 之后，旧版本（Format 只有 pdf/epub/txt）打开同一个书库，
/// 必须仍然读得到它认识的书，并且不能把新书的目录当成孤儿目录删掉。
///
/// 旧版本的两处行为是这一组用例的前提，都在 1.1.7 的
/// \`LocalBookLibraryWorker.load()\` 里：整份 \`JSONDecoder().decode([LocalBook].self)\`，
/// 遇到未知 Format 直接抛错；以及清扫规则「64 位十六进制目录名且不在 ids 里就删」。
@Suite("Local book downgrade compatibility")
struct LocalBookDowngradeTests {
    /// 旧版本解码 library.json 的那一版结构：Format 里没有 mobi/azw3。
    private struct LegacyBook: Decodable {
        enum Format: String, Decodable { case pdf, epub, txt }
        let id: String
        let title: String
        let format: Format
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("downgrade-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func book(id: String, format: LocalBook.Format, title: String) -> LocalBook {
        LocalBook(id: id, title: title, author: "", format: format,
                  chapters: [], navigation: [], coverPath: nil, importedAt: Date())
    }

    private func indexURL(_ root: URL, comic: Bool = false) -> URL {
        root.appendingPathComponent(comic ? "library-comic.json" : "library.json")
    }

    /// 旧版本 + 新版本共用一个根目录：老书在 library.json，漫画在 library-comic.json，
    /// 两个目录都在磁盘上。
    @discardableResult
    private func seed(_ root: URL) throws -> (legacy: LocalBook, comic: LocalBook) {
        let manager = FileManager.default
        let legacy = book(id: String(repeating: "a", count: 64), format: .epub, title: "老 EPUB")
        let comic = book(id: LocalBook.comicIDPrefix + String(repeating: "b", count: 64),
                         format: .mobi, title: "新漫画")
        try JSONEncoder().encode([legacy]).write(to: indexURL(root))
        try JSONEncoder().encode([comic]).write(to: indexURL(root, comic: true))
        for name in [legacy.id, comic.id] {
            try manager.createDirectory(at: root.appendingPathComponent(name, isDirectory: true),
                                        withIntermediateDirectories: true)
        }
        return (legacy, comic)
    }

    /// 旧版本读 library.json 必须成功：出现任何未知 Format 它会让整个书架打不开。
    @Test func legacyDecoderReadsLibraryJSONAfterComicImport() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try seed(root)
        let loaded = try await LocalBookLibraryWorker(rootURL: root).load()
        #expect(Set(loaded.map(\.id)) == Set([seeded.legacy.id, seeded.comic.id]))

        let data = try Data(contentsOf: indexURL(root))
        let visible = try JSONDecoder().decode([LegacyBook].self, from: data)
        #expect(visible.map(\.id) == [seeded.legacy.id])
        #expect(!String(decoding: data, as: UTF8.self).contains("mobi"))
        #expect(!String(decoding: data, as: UTF8.self).contains("azw3"))
    }

    /// 旧版本 load() 的孤儿清扫：它不认识漫画书，按旧规则不能动漫画目录。
    @Test func legacyOrphanSweepKeepsComicDirectories() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try seed(root)

        let legacyIDs = Set([seeded.legacy.id])
        for child in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let name = child.lastPathComponent
            guard name.count == 64, name.allSatisfy({ "0123456789abcdef".contains($0) }),
                  !legacyIDs.contains(name) else { continue }
            try FileManager.default.removeItem(at: child)
        }

        let comicDirectory = root.appendingPathComponent(seeded.comic.id, isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: comicDirectory.path))
    }

    /// 降级期间只读老书，重新升级后漫画原样回来，进度和原文件都还在。
    @Test func upgradingAgainRestoresTheComic() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try seed(root)

        _ = try await LocalBookLibraryWorker(rootURL: root).load()
        let restored = try await LocalBookLibraryWorker(rootURL: root).load()
        let match = restored.first { $0.id == seeded.comic.id }
        let comic = try #require(match)
        #expect(comic.format == .mobi)
        #expect(comic.title == "新漫画")
        #expect(restored.count == 2)
    }

    /// 升级后新版本自己也要容错：读不懂的条目只跳过它自己，保存时原样写回，目录不被删。
    @Test func unreadableEntrySurvivesARewrite() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        let legacy = book(id: String(repeating: "a", count: 64), format: .txt, title: "老 TXT")
        let futureID = String(repeating: "c", count: 64)
        let future = "{\"id\":\"\(futureID)\",\"title\":\"未来的书\",\"author\":\"\","
            + "\"format\":\"future\",\"chapters\":[],\"navigation\":[],\"coverPath\":null,"
            + "\"importedAt\":790000000}"
        let legacyJSON = String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self)
        try Data("[\(legacyJSON),\(future)]".utf8).write(to: indexURL(root))
        for name in [legacy.id, futureID] {
            try manager.createDirectory(at: root.appendingPathComponent(name, isDirectory: true),
                                        withIntermediateDirectories: true)
        }

        let worker = LocalBookLibraryWorker(rootURL: root)
        let loaded = try await worker.load()
        #expect(loaded.map(\.id) == [legacy.id])
        #expect(manager.fileExists(atPath: root.appendingPathComponent(futureID).path),
                "读不懂的条目对应的目录不能被当成孤儿删掉")

        _ = try await worker.updateIntroduction(id: legacy.id, text: "简介")
        let rewritten = try String(contentsOf: indexURL(root), encoding: .utf8)
        #expect(rewritten.contains(futureID), "保存时要把读不懂的条目原样写回")
        #expect(rewritten.contains("\"future\""))
    }
}
