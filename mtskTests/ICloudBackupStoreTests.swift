import Foundation
import XCTest
@testable import mtsk

final class ICloudBackupStoreTests: XCTestCase {
    func testUploadCompletesWhenAllPayloadsUploadedEvenIfDirectoryFlagIsFalse() {
        let dataPackage = "mtsk-data-1234.mtskicloud"
        XCTAssertTrue(
            ICloudBackupStore.isUploadComplete(
                directoryUploaded: false,
                packageName: dataPackage,
                uploadedFiles: ["snapshot.json", "data.mtskbackup"],
                inspectedLocalFileCount: 2
            )
        )

        let booksPackage = "mtsk-books-5678.mtskicloud"
        XCTAssertTrue(
            ICloudBackupStore.isUploadComplete(
                directoryUploaded: false,
                packageName: booksPackage,
                uploadedFiles: ["snapshot.json", "data.mtskbackup", "localbooks.zip"],
                inspectedLocalFileCount: 3
            )
        )
    }

    func testUploadRemainsPendingWhileAnyLocalPayloadHasNotUploaded() {
        let booksPackage = "mtsk-books-5678.mtskicloud"
        // 即使目录本身已上报 uploaded，但载荷文件尚未全部传完，也不能误判为已上传。
        XCTAssertFalse(
            ICloudBackupStore.isUploadComplete(
                directoryUploaded: true,
                packageName: booksPackage,
                uploadedFiles: ["snapshot.json", "data.mtskbackup"],
                inspectedLocalFileCount: 3
            )
        )

        // 存在任何上传错误时必须返回 false。
        XCTAssertFalse(
            ICloudBackupStore.isUploadComplete(
                directoryUploaded: true,
                packageName: "mtsk-data-1234.mtskicloud",
                uploadedFiles: ["snapshot.json", "data.mtskbackup"],
                inspectedLocalFileCount: 2,
                uploadError: "iCloud 空间不足"
            )
        )
    }

    func testUnmaterializedRemoteBackupRecognizedAsUploadedAcrossDevices() {
        let booksPackage = "mtsk-books-remote.mtskicloud"
        XCTAssertTrue(
            ICloudBackupStore.isUploadComplete(
                directoryUploaded: false,
                directoryIsRemotePlaceholder: true,
                packageName: booksPackage,
                uploadedFiles: [],
                inspectedLocalFileCount: 0
            )
        )

        XCTAssertTrue(
            ICloudBackupStore.isUploadComplete(
                directoryUploaded: true,
                directoryIsRemotePlaceholder: false,
                packageName: booksPackage,
                uploadedFiles: [],
                inspectedLocalFileCount: 0
            )
        )

        // 本机无任何文件且目录既未上传也非云端占位时，保持等待上传。
        XCTAssertFalse(
            ICloudBackupStore.isUploadComplete(
                directoryUploaded: false,
                directoryIsRemotePlaceholder: false,
                packageName: booksPackage,
                uploadedFiles: [],
                inspectedLocalFileCount: 0
            )
        )
    }

