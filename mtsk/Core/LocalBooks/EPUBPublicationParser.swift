import Foundation
import CryptoKit
import SwiftSoup

/// Small XML tree for OPF/container/NCX/encryption. External entities are never resolved.
private final class PublicationXML: NSObject, XMLParserDelegate {
    final class Node {
        let name: String
        let attributes: [String: String]
        var text = ""
        var children: [Node] = []
        init(_ name: String, _ attributes: [String: String] = [:]) {
            self.name = name.components(separatedBy: ":").last ?? name
            self.attributes = attributes
        }
        func attribute(localName: String) -> String? {
            if let direct = attributes[localName] { return direct }
            let target = localName.lowercased()
            return attributes.first { ($0.key.components(separatedBy: ":").last ?? $0.key).lowercased() == target }?.value
        }
        func descendants(_ name: String) -> [Node] {
            children.flatMap { ($0.name == name ? [$0] : []) + $0.descendants(name) }
        }
    }

    private static let maximumXMLBytes = 8 * 1024 * 1024
    private static let maximumNodeCount = 50_000
    private static let maximumDepth = 64
    private static let xmlEncodingRegex = try? NSRegularExpression(
        pattern: #"(<\?xml\s+[^>]*?\bencoding\s*=\s*["'])[^"']+(["'])"#,
        options: [.caseInsensitive]
    )
    private static let bareAmpersandRegex = try? NSRegularExpression(
        pattern: #"&(?!([a-zA-Z][a-zA-Z0-9._-]{0,31}|#[0-9]{1,7}|#x[0-9a-fA-F]{1,6});)"#
    )

    let root = Node("root")
    private var stack: [Node] = []
    private var count = 0
    private var rejected = false

    static func read(_ url: URL) throws -> Node {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= maximumXMLBytes else { throw LocalBookImportError.invalid("EPUB 目录文件过大。") }
        let data = try Data(contentsOf: url)
        let strict = parse(data)
        if let node = strict.node { return node }
        if strict.rejected { throw LocalBookImportError.invalid("EPUB 目录 XML 损坏。") }

        // Compatibility fallback: transcode legacy encodings (e.g. GB18030/Big5/UTF-16) and escape bare `&`.
        guard let decoded = LocalTextEncodingDecoder.decodeHTML(data) else {
            throw LocalBookImportError.invalid("EPUB 目录 XML 损坏。")
        }
        let repaired = sanitizeXML(decoded)
        let fallback = parse(Data(repaired.utf8))
        guard let node = fallback.node else {
            throw LocalBookImportError.invalid("EPUB 目录 XML 损坏。")
        }
        return node
    }

    private static func parse(_ data: Data) -> (node: Node?, rejected: Bool) {
        let delegate = PublicationXML()
        delegate.stack = [delegate.root]
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        return parser.parse() && !delegate.rejected ? (delegate.root, false) : (nil, delegate.rejected)
    }

    private static func sanitizeXML(_ text: String) -> String {
        var result = text
        if result.hasPrefix("\u{FEFF}") { result.removeFirst() }
        result = String(result.drop(while: { $0.isWhitespace }))
        if let regex = xmlEncodingRegex {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "$1UTF-8$2")
        }
        if let regex = bareAmpersandRegex {
            result = escapeBareAmpersandsOutsideCDATA(result, using: regex)
        }
        return result
    }

    private static func escapeBareAmpersandsOutsideCDATA(_ text: String, using regex: NSRegularExpression) -> String {
        func escape(_ slice: Substring) -> String {
            let chunk = String(slice)
            return regex.stringByReplacingMatches(in: chunk, options: [], range: NSRange(chunk.startIndex..., in: chunk), withTemplate: "&amp;")
        }
        guard text.contains("<![CDATA[") else { return escape(text[...]) }
        var output = ""
        var cursor = text.startIndex
        while let cdataStart = text.range(of: "<![CDATA[", range: cursor..<text.endIndex) {
            if cursor < cdataStart.lowerBound { output += escape(text[cursor..<cdataStart.lowerBound]) }
            guard let cdataEnd = text.range(of: "]]>", range: cdataStart.upperBound..<text.endIndex) else {
                return output + text[cdataStart.lowerBound...]
            }
            output += text[cdataStart.lowerBound..<cdataEnd.upperBound]
            cursor = cdataEnd.upperBound
        }
        return cursor < text.endIndex ? output + escape(text[cursor...]) : output
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        count += 1
        guard count <= Self.maximumNodeCount, stack.count < Self.maximumDepth else { rejected = true; parser.abortParsing(); return }
        let node = Node(elementName, attributeDict)
        stack.last?.children.append(node)
        stack.append(node)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) { if stack.count > 1 { stack.removeLast() } }
}

enum EPUBPublicationParser {
    static let currentCatalogVersion = 2

    struct Result {
        let title: String
        let author: String
        let chapters: [LocalBook.Chapter]
        let navigation: [LocalBook.Chapter]
        let cover: String?
        let introduction: String?
        let tags: [String]?
    }

    struct NavigationResult: Equatable, Sendable {
        let navigation: [LocalBook.Chapter]
        let titlesByRelativePath: [String: String]
        let titlesByLowercasedPath: [String: String]
    }

    enum PageLayout: Equatable, Sendable {
        case reflowable
        case fixed
    }

    struct SpineLayout: Sendable {
        static let unknown = SpineLayout(pages: [:], isEntirelyFixed: false)
        let pages: [String: PageLayout]
        let isEntirelyFixed: Bool

        var containsFixedPage: Bool { pages.values.contains(.fixed) }

        subscript(document: URL) -> PageLayout? {
            pages[document.standardizedFileURL.resolvingSymlinksInPath().path]
        }
    }

