import Foundation
import Testing
@testable import mtsk

/// 新版本写过 MOBI/AZW3 之后，旧版本（Format 只有 pdf/epub/txt）打开同一个书库，
/// 必须仍然读得到它认识的书、不能把新书的目录当成孤儿目录删掉，也不能连带弄丢
/// 漫画的阅读进度。
///
/// 旧版本（1.1.7）的两处行为是这组用例的前提，都在它的 LocalBookLibraryWorker 里：
/// load() 整份 JSONDecoder().decode([LocalBook].self)，遇到未知 Format 直接抛错；
/// save() 把 progress.json 里自己认识的进度并进 library.json，然后整份删掉这个文件。
@Suite("Local book downgrade compatibility")
struct LocalBookDowngradeTests {
    /// 旧版本解码 library.json 的那一版结构：Format 里没有 mobi/azw3。
    private struct LegacyBook: Decodable {
        enum Format: String, Decodable { case pdf, epub, txt }
        struct Chapter: Decodable {
            let path: String
            let title: String
        }
        let id: String
        let title: String
        let author: String
        let format: Format
        let chapters: [Chapter]
        let introduction: String?
    }

    /// 旧版本从 progress.json 里读到的进度，字段与它的 StoredProgress 一致。
    private struct LegacyProgress: Decodable {
        let chapterIndex: Int
        let progression: Double
        let lastReadAt: Date
        let lastResourcePath: String?
        let textOffset: Int?
    }

    private struct Seeded {
        let legacy: LocalBook
        let comic: LocalBook
        let epubBytes: Data
        let comicBytes: Data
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

    private func progressURL(_ root: URL, comic: Bool = false) -> URL {
        root.appendingPathComponent(comic ? "progress-comic.json" : "progress.json")
    }

    /// 原文件按导入时的约定落在 书目录/original.格式。
    private func originalURL(_ root: URL, _ book: LocalBook) -> URL {
        root.appendingPathComponent(book.id, isDirectory: true)
            .appendingPathComponent("original." + book.format.rawValue)
    }

    /// 旧版本 + 新版本共用一个根目录：老书在 library.json，漫画在 library-comic.json，
    /// 两个目录里都有真实的原文件字节。
    /// - Parameter comicInLegacyIndex: 早期本地构建曾把漫画条目写进 library.json。
    @discardableResult
    private func seed(_ root: URL, comicInLegacyIndex: Bool = false) throws -> Seeded {
        let manager = FileManager.default
        let epubBytes = Data("EPUB-ORIGINAL-\(UUID().uuidString)".utf8)
        let comicBytes = Data((0..<4096).map { UInt8($0 % 251) })
        let legacy = LocalBook(
            id: String(repeating: "a", count: 64), title: "老 EPUB", author: "", format: .epub,
            chapters: [LocalBook.Chapter(path: "OPS/chapter1.xhtml", title: "第一章")],
            navigation: [], coverPath: nil, importedAt: Date(timeIntervalSince1970: 1_730_000_000)
        )
        let comic = LocalBook(
            id: LocalBook.comicIDPrefix + String(repeating: "b", count: 64), title: "新漫画", author: "",
            format: .mobi,
            chapters: [LocalBook.Chapter(path: "pages.json", title: "全一话")],
            navigation: [], coverPath: nil, importedAt: Date(timeIntervalSince1970: 1_730_000_000)
        )
        try JSONEncoder().encode(comicInLegacyIndex ? [legacy, comic] : [legacy])
            .write(to: indexURL(root))
        if !comicInLegacyIndex {
            try JSONEncoder().encode([comic]).write(to: indexURL(root, comic: true))
        }
        for item in [(legacy, epubBytes), (comic, comicBytes)] {
            try manager.createDirectory(at: root.appendingPathComponent(item.0.id, isDirectory: true),
                                        withIntermediateDirectories: true)
            try item.1.write(to: originalURL(root, item.0))
        }
        return Seeded(legacy: legacy, comic: comic, epubBytes: epubBytes, comicBytes: comicBytes)
    }

    /// 让某个索引文件的每一次写入都抛错，模拟写到一半断电或磁盘满。
    private func failingWrites(to name: String) -> @Sendable (Data, URL) throws -> Void {
        { data, url in
            guard url.lastPathComponent != name else { throw CocoaError(.fileWriteUnknown) }
            try data.write(to: url, options: .atomic)
        }
    }

