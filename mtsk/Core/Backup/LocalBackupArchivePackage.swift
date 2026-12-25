//
//  LocalBackupArchivePackage.swift
//  mtsk
//
//  红笺墨语单文件选择性备份容器（`.mtskarchive`）。
//  采用 ZIP（stored，流式写入）打包清单、结构化载荷 JSON、自定义字体文件与可选本地书籍原件。
//  不把大字体或本地书原件转为 Base64 塞进 50 MiB JSON；同时兼容读取旧 V1/V2 `.mtskbackup` / `.json`
//  与旧 `LocalBookArchive` `.zip`。纯 Foundation + CryptoKit + LibArchiveKit。
//

import Foundation
import CryptoKit
import LibArchiveKit

enum LocalBackupArchiveFormat {
    static let formatIdentifier = "com.mantou.mtsk.backup-archive"
    static let fileExtension = "mtskarchive"
    static let currentVersion = 1
    static let manifestFileName = "backup-manifest.json"
    static let payloadFileName = "payload.json"
    static let maximumManifestBytes = 4 * 1024 * 1024
    static let maximumPayloadBytes = 100 * 1024 * 1024
    static let maximumFontFileBytes: Int64 = 300 * 1024 * 1024
    static let maximumArchiveBytes: Int64 = LocalBookArchive.maximumArchiveBytes
    static let maximumEntries = 20_000

    /// 校验一个 `.zip` 是否为旧版 `LocalBookArchive`（含合法 `manifest.json` 的 books 数组）。
    /// 普通 ZIP 或书架整本导出 ZIP 必须返回 `false`。
    static func looksLikeLocalBookArchiveZip(at url: URL) -> Bool {
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("localbooks-probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let manifestData = try LocalBookArchive.readManifestData(from: url)
            guard let manifestData else { return false }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let manifest = try decoder.decode(LocalBookArchiveManifest.self, from: manifestData)
            return (1...LocalBookArchiveManifest.currentVersion).contains(manifest.version)
        } catch {
            return false
        }
    }
}

enum LocalBackupArchiveError: LocalizedError {
    case emptySelection
    case invalidArchive(String)
    case missingAsset(String)
    case assetChanged(String)
    case tooLarge(String)
    case configurationFileDetected

    var errorDescription: String? {
        switch self {
        case .emptySelection:
            return String(localized: "请至少选择一项要备份或恢复的内容。")
        case .invalidArchive(let reason):
            return reason
        case .missingAsset(let reason):
            return reason
        case .assetChanged(let reason):
            return reason
        case .tooLarge(let reason):
            return reason
        case .configurationFileDetected:
            return String(localized: "这是配置文件（.mtskconfig），请在「设置 → 配置迁移与重置」中导入。")
        }
    }
}

// MARK: - 清单与载荷数据结构

struct LocalBackupArchiveManifest: Codable, Equatable, Sendable {
    let format: String
    let version: Int
    let exportedAt: Date
    let includedItems: [LocalBackupItemID]
    let files: [String: ICloudBackupPackage.Entry]
}

struct BackupShelfBookRecord: Codable, Equatable, Sendable {
    let bookID: String
    let bookTitle: String
    let author: String
    let coverURL: String
    let createdAt: Date
    let updatedAt: Date
}

/// 书架扩展资料（不含 `groupID`，避免单选书架时改写分组）。
struct BackupShelfBookExtraRecord: Codable, Equatable, Sendable {
    let bookID: String
    let customCover: String?
    let customIntro: String?
    let stopUpdate: Bool
    let totalChapterNum: Int
    let lastCheckTime: Date
    let customTag: String?
    let extraJSON: String?
    let customCoverArchivePath: String?
}

/// 书籍所属分组映射（同时兼容在线书与本地书）。
struct BackupBookGroupAssignment: Codable, Equatable, Sendable {
    enum Scope: String, Codable, Sendable {
        case online
        case local
    }
    let scope: Scope
    let bookID: String
    let groupID: String
}

struct BackupBookshelfGroupsPayload: Codable, Equatable, Sendable {
    let customGroupsJSON: String?
    let assignments: [BackupBookGroupAssignment]
}

