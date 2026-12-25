//
//  ComicImageCache.swift
//  mtsk
//
//  PR-3：漫画图片磁盘缓存。存“有效字节”（imageDecode 脚本执行后的结果），
//  显示尺寸解码在内存侧按需进行。
//  缓存身份 = 书源 + 书籍 + 章节 + 页序号 + 解码脚本盐 + 鉴权作用域，
//  与页身份解耦：签名 URL 过期刷新不改变键；同 URL 不同账号不混用。
//  文件按书分目录，整书清理只删本目录（PR-6 复用）。
//

import CryptoKit
import Foundation
import ImageIO

/// 磁盘缓存键输入。
struct ComicImageCacheKey: Sendable, Hashable {
    let sourceID: String
    let bookID: String
    let chapterID: String
    let pageIndex: Int
    let chapterRevision: String
    /// 图片解码计划盐值（JS 脚本原文或原生解码器标识；空与 nil 等价，由调用方归一化）。
    let scriptSalt: String
    let authScope: String

    init(
        sourceID: String,
        bookID: String,
        chapterID: String,
        pageIndex: Int,
        chapterRevision: String = "",
        scriptSalt: String,
        authScope: String
    ) {
        self.sourceID = sourceID
        self.bookID = bookID
        self.chapterID = chapterID
        self.pageIndex = pageIndex
        self.chapterRevision = chapterRevision
        self.scriptSalt = scriptSalt
        self.authScope = authScope
    }

    /// 按书分片目录名（稳定哈希，不含原始 ID 明文）。
    var bookShard: String {
        Self.hex("\(sourceID)|\(bookID)")
    }

    /// 文件键（稳定哈希）。
    var fileKey: String {
        Self.hex([sourceID, bookID, chapterID, String(pageIndex), chapterRevision, scriptSalt, authScope].joined(separator: "|"))
    }

    static func hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

actor ComicImageCache {
    /// 全库容量上限：在线阅读同样每页落盘，写满一批后按此裁剪（旧到新删，跳过正在写的书）。
    static let defaultBudgetBytes = 512_000_000
    /// 每写入这么多字节检查一次总量（避免每页都遍历目录）。
    static let pruneCheckIntervalBytes = 32_000_000

    private let fileManager: FileManager
    private let rootDirectory: URL
    private let budgetBytes: Int?
    private let pruneCheckIntervalBytes: Int
    private var bytesWrittenSinceCheck = 0
    /// 本次运行中读过/写过/校验过的书：启动补裁时一律保护（正在看的离线书、在跑的下载）。
    private var sessionShards: Set<String> = []

    /// - Parameter rootDirectory: 传 nil 则用 App Support 下的漫画缓存目录；
    ///   测试传入临时目录实现隔离。
    /// - Parameter budgetBytes: 自动裁剪上限；nil 表示只靠调用方显式裁剪。
    init(
        rootDirectory: URL? = nil,
        fileManager: FileManager = .default,
        budgetBytes: Int? = ComicImageCache.defaultBudgetBytes,
        pruneCheckIntervalBytes: Int = ComicImageCache.pruneCheckIntervalBytes
    ) {
        self.fileManager = fileManager
        self.budgetBytes = budgetBytes
        self.pruneCheckIntervalBytes = max(1, pruneCheckIntervalBytes)
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.rootDirectory = base
                .appendingPathComponent("mtsk", isDirectory: true)
                .appendingPathComponent("comic-image-cache", isDirectory: true)
        }
        CacheDirectoryBackupExclusion.prepare(self.rootDirectory, fileManager: fileManager)
    }

    func data(forKey key: ComicImageCacheKey, fileExtension: String) -> Data? {
        sessionShards.insert(key.bookShard)
        let url = fileURL(forKey: key, fileExtension: fileExtension)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return try? Data(contentsOf: url)
    }

