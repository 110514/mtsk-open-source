import Foundation
import CryptoKit

enum ICloudBackupError: LocalizedError {
    case unavailable, invalid, accountChanged, busy, downloadPending

    var errorDescription: String? {
        switch self {
        case .unavailable: return "无法访问 iCloud Drive，请检查 Apple 账户、iCloud Drive 开关和应用的 iCloud 权限。"
        case .invalid: return "备份不完整、已损坏或超过大小限制，未开始恢复。"
        case .accountChanged: return "iCloud 账户已变化，请刷新备份列表后重试。"
        case .busy: return "另一个备份任务正在进行，请稍后重试。"
        case .downloadPending: return "备份仍在从 iCloud 下载，请稍后重试。"
        }
    }
}

/// Legacy `.mtskicloud` package validation & shared bounded file/digest helpers.
enum ICloudBackupPackage {
    static let fileExtension = "mtskicloud"
    static let dataName = "data.mtskbackup"
    static let booksName = "localbooks.zip"
    static let manifestName = "snapshot.json"
    static let maximumDataBytes = 100 * 1024 * 1024

    /// The immutable name declares the optional ZIP, so upload status can be checked
    /// from metadata even on another device without downloading the manifest.
    static func uploadPayloadNames(packageName: String) -> [String] {
        packageName.hasPrefix("mtsk-data-") ? [manifestName, dataName] : [manifestName, dataName, booksName]
    }

    struct Entry: Codable, Equatable, Sendable {
        let bytes: Int64
        let sha256: String
    }

    struct Manifest: Codable, Equatable, Sendable {
        let version: Int
        let createdAt: Date
        let files: [String: Entry]
    }

    static func readBounded(_ url: URL, maximumBytes: Int) throws -> Data {
        let size = try regularFileSize(url)
        guard size <= maximumBytes else { throw ICloudBackupError.invalid }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        data.reserveCapacity(size)
        while true {
            try Task.checkCancellation()
            let remaining = maximumBytes + 1 - data.count
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: min(256 * 1024, remaining))
            }
            guard let chunk, !chunk.isEmpty else { break }
            data.append(chunk)
            guard data.count <= maximumBytes else { throw ICloudBackupError.invalid }
        }
        guard data.count <= maximumBytes, data.count == size else { throw ICloudBackupError.invalid }
        return data
    }

    static func regularFileSize(_ url: URL) throws -> Int {
        // URL resource values may be cached across atomic replacements. Query live attributes.
        let values = try FileManager.default.attributesOfItem(atPath: url.path)
        guard values[.type] as? FileAttributeType == .typeRegular,
              let size = (values[.size] as? NSNumber)?.intValue, size >= 0 else {
            throw ICloudBackupError.invalid
        }
        return size
    }

    static func digest(_ url: URL, limit: Int64) throws -> Entry {
        guard try regularFileSize(url) <= limit else { throw ICloudBackupError.invalid }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        var total: Int64 = 0
        while true {
            try Task.checkCancellation()
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: 256 * 1024)
            }
            guard let chunk, !chunk.isEmpty else { break }
            total += Int64(chunk.count)
            guard total <= limit else { throw ICloudBackupError.invalid }
            hash.update(data: chunk)
        }
        return Entry(bytes: total, sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    /// Validate all payloads before applying the first database or local-library mutation.
    static func readManifest(_ package: URL) throws -> Manifest {
        let root = try package.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard root.isDirectory == true, root.isSymbolicLink != true else { throw ICloudBackupError.invalid }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(Manifest.self, from: readBounded(package.appendingPathComponent(manifestName), maximumBytes: 64 * 1024))
        guard manifest.version == 1, manifest.createdAt.timeIntervalSince1970.isFinite,
              manifest.files[dataName] != nil,
              Set(manifest.files.keys).isSubset(of: [dataName, booksName]) else { throw ICloudBackupError.invalid }
        for (name, entry) in manifest.files {
            let maximum = name == dataName ? Int64(maximumDataBytes) : LocalBookArchive.maximumArchiveBytes
            guard entry.bytes >= 0, entry.bytes <= maximum, entry.sha256.count == 64,
                  entry.sha256.allSatisfy({ "0123456789abcdef".contains($0) }) else { throw ICloudBackupError.invalid }
        }
        return manifest
    }

    static func validate(_ package: URL) throws -> Manifest {
        let manifest = try readManifest(package)
        for (name, entry) in manifest.files {
            guard try digest(package.appendingPathComponent(name), limit: entry.bytes) == entry else { throw ICloudBackupError.invalid }
        }
        return manifest
    }
}
