import CLibArchive
import Darwin
import Foundation

public enum LibArchiveError: Error, Equatable, Sendable {
    case openFailed(String)
    case readFailed(String)
    case passphraseRequired(String)
    case unsupportedEncryption(String)
    case invalidPassphrase(String)
    case unsafeEntryPath(String)
    case limitExceeded(String)
}

/// Caps for archives from untrusted input. Header sizes can lie, so the
/// byte limits are checked against the data libarchive actually produces.
public struct LibArchiveLimits: Equatable, Sendable {
    public let maximumBytes: Int64
    public let maximumEntryBytes: Int64
    public let maximumEntries: Int

    public init(maximumBytes: Int64, maximumEntryBytes: Int64, maximumEntries: Int) {
        self.maximumBytes = maximumBytes
        self.maximumEntryBytes = maximumEntryBytes
        self.maximumEntries = maximumEntries
    }
}

public struct LibArchiveEntry: Equatable, Sendable {
    public let name: String
    public let data: Data

    public init(name: String, data: Data) {
        self.name = name
        self.data = data
    }
}

public final class LibArchiveReader: @unchecked Sendable {
    public static let shared = LibArchiveReader()

    public init() {}

    public func readEntries(
        archivePath: String,
        password: String? = nil,
        limits: LibArchiveLimits? = nil,
        includeEntry: ((String) -> Bool)? = nil
    ) throws -> [LibArchiveEntry] {
        let archive = try openArchive(path: archivePath, password: password)
        defer { archive_read_free(archive) }

        var budget = ExtractionBudget(limits)
        var entries: [LibArchiveEntry] = []
        while true {
            let next = try readNextHeader(from: archive, passwordWasProvided: hasPassword(password))
            guard let entry = next else { break }
            try budget.admitEntry()
            guard let name = entryName(entry), !isDirectory(entry) else {
                archive_read_data_skip(archive)
                continue
            }
            if let includeEntry, !includeEntry(name) {
                archive_read_data_skip(archive)
                continue
            }
            let data = try readCurrentEntryData(
                from: archive,
                passwordWasProvided: hasPassword(password),
                budget: &budget
            )
            entries.append(LibArchiveEntry(name: name, data: data))
        }
        return entries
    }

