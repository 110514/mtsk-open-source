import CryptoKit
import Foundation
import Testing
import LibArchiveKit
@testable import mtsk

@Suite("Local library archive and XBS related words")
struct LocalBookArchiveTests {
    @Test func crc32MatchesTheStandardCheckValue() {
        #expect(StreamingCRC32.checksum(Data("123456789".utf8)) == 0xCBF43926)
    }

    @Test func exportWritesAZipThatLibArchiveReadsBack() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("localbooks-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = String(repeating: "a", count: 64)
        let bookDirectory = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: bookDirectory, withIntermediateDirectories: true)
        let original = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try original.write(to: bookDirectory.appendingPathComponent("original.txt"))
        try Data("cover".utf8).write(to: bookDirectory.appendingPathComponent("custom-cover-x.jpg"))
        var book = LocalBook(id: id, title: "改过的书名", author: "", format: .txt, chapters: [], navigation: [],
                             coverPath: nil, importedAt: Date(timeIntervalSince1970: 100))
        book.customCoverPath = "custom-cover-x.jpg"
        book.chapterIndex = 7
        book.txtChapterPattern = "^第.+章$"
        let missing = LocalBook(id: String(repeating: "b", count: 64), title: "原文件丢了", author: "", format: .epub,
                                chapters: [], navigation: [], coverPath: nil, importedAt: Date())

        let zip = try LocalBookArchive.export(books: [book, missing], root: root, to: root)
        let extracted = root.appendingPathComponent("extracted", isDirectory: true)
        try LibArchiveReader.shared.extractPublication(archivePath: zip.path, to: extracted,
                                                      maximumBytes: 100_000_000, maximumEntryBytes: 50_000_000, maximumEntries: 10)

