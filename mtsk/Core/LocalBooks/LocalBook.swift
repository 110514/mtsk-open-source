import Foundation
import UniformTypeIdentifiers

struct LocalBook: Codable, Identifiable, Equatable, Sendable {
    static let maximumImportBytes = 1_024 * 1_024 * 1_024

    enum Format: String, Codable, Sendable {
        case pdf, epub, txt
        /// 图片型 MOBI / AZW3：只走漫画阅读器，没有正文排版路径。
        case mobi, azw3

        var isMOBIComic: Bool { self == .mobi || self == .azw3 }
    }

    /// 漫画书的目录名多一个前缀。1.1.7 及以前的版本把书库根目录下所有 64 位十六进制
    /// 目录当成无主目录删掉，裸哈希的漫画目录会连同原文件一起消失；带前缀的名字长度
    /// 不等于 64，旧版本的清扫碰不到它。
    static let comicIDPrefix = "comic-"

    /// id 里的内容哈希部分：漫画书去掉格式前缀，其余书原样返回。
    /// 备份还原要拿它跟重新算出来的 SHA-256 比对。
    static func contentDigest(_ id: String) -> String {
        id.hasPrefix(comicIDPrefix) ? String(id.dropFirst(comicIDPrefix.count)) : id
    }

    /// 书 id 是导入时的 SHA-256，漫画书多一个格式前缀。id 会被拼进路径，只认这两种形状。
    static func isValidID(_ id: String) -> Bool {
        let hash = contentDigest(id)
        guard hash.count == 64 else { return false }
        return hash.allSatisfy { "0123456789abcdef".contains($0) }
    }
    struct Chapter: Codable, Identifiable, Equatable, Sendable {
        struct TXTByteRange: Codable, Equatable, Sendable {
            let offset: UInt64
            let length: Int
        }

        let path: String
        let title: String
        var sourceUTF16Offset: Int? = nil
        var txtByteRange: TXTByteRange? = nil
        var volumeTitle: String? = nil
        var id: String { path }
    }
    let id: String
    var title: String
    var author: String
    let format: Format
    var chapters: [Chapter]
    var navigation: [Chapter]
    var txtChapterPattern: String? = nil
    var txtChapterTitleReplacement: String? = nil
    var txtEncodingName: String? = nil
    var txtCatalogVersion: Int? = nil
    var epubCatalogVersion: Int? = nil
    let coverPath: String?
    var customCoverPath: String? = nil
    var introduction: String? = nil
    /// 从其他书源匹配到的分类/标签，和本地文件自身的格式分开保存。
    var tags: [String]? = nil
    var effectiveCoverPath: String? { customCoverPath ?? coverPath }
    let importedAt: Date
    var chapterIndex: Int = 0
    var progression: Double = 0
    var lastReadAt: Date?
    var lastResourcePath: String?
    var textOffset: Int?
    /// Fraction of the current comic image above the viewport; absent in older libraries.
    var comicPageOffset: Double? = nil
    /// Written atomically with a newly imported backup record; cleared only after strict metadata/progress commits.
    var pendingArchiveRestore: Bool? = nil
    /// Custom bookshelf group ID; nil or missing in legacy libraries means the default shelf.
    var groupID: String? = nil
    /// 单书繁简转换：nil 跟随全局，0 保持原文，1 强制简体，2 强制繁体（与在线阅读器同一规则）。
    var fanjianMode: Int? = nil

    /// 全书进度（0…1）：所在章 + 章内进度，按总章数折算。
    ///
    /// 书架与阅读器页脚必须共用这一份算法，否则同一本书两处会显示不同的百分比。
    /// 此前书架只拿 `progression`（章内比例）当全书百分比，于是读到后面章节的书
    /// 仍显示小块百分比、停在第一章首页时恒为 0%。TXT 书尤其明显：整本被切成大量
    /// 短章，章内 `progression` 始终很小。
    ///
    /// - Parameters:
    ///   - chapterCount: 总章数；未知或不大于 0 时退化为章内进度。
    ///   - chapterProgression: 章内进度 0…1；0…1 之外的值会被夹紧。
    ///   - chapter: 所在章序号；nil 表示用书上已存的 `chapterIndex`。
    func wholeBookProgress(chapterCount: Int, chapterProgression: Double, chapter: Int? = nil) -> Double {
        let progress = Self.clampUnit(chapterProgression)
        guard chapterCount > 0 else { return progress }
        let index = min(max(chapter ?? chapterIndex, 0), chapterCount - 1)
        return min(max((Double(index) + progress) / Double(chapterCount), 0), 1)
    }

