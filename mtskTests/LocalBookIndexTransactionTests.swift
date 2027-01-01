import Foundation
import Testing
@testable import mtsk

/// 书库的两份索引（library.json / library-comic.json）各是一次独立提交。
/// 这组用例盯普通事务，不盯早期布局迁移：删除、导入失败之后，磁盘上的索引与目录
/// 必须还是调用前的样子 —— 重启的新 worker 既不能把用户的书当孤儿目录删掉，
/// 也不能留下指向空目录的条目。
@Suite("Local book index transactions")
struct LocalBookIndexTransactionTests {
    private struct Seeded {
        let epub: LocalBook
        let comicA: LocalBook
        let comicB: LocalBook
        let epubBytes: Data
        let comicABytes: Data
        let comicBBytes: Data
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("index-tx-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func indexURL(_ root: URL, comic: Bool = false) -> URL {
        root.appendingPathComponent(comic ? "library-comic.json" : "library.json")
    }

    private func directory(_ root: URL, _ id: String) -> URL {
        root.appendingPathComponent(id, isDirectory: true)
    }

    private func originalURL(_ root: URL, _ book: LocalBook) -> URL {
        directory(root, book.id).appendingPathComponent("original." + book.format.rawValue)
    }

    /// 一本老 EPUB 在 library.json，两本漫画在 library-comic.json，三个目录里都有真实字节。
    private func seed(_ root: URL) throws -> Seeded {
        let manager = FileManager.default
        let epub = LocalBook(
            id: String(repeating: "a", count: 64), title: "老 EPUB", author: "", format: .epub,
            chapters: [LocalBook.Chapter(path: "OPS/chapter1.xhtml", title: "第一章")],
            navigation: [], coverPath: nil, importedAt: Date(timeIntervalSince1970: 1_730_000_000)
        )
        let comicA = LocalBook(
            id: LocalBook.comicIDPrefix + String(repeating: "b", count: 64), title: "漫画甲", author: "",
            format: .mobi, chapters: [LocalBook.Chapter(path: "pages.json", title: "全一话")],
            navigation: [], coverPath: nil, importedAt: Date(timeIntervalSince1970: 1_730_000_000)
        )
        let comicB = LocalBook(
            id: LocalBook.comicIDPrefix + String(repeating: "c", count: 64), title: "漫画乙", author: "",
            format: .azw3, chapters: [LocalBook.Chapter(path: "pages.json", title: "全一话")],
            navigation: [], coverPath: nil, importedAt: Date(timeIntervalSince1970: 1_730_000_000)
        )
        let epubBytes = Data("EPUB-ORIGINAL-\(UUID().uuidString)".utf8)
        let comicABytes = Data((0..<4096).map { UInt8($0 % 251) })
        let comicBBytes = Data((0..<2048).map { UInt8(($0 * 7) % 253) })

        try JSONEncoder().encode([epub]).write(to: indexURL(root))
        try JSONEncoder().encode([comicA, comicB]).write(to: indexURL(root, comic: true))
        for item in [(epub, epubBytes), (comicA, comicABytes), (comicB, comicBBytes)] {
            try manager.createDirectory(at: directory(root, item.0.id), withIntermediateDirectories: true)
            try item.1.write(to: originalURL(root, item.0))
        }
        return Seeded(epub: epub, comicA: comicA, comicB: comicB,
                      epubBytes: epubBytes, comicABytes: comicABytes, comicBBytes: comicBBytes)
    }

    /// 让某个索引文件的每一次写入都抛错，模拟磁盘满或写到一半断电。
    private func failingWrites(to name: String) -> @Sendable (Data, URL) throws -> Void {
        { data, url in
            guard url.lastPathComponent != name else { throw CocoaError(.fileWriteUnknown) }
            try data.write(to: url, options: .atomic)
        }
    }

    /// 删一本漫画只提交漫画索引：library.json 即使根本写不进去，删除也该成功，
    /// 因为这份索引的内容没有变过。
    @Test func deletingAComicOnlyCommitsItsOwnIndex() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try seed(root)
        let libraryBefore = try Data(contentsOf: indexURL(root))

        let worker = LocalBookLibraryWorker(rootURL: root, indexWriter: failingWrites(to: "library.json"))
        _ = try await worker.load()
        let remaining = try await worker.remove(id: seeded.comicA.id)