    func testSingleFileSelectiveArchiveFormatAndUploadStates() {
        let base = URL(fileURLWithPath: "/tmp/Backups", isDirectory: true)
        let archiveWithBooks = ICloudBackupRecord(
            url: base.appendingPathComponent("mtsk-archive-books-1234.mtskarchive"),
            modifiedAt: Date(),
            isUploaded: true,
            uploadError: nil
        )
        let archiveWithoutBooks = ICloudBackupRecord(
            url: base.appendingPathComponent("mtsk-archive-data-5678.mtskarchive"),
            modifiedAt: Date(),
            isUploaded: false,
            uploadError: nil
        )
        let customArchive = ICloudBackupRecord(
            url: base.appendingPathComponent("manual.mtskarchive"),
            modifiedAt: Date(),
            isUploaded: false,
            uploadError: nil
        )
        let legacyWithBooks = ICloudBackupRecord(
            url: base.appendingPathComponent("mtsk-books-9999.mtskicloud"),
            modifiedAt: Date(),
            isUploaded: true,
            uploadError: nil
        )
        let legacyWithoutBooks = ICloudBackupRecord(
            url: base.appendingPathComponent("mtsk-data-0000.mtskicloud"),
            modifiedAt: Date(),
            isUploaded: true,
            uploadError: nil
        )

        XCTAssertEqual(archiveWithBooks.format, .selectiveArchive)
        XCTAssertEqual(archiveWithBooks.includesLocalBooks, true)
        XCTAssertEqual(archiveWithoutBooks.format, .selectiveArchive)
        XCTAssertEqual(archiveWithoutBooks.includesLocalBooks, false)
        XCTAssertEqual(customArchive.format, .selectiveArchive)
        XCTAssertNil(customArchive.includesLocalBooks)
        XCTAssertEqual(legacyWithBooks.format, .legacyPackage)
        XCTAssertEqual(legacyWithBooks.includesLocalBooks, true)
        XCTAssertEqual(legacyWithoutBooks.format, .legacyPackage)
        XCTAssertEqual(legacyWithoutBooks.includesLocalBooks, false)

        XCTAssertTrue(ICloudBackupStore.isSingleFileUploadComplete(
            metadataUploaded: true, fileUploaded: false, isRemotePlaceholder: false
        ))
        XCTAssertTrue(ICloudBackupStore.isSingleFileUploadComplete(
            metadataUploaded: false, fileUploaded: true, isRemotePlaceholder: false
        ))
        XCTAssertTrue(ICloudBackupStore.isSingleFileUploadComplete(
            metadataUploaded: false, fileUploaded: false, isRemotePlaceholder: true
        ))
        XCTAssertFalse(ICloudBackupStore.isSingleFileUploadComplete(
            metadataUploaded: false, fileUploaded: false, isRemotePlaceholder: false
        ))
        XCTAssertFalse(ICloudBackupStore.isSingleFileUploadComplete(
            metadataUploaded: true, fileUploaded: true, isRemotePlaceholder: true,
            uploadError: "iCloud 空间不足"
        ))
    }

    @MainActor
    func testSelectedItemsPersistenceAndLegacyIncludeBooksMigration() throws {
        let suiteName = "icloud.selection.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. 全新状态平滑承接旧默认（20 项默认导出 + 本地书原件 = 21 项），且不主动落盘。
        let fresh = ICloudBackupController.selectedItems(in: defaults)
        XCTAssertEqual(fresh, LocalBackupItemID.defaultExportSelection.union([.localBookOriginals]))
        XCTAssertNil(defaults.object(forKey: ICloudBackupController.selectedItemsKey))

        // 2. 旧版关闭了 includeLocalBooks 时，迁移结果不含本地书原件（20 项）。
        defaults.set(false, forKey: ICloudBackupController.includeBooksKey)
        let migratedNoBooks = ICloudBackupController.selectedItems(in: defaults)
        XCTAssertEqual(migratedNoBooks, LocalBackupItemID.defaultExportSelection)
        XCTAssertFalse(migratedNoBooks.contains(.localBookOriginals))

        // 3. 保存自定义勾选项同时持久化列表并同步 includeLocalBooks。
        ICloudBackupController.saveSelectedItems([.bookshelf, .notes], in: defaults)
        XCTAssertEqual(ICloudBackupController.selectedItems(in: defaults), [.bookshelf, .notes])
        XCTAssertFalse(ICloudBackupController.includesLocalBooks(in: defaults))
        XCTAssertEqual(
            defaults.stringArray(forKey: ICloudBackupController.selectedItemsKey),
            ["bookshelf", "notes"]
        )

        ICloudBackupController.saveSelectedItems([.bookshelf, .localBookOriginals], in: defaults)
        XCTAssertEqual(ICloudBackupController.selectedItems(in: defaults), [.bookshelf, .localBookOriginals])
        XCTAssertTrue(ICloudBackupController.includesLocalBooks(in: defaults))

        // 4. 遇到损坏或全未知项时安全回退，避免返回空集导致无法备份。
        defaults.set(["unknown.legacy.item"], forKey: ICloudBackupController.selectedItemsKey)
        let recovered = ICloudBackupController.selectedItems(in: defaults)
        XCTAssertFalse(recovered.isEmpty)
        XCTAssertTrue(recovered.contains(.bookshelf))
    }

