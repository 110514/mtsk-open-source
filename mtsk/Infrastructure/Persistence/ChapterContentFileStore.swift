//
//  ChapterContentFileStore.swift
//  mtsk
//
//  Created by Codex on 2026/5/4.
//

import Foundation

struct ChapterContentFileRecord {
    /// 相对正文缓存根目录的路径（如 `源目录/指纹.txt`）。
    let filePath: String
    let fingerprint: String
    let byteCount: Int
}

struct ChapterContentFileStore {
    private struct Payload: Codable {
        let rawContent: String
        let cleanContent: String
        let preservesSourceParagraphs: Bool?
    }

    private let fileManager: FileManager
    private let rootURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(fileManager: FileManager = .default, rootURL: URL? = nil) {
        self.fileManager = fileManager
        if let rootURL {
            self.rootURL = rootURL
            return
        }
        let baseURL = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        self.rootURL = baseURL
            .appendingPathComponent("mtsk", isDirectory: true)
            .appendingPathComponent("ChapterContent", isDirectory: true)
    }

    func write(_ entry: ChapterCacheEntry) throws -> ChapterContentFileRecord {
        let fingerprint = stableHash([
            entry.sourceID,
            normalizedChapterURLMatchText(entry.chapterURL),
            entry.rawContent,
            entry.cleanContent,
            entry.preservesSourceParagraphs == true ? "source-paragraphs" : ""
        ].joined(separator: "\u{1f}"))
        let directoryURL = rootURL.appendingPathComponent(safePathComponent(entry.sourceID), isDirectory: true)
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let fileURL = directoryURL.appendingPathComponent("\(fingerprint).txt")
        let data = try encoder.encode(Payload(rawContent: entry.rawContent, cleanContent: entry.cleanContent, preservesSourceParagraphs: entry.preservesSourceParagraphs))
        try data.write(to: fileURL, options: [.atomic])
        return ChapterContentFileRecord(
            filePath: "\(directoryURL.lastPathComponent)/\(fileURL.lastPathComponent)",
            fingerprint: fingerprint,
            byteCount: data.count
        )
    }

    /// 数据库里的 file_path 统一成「相对根目录」的形式。
    ///
    /// 旧版本存的是绝对路径，而 App 每次更新后数据容器目录（…/Application/<UUID>/）
    /// 都可能换，绝对路径随之失效。旧路径按 `mtsk/ChapterContent/` 之后的部分
    /// 换到当前根目录，不用迁移数据库；认不出的绝对路径原样返回。
    func canonicalKey(_ storedPath: String) -> String {
        let trimmed = storedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return trimmed }
        // /var 与 /private/var 是同一处：两种写法的根目录都认。
        for root in [rootURL.standardizedFileURL.path, rootURL.resolvingSymlinksInPath().path] {
            let rootPrefix = root + "/"
            if trimmed.hasPrefix(rootPrefix) {
                return String(trimmed.dropFirst(rootPrefix.count))
            }
        }
        if let marker = trimmed.range(of: "/\(Self.rootSuffix)/", options: .backwards) {
            return String(trimmed[marker.upperBound...])
        }
        return trimmed
    }

    /// `Caches/` 下的根目录相对部分（与 init 里的默认根目录一致）。
    private static let rootSuffix = "mtsk/ChapterContent"

    private func fileURL(forStoredPath storedPath: String) -> URL? {
        let key = canonicalKey(storedPath)
        guard !key.isEmpty else { return nil }
        if key.hasPrefix("/") { return URL(fileURLWithPath: key) }
        // 只接受本目录下的相对路径，不让库里的值跳出缓存根目录。
        guard !key.split(separator: "/").contains("..") else { return nil }
        return rootURL.appendingPathComponent(key)
    }

    /// 库里 file_path 对应的本机绝对路径（诊断与测试用）；越界或为空时返回空串。
    func absolutePath(_ storedPath: String) -> String {
        fileURL(forStoredPath: storedPath)?.path ?? ""
    }

    func read(filePath: String) throws -> (rawContent: String, cleanContent: String, preservesSourceParagraphs: Bool?)? {
        try Task.checkCancellation()
        guard let fileURL = fileURL(forStoredPath: filePath) else {
            return nil
        }
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return nil
        }
        try Task.checkCancellation()
        let data = try Data(contentsOf: fileURL)
        try Task.checkCancellation()
        let payload = try decoder.decode(Payload.self, from: data)
        try Task.checkCancellation()
        return (
            LegadoDecodedImageStore.relocatingCachedImageURLs(in: payload.rawContent),
            LegadoDecodedImageStore.relocatingCachedImageURLs(in: payload.cleanContent),
            payload.preservesSourceParagraphs
        )
    }

    func exists(filePath: String) -> Bool {
        guard let fileURL = fileURL(forStoredPath: filePath) else { return false }
        return fileManager.fileExists(atPath: fileURL.path)
    }

    /// 轻量存在性校验：只检查文件元数据（存在且非空），不读取或解码正文 JSON。
    func hasNonEmptyPayload(filePath: String) -> Bool {
        guard let fileURL = fileURL(forStoredPath: filePath),
              let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize else {
            return false
        }
        return size > 0
    }

    /// PR-16/F2: 递归枚举根目录下全部 .txt 载荷(孤儿扫描用)，返回 `canonicalKey` 形式。
    func listPayloadFilePaths() -> [String] {
        guard fileManager.fileExists(atPath: rootURL.path) else { return [] }
        guard let enumerator = fileManager.enumerator(at: rootURL, includingPropertiesForKeys: nil) else {
            return []
        }
        var paths: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "txt" {
            paths.append(canonicalKey(url.resolvingSymlinksInPath().path))
        }
        return paths
    }

    func remove(filePath: String) throws {
        guard let fileURL = fileURL(forStoredPath: filePath),
              fileManager.fileExists(atPath: fileURL.path) else { return }
        try fileManager.removeItem(at: fileURL)
    }

    func clear() throws {
        guard fileManager.fileExists(atPath: rootURL.path) else { return }
        try fileManager.removeItem(at: rootURL)
    }

    private func safePathComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = value.unicodeScalars.map { scalar in
            allowed.contains(scalar) ? Character(scalar) : "_"
        }
        let component = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if component.isEmpty {
            return stableHash(value)
        }
        return "\(component.prefix(64))-\(stableHash(value).prefix(10))"
    }

    private func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x100000001b3
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= prime
        }
        return "\(text.utf8.count)-\(String(hash, radix: 16))"
    }
}