    /// 已存进度折算成的全书进度；页数类（PDF）没有章内比例，按页码算。
    var storedWholeBookProgress: Double {
        if format == .pdf {
            let pages = max(chapters.count, 0)
            guard pages > 1 else { return 0 }
            return min(max(Double(chapterIndex) / Double(pages - 1), 0), 1)
        }
        return wholeBookProgress(chapterCount: chapters.count, chapterProgression: progression)
    }

    static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    var catalogEntries: [Chapter] {
        guard !navigation.isEmpty else { return chapters }
        guard format == .epub else { return navigation }

        // Publisher TOCs can omit linear pages. Keep their links and anchors,
        // inserting only the unlisted pages in the gaps of the reading order.
        let listed = Set(navigation.map { LocalBookFiles.documentPath($0.path) })
        let missing = chapters.enumerated().filter { !listed.contains(LocalBookFiles.documentPath($0.element.path)) }
        guard !missing.isEmpty else { return navigation }

        let readingIndices = Dictionary(chapters.enumerated().map {
            (LocalBookFiles.documentPath($0.element.path), $0.offset)
        }, uniquingKeysWith: { first, _ in first })
        var entries: [Chapter] = []
        entries.reserveCapacity(navigation.count + missing.count)
        var nextMissing = 0
        for link in navigation {
            if let index = readingIndices[LocalBookFiles.documentPath(link.path)] {
                let bridgedVolume: String? = {
                    guard let current = link.volumeTitle, !current.isEmpty,
                          entries.last?.volumeTitle == current else { return nil }
                    return current
                }()
                while nextMissing < missing.count, missing[nextMissing].offset < index {
                    var item = missing[nextMissing].element
                    if item.volumeTitle == nil, let bridgedVolume {
                        item.volumeTitle = bridgedVolume
                    }
                    entries.append(item)
                    nextMissing += 1
                }
            }
            entries.append(link)
        }
        entries.append(contentsOf: missing.dropFirst(nextMissing).map(\.element))
        return entries
    }

    func matchesShelf(_ selection: BookshelfShelfSelection, validGroupIDs: Set<String>?) -> Bool {
        let resolvedGroupID = BookshelfCustomGroups.resolvedGroupID(groupID, validGroupIDs: validGroupIDs)
        switch selection {
        case .primary:
            return resolvedGroupID == nil
        case .custom(let id):
            return resolvedGroupID == id
        }
    }

    static let epubType = UTType(importedAs: "org.idpf.epub-container", conformingTo: .data)
    /// MOBI / AZW3 没有系统类型，靠 Info.plist 的 `UTImportedTypeDeclarations` 声明。
    static let mobiType = UTType(importedAs: "com.amazon.mobi-ebook", conformingTo: .data)
    static let azw3Type = UTType(importedAs: "com.amazon.azw3-ebook", conformingTo: .data)
    static var importTypes: [UTType] { [.pdf, epubType, mobiType, azw3Type, .plainText, .json] }

    /// 图片型 MOBI / AZW3：整本只有一个图片章节，没有正文可读。
    var isMOBIComic: Bool { format.isMOBIComic }

    var originalEPUBPreferenceKey: String { "local.epub.original.\(id)" }
    var pdfDisplayModePreferenceKey: String { "local.pdf.displayMode.\(id)" }
}

enum LocalBookImportError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let message): return message }
    }
}

/// Navigation documents can point to notes outside the linear reading spine.
/// Opening those resources must not relocate the saved chapter to chapter zero.
enum LocalBookNavigationTarget: Equatable {
    case chapter(Int)
    case resource