    func testSelectiveFingerprintIsDeterministicAndSensitiveToChanges() {
        let payloadEntry = ICloudBackupPackage.Entry(bytes: 128, sha256: String(repeating: "a", count: 64))
        let fontEntry = ICloudBackupPackage.Entry(bytes: 4096, sha256: String(repeating: "b", count: 64))
        let filesA: [String: ICloudBackupPackage.Entry] = [
            "payload.json": payloadEntry,
            "fonts/demo.ttf": fontEntry
        ]
        let filesB: [String: ICloudBackupPackage.Entry] = [
            "fonts/demo.ttf": fontEntry,
            "payload.json": payloadEntry
        ]

        let fp1 = LocalBackupArchiveWriter.selectiveFingerprint(includedItems: [.bookshelf, .customFonts], files: filesA)
        let fp2 = LocalBackupArchiveWriter.selectiveFingerprint(includedItems: [.bookshelf, .customFonts], files: filesB)
        XCTAssertEqual(fp1, fp2)

        let fpDifferentItems = LocalBackupArchiveWriter.selectiveFingerprint(includedItems: [.bookshelf], files: filesA)
        XCTAssertNotEqual(fp1, fpDifferentItems)

        var modifiedFiles = filesA
        modifiedFiles["payload.json"] = ICloudBackupPackage.Entry(bytes: 129, sha256: String(repeating: "c", count: 64))
        let fpDifferentContent = LocalBackupArchiveWriter.selectiveFingerprint(
            includedItems: [.bookshelf, .customFonts],
            files: modifiedFiles
        )
        XCTAssertNotEqual(fp1, fpDifferentContent)
    }

    func testSelectedItemsSettingKeyScopedToLocalSelectiveOnly() {
        XCTAssertTrue(LocalBackupSettingPartition.bookshelfAndHomeSettingKeys.contains(ICloudBackupController.selectedItemsKey))
        XCTAssertEqual(LocalBackupSettingPartition.settingKind(for: ICloudBackupController.selectedItemsKey), .stringArray)
        XCTAssertNil(BackupSettingFormatLimits.settingKinds[ICloudBackupController.selectedItemsKey])
    }

    func testSelectedItemsSettingValidationRejectsEmptyAndUnknownItemIDs() throws {
        let valid = try LocalBackupSettingPartition.validateSettingRecords(
            [BackupSettingRecord(key: ICloudBackupController.selectedItemsKey, kind: .stringArray, value: "[\"bookshelf\",\"notes\"]")],
            allowedKeys: LocalBackupSettingPartition.bookshelfAndHomeSettingKeys,
            rejectUnknownKeys: true
        )
        XCTAssertEqual(valid.count, 1)

        XCTAssertThrowsError(
            try LocalBackupSettingPartition.validateSettingRecords(
                [BackupSettingRecord(key: ICloudBackupController.selectedItemsKey, kind: .stringArray, value: "[]")],
                allowedKeys: LocalBackupSettingPartition.bookshelfAndHomeSettingKeys,
                rejectUnknownKeys: true
            )
        )
        XCTAssertThrowsError(
            try LocalBackupSettingPartition.validateSettingRecords(
                [BackupSettingRecord(key: ICloudBackupController.selectedItemsKey, kind: .stringArray, value: "[\"bookshelf\",\"invalid.item\"]")],
                allowedKeys: LocalBackupSettingPartition.bookshelfAndHomeSettingKeys,
                rejectUnknownKeys: true
            )
        )
    }