/// 在线阅读进度（恢复时不改变 `isInBookshelf`）。
struct BackupOnlineProgressRecord: Codable, Equatable, Sendable {
    let bookID: String
    let bookTitle: String
    let author: String
    let coverURL: String
    let chapterURL: String
    let chapterTitle: String
    let offset: Double
    let createdAt: Date
    let updatedAt: Date
    let locator: ReaderLocator?
}

/// 本地书最小阅读进度快照。
struct BackupLocalProgressRecord: Codable, Equatable, Sendable {
    let bookID: String
    let chapterIndex: Int
    let progression: Double
    let lastReadAt: Date?
    let lastResourcePath: String?
    let textOffset: Int?
    let comicPageOffset: Double?
}

struct BackupReadingProgressPayload: Codable, Equatable, Sendable {
    let online: [BackupOnlineProgressRecord]
    let comic: [ComicReaderLocator]
    let local: [BackupLocalProgressRecord]
}

/// 仅划线字段，严格不包含 `noteText`。
struct BackupHighlightRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let bookID: String
    let sourceID: String
    let chapterID: String
    let chapterURL: String
    let chapterTitle: String
    let chapterIndex: Int
    let utf16Location: Int
    let utf16Length: Int
    let quoteText: String
    let prefixContext: String
    let suffixContext: String
    let style: BookHighlightStyle
    let color: BookHighlightColor
    let createdAt: Date
    let updatedAt: Date
}

/// 仅笔记字段，严格不包含 `style` 与 `color`。
struct BackupNoteRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let bookID: String
    let sourceID: String
    let chapterID: String
    let chapterURL: String
    let chapterTitle: String
    let chapterIndex: Int
    let utf16Location: Int
    let utf16Length: Int
    let quoteText: String
    let prefixContext: String
    let suffixContext: String
    let noteText: String
    let createdAt: Date
    let updatedAt: Date
}

struct BackupFontRecord: Codable, Equatable, Sendable {
    let postScriptName: String
    let title: String
    let fileExtension: String
    let archivePath: String
    let bytes: Int64
    let sha256: String
}

struct BackupGlobalAppearanceColorRecord: Codable, Equatable, Sendable {
    let enabled: Bool
    let modeRaw: String
    let dayThemeIndex: Int
    let dayCustomThemeID: String?
    let nightThemeIndex: Int
    let nightCustomThemeID: String?
    /// 独立壁纸槽（日夜共用）；旧备份没有这些字段时为 nil。
    var wallpaperIndex: Int? = nil
    var wallpaperCustomID: String? = nil
    var wallpaperVersion: Int? = nil
}

struct BackupReadingColorsPayload: Codable, Equatable, Sendable {
    var settings: [BackupSettingRecord]
    let globalAppearanceColors: BackupGlobalAppearanceColorRecord?
}

struct BackupCurrentLayoutPayload: Codable, Equatable, Sendable {
    var settings: [BackupSettingRecord]
    let fontDisplayName: String?
    let globalDayLayoutJSON: String?
    let globalNightLayoutJSON: String?
}

struct BackupWebDAVConnectionRecord: Codable, Equatable, Sendable {
    let endpoint: String?
    let username: String?
    let autoSyncIntervalHours: Int?
    var restoreStrategy: String? = nil
}

/// 本地书籍原件最小清单：仅含导入与定位原文件所需字段，不含进度、分组和封面。
struct BackupLocalOriginalRecord: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let author: String
    let formatRaw: String
    let importedAt: Date
    let archivePath: String
    let bytes: Int64
    let sha256: String
}

/// 本地书籍书架资料（书名、作者、标签、简介、TXT 目录规则、单书繁简、自定义封面路径），不含进度与分组。
struct BackupLocalBookShelfMetadataRecord: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let author: String
    let tags: [String]?
    let introduction: String?
    let txtChapterPattern: String?
    let txtChapterTitleReplacement: String?
    let txtEncodingName: String?
    let txtCatalogVersion: Int?
    let fanjianMode: Int?
    let customCoverArchivePath: String?

    init(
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
        customCoverArchivePath: String?
    ) {
        self.id = id
        self.title = title
        self.author = author
        self.tags = tags
        self.introduction = introduction
        self.txtChapterPattern = txtChapterPattern
        self.txtChapterTitleReplacement = txtChapterTitleReplacement
        self.txtEncodingName = txtEncodingName
        self.txtCatalogVersion = txtCatalogVersion
        self.fanjianMode = fanjianMode
        self.customCoverArchivePath = customCoverArchivePath
    }
}