    static func resolve(_ path: String, book: LocalBook, root: URL) throws -> Self {
        if book.format == .txt, let index = book.chapters.firstIndex(where: { $0.path == path }),
           book.chapters[index].txtByteRange != nil {
            let storage = try LocalBookFiles.txtChapterStorage(for: path, in: root)
            guard FileManager.default.fileExists(atPath: storage.path) else {
                throw LocalBookImportError.invalid("书籍中的目标页面不存在。")
            }
            return .chapter(index)
        }
        let target = try LocalBookFiles.resource(path, in: root)
        guard FileManager.default.fileExists(atPath: target.path) else {
            throw LocalBookImportError.invalid("书籍中的目标页面不存在。")
        }
        let document = LocalBookFiles.documentPath(path)
        if let index = book.chapters.firstIndex(where: { LocalBookFiles.documentPath($0.path) == document }) {
            return .chapter(index)
        }

        // Older saved links can spell the same file differently. The target is
        // already validated, so comparing path spellings requires no extra I/O.
        let targetPath = target.standardizedFileURL.path
        if let index = book.chapters.firstIndex(where: {
            (try? LocalBookFiles.relativeURL($0.path, in: root).standardizedFileURL.path) == targetPath
        }) {
            return .chapter(index)
        }
        return .resource
    }
}

struct LocalEPUBResumePosition {
    let chapter: Int
    let path: String?
    let progression: Double
    let textOffset: Int?

    init(book: LocalBook, root: URL) {
        let fallback = min(max(0, book.chapterIndex), max(0, book.chapters.count - 1))
        progression = book.progression.isFinite ? min(max(0, book.progression), 1) : 0
        if let saved = book.lastResourcePath, book.chapters.indices.contains(fallback),
           saved == book.chapters[fallback].path {
            chapter = fallback
            path = saved
        } else if let saved = book.lastResourcePath,
                  case .chapter(let index) = try? LocalBookNavigationTarget.resolve(saved, book: book, root: root) {
            chapter = index
            path = saved
        } else {
            chapter = fallback
            path = book.chapters.indices.contains(fallback) ? book.chapters[fallback].path : nil
        }
        textOffset = chapter == book.chapterIndex ? book.textOffset : nil
    }
}