    @MainActor
    func testLegacyIncludeLocalBooksRestoreAndConfigTransferSyncAndRevertSelectedItems() throws {
        let suiteName = "icloud.legacy.sync.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. 本机已存 selectedItems.v1（含本地书原件）时，恢复仅含旧开关 includeLocalBooks=false 的备份，应同步移除本地书原件。
        ICloudBackupController.saveSelectedItems([.bookshelf, .notes, .localBookOriginals], in: defaults)
        try BackupSettingsTransfer.apply(
            [BackupSettingRecord(key: ICloudBackupController.includeBooksKey, kind: .bool, value: "false")],
            userDefaults: defaults,
            emitNotifications: false
        )
        XCTAssertEqual(ICloudBackupController.selectedItems(in: defaults), [.bookshelf, .notes])

        // 2. 若原配置仅勾选本地书原件，旧开关关闭时回退默认导出集合，不产生空选。
        ICloudBackupController.saveSelectedItems([.localBookOriginals], in: defaults)
        try BackupSettingsTransfer.apply(
            [BackupSettingRecord(key: ICloudBackupController.includeBooksKey, kind: .bool, value: "false")],
            userDefaults: defaults,
            emitNotifications: false
        )
        XCTAssertEqual(ICloudBackupController.selectedItems(in: defaults), LocalBackupItemID.defaultExportSelection)

        // 3. 仅恢复新版 selectedItems.v1 时，反向对齐旧开关 includeLocalBooks。
        try BackupSettingsTransfer.apply(
            [BackupSettingRecord(key: ICloudBackupController.selectedItemsKey, kind: .stringArray, value: "[\"bookshelf\",\"localBookOriginals\"]")],
            userDefaults: defaults,
            emitNotifications: false
        )
        XCTAssertTrue(ICloudBackupController.includesLocalBooks(in: defaults))

        // 4. 配置迁移导入 includeLocalBooks=false 同步更新 selectedItems.v1，撤销后完整还原，重置默认时清除 selectedItems.v1。
        ICloudBackupController.saveSelectedItems([.bookshelf, .notes, .localBookOriginals], in: defaults)
        let configPackage = ConfigTransferPackage(entries: [
            ConfigTransferEntry(key: ICloudBackupController.includeBooksKey, kind: .bool, value: "false")
        ])
        let imported = try ConfigTransferService.apply(configPackage, to: defaults)
        XCTAssertEqual(ICloudBackupController.selectedItems(in: defaults), [.bookshelf, .notes])

        ConfigTransferService.revert(undoSnapshot: imported.undoSnapshot, in: defaults)
        XCTAssertEqual(ICloudBackupController.selectedItems(in: defaults), [.bookshelf, .notes, .localBookOriginals])
        XCTAssertTrue(ICloudBackupController.includesLocalBooks(in: defaults))

        ConfigTransferService.resetToDefaults(in: defaults)
        XCTAssertNil(defaults.object(forKey: ICloudBackupController.selectedItemsKey))
    }

    func testInspectRecordUploadStateRecognizesRemotePlaceholderAndDoesNotStickTransientError() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("icloud-store-inspect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileName = "mtsk-archive-data-1234.mtskarchive"
        let placeholderURL = dir.appendingPathComponent(".\(fileName).icloud")
        try Data("placeholder".utf8).write(to: placeholderURL)
        let logicalURL = dir.appendingPathComponent(fileName)

        // 模拟第 1 轮元数据报临时错误 -> 必须判定未上传并透传错误。
        let first = try XCTUnwrap(ICloudBackupStore.inspectRecordUploadState(
            url: logicalURL,
            id: fileName,
            format: .selectiveArchive,
            meta: .init(uploaded: false, isRemotePlaceholder: true, uploadError: "网络中断")
        ))
        XCTAssertFalse(first.isUploaded)
        XCTAssertEqual(first.uploadError, "网络中断")

        // 模拟第 2 轮元数据错误已清除（meta == nil 或 uploadError == nil），占位符立即可判定为已上传，不再被旧错误粘住。
        let second = try XCTUnwrap(ICloudBackupStore.inspectRecordUploadState(
            url: logicalURL,
            id: fileName,
            format: .selectiveArchive,
            meta: nil
        ))
        XCTAssertTrue(second.isUploaded)
        XCTAssertNil(second.uploadError)
    }

    func testUploadPollBackoffHasBoundedSchedule() {
        XCTAssertEqual(ICloudBackupStore.nextUploadPollDelayNanoseconds(pollCount: 0), 3_000_000_000)
        XCTAssertEqual(ICloudBackupStore.nextUploadPollDelayNanoseconds(pollCount: 9), 3_000_000_000)
        XCTAssertEqual(ICloudBackupStore.nextUploadPollDelayNanoseconds(pollCount: 10), 10_000_000_000)
        XCTAssertEqual(ICloudBackupStore.nextUploadPollDelayNanoseconds(pollCount: 19), 10_000_000_000)
        XCTAssertEqual(ICloudBackupStore.nextUploadPollDelayNanoseconds(pollCount: 20), 30_000_000_000)
        XCTAssertEqual(ICloudBackupStore.nextUploadPollDelayNanoseconds(pollCount: 29), 30_000_000_000)
        XCTAssertNil(ICloudBackupStore.nextUploadPollDelayNanoseconds(pollCount: 30))
    }