        #expect(try Data(contentsOf: extracted.appendingPathComponent("books/\(id)/original.txt")) == original)
        #expect(FileManager.default.fileExists(atPath: extracted.appendingPathComponent("books/\(id)/cover/custom-cover-x.jpg").path))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(LocalBookArchiveManifest.self,
                                          from: Data(contentsOf: extracted.appendingPathComponent("manifest.json")))
        #expect(manifest.books.map(\.id) == [id], "没有原文件的书不导出")
        #expect(manifest.books.first?.chapterIndex == 7)
        #expect(manifest.books.first?.txtChapterPattern == "^第.+章$")
    }

    @Test func publicationEstimateAndProgressUseUncompressedBytes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = root.appendingPathComponent("book.epub")
        var writer = try StoredZipWriter(url: zip)
        try writer.add(name: "chapter.xhtml", data: Data(repeating: 65, count: 300_000))
        try writer.add(name: "image.jpg", data: Data(repeating: 66, count: 20_000))
        try writer.finish()

        let reader = LibArchiveReader.shared
        #expect(try reader.publicationSizeEstimate(archivePath: zip.path, maximumBytes: 320_000) == 320_000)
        #expect(try reader.publicationSizeEstimate(archivePath: zip.path, maximumBytes: 319_999) == nil)
        var written: [Int64] = []
        try reader.extractPublication(archivePath: zip.path, to: root.appendingPathComponent("contents")) {
            written.append($0)
        }
        #expect(written.count > 1)
        #expect(written == written.sorted())
        #expect(written.last == 320_000)
    }

    @Test func cancellationDuringOriginalCheckLeavesNoImportedBook() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        let bytes = Data(repeating: 65, count: 5 * 1024 * 1024)
        try bytes.write(to: source)
        let library = root.appendingPathComponent("library", isDirectory: true)
        let worker = LocalBookLibraryWorker(rootURL: library)
        let importTask = Task {
            try await worker.importFile(source) { progress in
                guard progress.phase == .checking, progress.completedBytes > 0 else { return }
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await importTask.value
            Issue.record("Cancelled import wrote a book")
        } catch is CancellationError {}

        let books = try await worker.load()
        let contents = try FileManager.default.contentsOfDirectory(atPath: library.path)
        #expect(books.isEmpty)
        #expect(contents.isEmpty)
        #expect(try Data(contentsOf: source) == bytes)
    }

    @Test func extractionAcceptsDirectoryAliasesAndRejectsEscapes() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("archive-path-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let actual = base.appendingPathComponent("actual", isDirectory: true)
        let alias = base.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: actual)
        let archive = base.appendingPathComponent("fixture.zip")
        var writer = try StoredZipWriter(url: archive)
        try writer.add(name: "manifest.json", data: Data("{}".utf8))
        try writer.finish()
        try LibArchiveReader.shared.extractPublication(archivePath: archive.path, to: alias)
        #expect(try Data(contentsOf: actual.appendingPathComponent("manifest.json")) == Data("{}".utf8))

        for name in ["../escaped.txt", "nested/../../escaped.txt", "../actual-sibling/escaped.txt", "/escaped.txt"] {
            let zip = base.appendingPathComponent("unsafe-\(UUID().uuidString).zip")
            var writer = try StoredZipWriter(url: zip)
            try writer.add(name: name, data: Data("must not escape".utf8))
            try writer.finish()
            #expect(throws: (any Error).self) {
                try LibArchiveReader.shared.extractPublication(archivePath: zip.path, to: alias)
            }
        }
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: actual.appendingPathComponent("linked"), withDestinationURL: outside)
        let linked = base.appendingPathComponent("linked.zip")
        var linkedWriter = try StoredZipWriter(url: linked)
        try linkedWriter.add(name: "linked/escaped.txt", data: Data("must not escape".utf8))
        try linkedWriter.finish()
        #expect(throws: (any Error).self) {
            try LibArchiveReader.shared.extractPublication(archivePath: linked.path, to: alias)
        }
        #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("escaped.txt").path))
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("escaped.txt").path))
    }

    @Test func relatedWordsAcceptStringsTitlesAndAListWrapper() {
        #expect(XBSKernelService.relatedWords(from: ["斗罗", " 斗破 ", "斗罗", ""]) == ["斗罗", "斗破"])
        #expect(XBSKernelService.relatedWords(from: ["list": [["title": "剑来"], ["title": "雪中"]]]) == ["剑来", "雪中"])
        #expect(XBSKernelService.relatedWords(from: nil).isEmpty)
    }

    @MainActor
    @Test func exportedLibraryRestoresTitleChapterRuleAndPosition() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("localbooks-rt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let text = (1...6).map { "第\($0)章 标题\n" + String(repeating: "正文第\($0)章。", count: 40) }.joined(separator: "\n")
        let source = base.appendingPathComponent("原名.txt")
        try Data(text.utf8).write(to: source)

        let original = LocalBookLibrary(rootURL: base.appendingPathComponent("A", isDirectory: true))
        await original.load()
        try await original.importFile(source)
        let id = try #require(original.books.first?.id)
        try await original.edit(id: id, title: "改过的书名", coverData: nil, removeCustomCover: false)
        // 自定义目录规则会把章节重建到新的 catalog-<UUID> 目录：恢复后旧路径不存在。
        try await original.rebuildTXTChapters(id: id, pattern: "^第\\d章.*$")
        let originalPath = try #require(original.books.first?.chapters[3].path)
        await original.saveProgress(id: id, chapter: 3, progression: 0.5, resourcePath: originalPath, comicPageOffset: 0.37, refreshShelf: true)

        let zip = try LocalBookArchive.export(books: original.books, root: original.rootURL, to: base)

        let restoredLibrary = LocalBookLibrary(rootURL: base.appendingPathComponent("B", isDirectory: true))
        let result = try await LocalBookArchive.restore(from: zip, into: restoredLibrary)
        #expect(result == LocalBookArchiveRestoreResult(restored: 1, skippedExisting: 0, failed: []))
        let restored = try #require(restoredLibrary.books.first { $0.id == id })
        #expect(restored.title == "改过的书名")
        #expect(restored.chapterIndex == 3)
        #expect(restored.progression == 0.5)
        #expect(restored.comicPageOffset == 0.37)
        #expect(restored.txtChapterPattern == "^第\\d章.*$")
        let restoredPath = try #require(restored.lastResourcePath)
        #expect(restoredPath == restored.chapters[3].path)
        let directory = restoredLibrary.rootURL.appendingPathComponent(id, isDirectory: true)
        let contents = directory.appendingPathComponent("contents", isDirectory: true)
        #expect(try LocalBookNavigationTarget.resolve(restoredPath, book: restored, root: contents) == .chapter(3))
        let reader = LocalBookPublicationReader(book: restored, directoryURL: directory)
        let chapter = try await reader.chapter(at: 3)
        #expect(chapter.path == restoredPath)
        #expect(!chapter.text.isEmpty, "恢复后的阅读位置要指向新书库里可读取的正文章节")

        let again = try await LocalBookArchive.restore(from: zip, into: restoredLibrary)
        #expect(again.skippedExisting == 1, "已在书库里的书保留本地")
    }

    /// 直接构造旧版（upstream 13408c3）格式的固定备份 ZIP（不含 `txtEncodingName`，不调用新版导入/分章器）。
    private func makeLegacyTXTArchive(
        in base: URL,
        name: String,
        title: String,
        txt: String,
        chapters: [(path: String, title: String, sourceUTF16Offset: Int)],
        txtChapterPattern: String? = nil,
        chapterIndex: Int,
        progression: Double,
        lastResourcePath: String,
        textOffset: Int
    ) throws -> (id: String, zip: URL) {
        let data = Data(txt.utf8)
        let id = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        var bookObject: [String: Any] = [
            "id": id,
            "title": title,
            "author": "",
            "format": "txt",
            "chapters": chapters.map { [
                "path": $0.path,
                "title": $0.title,
                "sourceUTF16Offset": $0.sourceUTF16Offset
            ] },
            "navigation": [],
            "importedAt": "2026-01-01T00:00:00Z",
            "lastReadAt": "2026-01-02T00:00:00Z",
            "chapterIndex": chapterIndex,
            "progression": progression,
            "lastResourcePath": lastResourcePath,
            "textOffset": textOffset
        ]
        if let txtChapterPattern {
            bookObject["txtChapterPattern"] = txtChapterPattern
        }
        let manifest: [String: Any] = [
            "version": 1,
            "exportedAt": "2026-01-02T00:00:00Z",
            "books": [bookObject]
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        let zip = base.appendingPathComponent("\(name).zip")
        var writer = try StoredZipWriter(url: zip)
        try writer.add(name: LocalBookArchive.manifestName, data: manifestData)
        try writer.add(name: "books/\(id)/original.txt", data: data)
        try writer.finish()
        return (id, zip)
    }

    @MainActor
    private func assertRestoredTXT(
        zip: URL,
        bookID: String,
        in base: URL,
        name: String,
        chapterCount: Int,
        chapterIndex: Int,
        expectedTitle: String? = nil,
        expectedSourceOffset: Int? = nil,
        expectedTextOffset: Int,
        marker: String,
        expectNilPattern: Bool = false,
        expectedCatalogVersion: Int? = nil
    ) async throws -> LocalBook {
        let library = LocalBookLibrary(rootURL: base.appendingPathComponent(name, isDirectory: true))
        let result = try await LocalBookArchive.restore(from: zip, into: library)
        #expect(result == LocalBookArchiveRestoreResult(restored: 1, skippedExisting: 0, failed: []))
        let restored = try #require(library.books.first { $0.id == bookID })
        #expect(restored.chapters.count == chapterCount)
        #expect(restored.chapterIndex == chapterIndex)
        #expect(restored.txtCatalogVersion == expectedCatalogVersion)
        if expectNilPattern {
            #expect(restored.txtChapterPattern == nil)
        }
        if let expectedTitle {
            #expect(restored.chapters[chapterIndex].title == expectedTitle)
        }
        if let expectedSourceOffset {
            #expect(restored.chapters[chapterIndex].sourceUTF16Offset == expectedSourceOffset)
        }
        #expect(restored.textOffset == expectedTextOffset)
        let text = try await LocalBookPublicationReader(
            book: restored,
            directoryURL: library.rootURL.appendingPathComponent(bookID, isDirectory: true)
        ).chapter(at: chapterIndex).text as NSString
        #expect(text.substring(from: try #require(restored.textOffset)).hasPrefix(marker), "恢复场景 \(name)")
        return restored
    }

    @MainActor
    @Test func legacyTXTBackupRestoresExactParagraphOffsetWithoutAutoResplit() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("localbooks-legacy-txt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

        // 自动规则要求三章及以上时平均正文至少 100 字。
        let body1 = String(repeating: "第一段常规叙述内容用于凑足有效章节字数。", count: 14)
        let marker = "第二段专属锚点句子用于核对恢复位置"
        let body2 = marker + String(repeating: "第二段后续内容。", count: 14)
        let body3 = String(repeating: "第三段收尾叙述内容用于凑足有效章节字数。", count: 14)
        let bracketText = """
        【第1章 标题1】
        \(body1)

        【第2章 标题2】
        \(body2)

        【第3章 标题3】
        \(body3)
        """
        let source = base.appendingPathComponent("括号章节.txt")
        try Data(bracketText.utf8).write(to: source)

        // 1. 固定旧版括号章节单章导出（txtChapterPattern == nil）→ 恢复保持单章与精确偏移
        let bracketOffset = ("正文\n【第1章 标题1】\n\(body1)\n【第2章 标题2】\n" as NSString).length
        let (bracketID, bracketZip) = try makeLegacyTXTArchive(
            in: base, name: "legacy-bracket", title: "括号章节", txt: bracketText,
            chapters: [(path: "chapter-0.html", title: "正文", sourceUTF16Offset: 0)],
            chapterIndex: 0, progression: 0.4, lastResourcePath: "chapter-0.html", textOffset: bracketOffset
        )
        _ = try await assertRestoredTXT(
            zip: bracketZip, bookID: bracketID, in: base, name: "RestoredBracket",
            chapterCount: 1, chapterIndex: 0, expectedTextOffset: bracketOffset, marker: marker,
            expectNilPattern: true, expectedCatalogVersion: nil
        )

        // 2. 固定旧版含前导 U+00A0 伪标题、卷标与连续空格（txtChapterPattern == nil）→ 不误拆、不合卷标、不压空格
        let nbspText = "第一卷 起源\n第一章   开端\n第一段正文。\n\u{00A0}第二章 伪标题\n\(marker)\n"
        // 旧版目录标题保留连续空格，保存的位置则基于阅读器展示文本（压缩空格并去掉行首 NBSP）。
        let nbspOffset = ("第一章 开端\n第一段正文。\n第二章 伪标题\n" as NSString).length
        let (nbspID, nbspZip) = try makeLegacyTXTArchive(
            in: base, name: "legacy-nbsp", title: "NBSP 兼容测试", txt: nbspText,
            chapters: [(path: "chapter-0.html", title: "第一章   开端", sourceUTF16Offset: 7)],
            chapterIndex: 0, progression: 0.6, lastResourcePath: "chapter-0.html", textOffset: nbspOffset
        )
        _ = try await assertRestoredTXT(
            zip: nbspZip, bookID: nbspID, in: base, name: "RestoredNbsp",
            chapterCount: 1, chapterIndex: 0, expectedTitle: "第一章   开端", expectedSourceOffset: 7,
            expectedTextOffset: nbspOffset, marker: marker, expectedCatalogVersion: nil
        )

        // 3. 固定旧版超 16,000 UTF-16 单元长章续章（标题为「正文 · 2」而非「（续 2）」）
        let part1 = String(repeating: "甲", count: 8_001)
        let part2 = String(repeating: "乙", count: 8_001)
        let longText = "第一章 长章\n\(part1)\n\(part2)\n\(marker)\n"
        let continuationStart = ("第一章 长章\n\(part1)\n\(part2)\n" as NSString).length
        let continuationOffset = ("正文 · 2\n" as NSString).length
        let (longID, longZip) = try makeLegacyTXTArchive(
            in: base, name: "legacy-continuation", title: "长章续章", txt: longText,
            chapters: [
                (path: "chapter-0.html", title: "第一章 长章", sourceUTF16Offset: 0),
                (path: "chapter-1.html", title: "正文 · 2", sourceUTF16Offset: continuationStart)
            ],
            chapterIndex: 1, progression: 0.25, lastResourcePath: "chapter-1.html", textOffset: continuationOffset
        )
        _ = try await assertRestoredTXT(
            zip: longZip, bookID: longID, in: base, name: "RestoredLong",
            chapterCount: 2, chapterIndex: 1, expectedTitle: "正文 · 2",
            expectedTextOffset: continuationOffset, marker: marker, expectedCatalogVersion: nil
        )

        // 4. 固定旧版依赖原始 U+00A0 的自定义正则（新 writer 归一化空格后无匹配会抛错；旧版直通一次成功）
        let rawCustomText = "第一段。\n\u{00A0}第二章 秘境\n\(marker)\n"
        let rawCustomStart = ("第一段。\n" as NSString).length
        let rawCustomOffset = ("第二章 秘境\n" as NSString).length
        let (customID, customZip) = try makeLegacyTXTArchive(
            in: base, name: "legacy-custom-raw-nbsp", title: "旧自定义原始空格规则", txt: rawCustomText,
            chapters: [
                (path: "chapter-0.html", title: "正文", sourceUTF16Offset: 0),
                (path: "chapter-1.html", title: "第二章 秘境", sourceUTF16Offset: rawCustomStart)
            ],
            txtChapterPattern: "^\u{00A0}第二章.*$",
            chapterIndex: 1, progression: 0.5, lastResourcePath: "chapter-1.html", textOffset: rawCustomOffset
        )
        _ = try await assertRestoredTXT(
            zip: customZip, bookID: customID, in: base, name: "RestoredCustom",
            chapterCount: 2, chapterIndex: 1, expectedTitle: "第二章 秘境", expectedSourceOffset: rawCustomStart,
            expectedTextOffset: rawCustomOffset, marker: marker, expectedCatalogVersion: nil
        )

        // 5. 新版无匹配规则 TXT 导出→恢复（旧默认正则会误匹配「第无名章/第终末章」拆成两章，靠 txtCatalogVersion=2 保持单章）
        let unmatchedText = "第无名章 开端\n一段简短正文。\n第终末章 归来\n\(marker)\n"
        let unmatchedSource = base.appendingPathComponent("无匹配新版.txt")
        try Data(unmatchedText.utf8).write(to: unmatchedSource)
        let unmatchedLib = LocalBookLibrary(rootURL: base.appendingPathComponent("ModernUnmatched", isDirectory: true))
        await unmatchedLib.load()
        try await unmatchedLib.importFile(unmatchedSource)
        let unmatchedBook = try #require(unmatchedLib.books.first)
        #expect(unmatchedBook.chapters.count == 1)
        #expect(unmatchedBook.txtChapterPattern == nil)
        #expect(unmatchedBook.txtCatalogVersion == LocalTXTChapterCatalog.currentCatalogVersion)
        let unmatchedChapter = try await LocalBookPublicationReader(
            book: unmatchedBook, directoryURL: unmatchedLib.rootURL.appendingPathComponent(unmatchedBook.id, isDirectory: true)
        ).chapter(at: 0)
        let unmatchedOffset = (unmatchedChapter.text as NSString).range(of: marker).location
        #expect(unmatchedOffset != NSNotFound)
        await unmatchedLib.saveProgress(
            id: unmatchedBook.id, chapter: 0,
            progression: Double(unmatchedOffset) / Double(max((unmatchedChapter.text as NSString).length, 1)),
            resourcePath: unmatchedChapter.path, textOffset: unmatchedOffset, refreshShelf: true
        )
        let unmatchedZip = try LocalBookArchive.export(books: unmatchedLib.books, root: unmatchedLib.rootURL, to: base)
        _ = try await assertRestoredTXT(
            zip: unmatchedZip, bookID: unmatchedBook.id, in: base, name: "RestoredModernUnmatched",
            chapterCount: 1, chapterIndex: 0, expectedTextOffset: unmatchedOffset, marker: marker,
            expectNilPattern: true, expectedCatalogVersion: LocalTXTChapterCatalog.currentCatalogVersion
        )

        // 6. 新版自动分章导出（3 章，txtChapterPattern != nil，txtCatalogVersion == 2）恢复为 3 章并回到第 2 章原段落
        let modernLib = LocalBookLibrary(rootURL: base.appendingPathComponent("Modern", isDirectory: true))
        await modernLib.load()
        try await modernLib.importFile(source)
        let modernBook = try #require(modernLib.books.first)
        #expect(modernBook.chapters.count == 3)
        #expect(modernBook.txtChapterPattern != nil)
        #expect(modernBook.txtCatalogVersion == LocalTXTChapterCatalog.currentCatalogVersion)
        let modernChapter = try await LocalBookPublicationReader(
            book: modernBook, directoryURL: modernLib.rootURL.appendingPathComponent(bracketID, isDirectory: true)
        ).chapter(at: 1)
        let modernOffset = (modernChapter.text as NSString).range(of: marker).location
        #expect(modernOffset != NSNotFound)
        await modernLib.saveProgress(
            id: bracketID, chapter: 1,
            progression: Double(modernOffset) / Double(max((modernChapter.text as NSString).length, 1)),
            resourcePath: modernChapter.path, textOffset: modernOffset, refreshShelf: true
        )
        let modernZip = try LocalBookArchive.export(books: modernLib.books, root: modernLib.rootURL, to: base)
        let restoredModern = try await assertRestoredTXT(
            zip: modernZip, bookID: bracketID, in: base, name: "RestoredModern",
            chapterCount: 3, chapterIndex: 1, expectedTextOffset: modernOffset, marker: marker,
            expectedCatalogVersion: LocalTXTChapterCatalog.currentCatalogVersion
        )
        #expect(restoredModern.txtChapterPattern != nil)
    }
}
