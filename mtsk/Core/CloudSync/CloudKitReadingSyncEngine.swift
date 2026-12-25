import CloudKit
import Foundation

@MainActor
final class CloudKitReadingSyncEngine: ObservableObject {
    static let shared = CloudKitReadingSyncEngine()
    static let enabledKey = "cloudSync.readingEnabled"
    private static let accountKey = "cloudSync.reading.account"

    enum Status: Equatable {
        case idle
        case syncing
        case succeeded(Date)
        case failed(String)
    }

    private enum CloudKitUnavailableError: LocalizedError {
        case missingEntitlement(String)
        case accountUnavailable(String)

        var errorDescription: String? {
            switch self {
            case .missingEntitlement(let message), .accountUnavailable(let message):
                return message
            }
        }
    }

    @Published private(set) var status: Status = .idle
    @Published var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            if isEnabled, case .unavailable(let reason) = resolvedAvailability() {
                defaults.set(false, forKey: Self.enabledKey)
                defaults.removeObject(forKey: Self.accountKey)
                invalidateWork()
                status = .failed(reason)
                Task { @MainActor [weak self] in
                    guard let self, self.isEnabled else { return }
                    self.isEnabled = false
                    self.status = .failed(reason)
                }
                return
            }
            defaults.set(isEnabled, forKey: Self.enabledKey)
            invalidateWork()
            defaults.removeObject(forKey: Self.accountKey)
            status = .idle
            if isEnabled {
                Task { await syncNow() }
            }
        }
    }

    private let defaults: UserDefaults
    private let availabilityProvider: @Sendable () -> CloudKitAvailability
    private var cachedAvailability: CloudKitAvailability?
    private var cachedContainer: CKContainer?
    private var cachedDatabase: CKDatabase?
    private var store: SQLiteReadingSyncStore?
    private var gate: PremiumGate?
    private var preparedAccount: String?
    private var isForeground = false
    private lazy var scheduler = ReadingSyncScheduler { [weak self] in
        await self?.syncNow()
    }
    private var syncTask: Task<Void, Never>?
    private var generation = 0
    private var requestedAgain = false
    private var accountObserver: NSObjectProtocol?

    var unavailableReason: String? {
        if case .unavailable(let reason) = resolvedAvailability() {
            return reason
        }
        return nil
    }

    init(
        defaults: UserDefaults = .standard,
        availabilityProvider: @escaping @Sendable () -> CloudKitAvailability = {
            CloudKitEntitlementInspector.resolveCurrentProcess()
        }
    ) {
        self.defaults = defaults
        self.availabilityProvider = availabilityProvider
        let storedEnabled = defaults.bool(forKey: Self.enabledKey)
        if storedEnabled {
            let resolved = availabilityProvider()
            self.cachedAvailability = resolved
            if case .unavailable(let reason) = resolved {
                // Heal previously persisted enabled state on builds without CloudKit entitlements
                // so the app cannot enter a launch crash loop.
                defaults.set(false, forKey: Self.enabledKey)
                defaults.removeObject(forKey: Self.accountKey)
                self.isEnabled = false
                self.status = .failed(reason)
            } else {
                self.isEnabled = true
            }
        } else {
            self.isEnabled = false
        }
        accountObserver = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isEnabled else { return }
                self.invalidateWork()
                await self.syncNow()
            }
        }
    }

    deinit { if let accountObserver { NotificationCenter.default.removeObserver(accountObserver) } }

    @discardableResult
    func enable() -> Bool {
        if case .unavailable(let reason) = resolvedAvailability() {
            disableForMissingEntitlement(reason)
            return false
        }
        isEnabled = true
        return true
    }

    private func resolvedAvailability() -> CloudKitAvailability {
        if let cachedAvailability { return cachedAvailability }
        let resolved = availabilityProvider()
        cachedAvailability = resolved
        return resolved
    }

    private func disableForMissingEntitlement(_ reason: String) {
        cachedAvailability = .unavailable(reason: reason)
        cachedContainer = nil
        cachedDatabase = nil
        defaults.set(false, forKey: Self.enabledKey)
        defaults.removeObject(forKey: Self.accountKey)
        invalidateWork()
        if isEnabled {
            isEnabled = false
        }
        status = .failed(reason)
    }

    private func resolveCloudKit() throws -> (container: CKContainer, database: CKDatabase) {
        if let cachedContainer, let cachedDatabase {
            return (cachedContainer, cachedDatabase)
        }
        let containerID: String
        switch resolvedAvailability() {
        case .available(let id):
            containerID = id
        case .unavailable(let reason):
            throw CloudKitUnavailableError.missingEntitlement(reason)
        }
        var createdContainer: CKContainer?
        var createdDatabase: CKDatabase?
        do {
            try MTSKObjCExceptionGuard.execute {
                let container = CKContainer(identifier: containerID)
                createdContainer = container
                createdDatabase = container.privateCloudDatabase
            }
        } catch {
            throw CloudKitUnavailableError.missingEntitlement(CloudKitEntitlementInspector.missingEntitlementMessage)
        }
        guard let createdContainer, let createdDatabase else {
            throw CloudKitUnavailableError.missingEntitlement(CloudKitEntitlementInspector.missingEntitlementMessage)
        }
        cachedContainer = createdContainer
        cachedDatabase = createdDatabase
        return (createdContainer, createdDatabase)
    }

    private nonisolated static func fetchAccountStatus(from container: CKContainer) async throws -> CKAccountStatus {
        try await withCheckedThrowingContinuation { continuation in
            do {
                try MTSKObjCExceptionGuard.execute {
                    container.accountStatus { status, error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume(returning: status)
                        }
                    }
                }
            } catch {
                continuation.resume(
                    throwing: CloudKitUnavailableError.missingEntitlement(
                        CloudKitEntitlementInspector.missingEntitlementMessage
                    )
                )
            }
        }
    }

    private nonisolated static func fetchUserRecordID(from container: CKContainer) async throws -> CKRecord.ID {
        try await withCheckedThrowingContinuation { continuation in
            do {
                try MTSKObjCExceptionGuard.execute {
                    container.fetchUserRecordID { recordID, error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else if let recordID {
                            continuation.resume(returning: recordID)
                        } else {
                            continuation.resume(
                                throwing: ReaderError.storageFailure(
                                    String(localized: "无法获取 iCloud 账户标识，请稍后重试。")
                                )
                            )
                        }
                    }
                }
            } catch {
                continuation.resume(
                    throwing: CloudKitUnavailableError.missingEntitlement(
                        CloudKitEntitlementInspector.missingEntitlementMessage
                    )
                )
            }
        }
    }

    private func invalidateWork() {
        generation += 1
        scheduler.stop()
        requestedAgain = false
        syncTask?.cancel()
        syncTask = nil
        preparedAccount = nil
    }

    func configure(database: Database, gate: PremiumGate) {
        store = SQLiteReadingSyncStore(database: database)
        self.gate = gate
    }

    func setForeground(_ active: Bool) {
        guard store != nil, active != isForeground else { return }
        isForeground = active
        scheduler.setForeground(active && isEnabled)
        if active && isEnabled { Task { await syncNow() } }
    }

    var hasPendingSave: Bool { isEnabled && scheduler.hasPendingSave }

    var needsBackgroundFlush: Bool {
        hasPendingSave || (isEnabled && syncTask != nil)
    }

    func scheduleSync() {
        guard isEnabled, store != nil else { return }
        scheduler.localChange()
    }

    func syncNow() async {
        guard isEnabled, let store, let gate else { return }
        scheduler.cancelPendingSave()
        scheduler.setForeground(isForeground)
        if case .unavailable(let reason) = resolvedAvailability() {
            disableForMissingEntitlement(reason)
            return
        }
        if let syncTask {
            requestedAgain = true
            await syncTask.value
            return
        }
        let currentGeneration = generation
        let task = Task {
            defer { if generation == currentGeneration { syncTask = nil } }
            status = .syncing
            do {
                try await gate.requireResolved(.iCloudBackup)
                try Task.checkCancellation()
                let (container, cloud) = try resolveCloudKit()
                let accountStatus = try await Self.fetchAccountStatus(from: container)
                try Task.checkCancellation()
                switch accountStatus {
                case .available:
                    break
                case .noAccount:
                    throw CloudKitUnavailableError.accountUnavailable(
                        String(localized: "当前设备未登录 iCloud，请在系统「设置」中登录 Apple 账户后重试。")
                    )
                case .restricted:
                    throw CloudKitUnavailableError.accountUnavailable(
                        String(localized: "当前设备的 iCloud 权限受限，无法使用多设备同步。")
                    )
                case .couldNotDetermine, .temporarilyUnavailable:
                    throw CloudKitUnavailableError.accountUnavailable(
                        String(localized: "暂时无法确认 iCloud 账户状态，请稍后重试。")
                    )
                @unknown default:
                    break
                }
                let account = try await Self.fetchUserRecordID(from: container).recordName
                try Task.checkCancellation()
                if let bound = defaults.string(forKey: Self.accountKey), bound != account {
                    isEnabled = false
                    status = .failed(String(localized: "iCloud 账户已更换。如需同步到当前账户，请重新开启同步。"))
                    return
                }
                defaults.set(account, forKey: Self.accountKey)
                try await store.prepare()
                try validate(account)
                repeat {
                    requestedAgain = false
                    try await prepareZone(for: account, store: store, cloud: cloud)
                    try await pull(account: account, store: store, cloud: cloud)
                    try await push(account: account, store: store, cloud: cloud)
                    try validate(account)
                } while requestedAgain
                status = .succeeded(Date())
            } catch CloudKitUnavailableError.missingEntitlement(let reason) {
                if generation == currentGeneration { disableForMissingEntitlement(reason) }
            } catch {
                guard generation == currentGeneration else { return }
                if Self.isMissingEntitlement(error) {
                    disableForMissingEntitlement(CloudKitEntitlementInspector.missingEntitlementMessage)
                    return
                }
                if let ckError = error as? CKError, [.zoneNotFound, .userDeletedZone].contains(ckError.code) {
                    preparedAccount = nil
                }
                status = .failed(Self.failureMessage(for: error))
            }
        }
        syncTask = task
        await task.value
    }

    nonisolated static func isMissingEntitlement(_ error: Error) -> Bool {
        guard let cloudError = error as? CKError else { return false }
        if cloudError.code == .missingEntitlement { return true }
        return cloudError.partialErrorsByItemID?.values.contains {
            ($0 as? CKError)?.code == .missingEntitlement
        } ?? false
    }

    nonisolated static func failureMessage(for error: Error) -> String {
        let itemErrors = (error as? CKError)?.partialErrorsByItemID.map { Array($0.values) } ?? []
        let hasMissingProductionType = ([error] + itemErrors).contains { cause in
            let detail = cause as NSError
            return detail.domain == CKErrorDomain
                && detail.localizedDescription.localizedCaseInsensitiveContains("cannot create new type")
                && detail.localizedDescription.localizedCaseInsensitiveContains("production schema")
        }
        if hasMissingProductionType {
            return String(localized: "iCloud 同步服务的配置尚未就绪。阅读进度和笔记仍保留在本机，请稍后重试。")
        }
        return error.localizedDescription
    }

    private func validate(_ account: String) throws {
        try Task.checkCancellation()
        guard isEnabled, defaults.string(forKey: Self.accountKey) == account else { throw CancellationError() }
        try gate?.require(.iCloudBackup)
    }

    private func prepareZone(for account: String, store: SQLiteReadingSyncStore, cloud: CKDatabase) async throws {
        try validate(account)
        guard preparedAccount != account else { return }
        do {
            _ = try await cloud.recordZone(for: CloudSyncZone.zoneID)
        } catch let error as CKError where [.zoneNotFound, .userDeletedZone, .unknownItem].contains(error.code) {
            try validate(account)
            defaults.removeObject(forKey: tokenKey(account))
            try await store.resetVersions(account: account)
            try validate(account)
            _ = try await cloud.save(CKRecordZone(zoneID: CloudSyncZone.zoneID))
        }
        try validate(account)
        preparedAccount = account
    }

    private func tokenKey(_ account: String) -> String { "cloudSync.reading.zoneChangeToken.\(account)" }

    private func pull(account: String, store: SQLiteReadingSyncStore, cloud: CKDatabase) async throws {
        let key = tokenKey(account)
        var token = defaults.data(forKey: key).flatMap {
            try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0)
        }
        var applied = false
        defer { if applied { NotificationCenter.default.post(name: .bookshelfDidChange, object: nil) } }
        while true {
            try validate(account)
            do {
                let page = try await cloud.recordZoneChanges(inZoneWith: CloudSyncZone.zoneID, since: token)
                for result in page.modificationResultsByID.values {
                    try validate(account)
                    try await store.acknowledge(try result.get().record, account: account, applyingRemote: true)
                    applied = true
                }
                try validate(account)
                let data = try NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true)
                defaults.set(data, forKey: key)
                guard page.moreComing else { return }
                token = page.changeToken
            } catch let error as CKError where error.code == .changeTokenExpired && token != nil {
                defaults.removeObject(forKey: key)
                token = nil
            }
        }
    }

    private func push(account: String, store: SQLiteReadingSyncStore, cloud: CKDatabase) async throws {
        while true {
            try validate(account)
            let pending = try await store.pending(account: account)
            guard !pending.isEmpty else { return }
            try validate(account)
            let batch = try await cloud.modifyRecords(saving: pending, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
            for record in pending {
                try validate(account)
                guard var result = batch.saveResults[record.recordID] else {
                    throw ReaderError.storageFailure(String(localized: "iCloud 未确认阅读记录写入。"))
                }
                var retries = 3
                var remoteWinner: CKRecord?
                while case .failure(let error) = result {
                    guard let conflict = error as? CKError, conflict.code == .serverRecordChanged,
                          let server = conflict.serverRecord else { throw error }
                    guard let merged = try CloudSyncRecordMapper.merging(record, into: server) else {
                        remoteWinner = server
                        break
                    }
                    guard retries > 0 else { throw error }
                    retries -= 1
                    try validate(account)
                    do { result = .success(try await cloud.save(merged)) }
                    catch { result = .failure(error) }
                }
                try validate(account)
                try await store.acknowledge(remoteWinner ?? record, account: account, applyingRemote: remoteWinner != nil)
                if remoteWinner != nil { NotificationCenter.default.post(name: .bookshelfDidChange, object: nil) }
            }
        }
    }
}