    @MainActor
    func testPrecomputedAssetDigestMatchesFreshDigestAndStagedRestoreReleasesArchiveCopyImmediately() async throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("icloud-staged-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let fontURL = baseDir.appendingPathComponent("demo.ttf")
        try Data("fake-font-bytes".utf8).write(to: fontURL)
        let digest = try ICloudBackupPackage.digest(fontURL, limit: LocalBackupArchiveFormat.maximumFontFileBytes)

        var payload = LocalBackupArchivePayload()
        payload.customFonts = [
            BackupFontRecord(
                postScriptName: "DemoFont",
                title: "Demo Font",
                fileExtension: "ttf",
                archivePath: "fonts/\(digest.sha256).ttf",
                bytes: digest.bytes,
                sha256: digest.sha256
            )
        ]

        let assetPrecomputed = LocalBackupAssetFile(
            archivePath: "fonts/\(digest.sha256).ttf",
            sourceURL: fontURL,
            maximumBytes: LocalBackupArchiveFormat.maximumFontFileBytes,
            precomputedEntry: digest
        )
        let assetFresh = LocalBackupAssetFile(
            archivePath: "fonts/\(digest.sha256).ttf",
            sourceURL: fontURL,
            maximumBytes: LocalBackupArchiveFormat.maximumFontFileBytes
        )
        let preparedA = try LocalBackupArchiveWriter.prepare(payload: payload, includedItems: [.customFonts], assets: [assetPrecomputed])
        let preparedB = try LocalBackupArchiveWriter.prepare(payload: payload, includedItems: [.customFonts], assets: [assetFresh])
        XCTAssertEqual(preparedA.files, preparedB.files)
        XCTAssertEqual(
            LocalBackupArchiveWriter.selectiveFingerprint(includedItems: [.customFonts], files: preparedA.files),
            LocalBackupArchiveWriter.selectiveFingerprint(includedItems: [.customFonts], files: preparedB.files)
        )

        let stagingDir = baseDir.appendingPathComponent("staging-copy", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let archiveURL = stagingDir.appendingPathComponent("mtsk-archive-data-test.mtskarchive")
        _ = try LocalBackupArchiveWriter.write(prepared: preparedA, to: archiveURL)

        let preparedRestore = try await LocalBackupCoordinator.prepareStagedArchiveRestore(
            at: archiveURL,
            displayName: "iCloud 选择性备份",
            stagingDirectoryToCleanup: stagingDir
        )
        // 解压校验完成后原始压缩包暂存目录应立即删除，避免预览期间占双倍大文件空间。
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
        let extractedRoot = try XCTUnwrap(preparedRestore.archive?.extractedRootURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractedRoot.path))
        XCTAssertEqual(preparedRestore.availableIDs, [.customFonts])

        preparedRestore.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: extractedRoot.path))
    }

    func testWriteRejectsAssetContentChangeBetweenPrepareAndWriteAndRemovesTempArchive() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("icloud-asset-drift-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let originalFontData = Data("fake-font-v1!!!".utf8)
        let sameLengthMutatedFontData = Data("fake-font-v2!!!".utf8)
        XCTAssertEqual(originalFontData.count, sameLengthMutatedFontData.count)
        let longerMutatedFontData = Data("fake-font-v2-longer-payload".utf8)

        let fontURL = baseDir.appendingPathComponent("demo.ttf")
        try originalFontData.write(to: fontURL)
        let digest = try ICloudBackupPackage.digest(fontURL, limit: LocalBackupArchiveFormat.maximumFontFileBytes)

        var fontPayload = LocalBackupArchivePayload()
        fontPayload.customFonts = [
            BackupFontRecord(
                postScriptName: "DemoFont",
                title: "Demo Font",
                fileExtension: "ttf",
                archivePath: "fonts/\(digest.sha256).ttf",
                bytes: digest.bytes,
                sha256: digest.sha256
            )
        ]
        let precomputedAsset = LocalBackupAssetFile(
            archivePath: "fonts/\(digest.sha256).ttf",
            sourceURL: fontURL,
            maximumBytes: LocalBackupArchiveFormat.maximumFontFileBytes,
            precomputedEntry: digest
        )
        let preparedFont = try LocalBackupArchiveWriter.prepare(
            payload: fontPayload,
            includedItems: [.customFonts],
            assets: [precomputedAsset]
        )

        // 1. 准备与写入之间发生同长度内容变更：必须依赖实际写出字节的 SHA-256 拦截并删除暂存归档。
        try sameLengthMutatedFontData.write(to: fontURL)
        let sameLenArchiveURL = baseDir.appendingPathComponent("same-len.mtskarchive")
        XCTAssertThrowsError(try LocalBackupArchiveWriter.write(prepared: preparedFont, to: sameLenArchiveURL)) { error in
            guard case LocalBackupArchiveError.assetChanged(_) = error else {
                XCTFail("Expected LocalBackupArchiveError.assetChanged, got: \(error)")
                return
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: sameLenArchiveURL.path))

        // 2. 准备与写入之间发生体积变更：首遍扫描即拦截并删除暂存归档。
        try longerMutatedFontData.write(to: fontURL)
        let longerArchiveURL = baseDir.appendingPathComponent("longer.mtskarchive")
        XCTAssertThrowsError(try LocalBackupArchiveWriter.write(prepared: preparedFont, to: longerArchiveURL)) { error in
            guard case LocalBackupArchiveError.assetChanged(_) = error else {
                XCTFail("Expected LocalBackupArchiveError.assetChanged, got: \(error)")
                return
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: longerArchiveURL.path))

        // 3. 准备与写入之间文件被删除：抛出缺失错误并删除暂存归档。
        try FileManager.default.removeItem(at: fontURL)
        let deletedArchiveURL = baseDir.appendingPathComponent("deleted.mtskarchive")
        XCTAssertThrowsError(try LocalBackupArchiveWriter.write(prepared: preparedFont, to: deletedArchiveURL)) { error in
            guard case LocalBackupArchiveError.missingAsset(_) = error else {
                XCTFail("Expected LocalBackupArchiveError.missingAsset, got: \(error)")
                return
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: deletedArchiveURL.path))

        // 4. 对照：恢复原文件内容后写入成功，且生成的归档可通过恢复期完整校验。
        try originalFontData.write(to: fontURL)
        let validArchiveURL = baseDir.appendingPathComponent("valid.mtskarchive")
        _ = try LocalBackupArchiveWriter.write(prepared: preparedFont, to: validArchiveURL)
        let validated = try LocalBackupArchiveReader.readAndValidateArchive(at: validArchiveURL)
        validated.cleanup()

        // 5. 未传 precomputedEntry 的普通资产（如本地书自定义封面）在准备与写入间同长度变更时同样被拦截。
        let coverURL = baseDir.appendingPathComponent("cover.jpg")
        try Data("cover-bytes-v1".utf8).write(to: coverURL)
        var coverPayload = LocalBackupArchivePayload()
        coverPayload.bookshelf = BackupBookshelfPayload(
            onlineBooks: [],
            onlineExtras: [],
            readingModeOverrideJSON: nil,
            localMetadata: [
                BackupLocalBookShelfMetadataRecord(
                    id: "book-1",
                    title: "测试书",
                    author: "作者",
                    tags: nil,
                    introduction: nil,
                    txtChapterPattern: nil,
                    txtChapterTitleReplacement: nil,
                    fanjianMode: nil,
                    customCoverArchivePath: "covers/book-1/cover.jpg"
                )
            ]
        )
        let coverAsset = LocalBackupAssetFile(
            archivePath: "covers/book-1/cover.jpg",
            sourceURL: coverURL,
            maximumBytes: 20 * 1024 * 1024
        )
        let preparedCover = try LocalBackupArchiveWriter.prepare(
            payload: coverPayload,
            includedItems: [.bookshelf],
            assets: [coverAsset]
        )
        try Data("cover-bytes-v2".utf8).write(to: coverURL)
        let coverArchiveURL = baseDir.appendingPathComponent("cover-mutated.mtskarchive")
        XCTAssertThrowsError(try LocalBackupArchiveWriter.write(prepared: preparedCover, to: coverArchiveURL)) { error in
            guard case LocalBackupArchiveError.assetChanged(_) = error else {
                XCTFail("Expected LocalBackupArchiveError.assetChanged, got: \(error)")
                return
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: coverArchiveURL.path))
    }

    func testPrepareRejectsStalePrecomputedSizeAndNonRegularAsset() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("icloud-prepare-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let fontURL = baseDir.appendingPathComponent("demo.ttf")
        try Data("font-v1".utf8).write(to: fontURL)
        let digest = try ICloudBackupPackage.digest(fontURL, limit: LocalBackupArchiveFormat.maximumFontFileBytes)

        var payload = LocalBackupArchivePayload()
        payload.customFonts = [
            BackupFontRecord(
                postScriptName: "DemoFont",
                title: "Demo Font",
                fileExtension: "ttf",
                archivePath: "fonts/\(digest.sha256).ttf",
                bytes: digest.bytes,
                sha256: digest.sha256
            )
        ]
        let asset = LocalBackupAssetFile(
            archivePath: "fonts/\(digest.sha256).ttf",
            sourceURL: fontURL,
            maximumBytes: LocalBackupArchiveFormat.maximumFontFileBytes,
            precomputedEntry: digest
        )

        // 1. 采集到 prepare 之间文件体积变化，prepare 立即拒绝而不沿用过期摘要。
        try Data("font-v1-extended".utf8).write(to: fontURL)
        XCTAssertThrowsError(
            try LocalBackupArchiveWriter.prepare(payload: payload, includedItems: [.customFonts], assets: [asset])
        ) { error in
            guard case LocalBackupArchiveError.assetChanged(_) = error else {
                XCTFail("Expected LocalBackupArchiveError.assetChanged, got: \(error)")
                return
            }
        }

        // 2. 文件被替换为符号链接时拒绝打包。
        let targetURL = baseDir.appendingPathComponent("other.ttf")
        try Data("font-v1".utf8).write(to: targetURL)
        try FileManager.default.removeItem(at: fontURL)
        try FileManager.default.createSymbolicLink(at: fontURL, withDestinationURL: targetURL)
        XCTAssertThrowsError(
            try LocalBackupArchiveWriter.prepare(payload: payload, includedItems: [.customFonts], assets: [asset])
        ) { error in
            guard case LocalBackupArchiveError.assetChanged(_) = error else {
                XCTFail("Expected LocalBackupArchiveError.assetChanged, got: \(error)")
                return
            }
        }
    }

    func testStoredZipWriterVerifiesExpectedSizeAndStreamsExactWrittenChunks() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stored-zip-verify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let content = Data("streaming-zip-payload-0123456789".utf8)
        let sourceURL = baseDir.appendingPathComponent("payload.bin")
        try content.write(to: sourceURL)

        let okZipURL = baseDir.appendingPathComponent("ok.zip")
        var streamed = Data()
        var writer = try StoredZipWriter(url: okZipURL)
        let writtenBytes = try writer.add(name: "payload.bin", file: sourceURL, expectedSize: Int64(content.count)) { chunk in
            streamed.append(chunk)
        }
        try writer.finish()
        XCTAssertEqual(writtenBytes, Int64(content.count))
        XCTAssertEqual(streamed, content)

        for wrongSize in [Int64(content.count - 1), Int64(content.count + 1)] {
            let badZipURL = baseDir.appendingPathComponent("bad-\(wrongSize).zip")
            var badWriter = try StoredZipWriter(url: badZipURL)
            XCTAssertThrowsError(
                try badWriter.add(name: "payload.bin", file: sourceURL, expectedSize: wrongSize) { _ in }
            ) { error in
                guard case LocalBookArchiveError.invalid(_) = error else {
                    XCTFail("Expected LocalBookArchiveError.invalid, got: \(error)")
                    return
                }
            }
        }
    }
}