        #expect(Set(remaining.map(\.id)) == Set([seeded.epub.id, seeded.comicB.id]))
        #expect(!FileManager.default.fileExists(atPath: directory(root, seeded.comicA.id).path))
        #expect(try Data(contentsOf: indexURL(root)) == libraryBefore, "删漫画不该碰 library.json")

        let restarted = try await LocalBookLibraryWorker(rootURL: root).load()
        #expect(Set(restarted.map(\.id)) == Set([seeded.epub.id, seeded.comicB.id]))
        #expect(try Data(contentsOf: originalURL(root, seeded.comicB)) == seeded.comicBBytes)
        #expect(try Data(contentsOf: originalURL(root, seeded.epub)) == seeded.epubBytes)
    }

    /// 漫画索引写失败：删除整体失败，目录搬回去，索引没变 —— 重启后两本漫画都还在原位。
    @Test func deletingAComicKeepsItsDirectoryWhenItsIndexWriteFails() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try seed(root)
        let comicIndexBefore = try Data(contentsOf: indexURL(root, comic: true))

        let worker = LocalBookLibraryWorker(rootURL: root, indexWriter: failingWrites(to: "library-comic.json"))
        _ = try await worker.load()
        await #expect(throws: CocoaError.self) { try await worker.remove(id: seeded.comicA.id) }

