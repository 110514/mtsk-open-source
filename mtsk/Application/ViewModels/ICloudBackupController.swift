import Foundation

@MainActor
final class ICloudBackupController: ObservableObject {
    static let automaticKey = "icloud.backup.automatic"
    nonisolated static let includeBooksKey = "icloud.backup.includeLocalBooks"
    nonisolated static let selectedItemsKey = "icloud.backup.selectedItems.v1"
    static let intervalKey = "icloud.backup.intervalHours"
    let store: ICloudBackupStore
    @Published private(set) var isWorking = false
    @Published var message: String?
    @Published private(set) var lastPreparedAt: Date?
    @Published private(set) var selectedItems: Set<LocalBackupItemID>
    private let library: LocalBookLibrary
    private let gate: PremiumGate
    private let makeViewModel: () -> MeViewModel?
    private let makeCoordinator: () -> LocalBackupCoordinator?
    private let defaults: UserDefaults
    private nonisolated(unsafe) var configurationObservers: [NSObjectProtocol] = []

    init(store: ICloudBackupStore? = nil, library: LocalBookLibrary, gate: PremiumGate,
         defaults: UserDefaults = .standard, makeViewModel: @escaping () -> MeViewModel?,
         makeCoordinator: @escaping () -> LocalBackupCoordinator?) {
        self.store = store ?? ICloudBackupStore()
        self.library = library
        self.gate = gate
        self.defaults = defaults
        self.makeViewModel = makeViewModel
        self.makeCoordinator = makeCoordinator
        self.selectedItems = Self.selectedItems(in: defaults)
        gate.onChange { [weak self] in
            guard let self, !self.gate.allows(.iCloudBackup) else { return }
            self.store.disconnect()
            self.lastPreparedAt = nil
            self.message = "iCloud 备份与恢复需要 Pro。"
        }
        let expectedDefaultsID = ObjectIdentifier(defaults)
        for name in [Notification.Name.appConfigurationDidImport, Notification.Name.appConfigurationDidReset] {
            configurationObservers.append(
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                    let targetID = (notification.userInfo?[ConfigTransferService.defaultsUserInfoKey] as? UserDefaults)
                        .map(ObjectIdentifier.init)
                    guard targetID == nil || targetID == expectedDefaultsID else { return }
                    Task { @MainActor [weak self] in
                        self?.reloadSelectedItems()
                    }
                }
            )
        }
    }

    deinit {
        configurationObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    private func resolveCoordinator() throws -> LocalBackupCoordinator {
        guard let coordinator = makeCoordinator() else { throw ICloudBackupError.unavailable }
        return coordinator
    }

    // 注册域会被配置导出和重置当成用户写入的值，默认值仅在实际读取时补齐。
    static func intervalHours(in defaults: UserDefaults) -> Int {
        defaults.object(forKey: intervalKey) as? Int ?? 24
    }

    static func includesLocalBooks(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: includeBooksKey) as? Bool ?? true
    }

    /// 读取持久化的 iCloud 备份勾选项；未设置过时平滑承接旧版 `includeLocalBooks` 开关（默认含本地书原件）。
    static func selectedItems(in defaults: UserDefaults) -> Set<LocalBackupItemID> {
        if let rawValues = defaults.stringArray(forKey: selectedItemsKey) {
            let parsed = Set(rawValues.compactMap(LocalBackupItemID.init(rawValue:)))
            if !parsed.isEmpty { return parsed }
        }
        var fallback = LocalBackupItemID.defaultExportSelection
        if includesLocalBooks(in: defaults) {
            fallback.insert(.localBookOriginals)
        }
        return fallback
    }

    static func saveSelectedItems(_ items: Set<LocalBackupItemID>, in defaults: UserDefaults) {
        guard !items.isEmpty else { return }
        let ordered = LocalBackupItemID.allCases.filter { items.contains($0) }.map(\.rawValue)
        defaults.set(ordered, forKey: selectedItemsKey)
        defaults.set(items.contains(.localBookOriginals), forKey: includeBooksKey)
    }

    /// 仅收到旧版 `includeLocalBooks` 开关（无新版 `selectedItems.v1`）时，同步调整已保存的勾选项中的本地书原件。
    /// 返回修改前的原始字符串数组供撤销使用；本机此前未保存 `selectedItems.v1` 时保持不主动落盘并返回 `nil`。
    @discardableResult
    nonisolated static func applyLegacyIncludeLocalBooks(_ includeLocalBooks: Bool, in defaults: UserDefaults) -> [String]? {
        guard let previousRaw = defaults.stringArray(forKey: selectedItemsKey) else { return nil }
        var items = Set(previousRaw.compactMap(LocalBackupItemID.init(rawValue:)))
        if items.isEmpty {
            items = LocalBackupItemID.defaultExportSelection
        }
        if includeLocalBooks {
            items.insert(.localBookOriginals)
        } else {
            items.remove(.localBookOriginals)
            if items.isEmpty {
                items = LocalBackupItemID.defaultExportSelection
            }
        }
        let ordered = LocalBackupItemID.allCases.filter { items.contains($0) }.map(\.rawValue)
        defaults.set(ordered, forKey: selectedItemsKey)
        return previousRaw
    }

    /// 仅恢复了新版 `selectedItems.v1` 时，将旧开关 `includeLocalBooks` 对齐到当前勾选集合。
    nonisolated static func syncLegacyIncludeLocalBooksFromSelectedItems(in defaults: UserDefaults) {
        guard let rawValues = defaults.stringArray(forKey: selectedItemsKey) else { return }
        let parsed = Set(rawValues.compactMap(LocalBackupItemID.init(rawValue:)))
        guard !parsed.isEmpty else { return }
        defaults.set(parsed.contains(.localBookOriginals), forKey: includeBooksKey)
    }

    func updateSelectedItems(_ items: Set<LocalBackupItemID>) {
        guard !items.isEmpty else { return }
        Self.saveSelectedItems(items, in: defaults)
        selectedItems = Self.selectedItems(in: defaults)
    }

    func reloadSelectedItems() {
        selectedItems = Self.selectedItems(in: defaults)
    }

    func refresh() async {
        message = nil
        reloadSelectedItems()
        do {
            try await gate.requireResolved(.iCloudBackup)
            try await store.connect()
            if let account = store.accountID {
                lastPreparedAt = defaults.object(forKey: "icloud.backup.last.\(account)") as? Date
            }
        } catch {
            store.disconnect()
            lastPreparedAt = nil
            message = error.localizedDescription
        }
    }

    func backup(automatic: Bool = false) async throws {
        guard !isWorking, !library.isImporting else { throw ICloudBackupError.busy }
        isWorking = true
        defer { isWorking = false }
        try await gate.requireResolved(.iCloudBackup)
        try await store.connect()
        guard let account = store.accountID else { throw ICloudBackupError.unavailable }

        let preferredSelection = Self.selectedItems(in: defaults)
        selectedItems = preferredSelection
        let coordinator = try resolveCoordinator()
        let inventory = try await coordinator.loadExportInventory(for: preferredSelection)
        for item in LocalBackupItemID.allCases where preferredSelection.contains(item) {
            let descriptor = inventory.descriptor(for: item)
            if descriptor.isErrorUnavailable {
                throw LocalBackupArchiveError.invalidArchive(
                    descriptor.unavailableReason ?? String(localized: "「\(item.title)」读取失败，已取消备份。")
                )
            }
        }
        let effectiveItems = preferredSelection.intersection(inventory.selectableIDs)
        if effectiveItems.isEmpty {
            if automatic {
                message = "所选备份内容当前均无数据，已跳过自动备份。"
                return
            }
            throw LocalBackupArchiveError.invalidArchive(String(localized: "所选的备份内容当前均无数据，请在「备份内容」中调整勾选项。"))
        }

        let skipFingerprint: String?
        if automatic,
           let latest = defaults.string(forKey: "icloud.backup.latest.\(account)"),
           await store.isBackupUploaded(named: latest) {
            skipFingerprint = defaults.string(forKey: "icloud.backup.fingerprint.\(account)")
        } else {
            skipFingerprint = nil
        }

        let exportResult = try await coordinator.exportICloudArchive(
            selectedItems: effectiveItems,
            skipIfFingerprintMatches: skipFingerprint
        )
        guard case .exported(let archiveURL, let stagingDirectory, let fingerprint) = exportResult else {
            return
        }
        defer { Task.detached { try? FileManager.default.removeItem(at: stagingDirectory) } }

        try Task.checkCancellation()
        guard store.accountID == account, ICloudBackupStore.currentAccountID() == account else {
            throw ICloudBackupError.accountChanged
        }
        try await gate.requireResolved(.iCloudBackup)
        try await store.publish(archiveURL)
        try Task.checkCancellation()
        guard ICloudBackupStore.currentAccountID() == account else { throw ICloudBackupError.accountChanged }
        let now = Date()
        defaults.set(now, forKey: "icloud.backup.last.\(account)")
        defaults.set(fingerprint, forKey: "icloud.backup.fingerprint.\(account)")
        defaults.set(archiveURL.lastPathComponent, forKey: "icloud.backup.latest.\(account)")
        lastPreparedAt = now
        message = "备份已生成并交给 iCloud（共 \(effectiveItems.count) 项），云端上传完成状态请查看下方列表。"
    }

    func automaticBackupIfNeeded(now: Date = Date()) async -> Bool {
        guard defaults.bool(forKey: Self.automaticKey), !isWorking else { return true }
        guard let account = ICloudBackupStore.currentAccountID() else { return false }
        let last = defaults.object(forKey: "icloud.backup.checked.\(account)") as? Date
            ?? defaults.object(forKey: "icloud.backup.last.\(account)") as? Date
        guard Self.isDue(last: last, now: now, intervalHours: Self.intervalHours(in: defaults)) else { return true }
        do {
            try await backup(automatic: true)
            guard ICloudBackupStore.currentAccountID() == account else { throw ICloudBackupError.accountChanged }
            defaults.set(now, forKey: "icloud.backup.checked.\(account)")
            return true
        }
        catch { message = "自动备份未完成：\(error.localizedDescription)"; return false }
    }

    nonisolated static func isDue(last: Date?, now: Date, intervalHours: Int) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= TimeInterval(min(168, max(1, intervalHours)) * 3600)
    }

    /// 下载并校验 `.mtskarchive` 云端快照，交给共享的选择性恢复界面执行按项预览与恢复。
    func prepareSelectiveRestore(_ record: ICloudBackupRecord) async throws -> PreparedLocalBackupRestore {
        guard record.format == .selectiveArchive else { throw ICloudBackupError.invalid }
        guard !isWorking, !library.isImporting else { throw ICloudBackupError.busy }
        isWorking = true
        defer { isWorking = false }
        try await gate.requireResolved(.iCloudBackup)
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("icloud-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        message = "正在下载并校验备份…"
        do {
            let localFile = try await store.localCopy(of: record, to: temporary)
            let account = store.accountID
            guard account != nil, account == ICloudBackupStore.currentAccountID() else {
                throw ICloudBackupError.accountChanged
            }
            try await gate.requireResolved(.iCloudBackup)
            let prepared = try await LocalBackupCoordinator.prepareStagedArchiveRestore(
                at: localFile,
                displayName: String(localized: "iCloud 选择性备份"),
                stagingDirectoryToCleanup: temporary
            )
            message = nil
            return prepared
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            if error is PremiumRequiredError || error is CancellationError {
                message = nil
            }
            throw error
        }
    }

    /// 在持有 `isWorking` 锁与复验 Pro/账户的前提下执行 iCloud `.mtskarchive` 恢复，避免与自动备份并发读写库。
    func executeSelectiveRestore(
        prepared: PreparedLocalBackupRestore,
        selectedItems: Set<LocalBackupItemID>
    ) async throws -> LocalBackupRestoreReport {
        guard !isWorking, !library.isImporting else { throw ICloudBackupError.busy }
        isWorking = true
        defer { isWorking = false }
        try await gate.requireResolved(.iCloudBackup)
        guard let account = store.accountID, account == ICloudBackupStore.currentAccountID() else {
            throw ICloudBackupError.accountChanged
        }
        let report = try await resolveCoordinator().executeRestore(prepared: prepared, selectedItems: selectedItems)
        reloadSelectedItems()
        message = report.headline
        return report
    }

    /// 兼容恢复旧版 `.mtskicloud` 目录整包快照。
    func restore(_ record: ICloudBackupRecord) async throws {
        guard record.format == .legacyPackage else { throw ICloudBackupError.invalid }
        guard !isWorking, !library.isImporting else { throw ICloudBackupError.busy }
        isWorking = true
        defer { isWorking = false }
        try await gate.requireResolved(.iCloudBackup)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("icloud-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { Task.detached { try? FileManager.default.removeItem(at: temporary) } }
        message = "正在下载并校验备份…"
        let package = try await store.localCopy(of: record, to: temporary)
        let account = store.accountID
        guard let viewModel = makeViewModel() else { throw ICloudBackupError.unavailable }
        // Read, decode, and validate off the main actor once; release raw JSON Data before DB mutations.
        let decodeWork = Task.detached(priority: .userInitiated) {
            let data = try ICloudBackupPackage.readBounded(
                package.appendingPathComponent(ICloudBackupPackage.dataName),
                maximumBytes: ICloudBackupPackage.maximumDataBytes
            )
            return try MeViewModel.decodeValidatedICloudBackupOffMainActor(from: data)
        }
        let validatedPackage = try await withTaskCancellationHandler {
            try await decodeWork.value
        } onCancel: {
            decodeWork.cancel()
        }
        try Task.checkCancellation()
        guard account != nil, account == ICloudBackupStore.currentAccountID() else { throw ICloudBackupError.accountChanged }
        try await gate.requireResolved(.iCloudBackup)
        var bookResult: LocalBookArchiveRestoreResult?
        let booksArchive = package.appendingPathComponent(ICloudBackupPackage.booksName)
        if FileManager.default.fileExists(atPath: booksArchive.path) {
            bookResult = try await LocalBookArchive.restore(from: booksArchive, into: library)
        }
        do {
            let localBooks = try await library.snapshotForBackup()
            try await viewModel.restoreICloudBackup(package: validatedPackage, localBooks: localBooks)
        }
        catch {
            message = "普通数据恢复失败；已恢复的本地书籍会保留，可重试：\(error.localizedDescription)"
            throw error
        }
        var result = viewModel.actionMessage ?? "普通数据已恢复。"
        if let books = bookResult {
            result += " 本地书库恢复 \(books.restored) 本，保留已有 \(books.skippedExisting) 本。"
            if !books.failed.isEmpty {
                result += " \(books.failed.count) 本未完成：\(books.failed.prefix(3).joined(separator: "、"))；可重试本备份补齐。"
            }
        }
        message = result
    }

    func delete(_ record: ICloudBackupRecord) async throws {
        guard !isWorking else { throw ICloudBackupError.busy }
        isWorking = true
        defer { isWorking = false }
        try await gate.requireResolved(.iCloudBackup)
        try await store.delete(record)
        message = "已删除所选 iCloud 备份。"
    }
}
