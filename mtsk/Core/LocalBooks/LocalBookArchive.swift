//
//  LocalBookArchive.swift
//  mtsk
//
//  本地书库备份：每本书的原文件（original.pdf/epub/txt）+ 自定义封面 + 书库条目（书名、阅读位置、TXT 目录规则）。
//  单独一个 ZIP，不放进 .mtskbackup：那是上限 50 MB 的 JSON，还会被 WebDAV 自动同步反复上传，
//  本地书动辄几十上百 MB。恢复时把原文件重新走一遍正常导入（解压、解析、建目录都与新导入一致），
//  再把书名、封面、目录规则、阅读位置套回去。书的 id 是原文件的 SHA-256，所以导回来 id 不变。
//

import Foundation
import LibArchiveKit

struct LocalBookArchiveManifest: Codable {
    static let currentVersion = 1
    let version: Int
    let exportedAt: Date
    let books: [LocalBook]
}

enum LocalBookArchiveError: LocalizedError {
    case tooLarge
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .tooLarge: return "本地书总量超过 4 GB，无法打包成一个备份文件。"
        case .invalid(let message): return message
        }
    }
}

struct LocalBookArchiveRestoreResult: Equatable {
    var restored = 0
    var skippedExisting = 0
    var failed: [String] = []
}

enum LocalBookArchive {
    static let manifestName = "manifest.json"
    /// 不写 ZIP64：偏移与大小都是 32 位。
    static let maximumArchiveBytes: Int64 = 4_000_000_000
    static let maximumBooks = 5_000
    static let maximumManifestBytes = 64 * 1024 * 1024

    static func originalName(_ book: LocalBook) -> String { "original." + book.format.rawValue }

    // MARK: 导出

    /// 在 `directory` 里写出 `mtsk-localbooks-<时间>.zip`，返回其地址。
    static func export(books: [LocalBook], root: URL = LocalBookFiles.root, to directory: URL) throws -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = BackupSettingFormatLimits.dateFormat
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let destination = directory.appendingPathComponent("mtsk-localbooks-\(formatter.string(from: Date())).zip")