    /// 旧版本的一次完整保存：整份 decode([LocalBook]) 成功 → 把 progress.json 里自己
    /// 认识的书进度并进条目 → 编辑简介 → 重写 library.json → 整份删除 progress.json。
    private func simulateLegacySave(in root: URL, editingIntroductionOf id: String, to text: String) throws {
        let data = try Data(contentsOf: indexURL(root))
        let visible = try JSONDecoder().decode([LegacyBook].self, from: data)
        #expect(visible.contains { $0.id == id }, "旧版本必须读得懂这份 library.json")
        let progress = (try? JSONDecoder().decode([String: LegacyProgress].self,
                                                  from: Data(contentsOf: progressURL(root)))) ?? [:]

        var entries = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        for offset in entries.indices {
            guard let bookID = entries[offset]["id"] as? String, let stored = progress[bookID] else { continue }
            entries[offset]["chapterIndex"] = stored.chapterIndex
            entries[offset]["progression"] = stored.progression
            entries[offset]["lastReadAt"] = stored.lastReadAt.timeIntervalSinceReferenceDate
            if let path = stored.lastResourcePath { entries[offset]["lastResourcePath"] = path }
            if let textOffset = stored.textOffset { entries[offset]["textOffset"] = textOffset }
        }
        let target = try #require(entries.firstIndex { $0["id"] as? String == id })
        entries[target]["introduction"] = text
        try JSONSerialization.data(withJSONObject: entries).write(to: indexURL(root), options: .atomic)
        try FileManager.default.removeItem(at: progressURL(root))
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

    /// 新版本把漫画读到第 10 页（章内页序 9/299）后降级：旧版本编辑一本老书的简介，
    /// 整份重写自己的索引并删掉 progress.json。再升级时漫画必须还在第 10 页，
    /// 两本书的原文件字节都不能变。
    @Test func downgradeSaveKeepsTheComicPage() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try seed(root)
        let readAt = Date(timeIntervalSince1970: 1_760_000_000)

        let upgraded = LocalBookLibraryWorker(rootURL: root)
        _ = try await upgraded.load()
        let comicUpdate = try await upgraded.updateProgress(
            id: seeded.comic.id, chapter: 0, progression: 9.0 / 299, resourcePath: nil,
            textOffset: nil, comicPageOffset: 0.4, eventTime: readAt
        )
        #expect(comicUpdate.didPersist)
        _ = try await upgraded.updateProgress(
            id: seeded.legacy.id, chapter: 0, progression: 0.5, resourcePath: "OPS/chapter1.xhtml",
            textOffset: nil, eventTime: readAt.addingTimeInterval(60)
        )

        // 漫画进度落在旧版本不会删的那份文件里。
        let legacyPending = try String(contentsOf: progressURL(root), encoding: .utf8)
        #expect(!legacyPending.contains(seeded.comic.id), "漫画进度不能写进旧版本会删的 progress.json")
        #expect(FileManager.default.fileExists(atPath: progressURL(root, comic: true).path))

        try simulateLegacySave(in: root, editingIntroductionOf: seeded.legacy.id, to: "旧版改的简介")
        #expect(!FileManager.default.fileExists(atPath: progressURL(root).path), "旧版本会删掉 progress.json")
        #expect(FileManager.default.fileExists(atPath: progressURL(root, comic: true).path))

        let restored = try await LocalBookLibraryWorker(rootURL: root).load()
        let comic = try #require(restored.first { $0.id == seeded.comic.id })
        #expect(comic.format == .mobi)
        #expect(comic.chapterIndex == 0)
        #expect(abs(comic.progression - 9.0 / 299) < 1e-12, "漫画要回到第 10 页")
        #expect(comic.comicPageOffset == 0.4)
        #expect(comic.lastReadAt == readAt)
        let comicBytes = try Data(contentsOf: originalURL(root, seeded.comic))
        #expect(comicBytes == seeded.comicBytes)

        // 旧版本自己那本书的进度和简介也照旧，证明它真的整份重写过索引。
        let legacy = try #require(restored.first { $0.id == seeded.legacy.id })
        #expect(legacy.introduction == "旧版改的简介")
        #expect(legacy.progression == 0.5)
        let epubBytes = try Data(contentsOf: originalURL(root, seeded.legacy))
        #expect(epubBytes == seeded.epubBytes)
    }

