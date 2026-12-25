import Foundation
import CryptoKit

struct ICloudBackupRecord: Identifiable, Equatable, Sendable {
    enum Format: Equatable, Sendable {
        case selectiveArchive
        case legacyPackage
    }

    let url: URL
    let modifiedAt: Date
    let isUploaded: Bool
    let uploadError: String?
    var id: String { url.lastPathComponent }

    var format: Format {
        url.pathExtension.lowercased() == LocalBackupArchiveFormat.fileExtension
            ? .selectiveArchive : .legacyPackage
    }

    /// 无需下载即可从命名识别是否含本地书原件；`nil` 表示自定义命名的 `.mtskarchive`，需在恢复预览时按清单展示。
    var includesLocalBooks: Bool? {
        switch format {
        case .legacyPackage:
            return !id.hasPrefix("mtsk-data-")
        case .selectiveArchive:
            if id.hasPrefix("mtsk-archive-books-") { return true }
            if id.hasPrefix("mtsk-archive-data-") { return false }
            return nil
        }
    }
}

@MainActor
final class ICloudBackupStore: ObservableObject {
    struct MetadataUploadState: Sendable {
        let uploaded: Bool
        let isRemotePlaceholder: Bool
        let uploadError: String?
    }

    nonisolated static let containerIdentifier = "iCloud.com.mantou.mtsk"
    @Published private(set) var records: [ICloudBackupRecord] = []
    @Published private(set) var isSearching = false
    @Published private(set) var accountID: String?
    private(set) var directory: URL?
    private var query: NSMetadataQuery?
    private var queryObservers: [NSObjectProtocol] = []
    private var accountObserver: NSObjectProtocol?
    private var generation = 0
    private var metadataUploadStates: [String: MetadataUploadState] = [:]
    private var uploadRefreshTask: Task<Void, Never>?
    private var isUploadPollingActive = false
    private var consecutivePendingPolls = 0
    private let accountProvider: @Sendable () -> String?
    private let containerProvider: @Sendable () async -> URL?