        var entries: [(name: String, source: URL)] = []
        var exportedBooks: [LocalBook] = []
        for book in books {
            let bookDirectory = root.appendingPathComponent(book.id, isDirectory: true)
            let original = bookDirectory.appendingPathComponent(originalName(book))
            guard FileManager.default.fileExists(atPath: original.path) else { continue }
            entries.append(("books/\(book.id)/\(originalName(book))", original))
            if let cover = book.customCoverPath, let coverURL = try? LocalBookFiles.resource(cover, in: bookDirectory),
               FileManager.default.fileExists(atPath: coverURL.path) {
                entries.append(("books/\(book.id)/cover/\(coverURL.lastPathComponent)", coverURL))
            }
            exportedBooks.append(book)
        }
        // 导出与恢复用同一组上限：导得出、恢复不了的备份比导出失败更糟。
        guard exportedBooks.count <= maximumBooks else {
            throw LocalBookArchiveError.invalid("本地书超过 \(maximumBooks) 本，无法打包成一个备份文件。")
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifest = try encoder.encode(LocalBookArchiveManifest(
            version: LocalBookArchiveManifest.currentVersion, exportedAt: Date(), books: exportedBooks
        ))
        guard manifest.count <= maximumManifestBytes else {
            throw LocalBookArchiveError.invalid("本地书目录信息过大，无法打包成一个备份文件。")
        }

        try? FileManager.default.removeItem(at: destination)
        do {
            var writer = try StoredZipWriter(url: destination)
            try writer.add(name: manifestName, data: manifest)
            for entry in entries { try writer.add(name: entry.name, file: entry.source) }
            try writer.finish()
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return destination
    }

    /// 轻量读取 ZIP 内的 `manifest.json`（用于识别与预览旧版 `LocalBookArchive`），不解包整书。
    static func readManifestData(from archive: URL) throws -> Data? {
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("localbooks-manifest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try extractForSelectiveRestore(from: archive, to: staging)
        let manifestURL = staging.appendingPathComponent(manifestName)
        guard FileManager.default.fileExists(atPath: manifestURL.path) else { return nil }
        return try ICloudBackupPackage.readBounded(manifestURL, maximumBytes: maximumManifestBytes)
    }

    /// 供应用层选择性恢复旧版 `LocalBookArchive` ZIP 使用，避免上层直接依赖 `LibArchiveKit`。
    static func extractForSelectiveRestore(from archive: URL, to staging: URL) throws {
        try LibArchiveReader.shared.extractPublication(
            archivePath: archive.path,
            to: staging,
            maximumBytes: maximumArchiveBytes,
            maximumEntryBytes: Int64(LocalBook.maximumImportBytes),
            maximumEntries: maximumBooks * 3 + 1
        )
    }

    // MARK: 恢复

    /// 解开备份并逐本导入。库里已有的书（同一个原文件）保留本地，不覆盖阅读位置。
    @MainActor
    static func restore(from archive: URL, into library: LocalBookLibrary) async throws -> LocalBookArchiveRestoreResult {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("localbooks-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        try await Task.detached(priority: .userInitiated) {
            try LibArchiveReader.shared.extractPublication(
                archivePath: archive.path, to: staging,
                maximumBytes: maximumArchiveBytes, maximumEntryBytes: Int64(LocalBook.maximumImportBytes), maximumEntries: maximumBooks * 3 + 1
            )
        }.value

        let manifestURL = staging.appendingPathComponent(manifestName)
        let manifest = try await Task.detached(priority: .userInitiated) {
            let manifestData = try ICloudBackupPackage.readBounded(manifestURL, maximumBytes: maximumManifestBytes)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let value = try decoder.decode(LocalBookArchiveManifest.self, from: manifestData)
            guard (1...LocalBookArchiveManifest.currentVersion).contains(value.version), value.books.count <= maximumBooks else {
                throw LocalBookArchiveError.invalid("本地书库备份文件已损坏或版本不受支持。")
            }
            return value
        }.value

        await library.load()
        var result = LocalBookArchiveRestoreResult()
        for book in manifest.books {
            // id 来自文件名、要拼进路径：只认 64 位十六进制（导入时的 SHA-256）。
            guard book.id.count == 64, book.id.allSatisfy({ "0123456789abcdef".contains($0) }) else {
                result.failed.append(book.title); continue
            }
            let existing = library.books.first(where: { $0.id == book.id })
            if let existing, existing.pendingArchiveRestore != true { result.skippedExisting += 1; continue }
            let bookDirectory = staging.appendingPathComponent("books/\(book.id)", isDirectory: true)
            let original = bookDirectory.appendingPathComponent(originalName(book))
            guard FileManager.default.fileExists(atPath: original.path) else { result.failed.append(book.title); continue }
            do {
                // 导入用文件名当缺省书名，扩展名决定格式。
                let named = staging.appendingPathComponent("import-\(book.id).\(book.format.rawValue)")
                if existing == nil {
                    try FileManager.default.moveItem(at: original, to: named)
                    try await library.importFile(named, forBackupRestore: true, consumeTemporaryFile: true)
                }
                guard let imported = library.books.first(where: { $0.id == book.id }) else {
                    // 原文件被改过：哈希对不上，导进来的是另一本书，不套用旧条目。
                    result.failed.append(book.title); continue
                }
                try await applyMetadata(of: book, to: imported, coverDirectory: bookDirectory.appendingPathComponent("cover"), library: library)
                try await library.completeArchiveRestore(id: imported.id)
                result.restored += 1
            } catch {
                result.failed.append(book.title)
            }
        }
        return result
    }

    @MainActor
    private static func applyMetadata(of saved: LocalBook, to imported: LocalBook, coverDirectory: URL, library: LocalBookLibrary) async throws {
        let coverData = saved.customCoverPath.flatMap { path -> Data? in
            let url = coverDirectory.appendingPathComponent((path as NSString).lastPathComponent)
            guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
                  size.intValue <= 20 * 1024 * 1024 else { return nil }
            return try? Data(contentsOf: url)
        }
        if saved.title != imported.title || coverData != nil {
            try await library.edit(id: imported.id, title: saved.title, coverData: coverData, removeCustomCover: false)
        }
        let current = library.books.first(where: { $0.id == imported.id }) ?? imported
        // 旧备份没有作者/标签/简介字段：缺失时保留导入后已有的值，避免恢复备份把后来匹配的信息清空。
        let restoredAuthor = saved.author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? current.author : saved.author
        let restoredTags = saved.tags ?? current.tags
        let restoredIntroduction = saved.introduction ?? current.introduction
        if restoredAuthor != current.author
            || restoredTags != current.tags
            || restoredIntroduction != current.introduction {
            try await library.updateInfo(id: imported.id, author: restoredAuthor, tags: restoredTags,
                                         introduction: restoredIntroduction)
        }
        if let spec = LocalBookLibraryWorker.txtRebuildSpec(
            current: imported,
            restoredPattern: saved.txtChapterPattern,
            restoredReplacement: saved.txtChapterTitleReplacement,
            restoredEncodingName: saved.txtEncodingName,
            restoredCatalogVersion: saved.txtCatalogVersion
        ) {
            try await library.rebuildTXTChapters(
                id: imported.id,
                pattern: spec.pattern,
                replacement: spec.replacement,
                encodingName: spec.encodingName,
                allowUnmatchedFallback: spec.allowUnmatchedFallback,
                legacyCompatibility: spec.legacyCompatibility
            )
        }
        guard saved.lastReadAt != nil || saved.chapterIndex > 0 || saved.progression > 0 else { return }
        let chapters = library.books.first(where: { $0.id == imported.id })?.chapters ?? []
        let chapter = chapters.isEmpty ? saved.chapterIndex : min(saved.chapterIndex, chapters.count - 1)
        // TXT 的章节文件放在每次重建都不同的 `catalog-<UUID>` 目录里，备份里的旧路径在新书库不存在；
        // 换成恢复后同一章的路径。EPUB 的 `contents/...` 路径导回来不变，照旧用。
        let resourcePath = imported.format == .txt && saved.lastResourcePath != nil && chapters.indices.contains(chapter)
            ? chapters[chapter].path
            : saved.lastResourcePath
        try await library.saveRestoredProgress(id: imported.id, chapter: chapter, progression: saved.progression,
                                   resourcePath: resourcePath, textOffset: saved.textOffset,
                                   comicPageOffset: saved.comicPageOffset, savedAt: saved.lastReadAt)
    }
}

/// 只写不压缩（stored）的 ZIP，够备份原文件用（EPUB/PDF 本身已压缩）。
/// `BookExportService` 的 `StoredZip` 在内存里拼整个包，放不下几百 MB 的原文件，所以这里另写一个流式的。
/// 文件内容分块读两遍：第一遍算 CRC-32 与大小写进本地文件头，第二遍拷贝，不把整本书读进内存。
struct StoredZipWriter {
    private let handle: FileHandle
    private var offset: Int64 = 0
    private var central = Data()
    private var count = 0

    init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    mutating func add(name: String, data: Data) throws {
        let handle = self.handle
        try addEntry(name: name, crc: StreamingCRC32.checksum(data), size: Int64(data.count)) { try handle.write(contentsOf: data) }
    }

    mutating func add(name: String, file: URL) throws {
        _ = try add(name: name, file: file, expectedSize: nil) { _ in }
    }

    /// 流式写入本地常规文件，复验两遍读取的字节数与 CRC-32 一致；`onWrittenChunk` 按实际写出字节流顺序回调，供调用方核对摘要。
    @discardableResult
    mutating func add(
        name: String,
        file: URL,
        expectedSize: Int64? = nil,
        onWrittenChunk: (Data) throws -> Void
    ) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw LocalBookArchiveError.invalid("待打包文件不是常规文件：\(file.lastPathComponent)")
        }
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var crc = StreamingCRC32()
        var size: Int64 = 0
        while true {
            try Task.checkCancellation()
            let count: Int = try autoreleasepool {
                guard let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty else { return 0 }
                crc.update(chunk)
                return chunk.count
            }
            guard count > 0 else { break }
            size += Int64(count)
            if let expectedSize, size > expectedSize {
                throw LocalBookArchiveError.invalid("文件在打包写入期间发生变化：\(file.lastPathComponent)")
            }
            guard size <= Int64(UInt32.max), size < LocalBookArchive.maximumArchiveBytes else {
                throw LocalBookArchiveError.tooLarge
            }
        }
        if let expectedSize, size != expectedSize {
            throw LocalBookArchiveError.invalid("文件在打包写入期间发生变化：\(file.lastPathComponent)")
        }
        try reader.seek(toOffset: 0)
        let handle = self.handle
        var writtenSize: Int64 = 0
        var writtenCRC = StreamingCRC32()
        try addEntry(name: name, crc: crc.value, size: size) {
            while true {
                try Task.checkCancellation()
                let wrote: Bool = try autoreleasepool {
                    guard let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
                    writtenSize += Int64(chunk.count)
                    guard writtenSize <= size else {
                        throw LocalBookArchiveError.invalid("文件在打包写入期间发生变化：\(file.lastPathComponent)")
                    }
                    writtenCRC.update(chunk)
                    try handle.write(contentsOf: chunk)
                    try onWrittenChunk(chunk)
                    return true
                }
                guard wrote else { break }
            }
            guard writtenSize == size, writtenCRC.value == crc.value else {
                throw LocalBookArchiveError.invalid("文件在打包写入期间发生变化：\(file.lastPathComponent)")
            }
        }
        return writtenSize
    }

