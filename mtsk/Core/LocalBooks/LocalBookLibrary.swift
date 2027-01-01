import Foundation
import CryptoKit
import PDFKit
import LibArchiveKit

struct LocalBookImportProgress: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case preparing, downloading, copying, checking, checkingSpace, extracting, readingCatalog, saving, cancelling
    }

    let phase: Phase
    let completedBytes: Int64
    let totalBytes: Int64?

    init(_ phase: Phase, completedBytes: Int64 = 0, totalBytes: Int64? = nil) {
        self.phase = phase
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
    }

    var fraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1, Double(completedBytes) / Double(totalBytes))
    }
}

/// All file coordination, hashing, extraction and catalogue writes run off the
/// main actor. The actor serializes imports and progress/deletion transactions.
actor LocalBookLibraryWorker {
    static let defaultTXTChapterPattern = LocalTXTChapterCatalog.defaultPattern
    private let manager = FileManager.default
    private var recovered = false
    private let rootURL: URL
    private let progressWriter: @Sendable (Data, URL) throws -> Void
    private let indexWriter: @Sendable (Data, URL) throws -> Void

    init(
        rootURL: URL = LocalBookFiles.root,
        progressWriter: @escaping @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) },
        indexWriter: @escaping @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    ) {
        self.rootURL = rootURL
        self.progressWriter = progressWriter
        self.indexWriter = indexWriter
    }
    private func directory(_ id: String) -> URL { rootURL.appendingPathComponent(id, isDirectory: true) }
    private var index: URL { rootURL.appendingPathComponent("library.json") }
    /// MOBI/AZW3 条目单独存一份。1.1.7 及以前的 Format 只有 pdf/epub/txt，
    /// 解码 library.json 时碰到不认识的取值会让整份索引失败，书库直接打不开。
    private var comicIndex: URL { rootURL.appendingPathComponent("library-comic.json") }
    /// 阅读进度单独存：library.json 带着每本书的完整目录（两份），翻页时整份重写
    /// 太重。全量保存会把进度并回 library.json 并删掉这个文件。
    private var progressIndex: URL { rootURL.appendingPathComponent("progress.json") }
    /// 漫画进度再单独一份。1.1.7 的 save() 把旧书进度并回 library.json 后整份删掉
    /// progress.json，共用一份文件时降级期间随便改一本老书就会连带丢掉漫画页码。
    private var comicProgressIndex: URL { rootURL.appendingPathComponent("progress-comic.json") }
    /// 本 worker 是书库唯一写入方，内存里留一份，翻页时不再每次解码整份 library.json。
    private var cachedBooks: [LocalBook]?
    private var pendingProgress: [String: StoredProgress] = [:]
    /// 解不出来的条目按原始 JSON 留在这里，保存时写回它原来所在的文件；
    /// 它的 id 进保护名单，目录清扫不会把对应目录当成孤儿删掉。
    private var preservedEntries: (main: [Data], comic: [Data]) = ([], [])
    private var preservedIDs: Set<String> = []

    private struct DecodedIndex {
        var books: [LocalBook] = []
        var preserved: [Data] = []
        var preservedIDs: Set<String> = []
    }

    struct StoredProgress: Codable, Equatable, Sendable {
        var chapterIndex: Int
        var progression: Double
        var lastReadAt: Date
        var lastResourcePath: String?
        var textOffset: Int?
        var comicPageOffset: Double? = nil
    }

    func lastReadBook() throws -> LocalBook? {
        try load().lazy.filter { $0.lastReadAt != nil && $0.pendingArchiveRestore != true }
            .max { ($0.lastReadAt ?? .distantPast) < ($1.lastReadAt ?? .distantPast) }
    }

    func load() throws -> [LocalBook] {
        if let cachedBooks { return cachedBooks }
        try manager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let primary = try decodeEntries(at: index)
        let comics = try decodeEntries(at: comicIndex)
        preservedEntries = (primary.preserved, comics.preserved)
        preservedIDs = primary.preservedIDs.union(comics.preservedIDs)
        var books = Self.merging(primary.books, comics.books)
        // 进度文件坏了只丢最近几次翻页，书库本身照常打开。
        let sharedProgress = Self.decodedProgress(at: progressIndex)
        var pending = sharedProgress
        // 两份按 id 各归各的，同名时漫画那份更新。
        pending.merge(Self.decodedProgress(at: comicProgressIndex)) { _, comic in comic }
        pendingProgress = pending
        // 早期构建把漫画进度写进过共用那份：搬进它自己那份，之后旧版本删 progress.json 也带不走。
        if sharedProgress.keys.contains(where: { $0.hasPrefix(LocalBook.comicIDPrefix) }) {
            let comicProgress = pending.filter { $0.key.hasPrefix(LocalBook.comicIDPrefix) }
            if (try? progressWriter(JSONEncoder().encode(comicProgress), comicProgressIndex)) != nil {
                let shared = pending.filter { !$0.key.hasPrefix(LocalBook.comicIDPrefix) }
                try? progressWriter(JSONEncoder().encode(shared), progressIndex)
            }
        }
        books = Self.applying(pending, to: books)
        if !recovered {
            // 解不出来的条目也要算进清扫范围：它的目录不能因为读不懂就被当成孤儿删掉。
            let ids = Set(books.map(\.id)).union(preservedIDs)
            for child in try manager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil) {
                let name = child.lastPathComponent
                if name.hasPrefix(".import-") { try manager.removeItem(at: child) }
                else if name.hasPrefix(".delete-") {
                    let id = String(name.dropFirst(".delete-".count))
                    let original = directory(id)
                    if ids.contains(id), !manager.fileExists(atPath: original.path) { try manager.moveItem(at: child, to: original) }
                    else { try manager.removeItem(at: child) }
                } else if LocalBook.isValidID(name), !ids.contains(name) {
                    try manager.removeItem(at: child)
                }
            }
            recovered = true
        }
        cachedBooks = books
        // 早期本地构建把漫画条目写在了 library.json 里，读出来后就搬回单独文件。
        // 这是跨两份索引的一次事务：要么两处都搬好，要么一处都不动，下次启动再迁一次；
        // 任一刻磁盘上至少有一份索引认得这本漫画，目录不会被孤儿清扫当成无主的删掉。
        if primary.books.contains(where: { $0.format.isMOBIComic }) { try? save(books) }
        return books
    }

    /// 逐条解码：单条解不出来只丢它自己，不再让整份索引失败。旧版本这里是
    /// decode([LocalBook].self)，遇到不认识的 Format 会让整个书库都打不开。
    private func decodeEntries(at url: URL) throws -> DecodedIndex {
        guard manager.fileExists(atPath: url.path) else { return DecodedIndex() }
        return try Self.decodeEntries(from: try Data(contentsOf: url))
    }

    private static func decodeEntries(from data: Data) throws -> DecodedIndex {
        guard !data.isEmpty else { return DecodedIndex() }
        guard let elements = try JSONSerialization.jsonObject(with: data) as? [Any] else {
            throw LocalBookImportError.invalid("本地书架索引格式无效。")
        }
        var decoded = DecodedIndex()
        for element in elements {
            let encoded = try JSONSerialization.data(withJSONObject: element)
            if let book = try? JSONDecoder().decode(LocalBook.self, from: encoded) {
                decoded.books.append(book)
            } else {
                decoded.preserved.append(encoded)
                if let id = (element as? [String: Any])?["id"] as? String, LocalBook.isValidID(id) {
                    decoded.preservedIDs.insert(id)
                }
            }
        }
        return decoded
    }

    /// 进度文件坏了只丢最近几次翻页，不该让书库打不开。
    private static func decodedProgress(at url: URL) -> [String: StoredProgress] {
        (try? JSONDecoder().decode([String: StoredProgress].self, from: Data(contentsOf: url))) ?? [:]
    }

    /// 两份索引合起来是书架的全量。迁移写到一半被打断时同一个 id 两边都有，
    /// 这时留进度较新的那份：library.json 里那份可能已经落后一次全量保存。
    private static func merging(_ primary: [LocalBook], _ comics: [LocalBook]) -> [LocalBook] {
        guard !comics.isEmpty else { return primary }
        var merged = primary
        var positions: [String: Int] = [:]
        for (offset, book) in merged.enumerated() { positions[book.id] = offset }
        for comic in comics {
            guard let offset = positions[comic.id] else {
                positions[comic.id] = merged.count
                merged.append(comic)
                continue
            }
            if (comic.lastReadAt ?? .distantPast) > (merged[offset].lastReadAt ?? .distantPast) {
                merged[offset] = comic
            }
        }
        return merged
    }

    /// 只在进度比 library.json 里记的更新时才覆盖（两次写入之间被杀时以较新的为准）。
    static func applying(_ progress: [String: StoredProgress], to books: [LocalBook]) -> [LocalBook] {
        guard !progress.isEmpty else { return books }
        return books.map { book in
            guard let stored = progress[book.id], stored.lastReadAt > (book.lastReadAt ?? .distantPast) else { return book }
            var book = book
            book.chapterIndex = stored.chapterIndex
            book.progression = stored.progression
            book.lastReadAt = stored.lastReadAt
            book.lastResourcePath = stored.lastResourcePath
            book.textOffset = stored.textOffset
            book.comicPageOffset = stored.comicPageOffset
            return book
        }
    }

    /// 两份索引各是一次独立提交。普通操作只会改其中一份（删一本漫画不动 library.json，
    /// 删一本 EPUB 不动漫画索引），这时只提交它自己那一份：写失败等于整体没发生，
    /// 调用方把目录挪回去之后磁盘仍旧自洽。
    /// 两份都要改时（早期布局迁移、跨格式的批量改动）才是跨索引事务：第二份写失败就把
    /// 已经写进去的那份退回原字节。只靠固定写入顺序做不到这件事 —— 外层调用方按
    /// 「一份索引」的假设回滚目录，磁盘上却已经少了一条，重启的孤儿清扫会把它删掉。
    private func save(_ books: [LocalBook]) throws {
        // library.json 只放旧版本认得的格式：它在解码时碰到未知 Format 会让整份索引失败。
        let legacy = books.filter { !$0.format.isMOBIComic }
        let comics = books.filter { $0.format.isMOBIComic }
        let keepsComics = !comics.isEmpty || !preservedEntries.comic.isEmpty
        // 漫画索引已经在盘上时，删空了也要走一次事务写：直接把文件删掉的话，删除失败
        // 会被吞掉，旧索引留着一条指向已搬走目录的条目，重启后就是点不开的幽灵书。
        // 先原子写成 []，删掉这个空文件只是事后的清理，失败也无所谓。
        let comicsOnDisk = manager.fileExists(atPath: comicIndex.path)
        var writes: [(url: URL, books: [LocalBook], preserved: [Data])] = []
        if keepsComics || comicsOnDisk {
            writes.append((url: comicIndex, books: comics, preserved: preservedEntries.comic))
        }
        writes.append((url: index, books: legacy, preserved: preservedEntries.main))

        var committed: [(url: URL, previous: Data?)] = []
        do {
            for write in writes {
                let previous = try? Data(contentsOf: write.url)
                // 内容没变就不提交：单格式操作因此只会碰自己那份索引。
                guard Self.changed(write.books, preserving: write.preserved, from: previous) else { continue }
                let data = try Self.encode(write.books, preserving: write.preserved)
                try indexWriter(data, write.url)
                committed.append((url: write.url, previous: previous))
            }
        } catch {
            // 只回滚已经写成功的那几份，它们刚刚写通过，退回原样是最可能的成功路径。
            for step in committed.reversed() { restore(step.previous, to: step.url) }
            throw error
        }
        // 两份都提交成功后才清理：漫画索引这一刻已经是 []，删不掉也只是留个空文件。
        if !keepsComics { try? manager.removeItem(at: comicIndex) }
        cachedBooks = books
        // books 来自 load()，已含全部进度；进度文件留着也只会被判为不比书库新。
        pendingProgress.removeAll()
        try? manager.removeItem(at: progressIndex)
        try? manager.removeItem(at: comicProgressIndex)
    }

    /// 这份索引要不要重写：按内容判等，不比字节。
    /// 读索引走 JSONSerialization、写索引走 JSONEncoder，两者的键顺序不同，逻辑上原样不动的内容
    /// 重新编码出来也和磁盘上的字节不一样 —— 比字节会把「什么都没改」当成改动，
    /// 于是一次只该动漫画索引的删除连带着去写 library.json，那边一失败整个操作就被判失败。
    private static func changed(_ books: [LocalBook], preserving extra: [Data], from previous: Data?) -> Bool {
        guard let previous, !previous.isEmpty,
              let decoded = try? decodeEntries(from: previous) else { return true }
        // 读不懂的条目本来就解不出来，只比条数：它们只在 load() 时读进来，一次会话里不会变。
        return decoded.books != books || decoded.preserved.count != extra.count
    }

    /// 把一份索引退回保存前的字节；它原本不存在就把刚写的这份删掉。
    private func restore(_ previous: Data?, to url: URL) {
        guard let previous else { try? manager.removeItem(at: url); return }
        if (try? indexWriter(previous, url)) != nil { return }
        // 注入的写入器失败时再走一次直写：回滚本身比「谁写的」更要紧。
        try? previous.write(to: url, options: .atomic)
    }

    /// 读不懂的条目按原始 JSON 拼回数组：一次保存不该把升级前写下的书弄丢。
    private static func encode(_ books: [LocalBook], preserving extra: [Data]) throws -> Data {
        let encoder = JSONEncoder()
        var pieces = try books.map { try encoder.encode($0) }
        pieces += extra
        guard !pieces.isEmpty else { return Data("[]".utf8) }
        var data = Data("[".utf8)
        for (offset, piece) in pieces.enumerated() {
            if offset > 0 { data.append(UInt8(ascii: ",")) }
            data.append(piece)
        }
        data.append(UInt8(ascii: "]"))
        return data
    }

    func importFile(
        _ url: URL,
        forBackupRestore: Bool = false,
        consumeTemporaryFile: Bool = false,
        fallbackTitle: String? = nil,
        onProgress: (@Sendable (LocalBookImportProgress) -> Void)? = nil
    ) throws -> [LocalBook] {
        try Task.checkCancellation()
        var books = try load()
        guard let format = LocalBook.Format(rawValue: url.pathExtension.lowercased()) else {
            throw LocalBookImportError.invalid("请选择 PDF、EPUB、TXT、MOBI 或 AZW3 文件。")
        }
        let staging = rootURL.appendingPathComponent(".import-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        let original = staging.appendingPathComponent("original." + format.rawValue)
        if consumeTemporaryFile {
            // Wi-Fi transfers and backup restores already own a private staging file.
            let size = try Self.originalSize(at: url)
            let sourceVolume = (try? url.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier) as? NSObject
            let destinationVolume = (try? staging.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier) as? NSObject
            if let sourceVolume, let destinationVolume, !sourceVolume.isEqual(destinationVolume) {
                try Self.requireAvailableSpace(size, at: staging)
            }
            try Task.checkCancellation()
            try manager.moveItem(at: url, to: original)
        } else {
            onProgress?(.init(.copying))
            var coordinationError: NSError?
            var copyError: Error?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
                do {
                    try Task.checkCancellation()
                    let size = try Self.originalSize(at: readable)
                    try Self.requireAvailableSpace(size, at: staging)
                    if let onProgress {
                        try Self.copyOriginal(from: readable, to: original, size: size, onProgress: onProgress)
                    } else {
                        try manager.copyItem(at: readable, to: original)
                    }
                } catch { copyError = error }
            }
            try Task.checkCancellation()
            if let coordinationError { throw coordinationError }
            if let copyError { throw copyError }
        }
        let originalSize = try Self.originalSize(at: original)
        onProgress?(.init(.checking, totalBytes: originalSize))
        let digest = try Self.fileIdentifier(at: original, size: originalSize, onProgress: onProgress)
        // 漫画书目录名带前缀：旧版本的孤儿清扫只认 64 位十六进制名字，碰不到它，
        // 但 id 本体仍是原样的内容哈希，备份、封面、进度都按老格式继续用。
        let id = format.isMOBIComic ? LocalBook.comicIDPrefix + digest : digest
        try Task.checkCancellation()
        if books.contains(where: { $0.id == id }) { return books }
        let trimmedFallback = fallbackTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = trimmedFallback.isEmpty ? url.deletingPathExtension().lastPathComponent : trimmedFallback
        var book: LocalBook
        switch format {
        case .pdf:
            onProgress?(.init(.readingCatalog))
            guard let pdf = PDFDocument(url: original), !pdf.isLocked, pdf.pageCount > 0 else {
                throw LocalBookImportError.invalid("PDF 损坏或需要密码解锁，请先解锁后导入。")
            }
            let metadata = pdf.documentAttributes ?? [:]
            book = LocalBook(id: id, title: (metadata[PDFDocumentAttribute.titleAttribute] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? title,
                             author: metadata[PDFDocumentAttribute.authorAttribute] as? String ?? "", format: .pdf, chapters: [], navigation: [], coverPath: nil, importedAt: Date())
        case .epub:
            let resources = staging.appendingPathComponent("contents", isDirectory: true)
            try manager.createDirectory(at: resources, withIntermediateDirectories: true)
            let uncompressedLimit = 2 * Int64(LocalBook.maximumImportBytes)
            onProgress?(.init(.checkingSpace))
            let estimate = try? LibArchiveReader.shared.publicationSizeEstimate(
                archivePath: original.path, maximumBytes: uncompressedLimit
            )
            try Task.checkCancellation()
            if let estimate { try Self.requireAvailableSpace(estimate, at: staging) }
            onProgress?(.init(.extracting, totalBytes: estimate))
            var lastReportedBytes: Int64 = 0
            try LibArchiveReader.shared.extractPublication(
                archivePath: original.path, to: resources, maximumBytes: uncompressedLimit
            ) { written in
                guard written - lastReportedBytes >= Self.progressInterval || written == estimate else { return }
                lastReportedBytes = written
                onProgress?(.init(.extracting, completedBytes: written, totalBytes: estimate))
            }
            try Task.checkCancellation()
            onProgress?(.init(.readingCatalog))
            let publication = try EPUBPublicationParser.parse(at: resources, fallbackTitle: title)
            book = LocalBook(id: id, title: publication.title, author: publication.author, format: .epub,
                             chapters: publication.chapters, navigation: publication.navigation,
                             epubCatalogVersion: EPUBPublicationParser.currentCatalogVersion,
                             coverPath: publication.cover.map { "contents/" + $0 },
                             introduction: publication.introduction, tags: publication.tags, importedAt: Date())
        case .mobi, .azw3:
            // 图片型 MOBI / AZW3 不解包：记录表给出图片记录的偏移，阅读时按页读字节。
            // 只认图片记录，所以纯文本 MOBI 在这里就会被挡回去。
            onProgress?(.init(.readingCatalog))
            let publication: MOBIPublicationInfo
            do { publication = try MOBIPublication.read(at: original) }
            catch { throw LocalBookImportError.invalid(error.localizedDescription) }
            guard !publication.pages.isEmpty else { throw MOBIPublicationError.noImages }
            try Task.checkCancellation()
            // 第一页直接当封面：图片记录本来就是 JPEG / PNG / GIF 原始字节，不必重新编码。
            var coverName: String?
            if let first = publication.pages.first,
               let data = try? MOBIPublication.imageData(at: original, page: first),
               !data.isEmpty {
                let name = "cover." + first.format.fileExtension
                do {
                    try data.write(to: staging.appendingPathComponent(name), options: .atomic)
                    coverName = name
                } catch {
                    coverName = nil
                }
            }
            book = LocalBook(id: id, title: publication.title ?? title, author: "", format: format,
                             chapters: [], navigation: [], coverPath: coverName, importedAt: Date())
        case .txt:
            onProgress?(.init(.readingCatalog))
            if forBackupRestore {
                let catalog = try LocalTXTChapterCatalog.build(
                    from: original,
                    writingTo: staging,
                    pattern: LocalTXTChapterCatalog.legacyDefaultPattern,
                    legacyCompatibility: true
                )
                book = LocalBook(id: id, title: title, author: "", format: .txt,
                                 chapters: catalog.chapters, navigation: [],
                                 txtChapterPattern: nil, txtChapterTitleReplacement: nil,
                                 txtCatalogVersion: nil,
                                 coverPath: nil, importedAt: Date())
            } else {
                let (catalog, sample) = try LocalTXTChapterCatalog.buildAutoWithSample(from: original, writingTo: staging)
                let extracted = LocalTXTMetadataExtractor.extract(
                    filenameTitle: title,
                    sampleText: sample,
                    firstChapterUTF16Offset: catalog.firstHeadingUTF16Offset
                )
                book = LocalBook(id: id, title: extracted.title, author: extracted.author, format: .txt,
                                 chapters: catalog.chapters, navigation: [],
                                 txtChapterPattern: catalog.appliedPattern, txtChapterTitleReplacement: catalog.appliedReplacement,
                                 txtCatalogVersion: LocalTXTChapterCatalog.currentCatalogVersion,
                                 coverPath: nil, introduction: extracted.introduction, importedAt: Date())
            }
        }
        try Task.checkCancellation()
        onProgress?(.init(.saving))
        let destination = directory(id)
        // Recover a directory left behind by an interrupted catalogue write.
        if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
        try manager.moveItem(at: staging, to: destination)
        book.pendingArchiveRestore = forBackupRestore ? true : nil
        if !forBackupRestore {
            book.groupID = BookshelfCustomGroups.activeCustomGroupID()
        }
        books.insert(book, at: 0)
        // 保存失败时索引里还没有这本，删掉目录不会留下指向空目录的条目。
        do { try save(books) }
        catch { try? manager.removeItem(at: destination); throw error }
        return books
    }

    private static let progressInterval: Int64 = 4 * 1024 * 1024
    private static let importChunkBytes = 1024 * 1024

    private static func originalSize(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize, size > 0, size <= LocalBook.maximumImportBytes else {
            throw LocalBookImportError.invalid("请选择非空且不超过 1 GB 的书籍文件。")
        }
        return Int64(size)
    }

    private static func requireAvailableSpace(_ bytes: Int64, at directory: URL) throws {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let available = values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)
        guard let available, available >= 0, available < bytes else { return }
        let required = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let free = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
        throw LocalBookImportError.invalid("存储空间不足。当前步骤需要约 \(required)，可用 \(free)。")
    }

    private static func copyOriginal(from source: URL, to destination: URL, size: Int64,
                                     onProgress: (LocalBookImportProgress) -> Void) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw LocalBookImportError.invalid("无法创建书籍暂存文件，请检查存储空间。")
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var written: Int64 = 0
        var lastReportedBytes: Int64 = 0
        onProgress(.init(.copying, totalBytes: size))
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: importChunkBytes), !chunk.isEmpty else { return false }
            written += Int64(chunk.count)
            guard written <= size else { throw LocalBookImportError.invalid("导入时源文件已更改，请重试。") }
            try output.write(contentsOf: chunk)
            if written - lastReportedBytes >= progressInterval || written == size {
                lastReportedBytes = written
                onProgress(.init(.copying, completedBytes: written, totalBytes: size))
            }
            return true
        }) {}
        guard written == size else { throw LocalBookImportError.invalid("导入时源文件已更改，请重试。") }
    }

    private static func fileIdentifier(at url: URL, size: Int64,
                                       onProgress: ((LocalBookImportProgress) -> Void)?) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var checked: Int64 = 0
        var lastReportedBytes: Int64 = 0
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: importChunkBytes), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            checked += Int64(chunk.count)
            if checked - lastReportedBytes >= progressInterval || checked == size {
                lastReportedBytes = checked
                onProgress?(.init(.checking, completedBytes: checked, totalBytes: size))
            }
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func completeArchiveRestore(id: String) throws -> [LocalBook] {
        var books = try load()
        guard let index = books.firstIndex(where: { $0.id == id }) else { throw LocalBookImportError.invalid("书籍不存在。") }
        books[index].pendingArchiveRestore = nil
        try save(books)
        return books
    }

    func restoreArchiveProgress(id: String, chapter: Int, progression: Double, resourcePath: String?, textOffset: Int?, comicPageOffset: Double?, savedAt: Date?) throws -> [LocalBook] {
        let books = try load()
        if let localDate = books.first(where: { $0.id == id })?.lastReadAt, localDate > (savedAt ?? .distantPast) {
            return books
        }
        return try updateProgress(
            id: id,
            chapter: chapter,
            progression: progression,
            resourcePath: resourcePath,
            textOffset: textOffset,
            comicPageOffset: comicPageOffset,
            eventTime: savedAt ?? Date(),
            readingUpdateSource: .actualReading
        ).books
    }

    struct RestoreBatch: Sendable {
        let books: [LocalBook]
        let applied: Int
        let skipped: Int
        let missingBooks: Int
        let changed: Bool
    }

    /// 同一批记录只保存一次索引。缺书与已存在但未更新（如本机进度更新）分开统计。
    private func restoreBatch<Record>(
        _ records: [Record], keyedBy id: KeyPath<Record, String>,
        update: (inout LocalBook, Record) -> Bool
    ) throws -> RestoreBatch {
        var books = try load()
        var indexByID: [String: Int] = [:]
        for (index, book) in books.enumerated() { indexByID[book.id] = index }

        var applied = 0
        var skipped = 0
        var missingBooks = 0
        var changed = false
        for record in records {
            guard let index = indexByID[record[keyPath: id]] else {
                missingBooks += 1
                continue
            }
            var book = books[index]
            guard update(&book, record) else {
                skipped += 1
                continue
            }
            applied += 1
            if book != books[index] {
                books[index] = book
                changed = true
            }
        }
        if changed { try save(books) }
        return RestoreBatch(books: books, applied: applied, skipped: skipped, missingBooks: missingBooks, changed: changed)
    }

    func applyRestoredGroupsBatch(_ assignments: [BackupBookGroupAssignment]) throws -> RestoreBatch {
        try restoreBatch(assignments, keyedBy: \.bookID) { book, item in
            book.groupID = BookshelfCustomGroups.resolvedGroupID(item.groupID, validGroupIDs: nil)
            return true
        }
    }

    func applyRestoredProgressBatch(_ records: [BackupLocalProgressRecord]) throws -> RestoreBatch {
        try restoreBatch(records, keyedBy: \.bookID) { book, record in
            if let localDate = book.lastReadAt, localDate >= (record.lastReadAt ?? .distantPast) {
                return false
            }
            let chapters = book.chapters
            let safeChapter = chapters.isEmpty ? max(0, record.chapterIndex) : min(max(0, record.chapterIndex), chapters.count - 1)
            let resolvedPath: String? = (book.format == .txt && record.lastResourcePath != nil && chapters.indices.contains(safeChapter))
                ? chapters[safeChapter].path
                : record.lastResourcePath
            let safeProg = record.progression.isFinite ? min(max(record.progression, 0), 1) : 0
            let safeOffset = record.textOffset.map { max(0, $0) }
            let safeComic = record.comicPageOffset.flatMap { $0.isFinite ? min(max(0, $0), 1) : nil }
            let sameFields = book.chapterIndex == safeChapter
                && book.progression == safeProg
                && book.lastResourcePath == resolvedPath
                && book.textOffset == safeOffset
                && book.comicPageOffset == safeComic
            if record.lastReadAt == nil && sameFields { return false }
            book.chapterIndex = safeChapter
            book.progression = safeProg
            book.lastResourcePath = resolvedPath
            book.textOffset = safeOffset
            book.comicPageOffset = safeComic
            book.lastReadAt = record.lastReadAt ?? Date()
            return true
        }
    }

    struct ProgressUpdateResult: Sendable {
        let books: [LocalBook]
        let didPersist: Bool
    }

    /// Check the exact snapshot and commit on this actor without an intervening suspension.
    func saveSharedProgress(expected: LocalBook, chapter: Int, progression: Double, resourcePath: String?,
                            textOffset: Int?, comicPageOffset: Double? = nil, permit: LANReadPermit,
                            eventTime: Date = Date(),
                            readingUpdateSource: LastActualReadingUpdateSource = .actualReading) throws -> ProgressUpdateResult {
        let current = try load().first(where: { $0.id == expected.id })
        return try permit.withActive {
            guard let current, current == expected, current.pendingArchiveRestore != true else { throw LANReadingError.conflict }
            try Task.checkCancellation()
            return try updateProgress(id: current.id, chapter: chapter, progression: progression,
                                      resourcePath: resourcePath, textOffset: textOffset,
                                      comicPageOffset: comicPageOffset, eventTime: eventTime,
                                      readingUpdateSource: readingUpdateSource)
        }
    }

    func updateProgress(
        id: String,
        chapter: Int,
        progression: Double,
        resourcePath: String?,
        textOffset: Int?,
        comicPageOffset: Double? = nil,
        eventTime: Date = Date(),
        readingUpdateSource: LastActualReadingUpdateSource = .actualReading
    ) throws -> ProgressUpdateResult {
        var books = try load()
        guard readingUpdateSource == .actualReading,
              let i = books.firstIndex(where: { $0.id == id }) else {
            return ProgressUpdateResult(books: books, didPersist: false)
        }
        if let existingLastReadAt = books[i].lastReadAt, eventTime < existingLastReadAt {
            return ProgressUpdateResult(books: books, didPersist: false)
        }
        let stored = StoredProgress(
            chapterIndex: max(0, chapter),
            progression: progression.isFinite ? min(max(progression, 0), 1) : 0,
            lastReadAt: eventTime,
            lastResourcePath: resourcePath,
            textOffset: textOffset.map { max(0, $0) },
            comicPageOffset: comicPageOffset.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
        )
        var pending = pendingProgress
        pending[id] = stored
        // 漫画进度写进单独那份：旧版本只读也只删 progress.json，碰不到它。
        let isComic = id.hasPrefix(LocalBook.comicIDPrefix)
        let slice = pending.filter { $0.key.hasPrefix(LocalBook.comicIDPrefix) == isComic }
        try progressWriter(JSONEncoder().encode(slice), isComic ? comicProgressIndex : progressIndex)
        pendingProgress = pending
        books = Self.applying([id: stored], to: books)
        cachedBooks = books
        return ProgressUpdateResult(books: books, didPersist: true)
    }

    func updateIntroduction(id: String, text: String) throws -> [LocalBook] {
        var books = try load()
        guard let index = books.firstIndex(where: { $0.id == id }) else {
            throw LocalBookImportError.invalid("书籍已不存在。")
        }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        guard books[index].introduction != value else { return books }
        books[index].introduction = value
        try save(books)
        return books
    }

    /// 写入最终的书名（可选）、作者、标签和简介；nil 书名表示保留原书名，nil 标签或简介表示清空。
    func updateInfo(id: String, title: String? = nil, author: String, tags: [String]?, introduction: String?) throws -> [LocalBook] {
        var books = try load()
        guard let index = books.firstIndex(where: { $0.id == id }) else {
            throw LocalBookImportError.invalid("书籍已不存在。")
        }
        let finalTitle: String
        if let title {
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTitle.isEmpty else {
                throw LocalBookImportError.invalid("书名不能为空。")
            }
            finalTitle = trimmedTitle
        } else {
            finalTitle = books[index].title
        }
        let trimmedAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>()
        let cleanedTags = tags?.compactMap { raw -> String? in
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, seen.insert(value).inserted else { return nil }
            return value
        }
        let finalTags = cleanedTags?.isEmpty == false ? cleanedTags : nil
        let finalIntroduction = introduction.flatMap { text -> String? in
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        }
        guard books[index].title != finalTitle
            || books[index].author != trimmedAuthor
            || books[index].tags != finalTags
            || books[index].introduction != finalIntroduction else { return books }
        books[index].title = finalTitle
        books[index].author = trimmedAuthor
        books[index].tags = finalTags
        books[index].introduction = finalIntroduction
        try save(books)
        return books
    }

    func edit(id: String, title: String, coverData: Data?, removeCustomCover: Bool,
              matchedInfo: LocalBookMatchedInfo? = nil) throws -> [LocalBook] {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw LocalBookImportError.invalid("书名不能为空。") }
        var books = try load()
        guard let i = books.firstIndex(where: { $0.id == id }) else { throw LocalBookImportError.invalid("书籍已不存在。") }
        let oldCover = books[i].customCoverPath
        var createdURL: URL?
        books[i].title = title
        if let matchedInfo {
            if let matchedTitle = matchedInfo.title { books[i].title = matchedTitle }
            if let author = matchedInfo.author { books[i].author = author }
            if !matchedInfo.tags.isEmpty { books[i].tags = matchedInfo.tags }
            if let introduction = matchedInfo.introduction { books[i].introduction = introduction }
        }
        if let coverData {
            let data = try BookCoverImage.prepare(coverData)
            let name = "custom-cover-" + UUID().uuidString + ".jpg"
            let url = directory(id).appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            books[i].customCoverPath = name
            createdURL = url
        } else if removeCustomCover {
            books[i].customCoverPath = nil
        }
        do { try save(books) }
        catch { if let createdURL { try? manager.removeItem(at: createdURL) }; throw error }
        if oldCover != books[i].customCoverPath, let oldCover,
           oldCover.hasPrefix("custom-cover-"), oldCover == (oldCover as NSString).lastPathComponent {
            try? manager.removeItem(at: directory(id).appendingPathComponent(oldCover))
        }
        return books
    }

    func move(id: String, toGroupID groupID: String?) throws -> [LocalBook] {
        try move(ids: [id], toGroupID: groupID)
    }

    func move(ids: Set<String>, toGroupID groupID: String?) throws -> [LocalBook] {
        var books = try load()
        let indices = books.indices.filter { ids.contains(books[$0].id) }
        guard indices.count == ids.count else {
            throw LocalBookImportError.invalid("书籍已不存在。")
        }
        let normalized = BookshelfCustomGroups.resolvedGroupID(groupID, validGroupIDs: nil)
        let changed = indices.filter { books[$0].groupID != normalized }
        guard !changed.isEmpty else { return books }
        for index in changed { books[index].groupID = normalized }
        try save(books)
        return books
    }

    func clearGroupID(_ groupID: String) throws -> [LocalBook] {
        var books = try load()
        var changed = false
        for index in books.indices where books[index].groupID == groupID {
            books[index].groupID = nil
            changed = true
        }
        guard changed else { return books }
        try save(books)
        return books
    }

    func setFanjianMode(id: String, mode: Int?) throws -> [LocalBook] {
        var books = try load()
        guard let index = books.firstIndex(where: { $0.id == id }) else {
            throw LocalBookImportError.invalid("书籍已不存在。")
        }
        let normalized = mode.flatMap { (0...2).contains($0) ? $0 : nil }
        guard books[index].fanjianMode != normalized else { return books }
        books[index].fanjianMode = normalized
        try save(books)
        return books
    }

    func remove(id: String) throws -> [LocalBook] {
        var books = try load()
        guard books.contains(where: { $0.id == id }) else { return books }
        let directory = directory(id)
        let trash = rootURL.appendingPathComponent(".delete-" + id)
        let exists = manager.fileExists(atPath: directory.path)
        if exists { try manager.moveItem(at: directory, to: trash) }
        books.removeAll { $0.id == id }
        // save 抛错时磁盘索引与调用前一致，目录搬回去就还是原来那本书。
        do { try save(books) }
        catch { if exists { try? manager.moveItem(at: trash, to: directory) }; throw error }
        if exists { try? manager.removeItem(at: trash) }
        return books
    }

    static func decodeText(_ data: Data) throws -> String {
        try LocalTextEncodingDecoder.decodeText(data)
    }

    /// 改用 Big5 至少要命中这么多个常用字/中文标点。
    static var minimumBig5Evidence: Int { LocalTextEncodingDecoder.minimumBig5Evidence }

    /// 前 20000 个非空白字符里，常用汉字（简繁两套）与全角标点的个数与占比。
    static func commonChineseStats(_ text: String) -> (hits: Int, ratio: Double) {
        LocalTextEncodingDecoder.commonChineseStats(text)
    }

    func detectTXTChapterRules(id: String, encodingName: String? = nil) throws -> [LocalTXTChapterRuleEvaluation] {
        let books = try load()
        guard let book = books.first(where: { $0.id == id }), book.format == .txt else {
            throw LocalBookImportError.invalid("只有 TXT 书籍支持重新识别章节标题。")
        }
        let original = directory(id).appendingPathComponent("original.txt")
        return try LocalTXTChapterCatalog.detectRules(from: original, forcedEncodingName: encodingName)
    }

    func previewTXTChapterSummary(
        id: String,
        pattern: String,
        replacement: String = "",
        encodingName: String? = nil,
        allowUnmatchedFallback: Bool = false
    ) throws -> LocalTXTChapterCatalog.PreviewSummary {
        let books = try load()
        guard let book = books.first(where: { $0.id == id }), book.format == .txt else {
            throw LocalBookImportError.invalid("只有 TXT 书籍支持重新识别章节标题。")
        }
        let original = directory(id).appendingPathComponent("original.txt")
        return try LocalTXTChapterCatalog.build(from: original, pattern: pattern, replacement: replacement,
                                                forcedEncodingName: encodingName,
                                                requireMatches: !allowUnmatchedFallback).previewSummary
    }

    struct TXTRebuildSpec: Equatable, Sendable {
        let pattern: String
        let replacement: String
        let encodingName: String?
        let allowUnmatchedFallback: Bool
        let legacyCompatibility: Bool
    }

    static func txtRebuildSpec(
        current: LocalBook,
        restoredPattern: String?,
        restoredReplacement: String?,
        restoredEncodingName: String?,
        restoredCatalogVersion: Int? = nil
    ) -> TXTRebuildSpec? {
        guard current.format == .txt else { return nil }
        let targetPattern = restoredPattern?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? restoredPattern : nil
        let targetReplacement = targetPattern != nil ? (restoredReplacement ?? "") : (current.txtChapterTitleReplacement ?? "")
        let targetCatalogVersion = restoredCatalogVersion ?? (restoredEncodingName != nil ? LocalTXTChapterCatalog.currentCatalogVersion : nil)
        let legacyCompatibility = targetCatalogVersion == nil
        let needsPatternRebuild = targetPattern != nil
            && (targetPattern != current.txtChapterPattern || targetReplacement != (current.txtChapterTitleReplacement ?? ""))
        let needsEncodingRebuild = restoredEncodingName != current.txtEncodingName
        let needsVersionRebuild = targetCatalogVersion != current.txtCatalogVersion
        guard needsPatternRebuild || needsEncodingRebuild || needsVersionRebuild else { return nil }
        let fallbackPattern = legacyCompatibility ? LocalTXTChapterCatalog.legacyDefaultPattern : LocalTXTChapterCatalog.defaultPattern
        let pattern = targetPattern ?? (legacyCompatibility && current.txtCatalogVersion != nil ? fallbackPattern : (current.txtChapterPattern ?? fallbackPattern))
        return TXTRebuildSpec(
            pattern: pattern,
            replacement: targetReplacement,
            encodingName: restoredEncodingName,
            allowUnmatchedFallback: targetPattern == nil,
            legacyCompatibility: legacyCompatibility
        )
    }

    func rebuildTXTChapters(
        id: String,
        pattern: String,
        replacement: String = "",
        encodingName: String? = nil,
        allowUnmatchedFallback: Bool = false,
        legacyCompatibility: Bool = false
    ) async throws -> [LocalBook] {
        guard let book = try load().first(where: { $0.id == id }), book.format == .txt else {
            throw LocalBookImportError.invalid("只有 TXT 书籍支持重新识别章节标题。")
        }
        let trimmedEncoding = encodingName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedEncoding = (trimmedEncoding?.isEmpty == false) ? trimmedEncoding : nil
        let root = directory(id)
        let revision = "catalog-" + UUID().uuidString
        let generated = root.appendingPathComponent("contents/" + revision, isDirectory: true)
        do {
            let oldReader = LocalBookPublicationReader(book: book, directoryURL: root)
            let oldIndex = min(max(0, book.chapterIndex), max(0, book.chapters.count - 1))
            let oldText = try await oldReader.chapter(at: oldIndex).text as NSString
            let oldOffset = min(max(book.textOffset ?? Int(Double(oldText.length) * book.progression), 0), oldText.length)
            let quote = oldText.substring(with: oldText.rangeOfComposedCharacterSequences(for: NSRange(location: oldOffset, length: min(48, oldText.length - oldOffset))))
            let prefix = ReadAloudAnchor.makePrefix(offset: oldOffset, in: oldText as String)
            let previousOffset = book.chapters[oldIndex].sourceUTF16Offset.map { $0 + oldOffset }
            let anchor = LocalTXTChapterCatalog.ReadingAnchor(line: quote.components(separatedBy: "\n").first ?? "",
                                                             prefix: prefix, expectedOffset: previousOffset ?? 0)
            let catalog = try LocalTXTChapterCatalog.build(from: root.appendingPathComponent("original.txt"), writingTo: root,
                                                          subdirectory: revision, pattern: pattern, replacement: replacement,
                                                          forcedEncodingName: normalizedEncoding,
                                                          requireMatches: !allowUnmatchedFallback, readingAnchor: anchor,
                                                          legacyCompatibility: legacyCompatibility)
            let chapters = catalog.chapters
            let fraction = (Double(oldIndex) + book.progression) / Double(book.chapters.count)
            let absolute = catalog.restoredAnchorOffset ?? previousOffset ?? Int(Double(catalog.sourceUTF16Length) * fraction)
            var target = chapters.lastIndex(where: { ($0.sourceUTF16Offset ?? 0) <= absolute }) ?? 0
            var updated = book
            updated.chapters = chapters; updated.navigation = []; updated.txtChapterPattern = catalog.appliedPattern
            let reader = LocalBookPublicationReader(book: updated, directoryURL: root)
            var targetText = try await reader.chapter(at: target).text as NSString
            var offset = min(max(absolute - (chapters[target].sourceUTF16Offset ?? 0), 0), targetText.length)
            if !quote.isEmpty {
                let nearby = max(0, target - 2)...min(chapters.count - 1, target + 2)
                for candidate in [target] + nearby.filter({ $0 != target }) {
                    let candidateText = try await reader.chapter(at: candidate).text as NSString
                    let match = candidateText.range(of: quote)
                    if match.location != NSNotFound {
                        target = candidate; targetText = candidateText
                        let hint = max(absolute - (chapters[candidate].sourceUTF16Offset ?? 0), 0)
                        offset = ReadAloudAnchor.locate(offset: hint, anchor: quote, prefix: prefix, in: candidateText as String).offset
                        break
                    }
                }
            }
            try Task.checkCancellation()
            var latest = try load()
            guard let index = latest.firstIndex(where: { $0.id == id }), latest[index].chapters == book.chapters else {
                throw LocalBookImportError.invalid("本书已删除或目录已变化，请重新打开后重试。")
            }
            // Retain metadata edits and use new resource paths only after all
            // generation/parsing succeeded. Old readers can finish safely.
            updated = latest[index]
            updated.chapters = chapters; updated.navigation = []
            updated.txtChapterPattern = catalog.appliedPattern
            updated.txtChapterTitleReplacement = catalog.appliedReplacement
            updated.txtEncodingName = normalizedEncoding
            updated.txtCatalogVersion = legacyCompatibility ? nil : LocalTXTChapterCatalog.currentCatalogVersion
            updated.chapterIndex = target; updated.textOffset = offset
            updated.progression = Double(offset) / Double(max(targetText.length, 1))
            updated.lastResourcePath = chapters[target].path
            latest[index] = updated
            try save(latest)
            // The previous catalog is unreachable once the index points at the
            // new revision; its files would otherwise grow by one book copy per
            // rebuild. The caller closed the reader and retired read-aloud.
            let contents = root.appendingPathComponent("contents", isDirectory: true)
            for stale in (try? manager.contentsOfDirectory(at: contents, includingPropertiesForKeys: nil)) ?? []
            where stale.lastPathComponent != revision {
                try? manager.removeItem(at: stale)
            }
            return latest
        } catch {
            try? manager.removeItem(at: generated)
            throw error
        }
    }

    struct EPUBCatalogRefreshContext: Sendable {
        let contentsURL: URL
        let existingBook: LocalBook
    }

    func epubCatalogRefreshContext(id: String, force: Bool) throws -> EPUBCatalogRefreshContext? {
        let books = try load()
        guard let book = books.first(where: { $0.id == id }), book.format == .epub else {
            return nil
        }
        if !force && (book.epubCatalogVersion ?? 0) >= EPUBPublicationParser.currentCatalogVersion {
            return nil
        }
        let contentsURL = directory(id).appendingPathComponent("contents", isDirectory: true)
        guard manager.fileExists(atPath: contentsURL.path) else {
            throw LocalBookImportError.invalid("书籍内容目录不存在，无法刷新目录。")
        }
        return EPUBCatalogRefreshContext(contentsURL: contentsURL, existingBook: book)
    }

    static func validateEPUBCatalogCandidate(
        existing: LocalBook,
        candidateNavigation: [LocalBook.Chapter],
        contentsURL: URL
    ) throws {
        if !existing.navigation.isEmpty && candidateNavigation.isEmpty {
            throw LocalBookImportError.invalid("重新解析出的目录为空，已保留原目录。")
        }
        var existingReadableDocs = Set<String>()
        var existingReadableFragmentPaths = Set<String>()
        for entry in existing.navigation {
            guard let target = try? LocalBookFiles.resource(entry.path, in: contentsURL),
                  FileManager.default.fileExists(atPath: target.path) else { continue }
            let doc = String(LocalBookFiles.documentPath(entry.path))
            existingReadableDocs.insert(doc)
            if entry.path.contains("#") {
                existingReadableFragmentPaths.insert(entry.path)
            }
        }
        guard !existingReadableDocs.isEmpty else { return }
        var candidateBook = existing
        candidateBook.navigation = candidateNavigation
        let candidateEntries = candidateBook.catalogEntries
        let candidateDocs = Set(candidateEntries.map { String(LocalBookFiles.documentPath($0.path)) })
        let missingDocs = existingReadableDocs.subtracting(candidateDocs)
        let candidateExactPaths = Set(candidateEntries.map(\.path))
        let missingAnchors = existingReadableFragmentPaths.subtracting(candidateExactPaths)
        let missingCount = missingDocs.count + missingAnchors.count
        guard missingCount == 0 else {
            throw LocalBookImportError.invalid("新目录缺少原有可读章节（\(missingCount) 处），已保留原目录。")
        }
    }

    func commitRefreshedEPUBCatalog(
        id: String,
        navigation: [LocalBook.Chapter],
        version: Int
    ) throws -> [LocalBook] {
        var latest = try load()
        guard let index = latest.firstIndex(where: { $0.id == id }), latest[index].format == .epub else {
            throw LocalBookImportError.invalid("书籍已不存在。")
        }
        latest[index].navigation = navigation
        latest[index].epubCatalogVersion = version
        try save(latest)
        return latest
    }
}