    /// Lazy case-insensitive index of non-symlink regular files inside an extracted EPUB root.
    private final class FileIndex {
        private static let maximumIndexedFiles = 50_000
        let root: URL
        let rootPrefix: String
        private var lowercasedMap: [String: String]?

        init(root: URL) {
            self.root = root.standardizedFileURL.resolvingSymlinksInPath()
            self.rootPrefix = self.root.path + "/"
        }

        func lookup(lowercasedRelativePath key: String) -> String? {
            if lowercasedMap == nil {
                var map: [String: String] = [:]
                let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
                if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) {
                    var seen = 0
                    while let item = enumerator.nextObject() as? URL {
                        seen += 1
                        guard seen <= Self.maximumIndexedFiles else { break }
                        guard let values = try? item.resourceValues(forKeys: Set(keys)),
                              values.isSymbolicLink != true,
                              values.isRegularFile == true else { continue }
                        let resolved = item.standardizedFileURL.resolvingSymlinksInPath().path
                        guard resolved.hasPrefix(rootPrefix) else { continue }
                        let relative = String(resolved.dropFirst(rootPrefix.count))
                        let lowered = relative.lowercased()
                        if map[lowered] == nil { map[lowered] = relative }
                    }
                }
                lowercasedMap = map
            }
            return lowercasedMap?[key]
        }
    }

    private static let allowedFontExtensions: Set<String> = ["ttf", "otf", "ttc", "woff", "woff2"]
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "bmp", "svg", "heic", "avif"]
    private static let htmlExtensions: Set<String> = ["xhtml", "html", "htm", "svg"]
    private static let xmlChapterExtensions: Set<String> = ["xhtml", "html", "htm", "svg", "xml"]
    private static let readableMediaTypes: Set<String> = ["application/xhtml+xml", "text/html", "image/svg+xml"]
    private static let xmlMediaTypes: Set<String> = ["application/xml", "text/xml"]
    private static let htmlTagRegex = try? NSRegularExpression(pattern: #"</?[a-zA-Z][a-zA-Z0-9]*(?:\s[^>]*)?/?>"#)
    private static let blockBreakSelector = "br,p,div,li,h1,h2,h3,h4,h5,h6,blockquote,pre,tr"

    /// EPUB standard font obfuscation is a packaging transform, not DRM. Restore
    /// only fonts using the publication identifier; actual encrypted resources fail.
    private static func restoreEmbeddedFonts(at root: URL, package: PublicationXML.Node, fileIndex: FileIndex) throws {
        guard let encryptionRes = try resolveResource("META-INF/encryption.xml", relativeTo: root, fileIndex: fileIndex) else {
            return
        }
        let encryption = try PublicationXML.read(encryptionRes.url)
        let identifiers = package.descendants("identifier")
        let uniqueID = package.descendants("package").first?.attributes["unique-identifier"]
        let primaryID = uniqueID.flatMap { id in identifiers.first { $0.attributes["id"] == id } }
        let idpfText = primaryID?.text.nonEmptyTrimmed ?? identifiers.lazy.compactMap(\.text.nonEmptyTrimmed).first ?? ""
        let compactIDPF = idpfText.filter { ![" ", "\t", "\r", "\n"].contains($0) }
        var seenFonts = Set<String>()

        for encrypted in encryption.descendants("EncryptedData") {
            guard let algorithm = encrypted.descendants("EncryptionMethod").first?.attributes["Algorithm"],
                  let uri = encrypted.descendants("CipherReference").first?.attributes["URI"] else {
                throw LocalBookImportError.invalid("EPUB 加密信息不完整。")
            }
            let key: [UInt8]
            let count: Int
            switch algorithm {
            case "http://www.idpf.org/2008/embedding":
                guard !compactIDPF.isEmpty else { throw LocalBookImportError.invalid("EPUB 字体缺少书籍标识符。") }
                key = Array(Insecure.SHA1.hash(data: Data(compactIDPF.utf8)))
                count = 1040
            case "http://ns.adobe.com/pdf/enc#RC":
                guard let uuidBytes = resolveAdobeFontKey(primary: primaryID, all: identifiers) else {
                    throw LocalBookImportError.invalid("EPUB 字体标识符无效。")
                }
                key = uuidBytes
                count = 1024
            default:
                throw LocalBookImportError.invalid("此 EPUB 含加密资源，暂不支持 DRM 书籍。")
            }
            guard let font = try resolveResource(uri, relativeTo: root, fileIndex: fileIndex) else {
                continue
            }
            guard allowedFontExtensions.contains(font.url.pathExtension.lowercased()) else {
                throw LocalBookImportError.invalid("EPUB 将非字体资源标记为混淆字体。")
            }
            guard seenFonts.insert(font.url.standardizedFileURL.path).inserted else {
                continue
            }
            var bytes = try Data(contentsOf: font.url)
            for i in 0..<min(count, bytes.count) { bytes[i] ^= key[i % key.count] }
            try bytes.write(to: font.url, options: .atomic)
        }
    }

    private static func resolveAdobeFontKey(primary: PublicationXML.Node?, all: [PublicationXML.Node]) -> [UInt8]? {
        if let primary, let key = extractUUIDBytes(from: primary.text) {
            return key
        }
        for node in all where node.attribute(localName: "scheme")?.lowercased() == "uuid" {
            if let key = extractUUIDBytes(from: node.text) { return key }
        }
        for node in all {
            if let key = extractUUIDBytes(from: node.text) { return key }
        }
        return nil
    }

    private static func extractUUIDBytes(from raw: String) -> [UInt8]? {
        var stripped = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped.lowercased().hasPrefix("urn:uuid:") {
            stripped = String(stripped.dropFirst("urn:uuid:".count))
        }
        stripped = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        let uuid: UUID?
        if let direct = UUID(uuidString: stripped) {
            uuid = direct
        } else if stripped.count == 32, stripped.allSatisfy({ $0.isHexDigit }) {
            let chars = Array(stripped)
            let formatted = "\(String(chars[0..<8]))-\(String(chars[8..<12]))-\(String(chars[12..<16]))-\(String(chars[16..<20]))-\(String(chars[20..<32]))"
            uuid = UUID(uuidString: formatted)
        } else {
            uuid = nil
        }
        guard let uuid else { return nil }
        var bytes = uuid.uuid
        return withUnsafeBytes(of: &bytes) { Array($0) }
    }

    /// Read-only navigation extraction used by both fresh imports and legacy book refreshes.
    /// Never runs `restoreEmbeddedFonts` or writes back to the publication directory.
    static func parseNavigation(at root: URL) throws -> NavigationResult {
        let fileIndex = FileIndex(root: root)
        let packageURL = try packageDocument(in: root, fileIndex: fileIndex)
        let opf = try PublicationXML.read(packageURL)
        let base = packageURL.deletingLastPathComponent()
        let items = opf.descendants("item")
        var manifest: [String: PublicationXML.Node] = [:]
        for item in items { if let id = item.attributes["id"] { manifest[id] = item } }
        guard let spine = opf.descendants("spine").first else { throw LocalBookImportError.invalid("EPUB 缺少阅读顺序。") }
        return try extractNavigation(opf: opf, manifest: manifest, spine: spine, items: items, base: base, fileIndex: fileIndex)
    }

    static func parse(at root: URL, fallbackTitle: String) throws -> Result {
        let fileIndex = FileIndex(root: root)
        try validateMimetypeIfPresent(in: root, fileIndex: fileIndex)
        let packageURL = try packageDocument(in: root, fileIndex: fileIndex)
        let opf = try PublicationXML.read(packageURL)
        try restoreEmbeddedFonts(at: root, package: opf, fileIndex: fileIndex)
        let base = packageURL.deletingLastPathComponent()
        let items = opf.descendants("item")
        var manifest: [String: PublicationXML.Node] = [:]
        for item in items { if let id = item.attributes["id"] { manifest[id] = item } }
        guard let spine = opf.descendants("spine").first else { throw LocalBookImportError.invalid("EPUB 缺少阅读顺序。") }

        let navResult = try extractNavigation(opf: opf, manifest: manifest, spine: spine, items: items, base: base, fileIndex: fileIndex)
        let navigation = navResult.navigation
        let titles = navResult.titlesByRelativePath
        let titlesLower = navResult.titlesByLowercasedPath







        let itemRefs = spine.children.filter { $0.name == "itemref" }
        func extractChapters(from refs: [PublicationXML.Node]) throws -> [LocalBook.Chapter] {
            var list: [LocalBook.Chapter] = []
            var seenChapters = Set<String>()
            for ref in refs {
                guard let id = ref.attributes["idref"],
                      let item = manifest[id],
                      let href = item.attributes["href"] else {
                    continue
                }
                let mediaType = normalizedMediaType(item.attributes["media-type"])
                let ext = fileExtension(for: href)
                let isReadable = readableMediaTypes.contains(mediaType)
                    || (xmlMediaTypes.contains(mediaType) && xmlChapterExtensions.contains(ext))
                    || (mediaType.isEmpty && htmlExtensions.contains(ext))
                guard isReadable else { continue }
                guard let resource = try resolveResource(href, relativeTo: base, fileIndex: fileIndex) else {
                    continue
                }
                guard seenChapters.insert(resource.storedPath).inserted else { continue }
                let title = titles[resource.relativePath]
                    ?? titlesLower[resource.relativePath.lowercased()]
                    ?? "第 \(list.count + 1) 节"
                list.append(.init(path: resource.storedPath, title: title))
            }
            return list
        }

        var chapters = try extractChapters(from: itemRefs.filter { $0.attributes["linear"] != "no" })
        if chapters.isEmpty {
            chapters = try extractChapters(from: itemRefs)
        }
        guard !chapters.isEmpty else { throw LocalBookImportError.invalid("EPUB 没有可阅读章节。") }

        let cover = try resolveCover(items: items, manifest: manifest, opf: opf, base: base, root: root, fileIndex: fileIndex)
        let title = opf.descendants("title").lazy
            .compactMap(\.text.nonEmptySingleLine).first ?? fallbackTitle
        var seenAuthors = Set<String>()
        let authors = opf.descendants("creator").compactMap { node -> String? in
            guard let name = node.text.nonEmptySingleLine, seenAuthors.insert(name).inserted else { return nil }
            return name
        }
        let introduction = extractIntroduction(from: opf)
        let subjectText = opf.descendants("subject").map(\.text).joined(separator: ",")
        let parsedTags = LocalBookMatchedInfo.parseTags(subjectText, splittingWhitespace: false)
        return Result(
            title: title,
            author: authors.joined(separator: "、"),
            chapters: chapters,
            navigation: navigation,
            cover: cover,
            introduction: introduction,
            tags: parsedTags.isEmpty ? nil : parsedTags
        )
    }

    /// Reads the installed package without running the import-time font transform.
    static func spineLayout(in root: URL) throws -> SpineLayout {
        let fileIndex = FileIndex(root: root)
        let packageURL = try packageDocument(in: root, fileIndex: fileIndex)
        let opf = try PublicationXML.read(packageURL)
        let metadata = opf.descendants("metadata").first?.children ?? []
        let globalLayout = metadata.first {
            $0.name == "meta" && $0.attributes["property"] == "rendition:layout" && $0.attributes["refines"] == nil
        }?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultLayout: PageLayout?
        switch globalLayout {
        case nil, "reflowable": defaultLayout = .reflowable
        case "pre-paginated": defaultLayout = .fixed
        default: defaultLayout = nil
        }
        let spine = opf.descendants("spine").first?.children.filter { $0.name == "itemref" } ?? []
        let linear = spine.filter { $0.attributes["linear"] != "no" }
        let readingOrder = linear.isEmpty ? spine : linear
        var manifest: [String: String] = [:]
        for item in opf.descendants("item") {
            if let id = item.attributes["id"], let href = item.attributes["href"] { manifest[id] = href }
        }
        let base = packageURL.deletingLastPathComponent()
        var pages: [String: PageLayout] = [:]
        var fixedIDs = Set<String>()
        for ref in spine {
            guard let id = ref.attributes["idref"], let href = manifest[id],
                  let resource = try? resolveResource(href, relativeTo: base, fileIndex: fileIndex) else { continue }
            let properties = (ref.attributes["properties"] ?? "").split(whereSeparator: \.isWhitespace)
            let layout: PageLayout?
            if properties.contains("rendition:layout-pre-paginated") { layout = .fixed }
            else if properties.contains("rendition:layout-reflowable") { layout = .reflowable }
            else { layout = defaultLayout }
            pages[resource.url.standardizedFileURL.resolvingSymlinksInPath().path] = layout
            if layout == .fixed { fixedIDs.insert(id) }
        }
        let isEntirelyFixed = !readingOrder.isEmpty && readingOrder.allSatisfy { ref in
            ref.attributes["idref"].map { fixedIDs.contains($0) } ?? false
        }
        return SpineLayout(pages: pages, isEntirelyFixed: isEntirelyFixed)
    }

    // MARK: - Container & Mimetype

    private static func validateMimetypeIfPresent(in root: URL, fileIndex: FileIndex) throws {
        guard let mimeRes = try resolveResource("mimetype", relativeTo: root, fileIndex: fileIndex) else {
            return
        }
        guard let data = try? Data(contentsOf: mimeRes.url),
              let raw = String(data: data, encoding: .utf8) ?? LocalTextEncodingDecoder.decodeHTML(data) else {
            return
        }
        let cleaned = raw
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard cleaned.isEmpty || cleaned == "application/epub+zip" else {
            throw LocalBookImportError.invalid("此文件不是有效的 EPUB。")
        }
    }

    private static func packageDocument(in root: URL, fileIndex: FileIndex) throws -> URL {
        if let containerRes = try resolveResource("META-INF/container.xml", relativeTo: root, fileIndex: fileIndex) {
            let container = try PublicationXML.read(containerRes.url)
            let rootfiles = container.descendants("rootfile").filter {
                ($0.attributes["full-path"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            }
            let preferred = rootfiles.first {
                normalizedMediaType($0.attributes["media-type"]) == "application/oebps-package+xml"
            } ?? rootfiles.first
            guard let packagePath = preferred?.attributes["full-path"] else {
                throw LocalBookImportError.invalid("EPUB 缺少 OPF 文件。")
            }
            guard let opfRes = try resolveResource(packagePath, relativeTo: root, fileIndex: fileIndex) else {
                throw LocalBookImportError.invalid("EPUB 缺少 OPF 文件。")
            }
            return opfRes.url
        }

        // Fallback when META-INF/container.xml is missing: scan root and 1st-level subdirectories for a `.opf` file.
        let fm = FileManager.default
        let topEntries = (try? fm.contentsOfDirectory(at: fileIndex.root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? []
        var candidates: [URL] = []
        for entry in topEntries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isSymbolicLink != true else { continue }
            if entry.pathExtension.lowercased() == "opf" {
                candidates.append(entry)
            } else if values?.isDirectory == true {
                let children = (try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? []
                for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                where child.pathExtension.lowercased() == "opf" && (try? child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true {
                    candidates.append(child)
                }
            }
        }
        guard let opfURL = candidates.first else {
            throw LocalBookImportError.invalid("此文件不是有效的 EPUB。")
        }
        return try LocalBookFiles.resource(opfURL, in: root)
    }

    // MARK: - Cover & Metadata

    private static func resolveCover(
        items: [PublicationXML.Node],
        manifest: [String: PublicationXML.Node],
        opf: PublicationXML.Node,
        base: URL,
        root: URL,
        fileIndex: FileIndex
    ) throws -> String? {
        func validImagePath(href: String, relativeTo dir: URL, mediaType: String? = nil) throws -> String? {
            guard let res = try resolveResource(href, relativeTo: dir, fileIndex: fileIndex) else { return nil }
            let type = normalizedMediaType(mediaType)
            let isImage = type.hasPrefix("image/") || imageExtensions.contains(res.url.pathExtension.lowercased())
            return isImage ? res.storedPath : nil
        }

        // 1. EPUB 3 manifest property `cover-image`.
        for item in items where hasToken("cover-image", in: item.attributes["properties"]) {
            if let href = item.attributes["href"],
               let path = try validImagePath(href: href, relativeTo: base, mediaType: item.attributes["media-type"]) {
                return path
            }
        }
        // 2. EPUB 2 `<meta name="cover" content="id-or-path"/>`.
        let baseEqualsRoot = base.standardizedFileURL.resolvingSymlinksInPath() == fileIndex.root
        for meta in opf.descendants("meta") where meta.attributes["name"]?.lowercased() == "cover" {
            guard let content = meta.attributes["content"]?.nonEmptyTrimmed else { continue }
            let matchedItem = manifest[content]
                ?? items.first { $0.attributes["id"]?.caseInsensitiveCompare(content) == .orderedSame }
            if let item = matchedItem, let href = item.attributes["href"],
               let path = try validImagePath(href: href, relativeTo: base, mediaType: item.attributes["media-type"]) {
                return path
            }
            if let path = try validImagePath(href: content, relativeTo: base) {
                return path
            }
            if !baseEqualsRoot, let path = try validImagePath(href: content, relativeTo: root) {
                return path
            }
        }
        // 3. Common manifest IDs (`cover-image`, `cover`) with image media-type.
        for item in items {
            let id = item.attributes["id"]?.lowercased() ?? ""
            let type = normalizedMediaType(item.attributes["media-type"])
            if (id == "cover-image" || id == "cover"), type.hasPrefix("image/"),
               let href = item.attributes["href"],
               let path = try validImagePath(href: href, relativeTo: base, mediaType: type) {
                return path
            }
        }
        // 4. `<guide><reference type="cover" href="..."/>` (image directly or cover XHTML page).
        for ref in opf.descendants("reference") where ref.attributes["type"]?.lowercased() == "cover" {
            guard let href = ref.attributes["href"],
                  let res = try resolveResource(href, relativeTo: base, fileIndex: fileIndex) else { continue }
            let ext = res.url.pathExtension.lowercased()
            if imageExtensions.contains(ext) {
                return res.storedPath
            }
            if htmlExtensions.contains(ext),
               let data = try? Data(contentsOf: res.url),
               let html = LocalTextEncodingDecoder.decodeHTML(data),
               let doc = try? SwiftSoup.parse(html) {
                let pageDir = res.url.deletingLastPathComponent()
                let imgSources: [String] = (try? doc.select("img[src]").array().map { try $0.attr("src") }) ?? []
                let svgSources: [String] = (try? doc.select("image").array().compactMap { el in
                    let xlink = try el.attr("xlink:href")
                    return xlink.isEmpty ? (try? el.attr("href")) : xlink
                }) ?? []
                for src in imgSources + svgSources {
                    if let path = try validImagePath(href: src, relativeTo: pageDir) {
                        return path
                    }
                }
            }
        }
        return nil
    }

    private static func extractIntroduction(from opf: PublicationXML.Node) -> String? {
        guard let raw = opf.descendants("description").lazy.compactMap(\.text.nonEmptyTrimmed).first else {
            return nil
        }
        let containsHTMLTag = htmlTagRegex?.firstMatch(
            in: raw,
            options: [],
            range: NSRange(raw.startIndex..., in: raw)
        ) != nil
        if containsHTMLTag, let doc = try? SwiftSoup.parseBodyFragment(raw), let body = doc.body() {
            _ = try? body.select("script,style,noscript").remove()
            // Use a sentinel because SwiftSoup's `body.text()` collapses literal `\n` into spaces.
            let breakToken = "MTSK_NL_\(UUID().uuidString)"
            for el in (try? body.select(blockBreakSelector).array()) ?? [] {
                _ = try? el.after(breakToken)
            }
            let text = ((try? body.text()) ?? raw).replacingOccurrences(of: breakToken, with: "\n")
            let lines = text.components(separatedBy: .newlines)
                .compactMap(\.nonEmptyTrimmed)
            return lines.joined(separator: "\n").nonEmptyTrimmed
        }
        return raw
    }

    // MARK: - Nav Helpers

    private static func extractNavigation(
        opf: PublicationXML.Node,
        manifest: [String: PublicationXML.Node],
        spine: PublicationXML.Node,
        items: [PublicationXML.Node],
        base: URL,
        fileIndex: FileIndex
    ) throws -> NavigationResult {
        _ = opf
        let navResult = try parseNAVNavigation(items: items, base: base, fileIndex: fileIndex)
        let navHasHierarchy = navResult.navigation.contains { !($0.volumeTitle?.isEmpty ?? true) }

        let chosen: NavigationResult
        if navResult.navigation.isEmpty {
            chosen = try parseNCXNavigation(manifest: manifest, spine: spine, items: items, base: base, fileIndex: fileIndex)
        } else if navHasHierarchy {
            chosen = navResult
        } else {
            let ncxResult = try parseNCXNavigation(manifest: manifest, spine: spine, items: items, base: base, fileIndex: fileIndex)
            let ncxHasHierarchy = ncxResult.navigation.contains { !($0.volumeTitle?.isEmpty ?? true) }
            if ncxHasHierarchy {
                let merged = enrichFlatNavigation(navResult.navigation, withHierarchical: ncxResult.navigation)
                chosen = NavigationResult(
                    navigation: merged,
                    titlesByRelativePath: navResult.titlesByRelativePath,
                    titlesByLowercasedPath: navResult.titlesByLowercasedPath
                )
            } else {
                chosen = navResult
            }
        }

        let grouped = applyFlatVolumeGrouping(to: chosen.navigation)
        return NavigationResult(
            navigation: grouped,
            titlesByRelativePath: chosen.titlesByRelativePath,
            titlesByLowercasedPath: chosen.titlesByLowercasedPath
        )
    }

    private static func resolvedChildVolume(ownTitle: String?, inheritedVolume: String?) -> String? {
        let cleanOwn = ownTitle?.nonEmptySingleLine
        let cleanInherited = inheritedVolume?.nonEmptySingleLine
        guard let cleanInherited else { return cleanOwn }
        guard let cleanOwn else { return cleanInherited }
        if !CatalogVolumeTitleParser.isStandaloneVolumeTitle(cleanInherited),
           CatalogVolumeTitleParser.isStandaloneVolumeTitle(cleanOwn) {
            return cleanOwn
        }
        return cleanInherited
    }

    private static func firstDescendantNCXSrc(in points: [PublicationXML.Node]) -> String? {
        for point in points {
            if let directSrc = point.children.first(where: { $0.name == "content" })?.attributes["src"]?.nonEmptyTrimmed {
                return directSrc
            }
            let children = point.children.filter { $0.name == "navPoint" }
            if let nested = firstDescendantNCXSrc(in: children) {
                return nested
            }
        }
        return nil
    }

    private static func parseNAVNavigation(
        items: [PublicationXML.Node],
        base: URL,
        fileIndex: FileIndex
    ) throws -> NavigationResult {
        var titles: [String: String] = [:]
        var titlesLower: [String: String] = [:]
        var navigation: [LocalBook.Chapter] = []
        var seenNavigation = Set<String>()

        func appendNavigation(
            _ reference: String,
            title: String,
            relativeTo documentURL: URL,
            documentFile: URL,
            volumeTitle: String? = nil
        ) throws {
            guard let resolved = try resolveResource(reference, relativeTo: documentURL, documentFile: documentFile, fileIndex: fileIndex) else {
                return
            }
            let cleanTitle = title.nonEmptySingleLine ?? "章节"
            let cleanVolume = volumeTitle?.nonEmptySingleLine
            if seenNavigation.insert(resolved.storedPath).inserted {
                navigation.append(.init(path: resolved.storedPath, title: cleanTitle, volumeTitle: cleanVolume))
            }
            if titles[resolved.relativePath] == nil {
                titles[resolved.relativePath] = cleanTitle
            }
            let lowered = resolved.relativePath.lowercased()
            if titlesLower[lowered] == nil {
                titlesLower[lowered] = cleanTitle
            }
        }

        func collectNavList(
            _ listElement: Element,
            inheritedVolume: String?,
            navDir: URL,
            navFile: URL
        ) throws {
            for item in listElement.children().array() where item.tagName().lowercased() == "li" {
                let sublists = item.children().array().filter {
                    let tag = $0.tagName().lowercased()
                    return tag == "ol" || tag == "ul"
                }
                let nestedLinks = try sublists.flatMap { try $0.select("a[href]").array() }
                let directLink = item.children().array().first {
                    $0.tagName().lowercased() == "a" && $0.hasAttr("href")
                }
                if !nestedLinks.isEmpty {
                    let ownTitle: String?
                    if let directLink, let text = try linkTitle(for: directLink) {
                        ownTitle = text
                    } else {
                        ownTitle = try navItemLabelText(for: item)
                    }
                    let childVolume = resolvedChildVolume(ownTitle: ownTitle, inheritedVolume: inheritedVolume)
                    if let directLink, let ownTitle {
                        let parentHref = try directLink.attr("href")
                        let parentResolved = try resolveResource(parentHref, relativeTo: navDir, documentFile: navFile, fileIndex: fileIndex)
                        let firstChildHref = try nestedLinks[0].attr("href")
                        let firstChildResolved = try resolveResource(firstChildHref, relativeTo: navDir, documentFile: navFile, fileIndex: fileIndex)
                        if let parentResolved, parentResolved.storedPath != firstChildResolved?.storedPath {
                            try appendNavigation(parentHref, title: ownTitle, relativeTo: navDir, documentFile: navFile, volumeTitle: childVolume)
                        }
                    }
                    for sublist in sublists {
                        try collectNavList(sublist, inheritedVolume: childVolume, navDir: navDir, navFile: navFile)
                    }
                } else {
                    let leafLinks = try item.select("a[href]").array()
                    for link in leafLinks {
                        let rawTitle = try linkTitle(for: link)
                        guard let rawTitle, !rawTitle.isEmpty else { continue }
                        try appendNavigation(try link.attr("href"), title: rawTitle, relativeTo: navDir, documentFile: navFile, volumeTitle: inheritedVolume)
                    }
                }
            }
        }

        if let nav = items.first(where: { hasToken("nav", in: $0.attributes["properties"]) }),
           let href = nav.attributes["href"],
           let navRes = try resolveResource(href, relativeTo: base, fileIndex: fileIndex),
           let navData = try? Data(contentsOf: navRes.url),
           let navHTML = LocalTextEncodingDecoder.decodeHTML(navData),
           let document = try? SwiftSoup.parse(navHTML) {
            let navElements = try document.select("nav").array()
            if let toc = selectTOCNav(from: navElements) {
                let navDir = navRes.url.deletingLastPathComponent()
                let topLists = toc.children().array().filter {
                    let tag = $0.tagName().lowercased()
                    return tag == "ol" || tag == "ul"
                }
                if !topLists.isEmpty {
                    for list in topLists {
                        try collectNavList(list, inheritedVolume: nil, navDir: navDir, navFile: navRes.url)
                    }
                } else {
                    for link in try toc.select("a[href]").array() {
                        let rawTitle = try linkTitle(for: link)
                        guard let rawTitle, !rawTitle.isEmpty else { continue }
                        try appendNavigation(try link.attr("href"), title: rawTitle, relativeTo: navDir, documentFile: navRes.url)
                    }
                }
            }
        }

        return NavigationResult(navigation: navigation, titlesByRelativePath: titles, titlesByLowercasedPath: titlesLower)
    }

    private static func parseNCXNavigation(
        manifest: [String: PublicationXML.Node],
        spine: PublicationXML.Node,
        items: [PublicationXML.Node],
        base: URL,
        fileIndex: FileIndex
    ) throws -> NavigationResult {
        var titles: [String: String] = [:]
        var titlesLower: [String: String] = [:]
        var navigation: [LocalBook.Chapter] = []
        var seenNavigation = Set<String>()

        func appendNavigation(
            _ reference: String,
            title: String,
            relativeTo documentURL: URL,
            volumeTitle: String? = nil
        ) throws {
            guard let resolved = try resolveResource(reference, relativeTo: documentURL, fileIndex: fileIndex) else {
                return
            }
            let cleanTitle = title.nonEmptySingleLine ?? "章节"
            let cleanVolume = volumeTitle?.nonEmptySingleLine
            if seenNavigation.insert(resolved.storedPath).inserted {
                navigation.append(.init(path: resolved.storedPath, title: cleanTitle, volumeTitle: cleanVolume))
            }
            if titles[resolved.relativePath] == nil {
                titles[resolved.relativePath] = cleanTitle
            }
            let lowered = resolved.relativePath.lowercased()
            if titlesLower[lowered] == nil {
                titlesLower[lowered] = cleanTitle
            }
        }

        let ncxMediaType = "application/x-dtbncx+xml"
        let declaredNCX = spine.attributes["toc"].flatMap { manifest[$0] }
        let preferredHref: String? = {
            guard let declaredNCX, let href = declaredNCX.attributes["href"] else { return nil }
            let type = normalizedMediaType(declaredNCX.attributes["media-type"])
            return (type == ncxMediaType || type.isEmpty || href.lowercased().hasSuffix(".ncx")) ? href : nil
        }()
        let legacyHref = items.first {
            normalizedMediaType($0.attributes["media-type"]) == ncxMediaType
                || ($0.attributes["href"]?.lowercased().hasSuffix(".ncx") == true)
        }?.attributes["href"]
        if let href = preferredHref ?? legacyHref,
           let ncxRes = try resolveResource(href, relativeTo: base, fileIndex: fileIndex),
           let document = try? PublicationXML.read(ncxRes.url) {
            let ncxDir = ncxRes.url.deletingLastPathComponent()
            func collectNCXPoints(_ points: [PublicationXML.Node], inheritedVolume: String?) throws {
                for point in points {
                    let directLabel = point.children.first(where: { $0.name == "navLabel" })?
                        .descendants("text").first?.text.nonEmptySingleLine
                    let directSrc = point.children.first(where: { $0.name == "content" })?.attributes["src"]
                    let childPoints = point.children.filter { $0.name == "navPoint" }
                    if !childPoints.isEmpty {
                        let childVolume = resolvedChildVolume(ownTitle: directLabel, inheritedVolume: inheritedVolume)
                        if let directSrc {
                            let parentResolved = try resolveResource(directSrc, relativeTo: ncxDir, fileIndex: fileIndex)
                            let firstChildSrc = firstDescendantNCXSrc(in: childPoints)
                            let firstChildResolved = firstChildSrc.flatMap { try? resolveResource($0, relativeTo: ncxDir, fileIndex: fileIndex) }
                            if let parentResolved, parentResolved.storedPath != firstChildResolved?.storedPath {
                                try appendNavigation(directSrc, title: directLabel ?? "章节", relativeTo: ncxDir, volumeTitle: childVolume)
                            }
                        }
                        try collectNCXPoints(childPoints, inheritedVolume: childVolume)
                    } else if let directSrc {
                        try appendNavigation(directSrc, title: directLabel ?? "章节", relativeTo: ncxDir, volumeTitle: inheritedVolume)
                    }
                }
            }
            let rootPoints = document.descendants("navMap").flatMap { map in
                map.children.filter { $0.name == "navPoint" }
            }
            if !rootPoints.isEmpty {
                try collectNCXPoints(rootPoints, inheritedVolume: nil)
            }
            if navigation.isEmpty {
                for point in document.descendants("navPoint") {
                    if let src = point.descendants("content").first?.attributes["src"] {
                        let label = point.descendants("text").first?.text ?? "章节"
                        try appendNavigation(src, title: label, relativeTo: ncxDir)
                    }
                }
            }
        }

        return NavigationResult(navigation: navigation, titlesByRelativePath: titles, titlesByLowercasedPath: titlesLower)
    }

    /// Enriches a flat EPUB 3 NAV using a hierarchical NCX only when resolved paths
    /// (including `#fragment`) match unambiguously and relative reading order is strictly monotonic.
    static func enrichFlatNavigation(
        _ nav: [LocalBook.Chapter],
        withHierarchical ncx: [LocalBook.Chapter]
    ) -> [LocalBook.Chapter] {
        var volumeByPath: [String: String] = [:]
        var indexByPath: [String: Int] = [:]
        var ambiguousPaths = Set<String>()

        for (index, entry) in ncx.enumerated() {
            let key = entry.path
            guard !ambiguousPaths.contains(key) else { continue }
            if let existingIndex = indexByPath[key], existingIndex != index {
                ambiguousPaths.insert(key)
                volumeByPath.removeValue(forKey: key)
                indexByPath.removeValue(forKey: key)
                continue
            }
            indexByPath[key] = index
            if let volume = entry.volumeTitle?.nonEmptySingleLine {
                if let existingVolume = volumeByPath[key], existingVolume != volume {
                    ambiguousPaths.insert(key)
                    volumeByPath.removeValue(forKey: key)
                    indexByPath.removeValue(forKey: key)
                } else {
                    volumeByPath[key] = volume
                }
            }
        }

        var lastMatchedNCXIndex = -1
        var matchedCount = 0
        var updated = nav
        for i in updated.indices {
            let key = updated[i].path
            guard let ncxIndex = indexByPath[key] else { continue }
            guard ncxIndex > lastMatchedNCXIndex else {
                // Relative order conflict between NAV and NCX: keep original flat NAV untouched.
                return nav
            }
            lastMatchedNCXIndex = ncxIndex
            if let volume = volumeByPath[key] {
                updated[i].volumeTitle = volume
                matchedCount += 1
            }
        }
        return matchedCount > 0 ? updated : nav
    }

    /// Assigns `volumeTitle` to ungrouped flat EPUB volume-page segments when headings,
    /// child counts, and volume ordinals provide strong structural evidence.
    /// Existing nested `volumeTitle` ranges are never overwritten; links and order stay intact.
    static func applyFlatVolumeGrouping(to entries: [LocalBook.Chapter]) -> [LocalBook.Chapter] {
        guard !entries.isEmpty else { return entries }
        var output: [LocalBook.Chapter] = []
        output.reserveCapacity(entries.count)

        var index = 0
        while index < entries.count {
            if let existingVolume = entries[index].volumeTitle?.nonEmptySingleLine {
                var item = entries[index]
                item.volumeTitle = existingVolume
                output.append(item)
                index += 1
                continue
            }
            let start = index
            while index < entries.count, entries[index].volumeTitle?.nonEmptySingleLine == nil {
                index += 1
            }
            let segment = Array(entries[start..<index])
            output.append(contentsOf: groupFlatSegment(segment))
        }
        return output
    }

    private static func groupFlatSegment(_ segment: [LocalBook.Chapter]) -> [LocalBook.Chapter] {
        let candidateIndices = segment.indices.filter {
            CatalogVolumeTitleParser.isFlatEPUBVolumePageTitle(segment[$0].title)
        }
        guard !candidateIndices.isEmpty else { return segment }

        var childCounts: [Int] = []
        childCounts.reserveCapacity(candidateIndices.count)
        for (pos, candidateIndex) in candidateIndices.enumerated() {
            let nextBoundary = (pos + 1 < candidateIndices.count) ? candidateIndices[pos + 1] : segment.count
            childCounts.append(max(0, nextBoundary - candidateIndex - 1))
        }

        let totalNonVolume = childCounts.reduce(0, +)
        guard totalNonVolume >= 2 else { return segment }

        if candidateIndices.count == 1 {
            guard childCounts[0] >= 2 else { return segment }
        } else {
            let nonEmptyVolumes = childCounts.filter { $0 >= 1 }.count
            guard nonEmptyVolumes >= max(1, candidateIndices.count - 1) else { return segment }
        }

        let ordinals = candidateIndices.compactMap { CatalogVolumeTitleParser.volumeOrdinal(from: segment[$0].title) }
        if ordinals.count >= 2 {
            let monotonic = zip(ordinals, ordinals.dropFirst()).allSatisfy { $0 <= $1 }
            guard monotonic else { return segment }
        }

        var result = segment
        for (pos, candidateIndex) in candidateIndices.enumerated() {
            let volumeTitle = CatalogVolumeTitleParser.unwrapMatchingBrackets(segment[candidateIndex].title)
                .nonEmptySingleLine ?? segment[candidateIndex].title
            let end = (pos + 1 < candidateIndices.count) ? candidateIndices[pos + 1] : segment.count
            for idx in candidateIndex..<end {
                result[idx].volumeTitle = volumeTitle
            }
        }
        return result
    }

    private static func selectTOCNav(from navs: [Element]) -> Element? {
        if let explicit = navs.first(where: { el in
            let role = ((try? el.attr("role")) ?? "").lowercased()
            let epubType = attributeValue(el, localName: "type")?.lowercased() ?? ""
            let typeTokens = epubType.split(whereSeparator: \.isWhitespace)
            return typeTokens.contains("toc") || role == "doc-toc"
        }) {
            return explicit
        }
        if let untyped = navs.first(where: { el in
            let role = ((try? el.attr("role")) ?? "").lowercased()
            let epubType = attributeValue(el, localName: "type") ?? ""
            return epubType.isEmpty && (role.isEmpty || role == "navigation")
        }) {
            return untyped
        }
        return navs.first { (try? $0.select("a[href]").isEmpty()) == false }
    }

    private static func attributeValue(_ element: Element, localName: String) -> String? {
        let target = localName.lowercased()
        guard let attrs = element.getAttributes() else { return nil }
        for attr in attrs {
            let key = attr.getKey()
            guard key.contains(":") else { continue }
            let suffix = key.components(separatedBy: ":").last ?? key
            if suffix.lowercased() == target {
                return attr.getValue()
            }
        }
        return nil
    }

    private static func linkTitle(for link: Element) throws -> String? {
        if let text = (try link.text()).nonEmptySingleLine { return text }
        if let alt = try link.select("img[alt]").first()?.attr("alt").nonEmptySingleLine {
            return alt
        }
        return (try? link.attr("title"))?.nonEmptySingleLine
    }

    private static func navItemLabelText(for item: Element) throws -> String? {
        for child in item.children().array() {
            let tag = child.tagName().lowercased()
            guard tag != "ol" && tag != "ul" else { continue }
            if let text = (try child.text()).nonEmptySingleLine { return text }
        }
        return item.ownText().nonEmptySingleLine
    }

    // MARK: - Path Resolution

    private static func resolveResource(_ href: String, relativeTo base: URL, documentFile: URL? = nil, fileIndex: FileIndex) throws -> LocalBookFiles.ResolvedResource? {
        try LocalBookFiles.resolveHref(
            href,
            relativeTo: base,
            documentFile: documentFile,
            in: fileIndex.root,
            caseInsensitiveLookup: fileIndex.lookup(lowercasedRelativePath:)
        )
    }

    private static func normalizedMediaType(_ raw: String?) -> String {
        (raw ?? "")
            .split(separator: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
    }

    private static func fileExtension(for href: String) -> String {
        let stripped = href
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first
            .flatMap { $0.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first }
            .map(String.init) ?? href
        return URL(fileURLWithPath: stripped).pathExtension.lowercased()
    }

    private static func hasToken(_ token: String, in raw: String?) -> Bool {
        let target = token.lowercased()
        return (raw ?? "").split(whereSeparator: \.isWhitespace).contains { $0.lowercased() == target }
    }
}

private extension String {
    var nonEmptyTrimmed: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