    /// - Returns: 是否真正落盘成功（调用方据此打诊断日志；空数据/写入失败返回 false）。
    @discardableResult
    func store(_ data: Data, forKey key: ComicImageCacheKey, fileExtension: String) -> Bool {
        guard !data.isEmpty else { return false }
        sessionShards.insert(key.bookShard)
        let url = fileURL(forKey: key, fileExtension: fileExtension)
        do {
            try fileManager.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: [.atomic])
            bytesWrittenSinceCheck += data.count
            if let budgetBytes, bytesWrittenSinceCheck >= pruneCheckIntervalBytes {
                bytesWrittenSinceCheck = 0
                prune(targetBytes: budgetBytes, protectedShards: [key.bookShard])
            }
            return true
        } catch {
            return false
        }
    }

    func remove(key: ComicImageCacheKey, fileExtension: String) {
        try? fileManager.removeItem(at: fileURL(forKey: key, fileExtension: fileExtension))
    }

    /// 校验文件是否存在且可被 ImageIO 解码，按需读取，无需整文件读入内存。
    func verifyImageFile(forKey key: ComicImageCacheKey, fileExtension: String) -> Bool {
        sessionShards.insert(key.bookShard)
        let url = fileURL(forKey: key, fileExtension: fileExtension)
        guard fileManager.fileExists(atPath: url.path) else { return false }
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber, size.intValue > 0 else {
            return false
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) > 0 else {
            return false
        }
        return true
    }

    /// 解码失败后仅驱逐本次验证过的坏字节。读、比较、删除在同一 Actor 回合完成，
    /// 不删除其它等待者已经替换的新内容，也不影响同书其它页/其它版本。
    @discardableResult
    func removeIfMatching(_ expected: Data, key: ComicImageCacheKey, fileExtension: String) -> Bool {
        let url = fileURL(forKey: key, fileExtension: fileExtension)
        guard let current = try? Data(contentsOf: url), current == expected else { return false }
        do {
            try fileManager.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    /// 按键删除全部可能扩展名（存时扩展名来自远端 URL，驱逐时调用方未必知道）。
    func removeAllExtensions(key: ComicImageCacheKey) {
        for ext in ["jpg", "jpeg", "png", "webp", "gif", "bmp", "img"] {
            try? fileManager.removeItem(at: fileURL(forKey: key, fileExtension: ext))
        }
    }

    /// 整书清理：只删本书分片目录，不影响其他书籍（PR-6 离线管理复用）。
    func removeBook(sourceID: String, bookID: String) {
        let shard = ComicImageCacheKey(
            sourceID: sourceID, bookID: bookID, chapterID: "",
            pageIndex: 0, scriptSalt: "", authScope: ""
        ).bookShard
        try? fileManager.removeItem(at: rootDirectory.appendingPathComponent(shard, isDirectory: true))
    }

    /// 全库字节数（容量管理用）。
    func totalBytes() -> Int {
        guard let enumerator = fileManager.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total = 0
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { continue }
            total += size
        }
        return total
    }

    /// 容量裁剪：按修改时间从旧到新删除，直到低于目标或无可删。
    /// 受保护分片跳过（调用方用 `bookShard(sourceID:bookID:)` 构造）。
    /// 修改时间只在写入时更新（近似 LRU，文档注明）。
    /// - Returns: 实际删除的字节数。
    @discardableResult
    func prune(targetBytes: Int, protectedShards: Set<String> = []) -> Int {
        guard targetBytes >= 0 else { return 0 }
        guard let enumerator = fileManager.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var files: [(url: URL, size: Int, mtime: Date)] = []
        var total = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize,
                  let mtime = values.contentModificationDate else { continue }
            total += size
            // 分片目录首段即 bookShard；受保护分片整片跳过。
            let shard = url.deletingLastPathComponent().lastPathComponent
            if protectedShards.contains(shard) {
                continue
            }
            files.append((url, size, mtime))
        }
        guard total > targetBytes else { return 0 }
        var removed = 0
        for file in files.sorted(by: { $0.mtime < $1.mtime }) {
            if total - removed <= targetBytes { break }
            if (try? fileManager.removeItem(at: file.url)) != nil {
                removed += file.size
            }
        }
        return removed
    }

    /// 按书分片名（清理/保护作用域构造用）。
    static func bookShard(sourceID: String, bookID: String) -> String {
        ComicImageCacheKey(
            sourceID: sourceID, bookID: bookID, chapterID: "",
            pageIndex: 0, scriptSalt: "", authScope: ""
        ).bookShard
    }

    static func hex(_ input: String) -> String {
        ComicImageCacheKey.hex(input)
    }

    func removeAll() {
        try? fileManager.removeItem(at: rootDirectory)
        CacheDirectoryBackupExclusion.prepare(rootDirectory, fileManager: fileManager)
        bytesWrittenSinceCheck = 0
    }

    /// 启动时补一次：旧版本没有自动裁剪，存量可能远超上限。
    /// 本次运行里碰过的书都不裁，只有和阅读/下载共用同一实例时这层保护才成立。
    @discardableResult
    func pruneToBudget(protectedShards: Set<String> = []) -> Int {
        guard let budgetBytes else { return 0 }
        return prune(targetBytes: budgetBytes, protectedShards: protectedShards.union(sessionShards))
    }

    func fileURL(forKey key: ComicImageCacheKey, fileExtension: String) -> URL {
        let ext = Self.fileExtensionHint(fileExtension)
        return rootDirectory
            .appendingPathComponent(key.bookShard, isDirectory: true)
            .appendingPathComponent("\(key.fileKey).\(ext)")
    }

    /// 扩展名提示归一（调用方直接传远端 URL 即可）。
    static func fileExtensionHint(_ urlString: String) -> String {
        let hint = URL(string: urlString)?.pathExtension ?? ""
        return safeExtensionStatic(hint)
    }

    private static func safeExtensionStatic(_ hint: String) -> String {
        let lower = hint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["jpg", "jpeg", "png", "webp", "gif", "bmp"].contains(lower) {
            return lower
        }
        return "img"
    }

}
