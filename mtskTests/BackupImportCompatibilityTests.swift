import Foundation
import XCTest
@testable import mtsk

final class BackupImportCompatibilityTests: XCTestCase {
    func testValidatedSettingsSkipsUnknownUpstreamKeysWhileEnforcingKnownValidation() throws {
        let records: [BackupSettingRecord] = [
            BackupSettingRecord(key: "upstream.future.experimentalFlag", kind: .bool, value: "true"),
            BackupSettingRecord(key: "tr_fontSize", kind: .int, value: "22"),
            BackupSettingRecord(key: "reader.line.spacing", kind: .double, value: "10")
        ]

        let validated = try BackupPackage.validatedSettings(records)
        XCTAssertEqual(validated.count, 2)
        XCTAssertFalse(validated.contains(where: { $0.key == "upstream.future.experimentalFlag" }))
        XCTAssertEqual(validated.first(where: { $0.key == "tr_fontSize" })?.kind, .double)
        XCTAssertEqual(validated.first(where: { $0.key == "tr_fontSize" })?.value, "22")

        // Known key with invalid payload must still be rejected.
        let invalidKnown = [BackupSettingRecord(key: "tr_fontSize", kind: .double, value: "not-a-number")]
        XCTAssertThrowsError(try BackupPackage.validatedSettings(invalidKnown))
    }

    func testBackupDecodingSupportsUTF8BOMFractionalISO8601SparseFieldsAndBlankSearchHistory() throws {
        let rawJSON = """
        {
          "version": 2,
          "exportedAt": "2026-04-01T12:34:56.789Z",
          "searchHistory": ["  玄幻  ", "", "   ", "科幻"],
          "settings": [
            {"key": "unknown.otherVersion.key", "kind": "string", "value": "ignored"},
            {"key": "tr_fontSize", "kind": "double", "value": "21"}
          ]
        }
        """
        var bomData = Data([0xEF, 0xBB, 0xBF])
        bomData.append(Data(rawJSON.utf8))

        let decoded = try MeViewModel.decodeValidatedICloudBackupOffMainActor(from: bomData)
        XCTAssertEqual(decoded.version, 2)
        XCTAssertEqual(decoded.searchHistory, ["玄幻", "科幻"])
        XCTAssertEqual(decoded.settings.map(\.key), ["tr_fontSize"])
        XCTAssertTrue(decoded.sources.isEmpty)
        XCTAssertTrue(decoded.readingProgress.isEmpty)
    }