    private mutating func addEntry(name: String, crc: UInt32, size: Int64, body: () throws -> Void) throws {
        let nameData = Data(name.utf8)
        let headerOffset = offset
        guard size <= Int64(UInt32.max), offset + 30 + Int64(nameData.count) + size < LocalBookArchive.maximumArchiveBytes else {
            throw LocalBookArchiveError.tooLarge
        }
        var local = Data()
        local.append(le32: 0x04034b50); local.append(le16: 20); local.append(le16: 0x0800) // 版本、UTF-8 文件名
        local.append(le16: 0); local.append(le16: 0); local.append(le16: 0x21)             // stored，时间日期取 1980-01-01
        local.append(le32: crc); local.append(le32: UInt32(size)); local.append(le32: UInt32(size))
        local.append(le16: UInt16(nameData.count)); local.append(le16: 0)
        local.append(nameData)
        try handle.write(contentsOf: local)
        try body()
        offset += Int64(local.count) + size

        central.append(le32: 0x02014b50); central.append(le16: 20); central.append(le16: 20); central.append(le16: 0x0800)
        central.append(le16: 0); central.append(le16: 0); central.append(le16: 0x21)
        central.append(le32: crc); central.append(le32: UInt32(size)); central.append(le32: UInt32(size))
        central.append(le16: UInt16(nameData.count)); central.append(le16: 0); central.append(le16: 0)
        central.append(le16: 0); central.append(le16: 0); central.append(le32: 0)
        central.append(le32: UInt32(headerOffset))
        central.append(nameData)
        count += 1
    }

    mutating func finish() throws {
        var end = Data()
        end.append(le32: 0x06054b50); end.append(le16: 0); end.append(le16: 0)
        end.append(le16: UInt16(count)); end.append(le16: UInt16(count))
        end.append(le32: UInt32(central.count)); end.append(le32: UInt32(offset))
        end.append(le16: 0)
        try handle.write(contentsOf: central)
        try handle.write(contentsOf: end)
        try handle.close()
    }
}

struct StreamingCRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }
    private var crc: UInt32 = 0xFFFFFFFF
    var value: UInt32 { crc ^ 0xFFFFFFFF }

    mutating func update(_ data: Data) {
        var c = crc
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for byte in bytes { c = Self.table[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8) }
        }
        crc = c
    }

    static func checksum(_ data: Data) -> UInt32 { var c = StreamingCRC32(); c.update(data); return c.value }
}

private extension Data {
    mutating func append(le16 value: UInt16) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
    mutating func append(le32 value: UInt32) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
}