    @discardableResult
    public func extract(
        archivePath: String,
        to destination: URL,
        password: String? = nil,
        limits: LibArchiveLimits? = nil,
        includeEntry: ((String) -> Bool)? = nil
    ) throws -> [URL] {
        let archive = try openArchive(path: archivePath, password: password)
        defer { archive_read_free(archive) }

        let root = destination.standardizedFileURL.resolvingSymlinksInPath()
        var budget = ExtractionBudget(limits)
        var extracted: [URL] = []
        while true {
            let next = try readNextHeader(from: archive, passwordWasProvided: hasPassword(password))
            guard let entry = next else { break }
            try budget.admitEntry()
            guard let name = entryName(entry) else {
                archive_read_data_skip(archive)
                continue
            }
            if let includeEntry, !includeEntry(name) {
                archive_read_data_skip(archive)
                continue
            }
            let outputURL = try safeDestination(for: name, under: root)
            if isDirectory(entry) {
                try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
                continue
            }
            let data = try readCurrentEntryData(
                from: archive,
                passwordWasProvided: hasPassword(password),
                budget: &budget
            )
            try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: outputURL, options: [.atomic])
            extracted.append(outputURL)
        }
        return extracted
    }

    /// Bounded streaming extraction for user-imported publications. Existing JS APIs
    /// keep their contract; this entry point never buffers a whole book in memory.
    public func extractPublication(archivePath: String, to destination: URL,
                                   maximumBytes: Int64 = 1_073_741_824,
                                   maximumEntryBytes: Int64 = 67_108_864,
                                   maximumEntries: Int = 20_000,
                                   onBytesWritten: ((Int64) -> Void)? = nil) throws {
        let archive = try openArchive(path: archivePath, password: nil)
        defer { archive_read_free(archive) }
        let root = destination.resolvingSymlinksInPath()
        let manager = FileManager.default
        var preparedDirectories = Set<String>()
        func prepareDirectory(_ directory: URL) throws {
            if preparedDirectories.insert(directory.path).inserted {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }

        var total: Int64 = 0
        var count = 0
        var seen = Set<String>()
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while let entry = try readNextHeader(from: archive, passwordWasProvided: false) {
            try Task.checkCancellation()
            count += 1
            guard count <= maximumEntries, let name = entryName(entry),
                  !name.hasPrefix("/"), !name.contains("\\"),
                  archive_entry_symlink(entry) == nil, archive_entry_hardlink(entry) == nil else {
                throw LibArchiveError.readFailed("Unsupported or excessive archive entries")
            }
            let output = try safeDestination(for: name, under: root)
            guard seen.insert(output.path).inserted else {
                throw LibArchiveError.readFailed("Duplicate archive entry")
            }
            if isDirectory(entry) {
                try prepareDirectory(output)
                archive_read_data_skip(archive)
                continue
            }
            guard archive_entry_filetype(entry) == 0o100000,
                  archive_entry_size(entry) <= maximumEntryBytes else {
                throw LibArchiveError.readFailed("Unsupported or oversized archive entry")
            }
            try prepareDirectory(output.deletingLastPathComponent())
            guard manager.createFile(atPath: output.path, contents: nil) else {
                throw LibArchiveError.readFailed("Cannot create archive entry")
            }
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            var entryBytes: Int64 = 0
            while true {
                try Task.checkCancellation()
                let bytesRead = try buffer.withUnsafeMutableBytes { bytes in
                    let n = archive_read_data(archive, bytes.baseAddress, bytes.count)
                    guard n >= 0 else { throw LibArchiveError.readFailed(errorMessage(from: archive, fallback: "Invalid EPUB archive")) }
                    guard n > 0 else { return 0 }
                    total += Int64(n)
                    entryBytes += Int64(n)
                    guard total <= maximumBytes, entryBytes <= maximumEntryBytes else {
                        throw LibArchiveError.readFailed("Publication exceeds extraction limits")
                    }
                    if let base = bytes.baseAddress {
                        try handle.write(contentsOf: Data(bytesNoCopy: base, count: n, deallocator: .none))
                    }
                    return n
                }
                if bytesRead == 0 { break }
                onBytesWritten?(total)
            }
        }
    }

    /// ZIP 中央目录只用于进度和空间预估，提取时仍按实际写入字节检查上限。
    public func publicationSizeEstimate(archivePath: String, maximumBytes: Int64,
                                        maximumEntryBytes: Int64 = 67_108_864,
                                        maximumEntries: Int = 20_000) throws -> Int64? {
        let archive = try openArchive(path: archivePath, password: nil, seekableZIP: true)
        defer { archive_read_free(archive) }
        var total: Int64 = 0
        var count = 0
        while let entry = try readNextHeader(from: archive, passwordWasProvided: false) {
            try Task.checkCancellation()
            count += 1
            guard count <= maximumEntries else { return nil }
            if !isDirectory(entry) {
                let size = archive_entry_size(entry)
                guard archive_entry_size_is_set(entry) != 0, size >= 0,
                      size <= maximumEntryBytes, size <= maximumBytes - total else { return nil }
                total += size
            }
            guard archive_read_data_skip(archive) == archiveOK else { return nil }
        }
        return total
    }

    public func listEntryNames(
        archivePath: String,
        password: String? = nil,
        maximumEntries: Int = 30_000
    ) throws -> [String] {
        let archive = try openArchive(path: archivePath, password: password)
        defer { archive_read_free(archive) }

        var names: [String] = []
        while let entry = try readNextHeader(from: archive, passwordWasProvided: hasPassword(password)) {
            guard names.count < maximumEntries else {
                throw LibArchiveError.limitExceeded("Archive has more than \(maximumEntries) entries")
            }
            if let name = entryName(entry) {
                names.append(name)
            }
            archive_read_data_skip(archive)
        }
        return names
    }

    private func openArchive(path: String, password: String?, seekableZIP: Bool = false) throws -> OpaquePointer {
        guard let archive = archive_read_new() else {
            throw LibArchiveError.openFailed("archive_read_new failed")
        }

        if seekableZIP {
            archive_read_support_format_zip_seekable(archive)
        } else {
            archive_read_support_filter_all(archive)
            archive_read_support_format_all(archive)
        }

        if let password = normalizedPassword(password) {
            archive_read_add_passphrase(archive, password)
        }

        let status = archive_read_open_filename(archive, path, 64 * 1024)
        guard status == archiveOK else {
            let message = errorMessage(from: archive, fallback: "archive_read_open_filename failed")
            archive_read_free(archive)
            throw mapReadError(status: status, message: message, passwordWasProvided: hasPassword(password))
        }
        return archive
    }

    private func readNextHeader(from archive: OpaquePointer, passwordWasProvided: Bool) throws -> OpaquePointer? {
        var entry: OpaquePointer?
        let status = archive_read_next_header(archive, &entry)
        if status == archiveEOF {
            return nil
        }
        guard status == archiveOK, let entry else {
            throw mapReadError(
                status: status,
                message: errorMessage(from: archive, fallback: "archive_read_next_header failed"),
                passwordWasProvided: passwordWasProvided
            )
        }
        return entry
    }

    private func readCurrentEntryData(
        from archive: OpaquePointer,
        passwordWasProvided: Bool,
        budget: inout ExtractionBudget
    ) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return 0 }
                return archive_read_data(archive, baseAddress, rawBuffer.count)
            }
            if bytesRead == 0 {
                return data
            }
            guard bytesRead > 0 else {
                throw mapReadError(
                    status: Int32(bytesRead),
                    message: errorMessage(from: archive, fallback: "archive_read_data failed"),
                    passwordWasProvided: passwordWasProvided
                )
            }
            data.append(buffer, count: bytesRead)
            try budget.consume(bytesRead, entryBytes: Int64(data.count))
        }
    }

    private func entryName(_ entry: OpaquePointer) -> String? {
        if let utf8 = archive_entry_pathname_utf8(entry) {
            return String(cString: utf8)
        }
        if let raw = archive_entry_pathname(entry) {
            return String(cString: raw)
        }
        return nil
    }

    private func isDirectory(_ entry: OpaquePointer) -> Bool {
        archive_entry_filetype(entry) == aeIFDIR
    }

    private func safeDestination(for entryName: String, under directory: URL) throws -> URL {
        // Normalize relative components before appending to the root. Foundation's
        // URL standardization can spell the same iOS sandbox as /var or /private/var;
        // constructing from a single root avoids comparing those aliases as strings.
        guard !entryName.hasPrefix("/") else { throw LibArchiveError.unsafeEntryPath(entryName) }
        var components: [String] = []
        for part in entryName.split(separator: "/") {
            if part == "." { continue }
            if part == ".." {
                guard !components.isEmpty else { throw LibArchiveError.unsafeEntryPath(entryName) }
                components.removeLast()
            } else { components.append(String(part)) }
        }
        var outputURL = directory
        for component in components {
            outputURL.appendPathComponent(component)
            // Reject existing links too; an archive must not escape through a link
            // already present in the extraction directory (including dangling links).
            let isLink = outputURL.withUnsafeFileSystemRepresentation { path in
                guard let path else { return false }
                var info = stat()
                return lstat(path, &info) == 0 && info.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK)
            }
            if isLink {
                throw LibArchiveError.unsafeEntryPath(entryName)
            }
        }
        return outputURL
    }

    private func normalizedPassword(_ password: String?) -> String? {
        let trimmed = password?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private func hasPassword(_ password: String?) -> Bool {
        normalizedPassword(password) != nil
    }

    private func errorMessage(from archive: OpaquePointer, fallback: String) -> String {
        guard let error = archive_error_string(archive) else {
            return fallback
        }
        return String(cString: error)
    }

    private func mapReadError(status: Int32, message: String, passwordWasProvided: Bool) -> LibArchiveError {
        let lowercased = message.lowercased()
        if lowercased.contains("passphrase") || lowercased.contains("password") {
            return passwordWasProvided ? .invalidPassphrase(message) : .passphraseRequired(message)
        }
        if lowercased.contains("encrypted") || lowercased.contains("encryption") {
            return .unsupportedEncryption(message)
        }
        if passwordWasProvided, status == archiveFailed {
            return .invalidPassphrase(message)
        }
        return .readFailed(message)
    }
}

/// Running totals for one archive pass; without limits it never trips.
private struct ExtractionBudget {
    let limits: LibArchiveLimits?
    private var entries = 0
    private var totalBytes: Int64 = 0

    init(_ limits: LibArchiveLimits?) {
        self.limits = limits
    }

    mutating func admitEntry() throws {
        guard let limits else { return }
        entries += 1
        guard entries <= limits.maximumEntries else {
            throw LibArchiveError.limitExceeded("Archive has more than \(limits.maximumEntries) entries")
        }
    }

    mutating func consume(_ count: Int, entryBytes: Int64) throws {
        guard let limits else { return }
        totalBytes += Int64(count)
        guard entryBytes <= limits.maximumEntryBytes, totalBytes <= limits.maximumBytes else {
            throw LibArchiveError.limitExceeded("Archive exceeds extraction limits")
        }
    }
}

private let archiveOK: Int32 = 0
private let archiveEOF: Int32 = 1
private let archiveFailed: Int32 = -25
private let aeIFDIR: mode_t = 0o040000