@MainActor
final class LocalBookLibrary: ObservableObject {
    var onReadingChange: (() -> Void)?
    @Published private(set) var books: [LocalBook] = [] {
        didSet { onReadingChange?() }
    }
    @Published private(set) var isImporting = false
    @Published var errorMessage: String?
    /// 第一次读本地书架完成前为 false，书架据此显示占位而不是空状态。
    @Published private(set) var hasLoadedOnce = false
    private let worker: LocalBookLibraryWorker
    private var activeImports = 0
    private var epubCatalogRefreshTasks: [String: Task<Bool, Error>] = [:]
    /// 书库目录：默认 Application Support/LocalBooks；测试注入临时目录。
    let rootURL: URL

    init(
        rootURL: URL = LocalBookFiles.root,
        progressWriter: @escaping @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) },
        indexWriter: @escaping @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    ) {
        self.rootURL = rootURL
        worker = LocalBookLibraryWorker(rootURL: rootURL, progressWriter: progressWriter, indexWriter: indexWriter)
    }

    func load() async {
        defer { hasLoadedOnce = true }
        do { books = try await worker.load() }
        catch { errorMessage = "本地书架读取失败：\(error.localizedDescription)" }
    }
    func importFile(
        _ url: URL,
        forBackupRestore: Bool = false,
        consumeTemporaryFile: Bool = false,
        fallbackTitle: String? = nil,
        onProgress: (@Sendable (LocalBookImportProgress) -> Void)? = nil
    ) async throws {
        activeImports += 1
        isImporting = true
        defer {
            activeImports -= 1
            if activeImports == 0 { isImporting = false }
        }
        if !consumeTemporaryFile, let onProgress {
            try await Self.waitForCloudOriginal(url, onProgress: onProgress)
        }
        books = try await worker.importFile(
            url,
            forBackupRestore: forBackupRestore,
            consumeTemporaryFile: consumeTemporaryFile,
            fallbackTitle: fallbackTitle,
            onProgress: onProgress
        )
    }

    private nonisolated static func waitForCloudOriginal(
        _ url: URL, onProgress: @Sendable (LocalBookImportProgress) -> Void
    ) async throws {
        let keys: Set<URLResourceKey> = [.ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
                                         .ubiquitousItemDownloadingErrorKey]
        guard var values = try? url.resourceValues(forKeys: keys),
              values.ubiquitousItemDownloadingStatus == .notDownloaded else { return }
        onProgress(.init(.downloading))
        try Task.checkCancellation()
        if values.ubiquitousItemIsDownloading != true {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
        }
        while values.ubiquitousItemDownloadingStatus == .notDownloaded {
            if let error = values.ubiquitousItemDownloadingError { throw error }
            try await Task.sleep(nanoseconds: 300_000_000)
            (url as NSURL).removeAllCachedResourceValues()
            values = try url.resourceValues(forKeys: keys)
        }
    }

    func lastReadBook() async throws -> LocalBook? { try await worker.lastReadBook() }
    func currentSnapshot() async throws -> [LocalBook] { try await worker.load() }
    func snapshotForBackup() async throws -> [LocalBook] { try await currentSnapshot() }

    func saveSharedProgress(expected: LocalBook, chapter: Int, progression: Double, resourcePath: String?,
                            textOffset: Int?, comicPageOffset: Double? = nil, permit: LANReadPermit,
                            eventTime: Date = Date(),
                            readingUpdateSource: LastActualReadingUpdateSource = .actualReading) async throws -> LocalBook {
        let result = try await worker.saveSharedProgress(
            expected: expected,
            chapter: chapter,
            progression: progression,
            resourcePath: resourcePath,
            textOffset: textOffset,
            comicPageOffset: comicPageOffset,
            permit: permit,
            eventTime: eventTime,
            readingUpdateSource: readingUpdateSource
        )
        guard let saved = result.books.first(where: { $0.id == expected.id }) else { throw LANReadingError.conflict }
        if result.didPersist {
            LastActualReadingStore.shared.record(
                bookID: saved.id,
                sourceID: "",
                mediaKind: comicPageOffset != nil ? "comic" : "text",
                isLocal: true,
                lastReadAt: eventTime,
                source: readingUpdateSource
            )
            books = result.books
        }
        return saved
    }
    func exportBackup(to directory: URL, premiumGate: PremiumGate? = nil) async throws -> URL {
        try await PremiumBackupAccess.requireExport(using: premiumGate)
        let books = try await snapshotForBackup()
        let root = rootURL
        let exported = try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try LocalBookArchive.export(books: books, root: root, to: directory)
        }.value
        do {
            try await PremiumBackupAccess.requireExport(using: premiumGate)
            return exported
        } catch {
            try? FileManager.default.removeItem(at: exported)
            throw error
        }
    }
    func completeArchiveRestore(id: String) async throws { books = try await worker.completeArchiveRestore(id: id) }
    func saveRestoredProgress(id: String, chapter: Int, progression: Double, resourcePath: String?, textOffset: Int?, comicPageOffset: Double?, savedAt: Date? = nil) async throws {
        books = try await worker.restoreArchiveProgress(id: id, chapter: chapter, progression: progression, resourcePath: resourcePath, textOffset: textOffset, comicPageOffset: comicPageOffset, savedAt: savedAt)
    }

    /// 供备份恢复使用：刷新书库清单并在读取失败时直接抛错（区分空书库与读失败）。
    @discardableResult
    func reloadForBackup() async throws -> [LocalBook] {
        let loaded = try await worker.load()
        books = loaded
        hasLoadedOnce = true
        return loaded
    }

    enum BackupOriginalRestoreOutcome: Equatable, Sendable {
        case imported(LocalBook)
        case alreadyExists(LocalBook)
        case hashMismatch
    }

    /// 选择性恢复本地书籍原件：仅导入原文件，不自动套用未选的进度、分组或自定义封面。
    /// 在调用 `importFile` 之前先校验文件 SHA-256 与预期书籍 ID 一致，避免写入错误文件或遗留待恢复记录。
    /// `fallbackTitle` 用于在临时随机文件名场景下保留可信的原始书名（尤其是无内嵌元数据的 TXT）。
    func importOriginalForBackupRestore(
        from originalURL: URL,
        expectedBookID: String,
        format: LocalBook.Format,
        fallbackTitle: String? = nil
    ) async throws -> BackupOriginalRestoreOutcome {
        let currentBooks = try await worker.load()
        if let existing = currentBooks.first(where: { $0.id == expectedBookID }),
           existing.pendingArchiveRestore != true {
            return .alreadyExists(existing)
        }
        let digest = try await Task.detached(priority: .userInitiated) {
            try ICloudBackupPackage.digest(originalURL, limit: Int64(LocalBook.maximumImportBytes))
        }.value
        guard digest.sha256 == LocalBook.contentDigest(expectedBookID) else {
            return .hashMismatch
        }
        // `worker.importFile` 已在后台 actor 上流式拷贝至书籍目录，`consumeTemporaryFile: false` 保留解包暂存文件供校验与清理。
        try await importFile(
            originalURL,
            forBackupRestore: true,
            consumeTemporaryFile: false,
            fallbackTitle: fallbackTitle
        )
        guard let imported = books.first(where: { $0.id == expectedBookID }) else {
            return .hashMismatch
        }
        try await completeArchiveRestore(id: imported.id)
        let finalBook = books.first(where: { $0.id == imported.id }) ?? imported
        return .imported(finalBook)
    }

    /// 仅更新已有本地书的书架元数据与自定义封面（不修改原文件、阅读进度或分组）。
    @discardableResult
    func applyRestoredShelfMetadata(
        id: String,
        title: String,
        author: String,
        tags: [String]?,
        introduction: String?,
        txtChapterPattern: String?,
        txtChapterTitleReplacement: String?,
        txtEncodingName: String? = nil,
        txtCatalogVersion: Int? = nil,
        fanjianMode: Int?,
        coverData: Data?
    ) async throws -> Bool {
        guard let current = books.first(where: { $0.id == id }) else { return false }
        let safeTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? current.title : title
        if safeTitle != current.title || coverData != nil {
            try await edit(id: id, title: safeTitle, coverData: coverData, removeCustomCover: false)
        }
        let refreshed = books.first(where: { $0.id == id }) ?? current
        let safeAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? refreshed.author : author
        let mergedTags = tags ?? refreshed.tags
        let mergedIntro = introduction ?? refreshed.introduction
        if safeAuthor != refreshed.author || mergedTags != refreshed.tags || mergedIntro != refreshed.introduction {
            try await updateInfo(id: id, author: safeAuthor, tags: mergedTags, introduction: mergedIntro)
        }
        if let fanjianMode {
            try await setFanjianMode(id: id, mode: fanjianMode)
        }
        if let spec = LocalBookLibraryWorker.txtRebuildSpec(
            current: refreshed,
            restoredPattern: txtChapterPattern,
            restoredReplacement: txtChapterTitleReplacement,
            restoredEncodingName: txtEncodingName,
            restoredCatalogVersion: txtCatalogVersion
        ) {
            try await rebuildTXTChapters(
                id: id,
                pattern: spec.pattern,
                replacement: spec.replacement,
                encodingName: spec.encodingName,
                allowUnmatchedFallback: spec.allowUnmatchedFallback,
                legacyCompatibility: spec.legacyCompatibility
            )
        }
        return true
    }

    private func publishRestoredBatch(_ batch: LocalBookLibraryWorker.RestoreBatch) -> (applied: Int, skipped: Int, missingBooks: Int) {
        if batch.changed || !hasLoadedOnce { books = batch.books }
        if !hasLoadedOnce { hasLoadedOnce = true }
        return (batch.applied, batch.skipped, batch.missingBooks)
    }

    func applyRestoredGroupsBatch(_ assignments: [BackupBookGroupAssignment]) async throws -> (applied: Int, skipped: Int, missingBooks: Int) {
        publishRestoredBatch(try await worker.applyRestoredGroupsBatch(assignments))
    }

    func applyRestoredProgressBatch(_ records: [BackupLocalProgressRecord]) async throws -> (applied: Int, skipped: Int, missingBooks: Int) {
        publishRestoredBatch(try await worker.applyRestoredProgressBatch(records))
    }

    @discardableResult
    func saveProgress(id: String, chapter: Int, progression: Double, resourcePath: String? = nil, textOffset: Int? = nil, comicPageOffset: Double? = nil, refreshShelf: Bool = false, eventTime: Date = Date(), readingUpdateSource: LastActualReadingUpdateSource = .actualReading) async -> Bool {
        do {
            let result = try await worker.updateProgress(
                id: id,
                chapter: chapter,
                progression: progression,
                resourcePath: resourcePath,
                textOffset: textOffset,
                comicPageOffset: comicPageOffset,
                eventTime: eventTime,
                readingUpdateSource: readingUpdateSource
            )
            guard result.didPersist else { return false }
            LastActualReadingStore.shared.record(
                bookID: id,
                sourceID: "",
                mediaKind: comicPageOffset != nil ? "comic" : "text",
                isLocal: true,
                lastReadAt: eventTime,
                source: readingUpdateSource
            )
            if refreshShelf { books = result.books } else { onReadingChange?() }
            return true
        }
        catch {
            errorMessage = "阅读进度保存失败：\(error.localizedDescription)"
            return false
        }
    }
    func updateIntroduction(id: String, text: String) async throws {
        books = try await worker.updateIntroduction(id: id, text: text)
    }
    func updateInfo(id: String, title: String? = nil, author: String, tags: [String]?, introduction: String?) async throws {
        books = try await worker.updateInfo(id: id, title: title, author: author, tags: tags, introduction: introduction)
    }
    func edit(id: String, title: String, coverData: Data?, removeCustomCover: Bool,
              matchedInfo: LocalBookMatchedInfo? = nil) async throws {
        books = try await worker.edit(id: id, title: title, coverData: coverData, removeCustomCover: removeCustomCover,
                                      matchedInfo: matchedInfo)
    }
    func move(id: String, toGroupID groupID: String?) async throws {
        books = try await worker.move(id: id, toGroupID: groupID)
    }
    func move(ids: Set<String>, toGroupID groupID: String?) async throws {
        books = try await worker.move(ids: ids, toGroupID: groupID)
    }
    func clearGroupID(_ groupID: String) async throws {
        books = try await worker.clearGroupID(groupID)
    }
    func setFanjianMode(id: String, mode: Int?) async throws {
        books = try await worker.setFanjianMode(id: id, mode: mode)
    }
    func detectTXTChapterRules(id: String, encodingName: String? = nil) async throws -> [LocalTXTChapterRuleEvaluation] {
        try await worker.detectTXTChapterRules(id: id, encodingName: encodingName)
    }
    func previewTXTChapterSummary(
        id: String,
        pattern: String,
        replacement: String = "",
        encodingName: String? = nil,
        allowUnmatchedFallback: Bool = false
    ) async throws -> LocalTXTChapterCatalog.PreviewSummary {
        try await worker.previewTXTChapterSummary(
            id: id,
            pattern: pattern,
            replacement: replacement,
            encodingName: encodingName,
            allowUnmatchedFallback: allowUnmatchedFallback
        )
    }
    func rebuildTXTChapters(
        id: String,
        pattern: String,
        replacement: String = "",
        encodingName: String? = nil,
        allowUnmatchedFallback: Bool = false,
        legacyCompatibility: Bool = false
    ) async throws {
        books = try await worker.rebuildTXTChapters(
            id: id,
            pattern: pattern,
            replacement: replacement,
            encodingName: encodingName,
            allowUnmatchedFallback: allowUnmatchedFallback,
            legacyCompatibility: legacyCompatibility
        )
    }

    /// Lazily upgrades legacy EPUB navigation metadata once per book when needed.
    /// Failures preserve the original index, chapters, progress, bookmarks, and notes.
    func refreshEPUBCatalogIfNeeded(id: String) async {
        _ = try? await performEPUBCatalogRefresh(id: id, force: false)
    }

    /// Manually re-parses an EPUB's navigation hierarchy without altering spine, fonts, or reading progress.
    @discardableResult
    func rebuildEPUBCatalog(id: String) async throws -> Bool {
        try await performEPUBCatalogRefresh(id: id, force: true)
    }

    private func performEPUBCatalogRefresh(id: String, force: Bool) async throws -> Bool {
        if let existingTask = epubCatalogRefreshTasks[id] {
            return try await existingTask.value
        }
        let worker = self.worker
        let task = Task<Bool, Error> {
            guard let context = try await worker.epubCatalogRefreshContext(id: id, force: force) else {
                return false
            }
            let navResult = try await Task.detached(priority: .utility) {
                try EPUBPublicationParser.parseNavigation(at: context.contentsURL)
            }.value
            try LocalBookLibraryWorker.validateEPUBCatalogCandidate(
                existing: context.existingBook,
                candidateNavigation: navResult.navigation,
                contentsURL: context.contentsURL
            )
            let updatedBooks = try await worker.commitRefreshedEPUBCatalog(
                id: id,
                navigation: navResult.navigation,
                version: EPUBPublicationParser.currentCatalogVersion
            )
            #if DEBUG
            let volumeCount = navResult.navigation.filter { !($0.volumeTitle?.isEmpty ?? true) }.count
            let entryCount = updatedBooks.first(where: { $0.id == id })?.catalogEntries.count ?? 0
            print("[EPUBCatalogRefresh] idPrefix=\(id.prefix(8)) nav=\(navResult.navigation.count) withVolume=\(volumeCount) entries=\(entryCount) force=\(force)")
            #endif
            self.books = updatedBooks
            return true
        }
        epubCatalogRefreshTasks[id] = task
        defer { epubCatalogRefreshTasks[id] = nil }
        return try await task.value
    }
    @discardableResult func remove(_ book: LocalBook) async -> Bool {
        do {
            books = try await worker.remove(id: book.id)
            LastActualReadingStore.shared.clearIfMatches(bookID: book.id, isLocal: true)
            return true
        }
        catch { errorMessage = "本地书籍删除失败：\(error.localizedDescription)"; return false }
    }
}