    init(accountProvider: @escaping @Sendable () -> String? = ICloudBackupStore.currentAccountID,
         containerProvider: @escaping @Sendable () async -> URL? = {
             await Task.detached(priority: .utility) {
                 FileManager.default.url(forUbiquityContainerIdentifier: ICloudBackupStore.containerIdentifier)
             }.value
         }) {
        self.accountProvider = accountProvider
        self.containerProvider = containerProvider
        accountObserver = NotificationCenter.default.addObserver(forName: .NSUbiquityIdentityDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.disconnect()
                // Only the entitlement-checked controller may reconnect.
            }
        }
    }

    deinit {
        uploadRefreshTask?.cancel()
        if let accountObserver { NotificationCenter.default.removeObserver(accountObserver) }
        queryObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    nonisolated static func currentAccountID() -> String? {
        guard let token = FileManager.default.ubiquityIdentityToken,
              let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func disconnect() {
        generation += 1
        uploadRefreshTask?.cancel()
        uploadRefreshTask = nil
        consecutivePendingPolls = 0
        metadataUploadStates = [:]
        query?.stop()
        query = nil
        queryObservers.forEach { NotificationCenter.default.removeObserver($0) }
        queryObservers = []
        records = []
        directory = nil
        accountID = nil
        isSearching = false
    }

    func connect() async throws {
        guard let account = accountProvider() else {
            disconnect()
            throw ICloudBackupError.unavailable
        }
        if accountID == account, directory != nil, query != nil {
            // 首次 gathering 未完成前不提前 collectResults，避免过早清掉 isSearching 闪现空列表。
            if !isSearching { collectResults() }
            return
        }
        disconnect()
        let expectedGeneration = generation
        let root = await containerProvider()
        guard accountProvider() == account, generation == expectedGeneration else { throw ICloudBackupError.accountChanged }
        guard let root else { throw ICloudBackupError.unavailable }
        let folder = root.appendingPathComponent("Documents/Backups", isDirectory: true)
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }.value
        guard accountProvider() == account, generation == expectedGeneration else { throw ICloudBackupError.accountChanged }
        directory = folder
        accountID = account
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        query.predicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
            NSPredicate(format: "%K LIKE %@", NSMetadataItemFSNameKey, "*." + LocalBackupArchiveFormat.fileExtension),
            NSPredicate(format: "%K LIKE %@", NSMetadataItemFSNameKey, "*." + ICloudBackupPackage.fileExtension)
        ])
        for name in [Notification.Name.NSMetadataQueryDidFinishGathering, Notification.Name.NSMetadataQueryDidUpdate] {
            queryObservers.append(NotificationCenter.default.addObserver(forName: name, object: query, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.collectResults() }
            })
        }
        self.query = query
        isSearching = true
        guard query.start() else {
            disconnect()
            throw ICloudBackupError.unavailable
        }
    }

    private func collectResults() {
        guard let query, let directory, accountID == accountProvider() else { return }
        query.disableUpdates()
        defer { query.enableUpdates() }
        let previous = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0.isUploaded) })
        metadataUploadStates = [:]
        records = query.results.compactMap { item -> ICloudBackupRecord? in
            guard let item = item as? NSMetadataItem,
                  let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL,
                  url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL else { return nil }
            let ext = url.pathExtension.lowercased()
            guard ext == LocalBackupArchiveFormat.fileExtension || ext == ICloudBackupPackage.fileExtension else { return nil }
            let metadataUploaded = item.value(forAttribute: NSMetadataUbiquitousItemIsUploadedKey) as? Bool ?? false
            let downloadingStatus = item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
            let isRemotePlaceholder = downloadingStatus == NSMetadataUbiquitousItemDownloadingStatusNotDownloaded
            let uploadError = (item.value(forAttribute: NSMetadataUbiquitousItemUploadingErrorKey) as? Error)?.localizedDescription
            metadataUploadStates[url.lastPathComponent] = MetadataUploadState(
                uploaded: metadataUploaded,
                isRemotePlaceholder: isRemotePlaceholder,
                uploadError: uploadError
            )
            let isSelective = ext == LocalBackupArchiveFormat.fileExtension
            let initialUploaded = uploadError == nil && (
                previous[url.lastPathComponent] == true
                    || (isSelective && (metadataUploaded || isRemotePlaceholder))
            )
            return ICloudBackupRecord(
                url: url,
                modifiedAt: item.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date ?? .distantPast,
                isUploaded: initialUploaded,
                uploadError: uploadError
            )
        }.sorted { $0.modifiedAt > $1.modifiedAt }
        isSearching = false
        refreshUploadStates()
    }

    nonisolated static func isSingleFileUploadComplete(
        metadataUploaded: Bool,
        fileUploaded: Bool,
        isRemotePlaceholder: Bool,
        uploadError: String? = nil
    ) -> Bool {
        guard uploadError == nil else { return false }
        return metadataUploaded || fileUploaded || isRemotePlaceholder
    }

    nonisolated static func isUploadComplete(
        directoryUploaded: Bool,
        directoryIsRemotePlaceholder: Bool = false,
        packageName: String,
        uploadedFiles: Set<String>,
        inspectedLocalFileCount: Int? = nil,
        uploadError: String? = nil
    ) -> Bool {
        guard uploadError == nil else { return false }
        let required = ICloudBackupPackage.uploadPayloadNames(packageName: packageName)
        if required.allSatisfy(uploadedFiles.contains) {
            return true
        }
        // 跨设备尚未拉取目录内容时，本机还没有载荷文件或占位项；此时目录本身已被 iCloud 确认即视为云端已上传。
        if inspectedLocalFileCount == 0, directoryUploaded || directoryIsRemotePlaceholder {
            return true
        }
        return false
    }

    private nonisolated static func inspectUbiquitousFile(
        named name: String,
        in parentURL: URL
    ) -> (foundOnDisk: Bool, isUploaded: Bool, isRemotePlaceholder: Bool, uploadError: String?) {
        let directURL = URL(fileURLWithPath: parentURL.appendingPathComponent(name).path)
        let placeholderURL = URL(fileURLWithPath: parentURL.appendingPathComponent(".\(name).icloud").path)
        let targetURL: URL
        let foundPlaceholder: Bool
        if FileManager.default.fileExists(atPath: directURL.path) {
            targetURL = directURL
            foundPlaceholder = false
        } else if FileManager.default.fileExists(atPath: placeholderURL.path) {
            targetURL = placeholderURL
            foundPlaceholder = true
        } else {
            return (false, false, false, nil)
        }
        let keys: Set<URLResourceKey> = [
            .ubiquitousItemIsUploadedKey,
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemUploadingErrorKey
        ]
        let values = try? targetURL.resourceValues(forKeys: keys)
        let uploadError = values?.ubiquitousItemUploadingError?.localizedDescription
        let isRemotePlaceholder = foundPlaceholder || values?.ubiquitousItemDownloadingStatus == .notDownloaded
        let isUploaded = uploadError == nil && (values?.ubiquitousItemIsUploaded == true || isRemotePlaceholder)
        return (true, isUploaded, isRemotePlaceholder, uploadError)
    }

    nonisolated static func inspectRecordUploadState(
        url: URL,
        id: String,
        format: ICloudBackupRecord.Format,
        meta: MetadataUploadState?
    ) -> (isUploaded: Bool, uploadError: String?)? {
        if format == .selectiveArchive {
            let state = inspectUbiquitousFile(
                named: id,
                in: url.deletingLastPathComponent()
            )
            let uploadError = meta?.uploadError ?? state.uploadError
            let isUploaded = isSingleFileUploadComplete(
                metadataUploaded: meta?.uploaded == true,
                fileUploaded: state.isUploaded,
                isRemotePlaceholder: meta?.isRemotePlaceholder == true || state.isRemotePlaceholder,
                uploadError: uploadError
            )
            return (isUploaded, uploadError)
        }

        let dirKeys: Set<URLResourceKey> = [
            .ubiquitousItemIsUploadedKey,
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemUploadingErrorKey
        ]
        let dirURL = URL(fileURLWithPath: url.path)
        let dirValues = try? dirURL.resourceValues(forKeys: dirKeys)
        let directoryUploaded = meta?.uploaded == true
            || dirValues?.ubiquitousItemIsUploaded == true
        let directoryIsRemotePlaceholder = meta?.isRemotePlaceholder == true
            || dirValues?.ubiquitousItemDownloadingStatus == .notDownloaded
        var uploadError = meta?.uploadError ?? dirValues?.ubiquitousItemUploadingError?.localizedDescription
        var uploaded: Set<String> = []
        var inspectedCount = 0
        for name in ICloudBackupPackage.uploadPayloadNames(packageName: id) {
            guard !Task.isCancelled else { return nil }
            let state = inspectUbiquitousFile(named: name, in: url)
            if state.foundOnDisk { inspectedCount += 1 }
            if state.isUploaded { uploaded.insert(name) }
            if uploadError == nil, let payloadError = state.uploadError {
                uploadError = payloadError
            }
        }
        let isUploaded = isUploadComplete(
            directoryUploaded: directoryUploaded,
            directoryIsRemotePlaceholder: directoryIsRemotePlaceholder,
            packageName: id,
            uploadedFiles: uploaded,
            inspectedLocalFileCount: inspectedCount,
            uploadError: uploadError
        )
        return (isUploaded, uploadError)
    }

    /// 实时核验云端备份目录中指定文件名是否已确认上传，供冷启动/后台自动备份去重使用，
    /// 不依赖 `NSMetadataQuery` 是否已完成首次 gathering。
    func isBackupUploaded(named fileName: String) async -> Bool {
        guard !fileName.isEmpty, !fileName.contains("/"), !fileName.contains("\\"),
              fileName != ".", fileName != ".." else {
            return false
        }
        if let existing = records.first(where: { $0.id == fileName }),
           existing.isUploaded, existing.uploadError == nil {
            return true
        }
        guard let directory, let expectedAccount = accountID, accountProvider() == expectedAccount else {
            return false
        }
        let ext = (fileName as NSString).pathExtension.lowercased()
        let format: ICloudBackupRecord.Format
        if ext == LocalBackupArchiveFormat.fileExtension {
            format = .selectiveArchive
        } else if ext == ICloudBackupPackage.fileExtension {
            format = .legacyPackage
        } else {
            return false
        }
        let targetURL = directory.appendingPathComponent(fileName, isDirectory: format == .legacyPackage)
        let meta = metadataUploadStates[fileName]
        let accountProvider = accountProvider
        let work = Task.detached(priority: .utility) { () -> Bool in
            guard !Task.isCancelled, accountProvider() == expectedAccount else { return false }
            if format == .selectiveArchive {
                let state = Self.inspectUbiquitousFile(named: fileName, in: directory)
                guard state.foundOnDisk || meta != nil else { return false }
                let uploadError = meta?.uploadError ?? state.uploadError
                return Self.isSingleFileUploadComplete(
                    metadataUploaded: meta?.uploaded == true,
                    fileUploaded: state.isUploaded,
                    isRemotePlaceholder: meta?.isRemotePlaceholder == true || state.isRemotePlaceholder,
                    uploadError: uploadError
                )
            }
            let dirExists = FileManager.default.fileExists(atPath: targetURL.path)
                || FileManager.default.fileExists(atPath: directory.appendingPathComponent(".\(fileName).icloud").path)
            guard dirExists || meta != nil else { return false }
            guard let status = Self.inspectRecordUploadState(
                url: targetURL,
                id: fileName,
                format: .legacyPackage,
                meta: meta
            ) else { return false }
            return status.isUploaded && status.uploadError == nil
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    /// 控制待上传记录的主动轮询：仅在 iCloud 备份详情页可见期间启用，离开页面后停止后台定时扫盘。
    func setUploadPollingActive(_ active: Bool) {
        guard isUploadPollingActive != active else { return }
        isUploadPollingActive = active
        if active {
            consecutivePendingPolls = 0
            if records.contains(where: { !$0.isUploaded && $0.uploadError == nil }) {
                refreshUploadStates()
            }
        } else {
            uploadRefreshTask?.cancel()
            uploadRefreshTask = nil
        }
    }

    /// 有限退避轮询间隔：前 10 次每 3 秒、11~20 次每 10 秒、21~30 次每 30 秒，满 30 次停止主动轮询。
    nonisolated static func nextUploadPollDelayNanoseconds(pollCount: Int) -> UInt64? {
        switch pollCount {
        case 0..<10: return 3_000_000_000
        case 10..<20: return 10_000_000_000
        case 20..<30: return 30_000_000_000
        default: return nil
        }
    }

    /// Plain iCloud directories may leave `NSMetadataUbiquitousItemIsUploadedKey` unset even after
    /// all payloads upload. Inspect single `.mtskarchive` files and legacy `.mtskicloud` payloads off the main actor.
    private func refreshUploadStates(resetPollBackoff: Bool = true) {
        uploadRefreshTask?.cancel()
        if resetPollBackoff { consecutivePendingPolls = 0 }
        let candidates = records
        let metadataStates = metadataUploadStates
        let expectedGeneration = generation
        guard !candidates.isEmpty, let expectedAccount = accountID else { uploadRefreshTask = nil; return }
        uploadRefreshTask = Task { [weak self] in
            let work = Task.detached(priority: .utility) { () -> [ICloudBackupRecord]? in
                var updated: [ICloudBackupRecord] = []
                for record in candidates {
                    guard !Task.isCancelled else { return nil }
                    let meta = metadataStates[record.id]
                    guard let status = Self.inspectRecordUploadState(
                        url: record.url,
                        id: record.id,
                        format: record.format,
                        meta: meta
                    ) else { return nil }
                    updated.append(ICloudBackupRecord(
                        url: record.url,
                        modifiedAt: record.modifiedAt,
                        isUploaded: status.isUploaded,
                        uploadError: status.uploadError
                    ))
                }
                return updated
            }
            let updated = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self, let updated, self.generation == expectedGeneration,
                  self.accountID == expectedAccount, self.accountProvider() == expectedAccount else { return }
            self.records = updated
            if updated.contains(where: { !$0.isUploaded && $0.uploadError == nil }),
               self.isUploadPollingActive,
               let delay = Self.nextUploadPollDelayNanoseconds(pollCount: self.consecutivePendingPolls) {
                self.consecutivePendingPolls += 1
                do { try await Task.sleep(nanoseconds: delay) } catch { return }
                guard !Task.isCancelled, self.generation == expectedGeneration, self.isUploadPollingActive else { return }
                self.uploadRefreshTask = nil
                self.refreshUploadStates(resetPollBackoff: false)
            } else {
                self.uploadRefreshTask = nil
            }
        }
    }

    /// setUbiquitous moves the already complete snapshot (`.mtskarchive` file or legacy `.mtskicloud` directory)
    /// into the app container. Completion means queued for iCloud, not confirmed uploaded; metadata drives UI state.
    func publish(_ package: URL) async throws {
        try await connect()
        guard let directory, let account = accountID else { throw ICloudBackupError.unavailable }
        let accountProvider = accountProvider
        let isDirectory = package.pathExtension.lowercased() != LocalBackupArchiveFormat.fileExtension
        let destination = directory.appendingPathComponent(package.lastPathComponent, isDirectory: isDirectory)
        let work = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            guard accountProvider() == account else { throw ICloudBackupError.accountChanged }
            try FileManager.default.setUbiquitous(true, itemAt: package, destinationURL: destination)
        }
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        guard accountProvider() == account else { throw ICloudBackupError.accountChanged }
        collectResults()
    }

    func localCopy(of record: ICloudBackupRecord, to parent: URL) async throws -> URL {
        try await connect()
        try requireOwned(record)
        guard let account = accountID else { throw ICloudBackupError.unavailable }
        let accountProvider = accountProvider
        let isSelective = record.format == .selectiveArchive
        let destination = parent.appendingPathComponent(record.id, isDirectory: !isSelective)
        let coordinator = CoordinatedBackupAccess()
        let downloadDeadline = Task {
            do { try await Task.sleep(nanoseconds: 120_000_000_000) } catch { return }
            coordinator.expireIfWaiting()
        }
        defer { downloadDeadline.cancel() }
        let work = Task.detached(priority: .userInitiated) {
            guard accountProvider() == account else { throw ICloudBackupError.accountChanged }
            try FileManager.default.startDownloadingUbiquitousItem(at: record.url)
            if isSelective {
                try coordinator.copyFile(
                    from: record.url,
                    to: destination,
                    maximumBytes: LocalBackupArchiveFormat.maximumArchiveBytes
                )
                try Task.checkCancellation()
                guard accountProvider() == account else { throw ICloudBackupError.accountChanged }
                return destination
            }
            try coordinator.copyDirectory(from: record.url, to: destination)
            try Task.checkCancellation()
            guard accountProvider() == account else { throw ICloudBackupError.accountChanged }
            _ = try ICloudBackupPackage.validate(destination)
            return destination
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
            coordinator.cancel()
        }
    }

    func delete(_ record: ICloudBackupRecord) async throws {
        try await connect()
        try requireOwned(record)
        guard let account = accountID else { throw ICloudBackupError.unavailable }
        let accountProvider = accountProvider
        try await Task.detached(priority: .utility) {
            guard accountProvider() == account else { throw ICloudBackupError.accountChanged }
            var coordinationError: NSError?
            var deletionError: Error?
            NSFileCoordinator().coordinate(writingItemAt: record.url, options: .forDeleting, error: &coordinationError) { url in
                do { try FileManager.default.removeItem(at: url) } catch { deletionError = error }
            }
            if let coordinationError { throw coordinationError }
            if let deletionError { throw deletionError }
        }.value
        records.removeAll { $0.id == record.id }
        metadataUploadStates.removeValue(forKey: record.id)
        refreshUploadStates()
    }

    private func requireOwned(_ record: ICloudBackupRecord) throws {
        guard let directory, accountID == accountProvider(),
              record.url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
              records.contains(where: { $0.id == record.id }) else { throw ICloudBackupError.accountChanged }
    }
}