    @MainActor
    func testExternalBackupRestoreSearchHistoryPreservationExplicitEmptyAndValidation() async throws {
        let suiteName = "BackupImportCompatibilityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dbFilename = "backup-compat-\(UUID().uuidString).sqlite"
        let appSupportDir = try XCTUnwrap(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ).appendingPathComponent("mtsk")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: appSupportDir.appendingPathComponent(dbFilename + suffix))
            }
        }

        let container = DependencyContainer(databaseFilename: dbFilename)
        let fetchSearchHistory = FetchSearchHistoryUseCase(defaults: defaults)
        let saveSearchHistory = SaveSearchHistoryUseCase(defaults: defaults)
        let viewModel = MeViewModel(
            sourceRepository: container.sourceRepository,
            cacheRepository: container.cacheRepository,
            progressRepository: container.progressRepository,
            coverStore: container.coverStore,
            fetchSearchHistoryUseCase: fetchSearchHistory,
            saveSearchHistoryUseCase: saveSearchHistory,
            fetchBookDetailUseCase: container.fetchBookDetailUseCase,
            fetchChapterListUseCase: container.fetchChapterListUseCase,
            fetchChapterContentUseCase: container.fetchChapterContentUseCase,
            userDefaults: defaults
        )

        // Pre-populate local search history: ["历史记录1", "历史记录2"]
        saveSearchHistory.save(keyword: "历史记录2")
        saveSearchHistory.save(keyword: "历史记录1")
        XCTAssertEqual(fetchSearchHistory.execute().map(\.keyword), ["历史记录1", "历史记录2"])

        // 1. Sparse backup with ONLY version, exportedAt, and settings (NO searchHistory key):
        //    inspectBackup reports searchHistory omitted, and restore preserves local search history.
        let sparseSettingsOnlyJSON = """
        {
          "version": 2,
          "exportedAt": "2026-04-01T12:00:00Z",
          "settings": [
            {"key": "tr_fontSize", "kind": "double", "value": "23"}
          ]
        }
        """
        let sparseInspected = try MeViewModel.inspectBackup(from: Data(sparseSettingsOnlyJSON.utf8))
        XCTAssertFalse(sparseInspected.package.includesSearchHistory)
        XCTAssertFalse(sparseInspected.summary.includesSearchHistory)
        XCTAssertTrue(sparseInspected.summary.scopeDescription.contains("未包含"))
        await viewModel.restoreValidatedBackup(sparseInspected.package)
        XCTAssertEqual(defaults.object(forKey: "tr_fontSize") as? Double, 23)
        XCTAssertEqual(fetchSearchHistory.execute().map(\.keyword), ["历史记录1", "历史记录2"])

        // 2. Full backup with EXPLICIT empty "searchHistory": [] + settings:
        //    inspectBackup flags includesSearchHistory == true and warns search history will be cleared;
        //    inspection itself mutates nothing, and confirmed restore clears local search history.
        let explicitEmptyHistoryJSON = """
        {
          "version": 2,
          "exportedAt": "2026-04-01T12:05:00Z",
          "searchHistory": [],
          "settings": [
            {"key": "tr_fontSize", "kind": "double", "value": "24"}
          ]
        }
        """
        let emptyHistoryInspected = try MeViewModel.inspectBackup(from: Data(explicitEmptyHistoryJSON.utf8))
        XCTAssertTrue(emptyHistoryInspected.package.includesSearchHistory)
        XCTAssertTrue(emptyHistoryInspected.summary.includesSearchHistory)
        XCTAssertEqual(emptyHistoryInspected.summary.searchHistoryCount, 0)
        XCTAssertTrue(emptyHistoryInspected.summary.scopeDescription.contains("清空"))
        // Local state remains untouched until user confirms restore.
        XCTAssertEqual(defaults.object(forKey: "tr_fontSize") as? Double, 23)
        XCTAssertEqual(fetchSearchHistory.execute().map(\.keyword), ["历史记录1", "历史记录2"])

        await viewModel.restoreValidatedBackup(emptyHistoryInspected.package)
        XCTAssertEqual(defaults.object(forKey: "tr_fontSize") as? Double, 24)
        XCTAssertTrue(fetchSearchHistory.execute().isEmpty)

        // 3. Normal complete backup with non-empty searchHistory replaces local search history.
        let completeBackupJSON = """
        {
          "version": 2,
          "exportedAt": "2026-04-01T12:10:00Z",
          "searchHistory": ["新词"],
          "settings": [
            {"key": "tr_fontSize", "kind": "double", "value": "25"}
          ]
        }
        """
        let completeInspected = try MeViewModel.inspectBackup(from: Data(completeBackupJSON.utf8))
        XCTAssertTrue(completeInspected.package.includesSearchHistory)
        XCTAssertEqual(completeInspected.summary.searchHistoryCount, 1)
        XCTAssertTrue(completeInspected.summary.scopeDescription.contains("替换"))
        await viewModel.restoreValidatedBackup(completeInspected.package)
        XCTAssertEqual(defaults.object(forKey: "tr_fontSize") as? Double, 25)
        XCTAssertEqual(fetchSearchHistory.execute().map(\.keyword), ["新词"])

        // 4. Packages with NO restorable business content are rejected without mutating local state.
        let emptyPackageJSON = """
        {
          "version": 2,
          "exportedAt": "2026-04-01T12:15:00Z"
        }
        """
        XCTAssertThrowsError(try MeViewModel.inspectBackup(from: Data(emptyPackageJSON.utf8))) { error in
            XCTAssertTrue(error.localizedDescription.contains("没有可恢复的数据"))
        }

        let onlyEmptySearchHistoryJSON = """
        {
          "version": 2,
          "exportedAt": "2026-04-01T12:15:00Z",
          "searchHistory": []
        }
        """
        XCTAssertThrowsError(try MeViewModel.inspectBackup(from: Data(onlyEmptySearchHistoryJSON.utf8))) { error in
            XCTAssertTrue(error.localizedDescription.contains("没有可恢复的数据"))
        }

        // 5. Unsupported future version fails inspectBackup without touching local state.
        let unsupportedVersionJSON = """
        {
          "version": 99,
          "exportedAt": "2026-04-01T12:20:00Z",
          "searchHistory": ["不该生效"],
          "settings": [
            {"key": "tr_fontSize", "kind": "double", "value": "30"}
          ]
        }
        """
        XCTAssertThrowsError(try MeViewModel.inspectBackup(from: Data(unsupportedVersionJSON.utf8)))
        XCTAssertEqual(defaults.object(forKey: "tr_fontSize") as? Double, 25)
        XCTAssertEqual(fetchSearchHistory.execute().map(\.keyword), ["新词"])
    }

    @MainActor
    func testWhitespaceOnlySearchHistoryWithValidSourcesDoesNotClearLocalSearchHistory() async throws {
        let suiteName = "BackupImportCompatibilityTests.whitespace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let seedDB = "backup-seed-\(UUID().uuidString).sqlite"
        let targetDB = "backup-target-\(UUID().uuidString).sqlite"
        let appSupportDir = try XCTUnwrap(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ).appendingPathComponent("mtsk")
        defer {
            for db in [seedDB, targetDB] {
                for suffix in ["", "-wal", "-shm"] {
                    try? FileManager.default.removeItem(at: appSupportDir.appendingPathComponent(db + suffix))
                }
            }
        }

        // Seed a valid book source in a separate container to build a realistic backup payload.
        let seedContainer = DependencyContainer(databaseFilename: seedDB)
        let report = try await seedContainer.importSourcesUseCase.execute(rawJSON: C15ReadingFlowFixture.sourceJSON)
        XCTAssertGreaterThan(report.importedCount, 0)
        let seededSources = try await seedContainer.sourceRepository.fetchAll()
        XCTAssertFalse(seededSources.isEmpty)

        let targetContainer = DependencyContainer(databaseFilename: targetDB)
        let fetchSearchHistory = FetchSearchHistoryUseCase(defaults: defaults)
        let saveSearchHistory = SaveSearchHistoryUseCase(defaults: defaults)
        saveSearchHistory.save(keyword: "本机旧词2")
        saveSearchHistory.save(keyword: "本机旧词1")
        XCTAssertEqual(fetchSearchHistory.execute().map(\.keyword), ["本机旧词1", "本机旧词2"])

        let viewModel = MeViewModel(
            sourceRepository: targetContainer.sourceRepository,
            cacheRepository: targetContainer.cacheRepository,
            progressRepository: targetContainer.progressRepository,
            coverStore: targetContainer.coverStore,
            fetchSearchHistoryUseCase: fetchSearchHistory,
            saveSearchHistoryUseCase: saveSearchHistory,
            fetchBookDetailUseCase: targetContainer.fetchBookDetailUseCase,
            fetchChapterListUseCase: targetContainer.fetchChapterListUseCase,
            fetchChapterContentUseCase: targetContainer.fetchChapterContentUseCase,
            userDefaults: defaults
        )

        // Backup contains valid sources + non-empty searchHistory whose entries are ALL whitespace.
        // Unlike an explicit empty `[]`, sanitized-to-empty legacy entries must NOT wipe local search history.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let rawPackage = BackupPackage(
            version: BackupConstants.version,
            exportedAt: Date(timeIntervalSince1970: 1_775_000_000),
            sources: seededSources,
            readingProgress: [],
            searchHistory: ["   ", "\n\t", ""],
            settings: [],
            includesSearchHistory: true
        )
        let data = try encoder.encode(rawPackage)

        let inspected = try MeViewModel.inspectBackup(from: data)
        XCTAssertEqual(inspected.package.sources.count, seededSources.count)
        XCTAssertTrue(inspected.package.searchHistory.isEmpty)
        XCTAssertFalse(inspected.package.includesSearchHistory)
        XCTAssertFalse(inspected.summary.includesSearchHistory)
        XCTAssertTrue(inspected.summary.scopeDescription.contains("未包含"))
        XCTAssertFalse(inspected.summary.scopeDescription.contains("清空"))

        await viewModel.restoreValidatedBackup(inspected.package)
        let restoredSources = try await targetContainer.sourceRepository.fetchAll()
        XCTAssertEqual(restoredSources.count, seededSources.count)
        XCTAssertEqual(fetchSearchHistory.execute().map(\.keyword), ["本机旧词1", "本机旧词2"])
    }

    func testExternalFileImportKindClassifiesBackupsLargeSortedUTF8BoundaryAndOtherJSON() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("backup-kind-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. .mtskbackup & small backup JSON
        let mtskbackupURL = tempDir.appendingPathComponent("sample.mtskbackup")
        try Data("{}".utf8).write(to: mtskbackupURL)
        XCTAssertEqual(ExternalFileImportKind(fileURL: mtskbackupURL), .backup)

        let backupJSONURL = tempDir.appendingPathComponent("sample-backup.json")
        let backupJSON = """
        {"version":2,"exportedAt":"2026-04-01T12:00:00Z","sources":[],"readingProgress":[],"settings":[]}
        """
        try Data(backupJSON.utf8).write(to: backupJSONURL)
        let smallInspection = try XCTUnwrap(ExternalJSONStructureInspector.inspect(at: backupJSONURL))
        XCTAssertTrue(smallInspection.looksLikeBackup)
        XCTAssertEqual(ExternalFileImportKind(fileURL: backupJSONURL), .backup)
        XCTAssertTrue(BackupPackage.looksLikeBackupJSON(at: backupJSONURL))

        // 2. Large sorted JSON backup (> 5125 bytes) where "readingProgress"/"sources" pushes "version" past offset 5111
        let fillerText = String(repeating: "a", count: 5100)
        let largeSortedBackupJSON = """
        {"exportedAt":"2026-04-01T12:00:00Z","readingProgress":[{"bookID":"b1","note":"\(fillerText)"}],"settings":[],"sources":[],"version":2}
        """
        let largeSortedData = Data(largeSortedBackupJSON.utf8)
        XCTAssertGreaterThan(largeSortedData.count, 5125)
        let versionOffset = try XCTUnwrap(largeSortedData.range(of: Data("\"version\"".utf8))).lowerBound
        XCTAssertGreaterThan(versionOffset, 5111)

        let largeSortedURL = tempDir.appendingPathComponent("large-sorted-backup.json")
        try largeSortedData.write(to: largeSortedURL)
        let largeInspection = try XCTUnwrap(ExternalJSONStructureInspector.inspect(at: largeSortedURL))
        XCTAssertTrue(largeInspection.looksLikeBackup)
        XCTAssertTrue(largeInspection.matchedKeys.contains("version"))
        XCTAssertTrue(largeInspection.matchedKeys.contains("exportedAt"))
        XCTAssertEqual(ExternalFileImportKind(fileURL: largeSortedURL), .backup)
        XCTAssertTrue(BackupPackage.looksLikeBackupJSON(at: largeSortedURL))

        // 3. Multi-byte UTF-8 Chinese character straddling byte offset 4096 (starts at 4095, spans 4095..4097)
        let utf8Prefix = "{\"exportedAt\":\"2026-04-01T12:00:00Z\",\"sources\":[{\"name\":\""
        let padLength = 4095 - utf8Prefix.utf8.count
        XCTAssertGreaterThan(padLength, 0)
        let chineseStraddlingJSON = utf8Prefix
            + String(repeating: "x", count: padLength)
            + "中文字符跨越4096字节边界测试"
            + "\"}],\"settings\":[],\"version\":2}"
        let chineseData = Data(chineseStraddlingJSON.utf8)
        // Confirm byte 4095 is the leading byte 0xE4 of '中' (0xE4 0xB8 0xAD), straddling 4096.
        XCTAssertEqual(chineseData[4095], 0xE4)
        XCTAssertEqual(chineseData[4096], 0xB8)
        XCTAssertEqual(chineseData[4097], 0xAD)

        let chineseBoundaryURL = tempDir.appendingPathComponent("chinese-utf8-4096-backup.json")
        try chineseData.write(to: chineseBoundaryURL)
        let chineseInspection = try XCTUnwrap(ExternalJSONStructureInspector.inspect(at: chineseBoundaryURL))
        XCTAssertTrue(chineseInspection.looksLikeBackup)
        XCTAssertEqual(ExternalFileImportKind(fileURL: chineseBoundaryURL), .backup)

        // 4. Normal book source JSON (both array and single object)
        let sourceArrayURL = tempDir.appendingPathComponent("booksource-array.json")
        try Data("[{\"bookSourceName\":\"测试源\",\"bookSourceUrl\":\"https://example.com\"}]".utf8).write(to: sourceArrayURL)
        XCTAssertEqual(ExternalFileImportKind(fileURL: sourceArrayURL), .source)

        let sourceObjectURL = tempDir.appendingPathComponent("booksource-single.json")
        try Data("{\"bookSourceName\":\"单条测试源\",\"bookSourceUrl\":\"https://example.org\",\"searchUrl\":\"/s?q={{key}}\"}".utf8).write(to: sourceObjectURL)
        XCTAssertEqual(ExternalFileImportKind(fileURL: sourceObjectURL), .source)

        // 6. Theme manifest JSON -> .appTheme
        let themeManifestURL = tempDir.appendingPathComponent("theme.json")
        let themeManifestJSON = """
        {"schemaVersion":1,"id":"test.theme.paper","name":"测试纸张主题","base":"light"}
        """
        try Data(themeManifestJSON.utf8).write(to: themeManifestURL)
        let themeInspection = try XCTUnwrap(ExternalJSONStructureInspector.inspect(at: themeManifestURL))
        XCTAssertTrue(themeInspection.mayBeThemeManifest)
        XCTAssertFalse(themeInspection.looksLikeBackup)
        XCTAssertEqual(ExternalFileImportKind(fileURL: themeManifestURL), .appTheme)

        // 7. Voice pack JSON -> .voicePack
        let voicePackURL = tempDir.appendingPathComponent("voicepack.json")
        let voicePackJSON = """
        {"format":"mtsk-voicepack","version":1,"profiles":[{"name":"测试语音","url":"https://tts.example.com/speak?text={{speakText}}"}]}
        """
        try Data(voicePackJSON.utf8).write(to: voicePackURL)
        let voiceInspection = try XCTUnwrap(ExternalJSONStructureInspector.inspect(at: voicePackURL))
        XCTAssertTrue(voiceInspection.mayBeVoicePack)
        XCTAssertFalse(voiceInspection.looksLikeBackup)
        XCTAssertEqual(ExternalFileImportKind(fileURL: voicePackURL), .voicePack)
    }

    func testBackupFileLoaderReadsCoordinatedFileAndEnforcesSizeBound() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("backup-loader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("test.mtskbackup")
        let payload = Data("{\"version\":2}".utf8)
        try payload.write(to: fileURL)

        let read = try BackupFileLoader.readBackupDataSync(from: fileURL, maximumBytes: 1024)
        XCTAssertEqual(read, payload)

        XCTAssertThrowsError(try BackupFileLoader.readBackupDataSync(from: fileURL, maximumBytes: 4))
    }

    @MainActor
    func testExternalBackupRestoresLocalBookAnnotationsWithMatchingMissingNewerAndIdempotency() async throws {
        let suiteName = "BackupImportCompatibilityTests.localNotes.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dbFilename = "backup-local-notes-\(UUID().uuidString).sqlite"
        let appSupportDir = try XCTUnwrap(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ).appendingPathComponent("mtsk")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: appSupportDir.appendingPathComponent(dbFilename + suffix))
            }
        }

        let container = DependencyContainer(databaseFilename: dbFilename)
        let viewModel = MeViewModel(
            sourceRepository: container.sourceRepository,
            cacheRepository: container.cacheRepository,
            progressRepository: container.progressRepository,
            coverStore: container.coverStore,
            fetchSearchHistoryUseCase: FetchSearchHistoryUseCase(defaults: defaults),
            saveSearchHistoryUseCase: SaveSearchHistoryUseCase(defaults: defaults),
            fetchBookDetailUseCase: container.fetchBookDetailUseCase,
            fetchChapterListUseCase: container.fetchChapterListUseCase,
            fetchChapterContentUseCase: container.fetchChapterContentUseCase,
            userDefaults: defaults,
            bookDataStore: container.backupBookDataStore
        )

        let installedBook = LocalBook(
            id: "installed-local-book-1",
            title: "本地测试书",
            author: "Tester",
            format: .txt,
            chapters: [],
            navigation: [],
            coverPath: nil,
            importedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let uninstalledBook = LocalBook(
            id: "missing-local-book-2",
            title: "未安装的书",
            author: "Tester",
            format: .epub,
            chapters: [],
            navigation: [],
            coverPath: nil,
            importedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let installedBookID = LocalBookReadAloudSource.bookID(for: installedBook)
        let missingBookID = LocalBookReadAloudSource.bookID(for: uninstalledBook)

        let t1 = Date(timeIntervalSince1970: 1_710_000_000)
        let t2 = Date(timeIntervalSince1970: 1_710_001_000)
        let t3 = Date(timeIntervalSince1970: 1_710_002_000)

        let noteForInstalled = BookAnnotationEntry(
            id: "note-installed-1",
            bookID: installedBookID,
            chapterTitle: "第一章",
            chapterIndex: 0,
            utf16Location: 10,
            utf16Length: 8,
            quoteText: "雨声渐起",
            noteText: "备份笔记内容",
            createdAt: t1,
            updatedAt: t2
        )
        let noteForMissing = BookAnnotationEntry(
            id: "note-missing-1",
            bookID: missingBookID,
            chapterTitle: "第二章",
            chapterIndex: 1,
            utf16Location: 20,
            utf16Length: 6,
            quoteText: "缺失书籍摘录",
            noteText: "不该写入",
            createdAt: t1,
            updatedAt: t2
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        // 1. Local-notes-only backup when ZERO matching local books exist:
        //    must NOT report false success ("恢复完成"); must explicitly state skipped due to missing local books.
        let missingOnlyPackage = BackupPackage(
            version: BackupConstants.version,
            exportedAt: t2,
            sources: [],
            readingProgress: [],
            searchHistory: [],
            settings: [],
            localBookAnnotations: [noteForMissing],
            includesSearchHistory: false
        )
        let missingOnlyData = try encoder.encode(missingOnlyPackage)
        let missingOnlyInspected = try MeViewModel.inspectBackup(from: missingOnlyData)
        XCTAssertEqual(missingOnlyInspected.summary.localBookAnnotationCount, 1)
        await viewModel.restoreValidatedBackup(missingOnlyInspected.package, localBooks: [installedBook])
        let missingStored = try await container.bookAnnotationRepository.fetch(bookID: missingBookID)
        XCTAssertTrue(missingStored.isEmpty)
        let missingMsg = try XCTUnwrap(viewModel.actionMessage)
        XCTAssertFalse(missingMsg.contains("恢复完成"))
        XCTAssertTrue(missingMsg.contains("未找到") || missingMsg.contains("跳过"))

        // 2. Local-notes-only backup with matching local book -> restores into SQLite and reports count.
        let notesOnlyPackage = BackupPackage(
            version: BackupConstants.version,
            exportedAt: t2,
            sources: [],
            readingProgress: [],
            searchHistory: [],
            settings: [],
            localBookAnnotations: [noteForInstalled],
            includesSearchHistory: false
        )
        let notesOnlyData = try encoder.encode(notesOnlyPackage)
        let notesOnlyInspected = try MeViewModel.inspectBackup(from: notesOnlyData)
        await viewModel.restoreValidatedBackup(notesOnlyInspected.package, localBooks: [installedBook])
        let storedAfterFirst = try await container.bookAnnotationRepository.fetch(bookID: installedBookID)
        XCTAssertEqual(storedAfterFirst.count, 1)
        XCTAssertEqual(storedAfterFirst.first?.noteText, "备份笔记内容")
        XCTAssertTrue(viewModel.actionMessage?.contains("1 条") == true)

        // 3. Repeated restore is idempotent (same timestamp skipped, still 1 record in DB).
        await viewModel.restoreValidatedBackup(notesOnlyInspected.package, localBooks: [installedBook])
        let storedAfterRepeat = try await container.bookAnnotationRepository.fetch(bookID: installedBookID)
        XCTAssertEqual(storedAfterRepeat.count, 1)
        XCTAssertTrue(viewModel.actionMessage?.contains("无需更新") == true || viewModel.actionMessage?.contains("保留") == true)

        // 4. Newer local note is preserved when backup carries an older version of the same note ID.
        var newerLocalNote = noteForInstalled
        newerLocalNote.noteText = "本机更新后的笔记"
        newerLocalNote.updatedAt = t3
        try await container.bookAnnotationRepository.save(newerLocalNote)

        await viewModel.restoreValidatedBackup(notesOnlyInspected.package, localBooks: [installedBook])
        let storedAfterNewerGuard = try await container.bookAnnotationRepository.fetch(bookID: installedBookID)
        XCTAssertEqual(storedAfterNewerGuard.count, 1)
        XCTAssertEqual(storedAfterNewerGuard.first?.noteText, "本机更新后的笔记")

        // 5. Mixed backup (settings + matching local note + missing local book note):
        //    restores settings & matching new note, skips missing book note, and reports both in summary.
        let secondNoteForInstalled = BookAnnotationEntry(
            id: "note-installed-2",
            bookID: installedBookID,
            chapterTitle: "第三章",
            chapterIndex: 2,
            utf16Location: 50,
            utf16Length: 10,
            quoteText: "混合包摘录",
            noteText: "混合包笔记",
            createdAt: t2,
            updatedAt: t3
        )
        let mixedPackage = BackupPackage(
            version: BackupConstants.version,
            exportedAt: t3,
            sources: [],
            readingProgress: [],
            searchHistory: [],
            settings: [BackupSettingRecord(key: "tr_fontSize", kind: .double, value: "26")],
            localBookAnnotations: [secondNoteForInstalled, noteForMissing],
            includesSearchHistory: false
        )
        let mixedData = try encoder.encode(mixedPackage)
        let mixedInspected = try MeViewModel.inspectBackup(from: mixedData)
        await viewModel.restoreValidatedBackup(mixedInspected.package, localBooks: [installedBook])

        XCTAssertEqual(defaults.object(forKey: "tr_fontSize") as? Double, 26)
        let storedAfterMixed = try await container.bookAnnotationRepository.fetch(bookID: installedBookID)
        XCTAssertEqual(Set(storedAfterMixed.map(\.id)), ["note-installed-1", "note-installed-2"])
        XCTAssertEqual(storedAfterMixed.first(where: { $0.id == "note-installed-2" })?.noteText, "混合包笔记")
        let missingAfterMixed = try await container.bookAnnotationRepository.fetch(bookID: missingBookID)
        XCTAssertTrue(missingAfterMixed.isEmpty)
        let mixedMsg = try XCTUnwrap(viewModel.actionMessage)
        XCTAssertTrue(mixedMsg.contains("已恢复本地书籍笔记 1 条"))
        XCTAssertTrue(mixedMsg.contains("跳过 1 条本地笔记"))
    }

    @MainActor
    func testFullBackupNormalizesLegacyDiscoverPrefersCuratedAndValidatesTriStatePreferences() throws {
        // 旧 bool 键归一化为三态字符串键
        let legacyValidated = try BackupPackage.validatedSettings([
            BackupSettingRecord(key: "discover.prefersCurated", kind: .bool, value: "true")
        ])
        XCTAssertEqual(legacyValidated, [
            BackupSettingRecord(key: "discover.displayMode", kind: .string, value: "curated")
        ])

        // 新旧并存时以规范键为准
        let precedenceValidated = try BackupPackage.validatedSettings([
            BackupSettingRecord(key: "discover.prefersCurated", kind: .bool, value: "true"),
            BackupSettingRecord(key: "discover.displayMode", kind: .string, value: "list")
        ])
        XCTAssertEqual(precedenceValidated, [
            BackupSettingRecord(key: "discover.displayMode", kind: .string, value: "list")
        ])

        // 非法三态值或非法旧 bool 值必须拒绝
        XCTAssertThrowsError(try BackupPackage.validatedSettings([
            BackupSettingRecord(key: "discover.displayMode", kind: .string, value: "unexpected")
        ]))
        XCTAssertThrowsError(try BackupPackage.validatedSettings([
            BackupSettingRecord(key: "bookshelf.resumeCardMode", kind: .string, value: "unexpected")
        ]))
        XCTAssertThrowsError(try BackupPackage.validatedSettings([
            BackupSettingRecord(key: "discover.prefersCurated", kind: .bool, value: "maybe")
        ]))

        // applyBackupSettings 写入规范键时应移除遗留旧键
        let suite = "BackupLegacyDiscover.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "discover.prefersCurated")
        _ = try MeViewModel.applyBackupSettings([
            BackupSettingRecord(key: "discover.displayMode", kind: .string, value: "followTheme"),
            BackupSettingRecord(key: "bookshelf.resumeCardMode", kind: .string, value: "show")
        ], userDefaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "discover.displayMode"), "followTheme")
        XCTAssertEqual(defaults.string(forKey: "bookshelf.resumeCardMode"), "show")
        XCTAssertNil(defaults.object(forKey: "discover.prefersCurated"))
    }

    @MainActor
    func testFullBackupNormalizesLegacyYelanAppearanceAndCleansLegacyKey() throws {
        let legacyValidated = try BackupPackage.validatedSettings([
            BackupSettingRecord(key: "yelan.appearance", kind: .string, value: "night")
        ])
        XCTAssertEqual(legacyValidated, [
            BackupSettingRecord(key: "app.appearance", kind: .string, value: "night")
        ])

        let precedenceValidated = try BackupPackage.validatedSettings([
            BackupSettingRecord(key: "yelan.appearance", kind: .string, value: "night"),
            BackupSettingRecord(key: "app.appearance", kind: .string, value: "day")
        ])
        XCTAssertEqual(precedenceValidated, [
            BackupSettingRecord(key: "app.appearance", kind: .string, value: "day")
        ])

        XCTAssertThrowsError(try BackupPackage.validatedSettings([
            BackupSettingRecord(key: "yelan.appearance", kind: .string, value: "invalid")
        ]))
        XCTAssertThrowsError(try BackupPackage.validatedSettings([
            BackupSettingRecord(key: "app.appearance", kind: .string, value: "invalid")
        ]))
        XCTAssertThrowsError(try BackupPackage.validatedSettings([
            BackupSettingRecord(key: "yelan.appearance", kind: .string, value: " night ")
        ]))
        XCTAssertThrowsError(try BackupPackage.validatedSettings([
            BackupSettingRecord(key: "app.appearance", kind: .string, value: " night ")
        ]))

        let suite = "LegacyAppearanceBackup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("day", forKey: "yelan.appearance")
        _ = try MeViewModel.applyBackupSettings([
            BackupSettingRecord(key: "app.appearance", kind: .string, value: "night")
        ], userDefaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "app.appearance"), "night")
        XCTAssertNil(defaults.object(forKey: "yelan.appearance"))
    }

    @MainActor
    func testBackupRoundTripsFollowsSystemReduceMotionAndLegacyDefaultsToTrue() throws {
        let key = ReaderPreferencesStore.followsSystemReduceMotionKey
        let sourceSuite = "BackupReduceMotion.source.\(UUID().uuidString)"
        let sourceDefaults = try XCTUnwrap(UserDefaults(suiteName: sourceSuite))
        defer { sourceDefaults.removePersistentDomain(forName: sourceSuite) }

        // 旧备份缺失该键时默认开启（跟随系统减弱动态效果），且不污染 UserDefaults
        let freshStore = ReaderPreferencesStore(defaults: sourceDefaults, premiumGate: nil)
        XCTAssertTrue(freshStore.followsSystemReduceMotion)
        XCTAssertNil(sourceDefaults.object(forKey: key))

        sourceDefaults.set(false, forKey: key)
        let collected = try MeViewModel.collectBackupSettings(userDefaults: sourceDefaults)
        let record = try XCTUnwrap(collected.first(where: { $0.key == key }))
        XCTAssertEqual(record.kind, .bool)
        XCTAssertEqual(record.value, "false")

        let validated = try BackupPackage.validatedSettings([record])
        XCTAssertEqual(validated, [record])

        let targetSuite = "BackupReduceMotion.target.\(UUID().uuidString)"
        let targetDefaults = try XCTUnwrap(UserDefaults(suiteName: targetSuite))
        defer { targetDefaults.removePersistentDomain(forName: targetSuite) }
        let liveStore = ReaderPreferencesStore(defaults: targetDefaults, premiumGate: nil)
        XCTAssertTrue(liveStore.followsSystemReduceMotion)

        _ = try MeViewModel.applyBackupSettings(
            validated,
            userDefaults: targetDefaults,
            migrationSafeArea: .zero
        )
        XCTAssertEqual(targetDefaults.object(forKey: key) as? Bool, false)
        XCTAssertFalse(liveStore.followsSystemReduceMotion)
    }
}