/// Paths in the catalogue are relative to a publication directory, never to a
/// transient iCloud provider URL or an absolute app-container UUID.
enum LocalBookFiles {
    static let txtChapterStorageName = "chapters.bin"
    private static let storedPathAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "%#?"))
    private static let storedFragmentAllowed = CharacterSet.urlFragmentAllowed.subtracting(CharacterSet(charactersIn: "%#"))
    private static let externalSchemeRegex = try? NSRegularExpression(pattern: #"^[a-zA-Z][a-zA-Z0-9+.-]*:"#)

    struct ResolvedResource {
        /// Canonical percent-encoded relative path inside `root` (with optional `#fragment`),
        /// safe to pass directly to `LocalBookFiles.resource(_:in:)`.
        let storedPath: String
        /// Unencoded filesystem-relative path inside `root` (without `#fragment`).
        let relativePath: String
        let fragment: String?
        let url: URL
    }

    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocalBooks", isDirectory: true)
    }
    static func directory(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    static func txtChapterStorage(for path: String, in root: URL) throws -> URL {
        _ = try resource(path, in: root)
        let prefix = path.lastIndex(of: "/").map { String(path[...$0]) } ?? ""
        return try resource(prefix + txtChapterStorageName, in: root)
    }

    static func documentPath(_ path: String) -> Substring { path.prefix { $0 != "#" } }

    static func encodeRelativePath(_ relativePath: String) -> String {
        relativePath.addingPercentEncoding(withAllowedCharacters: storedPathAllowed) ?? relativePath
    }

    private static func encodeFragment(_ rawFragment: String) -> String {
        let decoded = rawFragment.removingPercentEncoding ?? rawFragment
        return decoded.addingPercentEncoding(withAllowedCharacters: storedFragmentAllowed) ?? rawFragment
    }

    /// Resolves a local relative href (tolerating `\`, unescaped spaces, literal `%`, double-encoding,
    /// and optional case-insensitive lookup) within `root`.
    /// - Throws `LocalBookImportError.invalid` if the href escapes `root`.
    /// - Returns `nil` for external URIs, empty hrefs, or missing regular files.
    static func resolveHref(
        _ href: String,
        relativeTo baseDirectory: URL,
        documentFile: URL? = nil,
        in root: URL,
        caseInsensitiveLookup: ((String) -> String?)? = nil
    ) throws -> ResolvedResource? {
        let cleaned = href
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        let hashIndex = cleaned.firstIndex(of: "#")
        let beforeHash = hashIndex.map { String(cleaned[..<$0]) } ?? cleaned
        let rawFragment = hashIndex.flatMap { idx -> String? in
            let rest = String(cleaned[cleaned.index(after: idx)...])
            return rest.isEmpty ? nil : rest
        }
        let decodedFragment = rawFragment.map { $0.removingPercentEncoding ?? $0 }
        let fragmentSuffix = rawFragment.map { "#" + encodeFragment($0) } ?? ""

        let normalizedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = normalizedRoot.path + "/"
        func makeResolved(relative: String, url: URL) -> ResolvedResource {
            ResolvedResource(
                storedPath: encodeRelativePath(relative) + fragmentSuffix,
                relativePath: relative,
                fragment: decodedFragment,
                url: url
            )
        }

        if beforeHash.isEmpty {
            guard let documentFile, rawFragment != nil else { return nil }
            let resolvedDoc = documentFile.standardizedFileURL.resolvingSymlinksInPath()
            guard resolvedDoc.path.hasPrefix(rootPrefix),
                  (try? resolvedDoc.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                return nil
            }
            let relative = String(resolvedDoc.path.dropFirst(rootPrefix.count))
            return relative.isEmpty ? nil : makeResolved(relative: relative, url: resolvedDoc)
        }

        if let regex = externalSchemeRegex,
           regex.firstMatch(in: beforeHash, options: [], range: NSRange(beforeHash.startIndex..., in: beforeHash)) != nil {
            return nil
        }

        let queryIndex = beforeHash.firstIndex(of: "?")
        let rawPath = queryIndex.map { String(beforeHash[..<$0]) } ?? beforeHash
        guard !rawPath.isEmpty else { return nil }
        guard !rawPath.hasPrefix("/") else {
            throw LocalBookImportError.invalid("书籍资源超出本书目录。")
        }

        var candidates: [String] = []
        let onceDecoded = rawPath.removingPercentEncoding
        for value in [onceDecoded, rawPath, onceDecoded?.removingPercentEncoding] {
            if let value, !value.isEmpty, !candidates.contains(value) { candidates.append(value) }
        }

        let baseDir = baseDirectory.standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent("", isDirectory: true)
        var inRootRelativeCandidates: [String] = []

        for candidate in candidates {
            guard !candidate.hasPrefix("/") else {
                throw LocalBookImportError.invalid("书籍资源超出本书目录。")
            }
            let resolvedURL = URL(fileURLWithPath: candidate, relativeTo: baseDir)
                .standardizedFileURL
                .resolvingSymlinksInPath()
            guard resolvedURL.path.hasPrefix(rootPrefix) else {
                throw LocalBookImportError.invalid("书籍资源超出本书目录。")
            }
            let relative = String(resolvedURL.path.dropFirst(rootPrefix.count))
            guard !relative.isEmpty else { continue }
            if (try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                return makeResolved(relative: relative, url: resolvedURL)
            }
            inRootRelativeCandidates.append(relative)
        }

        if let caseInsensitiveLookup {
            for relative in inRootRelativeCandidates {
                if let actualRelative = caseInsensitiveLookup(relative.lowercased()) {
                    let validated = try resource(normalizedRoot.appendingPathComponent(actualRelative), in: normalizedRoot)
                    return makeResolved(relative: actualRelative, url: validated)
                }
            }
        }
        return nil
    }

    /// Resolves a stored spelling for comparisons. Use resource(_:in:) before reading a file.
    static func relativeURL(_ path: String, in root: URL) throws -> URL {
        guard !path.hasPrefix("/"), !path.contains("\\"),
              let escaped = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.union(CharacterSet(charactersIn: "#%?"))),
              let url = URL(string: escaped, relativeTo: root.appendingPathComponent("", isDirectory: true))?.absoluteURL,
              url.isFileURL else { throw LocalBookImportError.invalid("书籍资源路径无效。") }
        return url
    }

    static func resource(_ path: String, in root: URL) throws -> URL {
        try resource(relativeURL(path, in: root), in: root)
    }

    static func resource(_ url: URL, in root: URL) throws -> URL {
        guard url.isFileURL else { throw LocalBookImportError.invalid("书籍资源路径无效。") }
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path
        guard resolved.path.hasPrefix(base + "/") else {
            throw LocalBookImportError.invalid("书籍资源超出本书目录。")
        }
        return url
    }
}