struct BackupBookshelfPayload: Codable, Equatable, Sendable {
    let onlineBooks: [BackupShelfBookRecord]
    let onlineExtras: [BackupShelfBookExtraRecord]
    let readingModeOverrideJSON: String?
    let localMetadata: [BackupLocalBookShelfMetadataRecord]
}

struct BackupRSSSubscriptionsPayload: Codable, Equatable, Sendable {
    let subscriptionsJSON: String
}

struct BackupRSSArticlesPayload: Codable, Equatable, Sendable {
    let articlesJSON: String
}

/// 阅读历史记录（仅含书籍识别信息、必要展示信息与阅读时间，严禁携带章节、偏移或定位字段）。
typealias BackupReadingHistoryRecord = BackupShelfBookRecord

/// 22 个独立模块的可选载荷。未选择项在导出时必须为 `nil`，绝不写入文件。
struct LocalBackupArchivePayload: Codable, Sendable {
    var bookshelf: BackupBookshelfPayload?
    var bookshelfGroups: BackupBookshelfGroupsPayload?
    var readingProgress: BackupReadingProgressPayload?
    var readingHistory: [BackupReadingHistoryRecord]?
    var bookmarks: [BookmarkEntry]?
    var highlights: [BackupHighlightRecord]?
    var notes: [BackupNoteRecord]?
    var customFonts: [BackupFontRecord]?
    var currentLayout: BackupCurrentLayoutPayload?
    var layoutPresetsSettings: [BackupSettingRecord]?
    var readingColors: BackupReadingColorsPayload?
    var sources: [StoredSource]?
    var searchHistory: [String]?
    var rssSubscriptions: BackupRSSSubscriptionsPayload?
    var rssArticles: BackupRSSArticlesPayload?
    var pageTurnAndGesturesSettings: [BackupSettingRecord]?
    var comicAndAppearanceSettings: [BackupSettingRecord]?
    var bookshelfAndHomeSettings: [BackupSettingRecord]?
    var searchSettings: [BackupSettingRecord]?
    var speechSettings: [BackupSettingRecord]?
    var webDAVConnection: BackupWebDAVConnectionRecord?
    var localBookOriginals: [BackupLocalOriginalRecord]?

    init() {}

    /// 实际出现在载荷中的模块集合。
    var presentItems: [LocalBackupItemID] {
        let checks: [(LocalBackupItemID, Bool)] = [
            (.bookshelf, bookshelf != nil), (.bookshelfGroups, bookshelfGroups != nil),
            (.readingProgress, readingProgress != nil), (.readingHistory, readingHistory != nil),
            (.bookmarks, bookmarks != nil), (.highlights, highlights != nil),
            (.notes, notes != nil), (.customFonts, customFonts != nil),
            (.currentLayout, currentLayout != nil), (.layoutPresets, layoutPresetsSettings != nil),
            (.readingColors, readingColors != nil), (.sources, sources != nil),
            (.searchHistory, searchHistory != nil), (.rssSubscriptions, rssSubscriptions != nil),
            (.rssArticles, rssArticles != nil), (.pageTurnAndGestures, pageTurnAndGesturesSettings != nil),
            (.comicAndAppearanceSettings, comicAndAppearanceSettings != nil),
            (.bookshelfAndHomeSettings, bookshelfAndHomeSettings != nil),
            (.searchSettings, searchSettings != nil), (.speechSettings, speechSettings != nil),
            (.webDAVSettings, webDAVConnection != nil), (.localBookOriginals, localBookOriginals != nil)
        ]
        return checks.compactMap { $0.1 ? $0.0 : nil }
    }
}

/// 待写入归档的外部资产（字体、本地书原件、本地书自定义封面）。
struct LocalBackupAssetFile: Sendable {
    let archivePath: String
    let sourceURL: URL
    let maximumBytes: Int64
    /// 已在采集阶段计算过摘要时直接复用，避免对大字体或本地书原件二次全盘读盘。
    let precomputedEntry: ICloudBackupPackage.Entry?