        #expect(try Data(contentsOf: indexURL(root, comic: true)) == comicIndexBefore)
        #expect(try Data(contentsOf: originalURL(root, seeded.comicA)) == seeded.comicABytes,
                "删除失败之后原文件必须还在")

        let restarted = try await LocalBookLibraryWorker(rootURL: root).load()
        #expect(Set(restarted.map(\.id)) == Set([seeded.epub.id, seeded.comicA.id, seeded.comicB.id]),
                "索引里还有它，重启不能把它当孤儿目录删掉")
        #expect(try Data(contentsOf: originalURL(root, seeded.comicA)) == seeded.comicABytes)
    }

    /// 导入漫画只提交漫画索引，写失败时刚搬进书库的目录要删掉，
    /// 不能留下一条指向空目录的条目。
    @Test func importingAComicRollsBackWhenTheIndexWriteFails() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try seed(root)
        let comicIndexBefore = try Data(contentsOf: indexURL(root, comic: true))
        let source = try MOBIFixture.assemble(payloads: [MOBIFixture.png(width: 800, height: 1200, fill: 0x77)],
                                             title: "待导入漫画")
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }

        let worker = LocalBookLibraryWorker(rootURL: root, indexWriter: failingWrites(to: "library-comic.json"))
        _ = try await worker.load()
        await #expect(throws: CocoaError.self) { try await worker.importFile(source) }

        #expect(try Data(contentsOf: indexURL(root, comic: true)) == comicIndexBefore)
        let comicDirectories = try FileManager.default
            .contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .map(\.lastPathComponent)
            .filter { $0.hasPrefix(LocalBook.comicIDPrefix) }
        #expect(comicDirectories.count == 2, "导入失败不能留下目录")

        let restarted = try await LocalBookLibraryWorker(rootURL: root).load()
        #expect(Set(restarted.map(\.id)) == Set([seeded.epub.id, seeded.comicA.id, seeded.comicB.id]))
    }

    /// 反过来：导入漫画时 library.json 写不进去也不该失败，它本来就不需要被改。
    @Test func importingAComicDoesNotNeedTheLegacyIndex() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try seed(root)
        let libraryBefore = try Data(contentsOf: indexURL(root))
        let source = try MOBIFixture.assemble(payloads: [MOBIFixture.jpeg(width: 800, height: 1200, fill: 0x88)],
                                             title: "能导入的漫画")
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }

        let worker = LocalBookLibraryWorker(rootURL: root, indexWriter: failingWrites(to: "library.json"))
        _ = try await worker.load()
        let imported = try await worker.importFile(source)
        #expect(imported.count == 4)
        #expect(try Data(contentsOf: indexURL(root)) == libraryBefore)

        let restarted = try await LocalBookLibraryWorker(rootURL: root).load()
        let comic = try #require(restarted.first { $0.title == "能导入的漫画" })
        #expect(comic.format == .mobi)
        #expect(restarted.count == 4)
    }

    /// 一次改动同时落在两份索引上（一本 EPUB 与一本漫画在同一个分组里被清空分组）：
    /// 第二份写失败时，已经写进去的第一份要退回原字节，否则漫画那本会在重启后
    /// 变成「索引里没有、目录还在」的孤儿。
    @Test func crossIndexSaveRestoresTheIndexItAlreadyWrote() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try seed(root)

        let grouping = LocalBookLibraryWorker(rootURL: root)
        _ = try await grouping.load()
        let grouped = try await grouping.move(ids: [seeded.epub.id, seeded.comicA.id], toGroupID: "g1")
        #expect(grouped.filter { $0.groupID == "g1" }.count == 2)
        let comicIndexBefore = try Data(contentsOf: indexURL(root, comic: true))
        let libraryBefore = try Data(contentsOf: indexURL(root))

        let broken = LocalBookLibraryWorker(rootURL: root, indexWriter: failingWrites(to: "library.json"))
        _ = try await broken.load()
        await #expect(throws: CocoaError.self) { try await broken.clearGroupID("g1") }

        #expect(try Data(contentsOf: indexURL(root, comic: true)) == comicIndexBefore,
                "漫画索引已经写进去了，第二份失败时要退回原样")
        #expect(try Data(contentsOf: indexURL(root)) == libraryBefore)

        let restarted = try await LocalBookLibraryWorker(rootURL: root).load()
        let epub = try #require(restarted.first { $0.id == seeded.epub.id })
        let comic = try #require(restarted.first { $0.id == seeded.comicA.id })
        #expect(epub.groupID == "g1")
        #expect(comic.groupID == "g1", "两份索引都该还是改动前的样子")
        #expect(try Data(contentsOf: originalURL(root, seeded.comicA)) == seeded.comicABytes)
    }

    /// 删掉最后一本漫画：漫画索引还在盘上，这次删除同样要经过一次事务写。
    /// 写失败就整体失败、目录搬回去；不能留下一条指向已搬走目录的条目 ——
    /// 重启的孤儿清扫会删掉目录，书架上却挂着一本点不开的漫画。
    @Test func deletingTheLastComicFailsWhenItsIndexCannotBeWritten() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try seed(root)

        let trimming = LocalBookLibraryWorker(rootURL: root)
        _ = try await trimming.load()
        _ = try await trimming.remove(id: seeded.comicB.id)
        let comicIndexBefore = try Data(contentsOf: indexURL(root, comic: true))

        let worker = LocalBookLibraryWorker(rootURL: root, indexWriter: failingWrites(to: "library-comic.json"))
        _ = try await worker.load()
        await #expect(throws: CocoaError.self) { try await worker.remove(id: seeded.comicA.id) }

        #expect(try Data(contentsOf: indexURL(root, comic: true)) == comicIndexBefore,
                "最后一本漫画的删除失败时，漫画索引必须还是原字节")
        #expect(try Data(contentsOf: originalURL(root, seeded.comicA)) == seeded.comicABytes,
                "删除失败之后原文件必须搬回原位")

        let restarted = try await LocalBookLibraryWorker(rootURL: root).load()
        #expect(Set(restarted.map(\.id)) == Set([seeded.epub.id, seeded.comicA.id]))
        #expect(try Data(contentsOf: originalURL(root, seeded.comicA)) == seeded.comicABytes)
    }

    /// 成功删掉最后一本漫画之后重启：索引里不能再有它，目录也不该被当成孤儿留下，
    /// 只在 library.json 里的那本 EPUB 照旧能打开。
    @Test func deletingTheLastComicLeavesNoGhostEntry() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try seed(root)
        let libraryBefore = try Data(contentsOf: indexURL(root))

        let worker = LocalBookLibraryWorker(rootURL: root)
        _ = try await worker.load()
        _ = try await worker.remove(id: seeded.comicB.id)
        let afterLast = try await worker.remove(id: seeded.comicA.id)
        #expect(Set(afterLast.map(\.id)) == Set([seeded.epub.id]))

        #expect(!FileManager.default.fileExists(atPath: directory(root, seeded.comicA.id).path))
        #expect(!FileManager.default.fileExists(atPath: directory(root, seeded.comicB.id).path))
        let comicIndexData = try? Data(contentsOf: indexURL(root, comic: true))
        #expect(comicIndexData == nil || comicIndexData == Data("[]".utf8),
                "漫画索引要么清掉，要么留一个空数组")

        let restarted = try await LocalBookLibraryWorker(rootURL: root).load()
        #expect(Set(restarted.map(\.id)) == Set([seeded.epub.id]), "重启后不能有幽灵条目")
        #expect(try Data(contentsOf: indexURL(root)) == libraryBefore, "删漫画不该碰 library.json")
        #expect(try Data(contentsOf: originalURL(root, seeded.epub)) == seeded.epubBytes)
    }
}