    /// 早期构建把漫画进度写进了共用那份 progress.json：升级后要挪进它自己那份，
    /// 旧版本随后删掉 progress.json 也带不走。
    @Test func comicProgressInTheSharedFileMovesToItsOwnFile() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try seed(root)
        let readAt = Date(timeIntervalSince1970: 1_760_000_000)
        let stored = LocalBookLibraryWorker.StoredProgress(
            chapterIndex: 0, progression: 0.3, lastReadAt: readAt,
            lastResourcePath: nil, textOffset: nil, comicPageOffset: nil
        )
        try JSONEncoder().encode([seeded.comic.id: stored]).write(to: progressURL(root))

        let loaded = try await LocalBookLibraryWorker(rootURL: root).load()
        let comic = try #require(loaded.first { $0.id == seeded.comic.id })
        #expect(abs(comic.progression - 0.3) < 1e-12)
        let ownFile = try String(contentsOf: progressURL(root, comic: true), encoding: .utf8)
        #expect(ownFile.contains(seeded.comic.id))
        let sharedFile = try String(contentsOf: progressURL(root), encoding: .utf8)
        #expect(!sharedFile.contains(seeded.comic.id), "共用那份不能再留着漫画条目")
    }

    /// 早期布局迁移写了第一份、第二份失败：library.json 里的漫画条目还在，就是重启时的
    /// 恢复依据；重启后再迁移一次，漫画搬进单独索引，原文件一个字节都没动。
    @Test func interruptedMigrationKeepsTheComicRecoverable() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try seed(root, comicInLegacyIndex: true)

        let interrupted = LocalBookLibraryWorker(rootURL: root, indexWriter: failingWrites(to: "library.json"))
        let loaded = try await interrupted.load()
        #expect(Set(loaded.map(\.id)) == Set([seeded.legacy.id, seeded.comic.id]))
        #expect(!FileManager.default.fileExists(atPath: indexURL(root, comic: true).path),
                "第二份写失败，已经写进去的漫画索引要被回滚撤掉")
        let keptLegacyIndex = try String(contentsOf: indexURL(root), encoding: .utf8)
        #expect(keptLegacyIndex.contains(seeded.comic.id), "磁盘要回到迁移前的样子，旧条目必须还在")

        let restarted = try await LocalBookLibraryWorker(rootURL: root).load()
        let comic = try #require(restarted.first { $0.id == seeded.comic.id })
        #expect(comic.format == .mobi)
        let comicBytes = try Data(contentsOf: originalURL(root, seeded.comic))
        #expect(comicBytes == seeded.comicBytes)
        let migratedLegacyIndex = try String(contentsOf: indexURL(root), encoding: .utf8)
        #expect(!migratedLegacyIndex.contains(seeded.comic.id), "重试成功后漫画要搬出 library.json")
        let migratedComicIndex = try String(contentsOf: indexURL(root, comic: true), encoding: .utf8)
        #expect(migratedComicIndex.contains(seeded.comic.id))
    }

    /// 第一份（漫画索引）就写失败：library.json 一个字节都不该被改。
    @Test func failedComicIndexWriteLeavesLegacyIndexUntouched() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let seeded = try seed(root, comicInLegacyIndex: true)
        let untouched = try Data(contentsOf: indexURL(root))

        let interrupted = LocalBookLibraryWorker(rootURL: root, indexWriter: failingWrites(to: "library-comic.json"))
        let loaded = try await interrupted.load()
        #expect(loaded.count == 2)

        let afterFailure = try Data(contentsOf: indexURL(root))
        #expect(afterFailure == untouched, "漫画索引没写成功前不能动 library.json")
        #expect(!FileManager.default.fileExists(atPath: indexURL(root, comic: true).path))

        let restarted = try await LocalBookLibraryWorker(rootURL: root).load()
        #expect(Set(restarted.map(\.id)) == Set([seeded.legacy.id, seeded.comic.id]))
        let comicBytes = try Data(contentsOf: originalURL(root, seeded.comic))
        #expect(comicBytes == seeded.comicBytes)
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