/// The Foundation coordinator is safe to cancel from the cancellation handler.
private final class CoordinatedBackupAccess: @unchecked Sendable {
    private let coordinator = NSFileCoordinator()
    private let lock = NSLock()
    private var reading = false
    private var expired = false
    func cancel() { coordinator.cancel() }
    func expireIfWaiting() {
        lock.lock()
        let shouldCancel = !reading
        if shouldCancel { expired = true }
        lock.unlock()
        if shouldCancel { coordinator.cancel() }
    }
    private func beginReading() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !expired else { throw ICloudBackupError.downloadPending }
        reading = true
    }
    func copyDirectory(from source: URL, to destination: URL) throws {
        try coordinateRead(from: source, expectingExistsAt: destination) { url in
            let manifest = try ICloudBackupPackage.readManifest(url)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            // Never recursively copy untrusted package contents. Unknown files and symlinks are excluded.
            for (name, entry) in manifest.files {
                let sourceFile = url.appendingPathComponent(name)
                guard try Int64(ICloudBackupPackage.regularFileSize(sourceFile)) == entry.bytes else {
                    throw ICloudBackupError.invalid
                }
                try Self.streamCopy(
                    from: sourceFile,
                    to: destination.appendingPathComponent(name),
                    expectedBytes: entry.bytes
                )
            }
            let manifestData = try ICloudBackupPackage.readBounded(
                url.appendingPathComponent(ICloudBackupPackage.manifestName),
                maximumBytes: 64 * 1024
            )
            try manifestData.write(to: destination.appendingPathComponent(ICloudBackupPackage.manifestName), options: .atomic)
        }
    }

    func copyFile(from source: URL, to destination: URL, maximumBytes: Int64) throws {
        try coordinateRead(from: source, expectingExistsAt: destination) { url in
            let size = try Int64(ICloudBackupPackage.regularFileSize(url))
            guard size > 0, size <= maximumBytes else { throw ICloudBackupError.invalid }
            try Self.streamCopy(from: url, to: destination, expectedBytes: size)
        }
    }

    private func coordinateRead(from source: URL, expectingExistsAt destination: URL, body: (URL) throws -> Void) throws {
        var coordinationError: NSError?
        var copyError: Error?
        coordinator.coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinationError) { url in
            do {
                try Task.checkCancellation()
                try beginReading()
                try body(url)
            } catch { copyError = error }
        }
        lock.lock()
        let didExpire = expired
        lock.unlock()
        if didExpire { throw ICloudBackupError.downloadPending }
        if let coordinationError { throw coordinationError }
        if let copyError { throw copyError }
        guard FileManager.default.fileExists(atPath: destination.path) else { throw ICloudBackupError.downloadPending }
    }

    private static func streamCopy(from source: URL, to target: URL, expectedBytes: Int64) throws {
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
            throw ICloudBackupError.invalid
        }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        var copied: Int64 = 0
        while true {
            try Task.checkCancellation()
            let chunkSize: Int = try autoreleasepool {
                guard let data = try input.read(upToCount: 256 * 1024), !data.isEmpty else { return 0 }
                let next = copied + Int64(data.count)
                guard next <= expectedBytes else { throw ICloudBackupError.invalid }
                try output.write(contentsOf: data)
                return data.count
            }
            guard chunkSize > 0 else { break }
            copied += Int64(chunkSize)
        }
        guard copied == expectedBytes else { throw ICloudBackupError.invalid }
    }
}