    init(
        archivePath: String,
        sourceURL: URL,
        maximumBytes: Int64,
        precomputedEntry: ICloudBackupPackage.Entry? = nil
    ) {
        self.archivePath = archivePath
        self.sourceURL = sourceURL
        self.maximumBytes = maximumBytes
        self.precomputedEntry = precomputedEntry
    }
}

// MARK: - 写入器

enum LocalBackupArchiveWriter {
    struct PreparedArchive: Sendable {
        let includedItems: [LocalBackupItemID]
        let payloadData: Data
        let files: [String: ICloudBackupPackage.Entry]
        let assets: [LocalBackupAssetFile]
    }

    static func prepare(
        payload: LocalBackupArchivePayload,
        includedItems: [LocalBackupItemID],
        assets: [LocalBackupAssetFile]
    ) throws -> PreparedArchive {
        guard !includedItems.isEmpty else {
            throw LocalBackupArchiveError.emptySelection
        }
        guard assets.count + 2 <= LocalBackupArchiveFormat.maximumEntries else {
            throw LocalBackupArchiveError.tooLarge(String(localized: "备份文件数量超过上限。"))
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let payloadData = try encoder.encode(payload)
        guard payloadData.count <= LocalBackupArchiveFormat.maximumPayloadBytes else {
            throw LocalBackupArchiveError.tooLarge(String(localized: "结构化备份数据超过 100 MB 上限。"))
        }

        var files: [String: ICloudBackupPackage.Entry] = [:]
        // 计入清单上限与 ZIP 条目头开销（每条目本地头 30B + 中央目录头 46B + 2*文件名长度，外加 EOCD 22B），
        // 避免载荷贴近 4 GB 时实际写出归档超出 maximumArchiveBytes。
        let manifestOverhead = Int64(LocalBackupArchiveFormat.maximumManifestBytes)
            + 76 + Int64(LocalBackupArchiveFormat.manifestFileName.utf8.count * 2)
        let payloadOverhead = 76 + Int64(LocalBackupArchiveFormat.payloadFileName.utf8.count * 2)
        var totalBytes = Int64(payloadData.count) + manifestOverhead + payloadOverhead + 22
        let payloadHash = SHA256.hash(data: payloadData).map { String(format: "%02x", $0) }.joined()
        files[LocalBackupArchiveFormat.payloadFileName] = ICloudBackupPackage.Entry(
            bytes: Int64(payloadData.count),
            sha256: payloadHash
        )

        var seenPaths = Set<String>([
            LocalBackupArchiveFormat.manifestFileName,
            LocalBackupArchiveFormat.payloadFileName
        ])
        for asset in assets {
            try Task.checkCancellation()
            guard Self.isSafeArchivePath(asset.archivePath),
                  seenPaths.insert(asset.archivePath).inserted else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "归档路径无效或重复：\(asset.archivePath)"))
            }
            guard FileManager.default.fileExists(atPath: asset.sourceURL.path) else {
                throw LocalBackupArchiveError.missingAsset(String(localized: "缺少待备份的文件：\(asset.sourceURL.lastPathComponent)"))
            }
            let entry: ICloudBackupPackage.Entry
            if let precomputed = asset.precomputedEntry {
                guard precomputed.bytes <= asset.maximumBytes else {
                    throw LocalBackupArchiveError.tooLarge(
                        String(localized: "待备份文件超过大小上限：\(asset.sourceURL.lastPathComponent)")
                    )
                }
                guard precomputed.bytes >= 0, Self.isValidSHA256Hex(precomputed.sha256) else {
                    throw LocalBackupArchiveError.invalidArchive(
                        String(localized: "待备份文件摘要无效：\(asset.sourceURL.lastPathComponent)")
                    )
                }
                let liveSize: Int64
                do {
                    liveSize = Int64(try ICloudBackupPackage.regularFileSize(asset.sourceURL))
                } catch {
                    throw LocalBackupArchiveError.assetChanged(
                        String(localized: "备份期间文件状态已变更，已取消本次备份，请重试：\(asset.sourceURL.lastPathComponent)")
                    )
                }
                guard liveSize == precomputed.bytes else {
                    throw LocalBackupArchiveError.assetChanged(
                        String(localized: "备份期间文件已变更，已取消本次备份，请重试：\(asset.sourceURL.lastPathComponent)")
                    )
                }
                entry = precomputed
            } else {
                entry = try ICloudBackupPackage.digest(asset.sourceURL, limit: asset.maximumBytes)
            }
            totalBytes += entry.bytes + 76 + Int64(asset.archivePath.utf8.count * 2)
            guard totalBytes < LocalBackupArchiveFormat.maximumArchiveBytes else {
                throw LocalBackupArchiveError.tooLarge(String(localized: "备份总大小超过 4 GB 上限，请取消勾选部分大体积文件后重试。"))
            }
            files[asset.archivePath] = entry
        }

        return PreparedArchive(
            includedItems: includedItems,
            payloadData: payloadData,
            files: files,
            assets: assets
        )
    }

    /// 供自动备份去重使用的确定性内容指纹（仅依赖模块清单、载荷及资产摘要，不含 `exportedAt`）。
    static func selectiveFingerprint(
        includedItems: [LocalBackupItemID],
        files: [String: ICloudBackupPackage.Entry]
    ) -> String {
        var hash = SHA256()
        hash.update(data: Data("mtsk-selective-fingerprint-v1\n".utf8))
        hash.update(data: Data((includedItems.map(\.rawValue).joined(separator: ",") + "\n").utf8))
        for (path, entry) in files.sorted(by: { $0.key < $1.key }) {
            hash.update(data: Data("\(path)\0\(entry.bytes)\0\(entry.sha256)\n".utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func write(
        prepared: PreparedArchive,
        to destinationURL: URL,
        exportedAt: Date = Date()
    ) throws -> URL {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]

        let manifest = LocalBackupArchiveManifest(
            format: LocalBackupArchiveFormat.formatIdentifier,
            version: LocalBackupArchiveFormat.currentVersion,
            exportedAt: exportedAt,
            includedItems: prepared.includedItems,
            files: prepared.files
        )
        let manifestData = try encoder.encode(manifest)
        guard manifestData.count <= LocalBackupArchiveFormat.maximumManifestBytes else {
            throw LocalBackupArchiveError.tooLarge(String(localized: "备份清单过大。"))
        }

        try? FileManager.default.removeItem(at: destinationURL)
        do {
            var writer = try StoredZipWriter(url: destinationURL)
            try writer.add(name: LocalBackupArchiveFormat.manifestFileName, data: manifestData)
            try writer.add(name: LocalBackupArchiveFormat.payloadFileName, data: prepared.payloadData)
            for asset in prepared.assets {
                try Task.checkCancellation()
                guard let expected = prepared.files[asset.archivePath] else {
                    throw LocalBackupArchiveError.invalidArchive(
                        String(localized: "备份清单缺少待写入文件的摘要信息：\(asset.archivePath)")
                    )
                }
                guard FileManager.default.fileExists(atPath: asset.sourceURL.path) else {
                    throw LocalBackupArchiveError.missingAsset(
                        String(localized: "备份期间文件已缺失，已取消本次备份：\(asset.sourceURL.lastPathComponent)")
                    )
                }
                var actualHash = SHA256()
                let writtenBytes: Int64
                do {
                    writtenBytes = try writer.add(
                        name: asset.archivePath,
                        file: asset.sourceURL,
                        expectedSize: expected.bytes
                    ) { chunk in
                        actualHash.update(data: chunk)
                    }
                } catch LocalBookArchiveError.tooLarge {
                    throw LocalBackupArchiveError.tooLarge(
                        String(localized: "备份总大小超过 4 GB 上限，请取消勾选部分大体积文件后重试。")
                    )
                } catch LocalBookArchiveError.invalid(_) {
                    throw LocalBackupArchiveError.assetChanged(
                        String(localized: "备份期间文件已变更，已取消本次备份，请重试：\(asset.sourceURL.lastPathComponent)")
                    )
                }
                let actualSHA256 = actualHash.finalize().map { String(format: "%02x", $0) }.joined()
                guard writtenBytes == expected.bytes, actualSHA256 == expected.sha256 else {
                    throw LocalBackupArchiveError.assetChanged(
                        String(localized: "备份期间文件已变更，已取消本次备份，请重试：\(asset.sourceURL.lastPathComponent)")
                    )
                }
            }
            try writer.finish()
            return destinationURL
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            throw error
        }
    }

    private static func isValidSHA256Hex(_ sha256: String) -> Bool {
        sha256.count == 64 && sha256.allSatisfy { "0123456789abcdef".contains($0) }
    }

    static func write(
        payload: LocalBackupArchivePayload,
        includedItems: [LocalBackupItemID],
        assets: [LocalBackupAssetFile],
        to destinationURL: URL,
        exportedAt: Date = Date()
    ) throws -> URL {
        let prepared = try prepare(payload: payload, includedItems: includedItems, assets: assets)
        return try write(prepared: prepared, to: destinationURL, exportedAt: exportedAt)
    }

    static func isSafeArchivePath(_ path: String) -> Bool {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.contains("\\") else {
            return false
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        return !segments.isEmpty && segments.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

// MARK: - 读取与校验器

/// 解包并通过完整性校验后的 `.mtskarchive`；调用方负责在关闭预览/完成恢复后调用 `cleanup()`。
final class ValidatedLocalBackupArchive: @unchecked Sendable {
    let manifest: LocalBackupArchiveManifest
    let payload: LocalBackupArchivePayload
    let extractedRootURL: URL
    private let lock = NSLock()
    private var didCleanUp = false

    init(manifest: LocalBackupArchiveManifest, payload: LocalBackupArchivePayload, extractedRootURL: URL) {
        self.manifest = manifest
        self.payload = payload
        self.extractedRootURL = extractedRootURL
    }

    func assetURL(for archivePath: String) -> URL? {
        guard LocalBackupArchiveWriter.isSafeArchivePath(archivePath),
              manifest.files[archivePath] != nil else {
            return nil
        }
        let candidate = extractedRootURL.appendingPathComponent(archivePath).standardizedFileURL
        let base = extractedRootURL.standardizedFileURL.path
        guard candidate.path.hasPrefix(base + "/"),
              FileManager.default.fileExists(atPath: candidate.path) else {
            return nil
        }
        return candidate
    }

    func cleanup() {
        lock.lock()
        let shouldRemove = !didCleanUp
        didCleanUp = true
        lock.unlock()
        if shouldRemove {
            try? FileManager.default.removeItem(at: extractedRootURL)
        }
    }

    deinit {
        cleanup()
    }
}

enum LocalBackupArchiveReader {
    /// 读取并完整校验 `.mtskarchive` 文件。
    static func readAndValidateArchive(at archiveURL: URL) throws -> ValidatedLocalBackupArchive {
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("mtskarchive-read-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            try LibArchiveReader.shared.extractPublication(
                archivePath: archiveURL.path,
                to: staging,
                maximumBytes: LocalBackupArchiveFormat.maximumArchiveBytes,
                maximumEntryBytes: Int64(LocalBook.maximumImportBytes),
                maximumEntries: LocalBackupArchiveFormat.maximumEntries
            )

            let manifestURL = staging.appendingPathComponent(LocalBackupArchiveFormat.manifestFileName)
            guard FileManager.default.fileExists(atPath: manifestURL.path) else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份文件缺少清单，已停止恢复。"))
            }
            let manifestData = try ICloudBackupPackage.readBounded(
                manifestURL,
                maximumBytes: LocalBackupArchiveFormat.maximumManifestBytes
            )
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let manifest = try decoder.decode(LocalBackupArchiveManifest.self, from: manifestData)

            guard manifest.format == LocalBackupArchiveFormat.formatIdentifier,
                  (1...LocalBackupArchiveFormat.currentVersion).contains(manifest.version),
                  manifest.exportedAt.timeIntervalSince1970.isFinite,
                  manifest.files[LocalBackupArchiveFormat.payloadFileName] != nil else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份格式或版本不受支持。"))
            }

            // 校验清单中每个文件的存在性、字节数与 SHA-256。
            for (path, expected) in manifest.files {
                try Task.checkCancellation()
                guard LocalBackupArchiveWriter.isSafeArchivePath(path) else {
                    throw LocalBackupArchiveError.invalidArchive(String(localized: "备份包含非法文件路径。"))
                }
                let fileURL = staging.appendingPathComponent(path)
                guard FileManager.default.fileExists(atPath: fileURL.path) else {
                    throw LocalBackupArchiveError.invalidArchive(String(localized: "备份缺少文件：\(path)"))
                }
                let limit = assetByteLimit(for: path)
                let actual = try ICloudBackupPackage.digest(fileURL, limit: limit)
                guard actual == expected else {
                    throw LocalBackupArchiveError.invalidArchive(String(localized: "备份文件校验失败，可能已损坏：\(path)"))
                }
            }

            let payloadURL = staging.appendingPathComponent(LocalBackupArchiveFormat.payloadFileName)
            let payloadData = try ICloudBackupPackage.readBounded(
                payloadURL,
                maximumBytes: LocalBackupArchiveFormat.maximumPayloadBytes
            )
            let payload = try decoder.decode(LocalBackupArchivePayload.self, from: payloadData)

            // 严格核对 manifest.includedItems 与实际载荷完全一致且无重复。
            let declaredItems = Set(manifest.includedItems)
            guard declaredItems.count == manifest.includedItems.count else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份清单包含重复模块。"))
            }
            let actualItems = Set(payload.presentItems)
            guard !actualItems.isEmpty, declaredItems == actualItems else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份清单与实际数据内容不一致，已拒绝恢复。"))
            }

            // 校验资产引用、归属、无多余未引用文件，以及记录声明的 bytes/sha256 与清单一致。
            try validateReferencedAssets(payload: payload, manifestFiles: manifest.files)
            try validateStructuredFields(payload)

            return ValidatedLocalBackupArchive(
                manifest: manifest,
                payload: payload,
                extractedRootURL: staging
            )
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    private static func assetByteLimit(for path: String) -> Int64 {
        if path == LocalBackupArchiveFormat.payloadFileName {
            return Int64(LocalBackupArchiveFormat.maximumPayloadBytes)
        }
        if path.hasPrefix("fonts/") {
            return LocalBackupArchiveFormat.maximumFontFileBytes
        }
        if path.hasPrefix("covers/") {
            return 20 * 1024 * 1024
        }
        return Int64(LocalBook.maximumImportBytes)
    }

    private static func validateReferencedAssets(
        payload: LocalBackupArchivePayload,
        manifestFiles: [String: ICloudBackupPackage.Entry]
    ) throws {
        var referenced = Set<String>([LocalBackupArchiveFormat.payloadFileName])

        func checkHashedAsset(
            path: String,
            prefix: String,
            bytes: Int64,
            sha256: String,
            limit: Int64,
            label: String
        ) throws {
            guard path.hasPrefix(prefix),
                  LocalBackupArchiveWriter.isSafeArchivePath(path),
                  referenced.insert(path).inserted else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "\(label)路径无效或重复：\(path)"))
            }
            guard let entry = manifestFiles[path],
                  entry.bytes == bytes, entry.sha256 == sha256, entry.bytes <= limit else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "\(label)校验信息不匹配：\(path)"))
            }
        }

        for font in payload.customFonts ?? [] {
            try checkHashedAsset(
                path: font.archivePath, prefix: "fonts/", bytes: font.bytes,
                sha256: font.sha256, limit: LocalBackupArchiveFormat.maximumFontFileBytes,
                label: String(localized: "字体资源")
            )
        }
        for book in payload.localBookOriginals ?? [] {
            try checkHashedAsset(
                path: book.archivePath, prefix: "books/", bytes: book.bytes,
                sha256: book.sha256, limit: Int64(LocalBook.maximumImportBytes),
                label: String(localized: "本地书原件")
            )
        }
        func checkCover(_ path: String, online: Bool) throws {
            guard path.hasPrefix("covers/"), path.hasPrefix("covers/online/") == online,
                  LocalBackupArchiveWriter.isSafeArchivePath(path) else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "封面路径无效：\(path)"))
            }
            // 在线书可以共用同一张按内容去重的封面。
            guard referenced.insert(path).inserted || online else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "本地书封面路径重复：\(path)"))
            }
            guard let entry = manifestFiles[path], entry.bytes > 0, entry.bytes <= assetByteLimit(for: path) else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "封面文件缺失或超出上限：\(path)"))
            }
        }
        for book in payload.bookshelf?.localMetadata ?? [] {
            if let path = book.customCoverArchivePath { try checkCover(path, online: false) }
        }
        for extra in payload.bookshelf?.onlineExtras ?? [] {
            if let path = extra.customCoverArchivePath { try checkCover(path, online: true) }
        }

        let extraFiles = Set(manifestFiles.keys).subtracting(referenced)
        guard extraFiles.isEmpty else {
            throw LocalBackupArchiveError.invalidArchive(String(localized: "备份包含未被引用的额外文件：\(extraFiles.sorted().first ?? "")"))
        }
    }

    /// 归档层仅保留容器/结构/边界/时间戳校验；设置白名单、范围、WebDAV 与 RSS 业务校验统一在 `LocalBackupRestorePlanBuilder.validateAndNormalize` 执行一次。
    private static func validateStructuredFields(_ payload: LocalBackupArchivePayload) throws {
        if let layout = payload.currentLayout {
            if let dayJSON = layout.globalDayLayoutJSON, !isJSONObjectDictionary(dayJSON) {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的日间排版数据已损坏。"))
            }
            if let nightJSON = layout.globalNightLayoutJSON, !isJSONObjectDictionary(nightJSON) {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的夜间排版数据已损坏。"))
            }
        }
        for font in payload.customFonts ?? [] {
            let ext = font.fileExtension.lowercased()
            guard !font.postScriptName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !font.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ["ttf", "otf", "ttc"].contains(ext) else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的字体元数据无效：\(font.title)"))
            }
        }
        for book in payload.localBookOriginals ?? [] {
            guard !book.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  LocalBook.Format(rawValue: book.formatRaw) != nil,
                  book.importedAt.timeIntervalSince1970.isFinite else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的本地书原件元数据无效：\(book.title)"))
            }
        }
        for entry in payload.readingHistory ?? [] {
            guard !entry.bookID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  entry.createdAt.timeIntervalSince1970.isFinite,
                  entry.updatedAt.timeIntervalSince1970.isFinite else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的阅读历史数据无效。"))
            }
        }
        for entry in payload.bookmarks ?? [] {
            guard !entry.bookID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  entry.pageIndex >= 0,
                  entry.createdAt.timeIntervalSince1970.isFinite,
                  entry.updatedAt.timeIntervalSince1970.isFinite else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的书签数据无效。"))
            }
        }
        for entry in payload.highlights ?? [] {
            guard !entry.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !entry.bookID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  entry.chapterIndex >= 0, entry.utf16Location >= 0, entry.utf16Length >= 0,
                  entry.createdAt.timeIntervalSince1970.isFinite,
                  entry.updatedAt.timeIntervalSince1970.isFinite else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的划线数据无效。"))
            }
        }
        for entry in payload.notes ?? [] {
            guard !entry.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !entry.bookID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  entry.chapterIndex >= 0, entry.utf16Location >= 0, entry.utf16Length >= 0,
                  entry.createdAt.timeIntervalSince1970.isFinite,
                  entry.updatedAt.timeIntervalSince1970.isFinite else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的笔记数据无效。"))
            }
        }
        if let searchHistory = payload.searchHistory {
            guard searchHistory.count <= BackupSettingFormatLimits.maxSearchHistoryCount,
                  searchHistory.allSatisfy({ $0.utf8.count <= BackupSettingFormatLimits.maxSearchKeywordBytes }) else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的搜索历史超出限制。"))
            }
        }
        if let customJSON = payload.bookshelfGroups?.customGroupsJSON, !customJSON.isEmpty {
            guard let data = customJSON.data(using: .utf8),
                  (try? JSONSerialization.jsonObject(with: data)) != nil else {
                throw LocalBackupArchiveError.invalidArchive(String(localized: "备份中的书架分组数据已损坏。"))
            }
        }
    }

    private static func isJSONObjectDictionary(_ json: String) -> Bool {
        guard let data = json.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            return false
        }
        return true
    }

    /// 检测一个文件的前几个字节是否为 ZIP 容器（`PK\x03\x04`）。
    static func isZipFile(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count == 4 else { return false }
        return header == Data([0x50, 0x4B, 0x03, 0x04])
    }
}
