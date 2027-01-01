import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import mtsk

final class LocalBackupSelectiveArchiveTests: XCTestCase {
    func testAll22BackupItemsExistNoDuplicateSettingOwnershipAndSensitiveKeysExcluded() {
        XCTAssertEqual(LocalBackupItemID.allCases.count, 22)
        let grouped = Set(LocalBackupGroup.allCases.flatMap(\.items))
        XCTAssertEqual(grouped, Set(LocalBackupItemID.allCases))

        let defaultSelection = LocalBackupItemID.defaultExportSelection
        XCTAssertEqual(defaultSelection.count, 20)
        XCTAssertFalse(defaultSelection.contains(.localBookOriginals))
        XCTAssertFalse(defaultSelection.contains(.webDAVSettings))
        XCTAssertTrue(defaultSelection.contains(.comicAndAppearanceSettings))

        // Dynamically derived from actual partitions (no copied test list).
        let allPartitionedKeys = LocalBackupSettingPartition.allSelectableSettingKeys
        XCTAssertFalse(allPartitionedKeys.isEmpty)

        // Every selectable setting key must map back to exactly one item owner.
        var ownerCountByKey: [String: Int] = [:]
        for item in LocalBackupItemID.allCases {
            for key in LocalBackupSettingPartition.settingKeys(for: item) {
                ownerCountByKey[key, default: 0] += 1
            }
        }
        let duplicates = ownerCountByKey.filter { $0.value > 1 }.keys.sorted()
        XCTAssertTrue(duplicates.isEmpty, "Duplicate setting key ownership: \(duplicates)")

        for key in allPartitionedKeys {
            XCTAssertNotNil(
                LocalBackupSettingPartition.itemID(forSettingKey: key),
                "Key must resolve to an item owner: \(key)"
            )
            XCTAssertFalse(
                LocalBackupSettingPartition.excludedSensitiveOrTransientKeys.contains(key),
                "Excluded key must not appear in selectable partition: \(key)"
            )
        }

        for forbidden in [
            "tr_speechHTTPAuthTemplate",
            "tr_speechHTTPAuthToken",
            "webdav.autoSync",
            "webdav.lastAutoSyncAt",
            "icloud.backup.automatic",
            "webdav.sync.history",
            "webdav.retry.queue",
            "webdav.legacyCredentialScope.v1",
            "mtsk.cookie.store",
            "mtsk.backup.lastExportAt",
            LocalBackupSettingPartition.annotationFieldPendingKey,
            "mtsk.backup.noteOnlyAnnotationIDs.v1"
        ] {
            XCTAssertFalse(allPartitionedKeys.contains(forbidden))
            XCTAssertTrue(LocalBackupSettingPartition.excludedSensitiveOrTransientKeys.contains(forbidden))
        }
    }

    func testGlobalAppearanceSplitAndSelectiveMergePreservesUntouchedSection() {
        let original = """
        {
          "enabled": true,
          "mode": "manual",
          "day": {
            "themeIndex": 12,
            "layout": { "fontSize": 18, "lineSpacing": 8 }
          },
          "night": {
            "themeIndex": 11,
            "customThemeID": "custom-night-1",
            "layout": { "fontSize": 20, "lineSpacing": 10 }
          }
        }
        """

        let split = LocalBackupSettingPartition.splitGlobalAppearanceJSON(original)
        XCTAssertEqual(split.colors?.enabled, true)
        XCTAssertEqual(split.colors?.dayThemeIndex, 12)
        XCTAssertEqual(split.colors?.nightCustomThemeID, "custom-night-1")
        XCTAssertNotNil(split.dayLayoutJSON)
        XCTAssertNotNil(split.nightLayoutJSON)

        let updatedColors = BackupGlobalAppearanceColorRecord(
            enabled: false,
            modeRaw: "system",
            dayThemeIndex: 4,
            dayCustomThemeID: "custom-day-2",
            nightThemeIndex: 9,
            nightCustomThemeID: nil
        )
        let colorMerged = LocalBackupSettingPartition.mergingGlobalAppearanceJSON(
            existingJSON: original,
            colors: updatedColors,
            dayLayoutJSON: nil,
            nightLayoutJSON: nil
        )
        let colorMergedSplit = LocalBackupSettingPartition.splitGlobalAppearanceJSON(colorMerged ?? "")
        XCTAssertEqual(colorMergedSplit.colors?.dayThemeIndex, 4)
        XCTAssertEqual(colorMergedSplit.dayLayoutJSON, split.dayLayoutJSON)
        XCTAssertEqual(colorMergedSplit.nightLayoutJSON, split.nightLayoutJSON)
    }

    func testOrdinaryZipIsRejectedAsLocalBookArchive() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OrdinaryZipTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let zipURL = tempDir.appendingPathComponent("random.zip")
        try Data("not-a-valid-zip-or-local-book-archive".utf8).write(to: zipURL)

        XCTAssertFalse(LocalBackupArchiveFormat.looksLikeLocalBookArchiveZip(at: zipURL))
        XCTAssertNil(ExternalFileImportKind(fileURL: zipURL))
    }

    func testLegacyCategoryPlaceholderSearchHistoryNeverExposesOrClears() {
        let now = Date(timeIntervalSince1970: 1_720_000_000)

        for category in [BackupContentCategory.sources, .bookshelf] {
            let pkg = BackupPackage(
                version: BackupConstants.version,
                exportedAt: now,
                category: category,
                sources: [],
                readingProgress: [],
                searchHistory: [],
                settings: [],
                includesSearchHistory: true
            )
            let normalized = LocalBackupRestorePlanBuilder.adaptLegacyPackage(pkg)
            XCTAssertEqual(normalized.searchHistoryMode, .none)
            XCTAssertNil(normalized.payload.searchHistory)
            let descriptors = LocalBackupRestorePlanBuilder.buildDescriptors(for: normalized)
            XCTAssertFalse(descriptors.contains { $0.id == .searchHistory })
        }

        let emptyHistoryCat = BackupPackage(
            version: BackupConstants.version,
            exportedAt: now,
            category: .readingHistory,
            sources: [],
            readingProgress: [],
            searchHistory: [],
            settings: [],
            includesSearchHistory: true
        )
        XCTAssertEqual(LocalBackupRestorePlanBuilder.adaptLegacyPackage(emptyHistoryCat).searchHistoryMode, .none)

        let nonEmptyHistoryCat = BackupPackage(
            version: BackupConstants.version,
            exportedAt: now,
            category: .readingHistory,
            sources: [],
            readingProgress: [],
            searchHistory: ["合并词"],
            settings: [],
            includesSearchHistory: true
        )
        XCTAssertEqual(LocalBackupRestorePlanBuilder.adaptLegacyPackage(nonEmptyHistoryCat).searchHistoryMode, .merge(count: 1))
    }

    @MainActor
    func testReadingHistoryExportAndRestoreNeverOverwriteProgressOrBookshelf() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let oldDate = Date(timeIntervalSince1970: 1_720_000_000)
        let newDate = Date(timeIntervalSince1970: 1_720_020_000)
        let bookID = "src::https://example.com/history-progress-sep"

        // Backup contains a NEWER non-shelf record at chapter 2, offset 12.
        try await fixture.container.progressRepository.save(
            ReadingProgressEntry(
                bookID: bookID,
                bookTitle: "分离测试书",
                author: "作者",
                coverURL: "",
                coverLocalPath: "",
                chapterURL: "https://example.com/c2",
                chapterTitle: "第 2 章",
                offset: 12,
                createdAt: oldDate,
                updatedAt: newDate,
                isInBookshelf: false
            )
        )

        let historyURL = try await fixture.coordinator.exportBackup(selectedItems: [.readingHistory])
        defer { try? FileManager.default.removeItem(at: historyURL.deletingLastPathComponent()) }
        let bothURL = try await fixture.coordinator.exportBackup(selectedItems: [.readingHistory, .readingProgress])
        defer { try? FileManager.default.removeItem(at: bothURL.deletingLastPathComponent()) }

        // Verify exported history payload has NO chapter/offset/locator fields.
        let preparedHistory = try await fixture.coordinator.inspectRestoreSource(at: historyURL)
        defer { preparedHistory.cleanup() }
        XCTAssertEqual(preparedHistory.availableIDs, [.readingHistory])
        let payloadData = try Data(contentsOf: try XCTUnwrap(preparedHistory.archive?.extractedRootURL.appendingPathComponent(LocalBackupArchiveFormat.payloadFileName)))
        let payloadJSON = try XCTUnwrap(String(data: payloadData, encoding: .utf8))
        XCTAssertFalse(payloadJSON.contains("chapterURL"))
        XCTAssertFalse(payloadJSON.contains("chapterTitle"))
        XCTAssertFalse(payloadJSON.contains("\"offset\""))
        XCTAssertFalse(payloadJSON.contains("\"locator\""))

        // Replace local state with non-shelf chapter 9, offset 420 (OLDER timestamp).
        try await fixture.container.progressRepository.saveReplacingNewer(
            ReadingProgressEntry(
                bookID: bookID,
                bookTitle: "分离测试书",
                author: "作者",
                coverURL: "",
                coverLocalPath: "",
                chapterURL: "https://example.com/c9",
                chapterTitle: "第 9 章",
                offset: 420,
                createdAt: oldDate,
                updatedAt: oldDate,
                isInBookshelf: false
            )
        )

        // Restore ONLY readingHistory: chapter 9 offset 420 and isInBookshelf=false MUST stay intact!
        _ = try await fixture.coordinator.executeRestore(prepared: preparedHistory, selectedItems: [.readingHistory])
        let fetchedAfterHistoryOnly = try await fixture.container.progressRepository.fetch(bookID: bookID)
        let afterHistoryOnly = try XCTUnwrap(fetchedAfterHistoryOnly)
        XCTAssertEqual(afterHistoryOnly.chapterTitle, "第 9 章")
        XCTAssertEqual(afterHistoryOnly.offset, 420)
        XCTAssertFalse(afterHistoryOnly.isInBookshelf)

        // Restore history -> then progress from empty DB: exact chapter 2 offset 12 is restored without joining bookshelf.
        try await fixture.container.progressRepository.remove(bookID: bookID)
        let preparedBoth = try await fixture.coordinator.inspectRestoreSource(at: bothURL)
        defer { preparedBoth.cleanup() }
        _ = try await fixture.coordinator.executeRestore(prepared: preparedBoth, selectedItems: [.readingHistory])
        let fetchedPlaceholder = try await fixture.container.progressRepository.fetch(bookID: bookID)
        let placeholder = try XCTUnwrap(fetchedPlaceholder)
        XCTAssertTrue(placeholder.chapterURL.isEmpty)
        XCTAssertFalse(placeholder.isInBookshelf)

        _ = try await fixture.coordinator.executeRestore(prepared: preparedBoth, selectedItems: [.readingProgress])
        let fetchedAfterProgress = try await fixture.container.progressRepository.fetch(bookID: bookID)
        let afterProgress = try XCTUnwrap(fetchedAfterProgress)
        XCTAssertEqual(afterProgress.chapterTitle, "第 2 章")
        XCTAssertEqual(afterProgress.offset, 12)
        XCTAssertFalse(afterProgress.isInBookshelf)
    }

    @MainActor
    func testHighlightsAndNotesSplitSequentialAndCombinedRestoreSameTimestamp() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let t1 = Date(timeIntervalSince1970: 1_720_010_000)
        let t2 = Date(timeIntervalSince1970: 1_720_011_000)
        let bookID = "src::https://example.com/ann-seq"

        let seedBook = ReadingProgressEntry(
            bookID: bookID,
            bookTitle: "标注书",
            author: "乙",
            coverURL: "",
            coverLocalPath: "",
            chapterURL: "https://example.com/c1",
            chapterTitle: "第一章",
            offset: 0,
            createdAt: t1,
            updatedAt: t1,
            isInBookshelf: true
        )
        try await fixture.container.progressRepository.save(seedBook)
        try await fixture.container.bookAnnotationRepository.save(
            BookAnnotationEntry(
                id: "ann-seq-1",
                bookID: bookID,
                chapterTitle: "第一章",
                chapterIndex: 0,
                utf16Location: 10,
                utf16Length: 6,
                quoteText: "原文摘录",
                style: .wave,
                color: .plum,
                noteText: "同版本笔记",
                createdAt: t1,
                updatedAt: t1
            )
        )

        let bothURL = try await fixture.coordinator.exportBackup(selectedItems: [.highlights, .notes])
        defer { try? FileManager.default.removeItem(at: bothURL.deletingLastPathComponent()) }
        let prepared = try await fixture.coordinator.inspectRestoreSource(at: bothURL)
        defer { prepared.cleanup() }

        // Sequence 1: note -> highlight (same timestamp t1) must backfill true style/color into placeholder.
        try await fixture.container.bookAnnotationRepository.remove(id: "ann-seq-1")
        _ = try await fixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.notes])
        let fetchedNoteOnly = try await fixture.container.bookAnnotationRepository.fetch(bookID: bookID).first
        let noteOnly = try XCTUnwrap(fetchedNoteOnly)
        XCTAssertEqual(noteOnly.noteText, "同版本笔记")

        _ = try await fixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.highlights])
        let afterNoteThenHighlight = try await fixture.container.bookAnnotationRepository.fetch(bookID: bookID)
        XCTAssertEqual(afterNoteThenHighlight.count, 1)
        XCTAssertEqual(afterNoteThenHighlight[0].style, .wave)
        XCTAssertEqual(afterNoteThenHighlight[0].color, .plum)
        XCTAssertEqual(afterNoteThenHighlight[0].noteText, "同版本笔记")

        // Sequence 2: highlight -> note (same timestamp t1) must backfill noteText.
        try await fixture.container.bookAnnotationRepository.remove(id: "ann-seq-1")
        _ = try await fixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.highlights])
        _ = try await fixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.notes])
        let afterHighlightThenNote = try await fixture.container.bookAnnotationRepository.fetch(bookID: bookID)
        XCTAssertEqual(afterHighlightThenNote.count, 1)
        XCTAssertEqual(afterHighlightThenNote[0].style, .wave)
        XCTAssertEqual(afterHighlightThenNote[0].color, .plum)
        XCTAssertEqual(afterHighlightThenNote[0].noteText, "同版本笔记")

        // Newer local edit must be protected when restoring older backup t1.
        var newerLocal = afterHighlightThenNote[0]
        newerLocal.style = .highlight
        newerLocal.color = .sage
        newerLocal.noteText = "本地最新笔记"
        newerLocal.updatedAt = t2
        try await fixture.container.bookAnnotationRepository.save(newerLocal)

        _ = try await fixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.highlights, .notes])
        let fetchedProtected = try await fixture.container.bookAnnotationRepository.fetch(bookID: bookID).first
        let protected = try XCTUnwrap(fetchedProtected)
        XCTAssertEqual(protected.style, .highlight)
        XCTAssertEqual(protected.color, .sage)
        XCTAssertEqual(protected.noteText, "本地最新笔记")
    }

    @MainActor
    func testExistingAnnotationSequentialHighlightAndNoteRestoreWithMidStepEditProtection() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let t1 = Date(timeIntervalSince1970: 1_720_010_000)
        let t2 = Date(timeIntervalSince1970: 1_720_020_000)
        let bookID = "src::https://example.com/ann-existing-seq"
        let annID = "ann-existing-1"

        try await fixture.container.progressRepository.save(
            ReadingProgressEntry(
                bookID: bookID,
                bookTitle: "已有标注书",
                author: "丙",
                coverURL: "",
                coverLocalPath: "",
                chapterURL: "https://example.com/c1",
                chapterTitle: "第一章",
                offset: 0,
                createdAt: t1,
                updatedAt: t1,
                isInBookshelf: true
            )
        )

        // Export backup at T2 (wave + plum + newNote)
        try await fixture.container.bookAnnotationRepository.save(
            BookAnnotationEntry(
                id: annID,
                bookID: bookID,
                chapterTitle: "第一章",
                chapterIndex: 0,
                utf16Location: 5,
                utf16Length: 4,
                quoteText: "原文",
                style: .wave,
                color: .plum,
                noteText: "备份新笔记",
                createdAt: t1,
                updatedAt: t2
            )
        )
        let archiveURL = try await fixture.coordinator.exportBackup(selectedItems: [.highlights, .notes])
        defer { try? FileManager.default.removeItem(at: archiveURL.deletingLastPathComponent()) }
        let prepared = try await fixture.coordinator.inspectRestoreSource(at: archiveURL)
        defer { prepared.cleanup() }

        func seedLocalOld() async throws {
            try await fixture.container.bookAnnotationRepository.save(
                BookAnnotationEntry(
                    id: annID,
                    bookID: bookID,
                    chapterTitle: "第一章",
                    chapterIndex: 0,
                    utf16Location: 5,
                    utf16Length: 4,
                    quoteText: "原文",
                    style: .highlight,
                    color: .cerulean,
                    noteText: "本机旧笔记",
                    createdAt: t1,
                    updatedAt: t1
                )
            )
            fixture.defaults.removeObject(forKey: LocalBackupSettingPartition.annotationFieldPendingKey)
        }

        // Case 1: H -> N on existing record must finish with full T2 state
        try await seedLocalOld()
        _ = try await fixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.highlights])
        let fetchedMidH = try await fixture.container.bookAnnotationRepository.fetch(bookID: bookID).first
        let midH = try XCTUnwrap(fetchedMidH)
        XCTAssertEqual(midH.style, .wave)
        XCTAssertEqual(midH.color, .plum)
        XCTAssertEqual(midH.noteText, "本机旧笔记")

        // Verify UserDefaults pending state stores only SHA-256 hash, never plaintext noteText.
        let pendingRaw = try XCTUnwrap(fixture.defaults.data(forKey: LocalBackupSettingPartition.annotationFieldPendingKey))
        let pendingText = try XCTUnwrap(String(data: pendingRaw, encoding: .utf8))
        XCTAssertFalse(pendingText.contains("本机旧笔记"))
        XCTAssertFalse(pendingText.contains("备份新笔记"))

        _ = try await fixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.notes])
        let fetchedAfterHN = try await fixture.container.bookAnnotationRepository.fetch(bookID: bookID).first
        let afterHN = try XCTUnwrap(fetchedAfterHN)
        XCTAssertEqual(afterHN.style, .wave)
        XCTAssertEqual(afterHN.color, .plum)
        XCTAssertEqual(afterHN.noteText, "备份新笔记")
        XCTAssertNil(fixture.defaults.data(forKey: LocalBackupSettingPartition.annotationFieldPendingKey))

        // Case 2: N -> H on existing record must finish with full T2 state
        try await seedLocalOld()
        _ = try await fixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.notes])
        let fetchedMidN = try await fixture.container.bookAnnotationRepository.fetch(bookID: bookID).first
        let midN = try XCTUnwrap(fetchedMidN)
        XCTAssertEqual(midN.style, .highlight)
        XCTAssertEqual(midN.color, .cerulean)
        XCTAssertEqual(midN.noteText, "备份新笔记")
        _ = try await fixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.highlights])
        let fetchedAfterNH = try await fixture.container.bookAnnotationRepository.fetch(bookID: bookID).first
        let afterNH = try XCTUnwrap(fetchedAfterNH)
        XCTAssertEqual(afterNH.style, .wave)
        XCTAssertEqual(afterNH.color, .plum)
        XCTAssertEqual(afterNH.noteText, "备份新笔记")

        // Case 3: User edits highlight color between N and H -> H step must preserve user's edit
        try await seedLocalOld()
        _ = try await fixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.notes])
        let fetchedEditedMid = try await fixture.container.bookAnnotationRepository.fetch(bookID: bookID).first
        var editedMid = try XCTUnwrap(fetchedEditedMid)
        editedMid.color = .sage
        try await fixture.container.bookAnnotationRepository.save(editedMid)
        _ = try await fixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.highlights])
        let fetchedPreserved = try await fixture.container.bookAnnotationRepository.fetch(bookID: bookID).first
        let preserved = try XCTUnwrap(fetchedPreserved)
        XCTAssertEqual(preserved.color, .sage)
        XCTAssertEqual(preserved.noteText, "备份新笔记")
    }

    @MainActor
    func testReadFailureNeverSilentlyBecomesEmptyBackupOrWipesRSS() async throws {
        let token = UUID().uuidString
        let suiteName = "LocalBackupReadFailTests.\(token)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dbFilename = "readfail-\(token).sqlite"
        let appSupportDir = try XCTUnwrap(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ).appendingPathComponent("mtsk", isDirectory: true)
        defer {
            for suffix in ["", "-wal", "-shm"] {
                removeFileIfExists(appSupportDir.appendingPathComponent(dbFilename + suffix))
            }
        }

        let rssSnapshotURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rss-readfail-\(token).json")
        defer {
            removeFileIfExists(rssSnapshotURL)
            removeFileIfExists(rssSnapshotURL.appendingPathExtension("recovery"))
        }

        let premiumGate = await makeUnlockedPremiumGate(defaults: defaults)
        let container = DependencyContainer(databaseFilename: dbFilename)
        let failingStore = BackupBookDataStore(
            comicProgress: FailingComicProgressRepository(),
            bookmarks: FailingBookmarkRepository(),
            bookExtras: container.bookExtraRepository,
            annotations: FailingAnnotationRepository()
        )
        let coordinator = LocalBackupCoordinator(
            sourceRepository: container.sourceRepository,
            progressRepository: container.progressRepository,
            bookDataStore: failingStore,
            fetchSearchHistoryUseCase: FetchSearchHistoryUseCase(defaults: defaults),
            saveSearchHistoryUseCase: SaveSearchHistoryUseCase(defaults: defaults),
            localLibrary: nil,
            userDefaults: defaults,
            appearanceLibrary: nil,
            premiumGate: premiumGate,
            appLogger: nil,
            rssStoreFactory: { RSSSubscriptionStore(userDefaults: $0, snapshotURL: rssSnapshotURL) }
        )

        let inventory = try await coordinator.loadExportInventory()
        XCTAssertTrue(inventory.hasLoadFailures)
        XCTAssertFalse(inventory.descriptor(for: .bookmarks).isSelectable)
        XCTAssertTrue(inventory.descriptor(for: .bookmarks).effectiveDetail.contains("读取失败"))

        // Selected failing module MUST throw the exact simulated read error (never swallowed or entitlement error).
        do {
            _ = try await coordinator.exportBackup(selectedItems: [.bookmarks])
            XCTFail("Expected export to throw SimulatedReadError.boom when bookmarks read fails")
        } catch SimulatedReadError.boom {
            // Expected.
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        // Unrelated module (search history) still exports cleanly and reports structured size flag.
        let saveSearch = SaveSearchHistoryUseCase(defaults: defaults)
        saveSearch.save(keyword: "独立搜索词")
        XCTAssertFalse(inventory.descriptor(for: .searchHistory).hasExactByteSize)
        let searchURL = try await coordinator.exportBackup(selectedItems: [.searchHistory])
        defer { try? FileManager.default.removeItem(at: searchURL.deletingLastPathComponent()) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: searchURL.path))

        // Corrupted legacy String RSS articles must abort RSS subscriptions restore without wiping existing data.
        defaults.set("corrupt-json", forKey: BackupSettingFormatLimits.rssArticlesKey)
        let validSubsData = try JSONEncoder().encode([RSSSubscription(title: "订阅A", url: "https://example.com/feed")])
        let validSubsJSON = String(data: validSubsData, encoding: .utf8)!
        var payload = LocalBackupArchivePayload()
        payload.rssSubscriptions = BackupRSSSubscriptionsPayload(subscriptionsJSON: validSubsJSON)
        let rssArchiveURL = FileManager.default.temporaryDirectory.appendingPathComponent("rss-\(UUID().uuidString).mtskarchive")
        defer { try? FileManager.default.removeItem(at: rssArchiveURL) }
        _ = try LocalBackupArchiveWriter.write(payload: payload, includedItems: [.rssSubscriptions], assets: [], to: rssArchiveURL)
        let preparedRSS = try await coordinator.inspectRestoreSource(at: rssArchiveURL)
        defer { preparedRSS.cleanup() }
        let report = try await coordinator.executeRestore(prepared: preparedRSS, selectedItems: [.rssSubscriptions])
        XCTAssertEqual(report.outcome, .failed)
        XCTAssertEqual(defaults.string(forKey: BackupSettingFormatLimits.rssArticlesKey), "corrupt-json")
    }

    @MainActor
    func testPartialWebDAVLegacyMigrationsBookmarksArrayAndDeviceClassLayout() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        // 1. Partial WebDAV record (omitted endpoint & username) must keep existing values.
        fixture.defaults.set("https://dav.keep.example.com/mtsk/", forKey: "webdav.endpoint")
        fixture.defaults.set("alice", forKey: "webdav.username")
        fixture.defaults.set(true, forKey: "webdav.autoSync")
        var partialPayload = LocalBackupArchivePayload()
        partialPayload.webDAVConnection = BackupWebDAVConnectionRecord(endpoint: nil, username: nil, autoSyncIntervalHours: 6)
        partialPayload.pageTurnAndGesturesSettings = [
            BackupSettingRecord(key: "r_popGestureType", kind: .int, value: "2")
        ]
        partialPayload.bookshelfAndHomeSettings = [
            BackupSettingRecord(key: "discover.displayMode", kind: .string, value: "curated")
        ]
        fixture.defaults.set(true, forKey: "discover.prefersCurated")

        let archiveURL = FileManager.default.temporaryDirectory.appendingPathComponent("n02-n03-\(UUID().uuidString).mtskarchive")
        defer { try? FileManager.default.removeItem(at: archiveURL) }
        _ = try LocalBackupArchiveWriter.write(
            payload: partialPayload,
            includedItems: [.webDAVSettings, .pageTurnAndGestures, .bookshelfAndHomeSettings],
            assets: [],
            to: archiveURL
        )
        let prepared = try await fixture.coordinator.inspectRestoreSource(at: archiveURL)
        defer { prepared.cleanup() }
        let report = try await fixture.coordinator.executeRestore(
            prepared: prepared,
            selectedItems: [.webDAVSettings, .pageTurnAndGestures, .bookshelfAndHomeSettings]
        )
        XCTAssertEqual(report.outcome, .completed)
        XCTAssertEqual(fixture.defaults.string(forKey: "webdav.endpoint"), "https://dav.keep.example.com/mtsk/")
        XCTAssertEqual(fixture.defaults.string(forKey: "webdav.username"), "alice")
        XCTAssertEqual(fixture.defaults.integer(forKey: "webdav.autoSyncIntervalHours"), 6)
        XCTAssertTrue(fixture.defaults.bool(forKey: "webdav.autoSync"))
        XCTAssertEqual(fixture.defaults.integer(forKey: ReaderPopGestureMode.comicPopGestureKey), 2)
        XCTAssertNil(fixture.defaults.object(forKey: "discover.prefersCurated"))

        // 2. Legacy `reader.bookmarks` stringArray merges independently of repository bookmarks.
        fixture.defaults.set(["existing-bm"], forKey: LocalBackupSettingPartition.legacyBookmarksKey)
        let legacyBMJSON = String(decoding: try JSONEncoder().encode(["existing-bm", "backup-bm"]), as: UTF8.self)
        let legacyPkg = BackupPackage(
            version: BackupConstants.version,
            exportedAt: Date(timeIntervalSince1970: 1_720_000_000),
            category: nil,
            sources: [],
            readingProgress: [],
            searchHistory: [],
            settings: [BackupSettingRecord(key: "reader.bookmarks", kind: .stringArray, value: legacyBMJSON)],
            includesSearchHistory: false
        )
        let normalizedBM = LocalBackupRestorePlanBuilder.adaptLegacyPackage(legacyPkg)
        XCTAssertEqual(normalizedBM.legacyBookmarksArray, ["existing-bm", "backup-bm"])
        let preparedBM = PreparedLocalBackupRestore(
            fileName: "legacy-bm.mtskbackup",
            exportedAt: legacyPkg.exportedAt,
            sourceFormat: .legacyBackup(category: nil),
            descriptors: LocalBackupRestorePlanBuilder.buildDescriptors(for: normalizedBM),
            normalized: normalizedBM
        )
        _ = try await fixture.coordinator.executeRestore(prepared: preparedBM, selectedItems: [.bookmarks])
        XCTAssertEqual(fixture.defaults.stringArray(forKey: LocalBackupSettingPartition.legacyBookmarksKey), ["existing-bm", "backup-bm"])

        // 3. `currentStandardLayoutJSON` respects deviceClass and never persists migration flags when reading.
        let layoutSuite = "DeviceClassLayout.\(UUID().uuidString)"
        let layoutDefaults = try XCTUnwrap(UserDefaults(suiteName: layoutSuite))
        defer { layoutDefaults.removePersistentDomain(forName: layoutSuite) }
        let phoneJSON = try XCTUnwrap(ReaderPreferencesStore.currentStandardLayoutJSON(in: layoutDefaults, deviceClass: .phone))
        let padJSON = try XCTUnwrap(ReaderPreferencesStore.currentStandardLayoutJSON(in: layoutDefaults, deviceClass: .pad))
        let phoneLayout = try JSONDecoder().decode(ReaderLayoutPreferences.self, from: Data(phoneJSON.utf8))
        let padLayout = try JSONDecoder().decode(ReaderLayoutPreferences.self, from: Data(padJSON.utf8))
        XCTAssertNotEqual(phoneLayout.horizontalPadding, padLayout.horizontalPadding)
        XCTAssertNil(layoutDefaults.object(forKey: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey))
    }

    @MainActor
    func testColorOnlyRestoreWithoutGlobalAppearancePreservesLegacyVerticalWidgetPositionsAndKeys() async throws {
        let safeArea = BackupVerticalSafeArea(top: 59, bottom: 34)
        let sourceFixture = try await makeFixture(deviceClass: .notch, verticalSafeArea: safeArea)
        defer { sourceFixture.cleanup() }

        // Export a backup containing both readingColors (with globalAppearanceColors) and a distinct currentLayout.
        var backupLayout = ReaderLayoutPreferences(snapshot: ReaderLayoutSnapshot(), fontName: "", layoutPresetID: "default1")
        backupLayout.fontSize = 26
        backupLayout.widgetTitleTop = 2
        backupLayout.widgetBottom = 3
        let backupProfile = ReaderBookAppearanceProfile(
            enabled: true,
            mode: .system,
            day: .init(themeIndex: 4, layout: backupLayout),
            night: .init(themeIndex: 11, layout: backupLayout)
        )
        let backupProfileJSON = try XCTUnwrap(String(data: try JSONEncoder().encode(backupProfile), encoding: .utf8))
        sourceFixture.defaults.set(backupProfileJSON, forKey: LocalBackupSettingPartition.globalAppearanceKey)
        sourceFixture.defaults.set(4, forKey: ReaderPreferencesStore.themeIndexStorageKey)
        sourceFixture.defaults.set(26.0, forKey: "tr_fontSize")

        let archiveURL = try await sourceFixture.coordinator.exportBackup(selectedItems: [.readingColors, .currentLayout])
        defer { try? FileManager.default.removeItem(at: archiveURL.deletingLastPathComponent()) }

        // Target device has NO globalAppearance yet, and uses legacy absolute widget coordinates (v1, unmigrated).
        let targetFixture = try await makeFixture(deviceClass: .notch, verticalSafeArea: safeArea)
        defer { targetFixture.cleanup() }
        targetFixture.defaults.set(19.0, forKey: "tr_fontSize")
        targetFixture.defaults.set(80.0, forKey: ReaderPreferencesStore.widgetTitleTopKey)
        targetFixture.defaults.set(50.0, forKey: ReaderPreferencesStore.widgetBottomKey)
        XCTAssertNil(targetFixture.defaults.object(forKey: LocalBackupSettingPartition.globalAppearanceKey))
        XCTAssertNil(targetFixture.defaults.object(forKey: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey))
        XCTAssertNil(targetFixture.defaults.object(forKey: "reader.layout.marginsAreExtraSpace.v1"))

        let expectedTitleTopOffset = ReaderViewportLayout.migratedLegacyWidgetTitleTop(80, safeAreaTop: safeArea.top)
        let expectedFooterBottomOffset = ReaderViewportLayout.migratedLegacyWidgetBottom(50, safeAreaBottom: safeArea.bottom)
        let expectedEffectiveTitleTop = ReaderViewportLayout.resolvedTitleTop(CGFloat(expectedTitleTopOffset), safeAreaTop: safeArea.top)
        let expectedEffectiveFooterBottom = ReaderViewportLayout.resolvedFooterBottom(CGFloat(expectedFooterBottomOffset), safeAreaBottom: safeArea.bottom)
        XCTAssertEqual(expectedTitleTopOffset, 13)
        XCTAssertEqual(expectedFooterBottomOffset, 12)
        XCTAssertEqual(expectedEffectiveTitleTop, 80)
        XCTAssertEqual(expectedEffectiveFooterBottom, 50)

        let prepared = try await targetFixture.coordinator.inspectRestoreSource(at: archiveURL)
        defer { prepared.cleanup() }
        let report = try await targetFixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.readingColors])
        XCTAssertEqual(report.outcome, .completed)

        // 1. Untouched legacy layout keys in UserDefaults must remain unchanged (no silent migration write-back).
        XCTAssertEqual(targetFixture.defaults.object(forKey: ReaderPreferencesStore.widgetTitleTopKey) as? Double, 80.0)
        XCTAssertEqual(targetFixture.defaults.object(forKey: ReaderPreferencesStore.widgetBottomKey) as? Double, 50.0)
        XCTAssertNil(targetFixture.defaults.object(forKey: ReaderPreferencesStore.widgetVerticalMarginsAreRelativeKey))
        XCTAssertNil(targetFixture.defaults.object(forKey: "reader.layout.marginsAreExtraSpace.v1"))
        XCTAssertEqual(targetFixture.defaults.object(forKey: "tr_fontSize") as? Double, 19.0)

        // 2. Synthesized globalAppearance carries restored colors + migrated relative offsets keeping effective positions identical.
        let restoredStore = ReaderPreferencesStore(defaults: targetFixture.defaults, premiumGate: nil)
        restoredStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-color-only", systemIsDark: false))
        XCTAssertTrue(restoredStore.isGlobalAppearanceEnabled)
        XCTAssertEqual(restoredStore.themeIndex, 4)
        XCTAssertEqual(restoredStore.fontSize, 19.0)
        XCTAssertEqual(restoredStore.widgetTitleTop, expectedTitleTopOffset)
        XCTAssertEqual(restoredStore.widgetBottom, expectedFooterBottomOffset)
        XCTAssertEqual(
            ReaderViewportLayout.resolvedTitleTop(CGFloat(restoredStore.widgetTitleTop), safeAreaTop: safeArea.top),
            expectedEffectiveTitleTop
        )
        XCTAssertEqual(
            ReaderViewportLayout.resolvedFooterBottom(CGFloat(restoredStore.widgetBottom), safeAreaBottom: safeArea.bottom),
            expectedEffectiveFooterBottom
        )

        restoredStore.bindBookAppearance(to: ReaderBookAppearanceScope(bookID: "book-color-only", systemIsDark: true))
        XCTAssertEqual(restoredStore.themeIndex, 11)
        XCTAssertEqual(restoredStore.widgetTitleTop, expectedTitleTopOffset)
        XCTAssertEqual(restoredStore.widgetBottom, expectedFooterBottomOffset)
    }

    @MainActor
    func testCorruptLayoutPresetsInventoryAndPartialRestoreReport() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        fixture.defaults.set("not-json-presets", forKey: ReaderLayoutPresetStore.storageKey)
        let inventory = try await fixture.coordinator.loadExportInventory()
        XCTAssertFalse(inventory.descriptor(for: .layoutPresets).isSelectable)
        XCTAssertTrue(inventory.descriptor(for: .layoutPresets).effectiveDetail.contains("无法解析"))

        let now = Date(timeIntervalSince1970: 1_720_000_000)
        var payload = LocalBackupArchivePayload()
        payload.searchHistory = ["ok-keyword"]
        payload.customFonts = [
            BackupFontRecord(
                postScriptName: "MissingFont-Regular",
                title: "缺失字体",
                fileExtension: "ttf",
                archivePath: "fonts/missing.ttf",
                bytes: 0,
                sha256: ""
            )
        ]
        let normalized = NormalizedLocalBackupData(
            payload: payload,
            searchHistoryMode: .replace(count: 1),
            legacyBookmarksArray: nil,
            isLegacyFormat: false
        )
        let prepared = PreparedLocalBackupRestore(
            fileName: "partial.mtskarchive",
            exportedAt: now,
            sourceFormat: .archive,
            descriptors: [
                LocalBackupItemDescriptor(id: .searchHistory, countText: "1 条"),
                LocalBackupItemDescriptor(id: .customFonts, countText: "1 个")
            ],
            normalized: normalized
        )
        let report = try await fixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.searchHistory, .customFonts])
        XCTAssertEqual(report.outcome, .partial)
        XCTAssertFalse(report.failedItems.isEmpty)
        XCTAssertEqual(fixture.fetchSearchHistory.execute().map(\.keyword), ["ok-keyword"])
    }

    @MainActor
    func testRound4SearchHistoryFourStatesHighlightNoteFieldIsolationBookmarksAndOutcomeAccuracy() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let t1 = Date(timeIntervalSince1970: 1_720_010_000)
        let t2 = Date(timeIntervalSince1970: 1_720_020_000)
        let bookID = "src::https://example.com/r4-book"

        try await fixture.container.progressRepository.save(
            ReadingProgressEntry(
                bookID: bookID,
                bookTitle: "第四轮测试书",
                author: "甲",
                coverURL: "",
                coverLocalPath: "",
                chapterURL: "https://example.com/c1",
                chapterTitle: "第 1 章",
                offset: 10,
                createdAt: t1,
                updatedAt: t1,
                isInBookshelf: true
            )
        )
        try await fixture.container.bookmarkRepository.save(
            BookmarkEntry(
                bookID: bookID,
                bookTitle: "第四轮测试书",
                chapterURL: "https://example.com/c1",
                chapterTitle: "第 1 章",
                pageIndex: 3,
                createdAt: t1,
                updatedAt: t1
            )
        )
        try await fixture.container.bookAnnotationRepository.save(
            BookAnnotationEntry(
                id: "r4-ann",
                bookID: bookID,
                chapterTitle: "第 1 章",
                chapterIndex: 0,
                utf16Location: 1,
                utf16Length: 5,
                quoteText: "摘录",
                style: .wave,
                color: .plum,
                noteText: "仅笔记文字",
                createdAt: t1,
                updatedAt: t1
            )
        )

        // 1. Export highlights-only and notes-only payloads and verify strict field isolation.
        let hURL = try await fixture.coordinator.exportBackup(selectedItems: [.highlights])
        defer { try? FileManager.default.removeItem(at: hURL.deletingLastPathComponent()) }
        let preparedH = try await fixture.coordinator.inspectRestoreSource(at: hURL)
        defer { preparedH.cleanup() }
        let hPayload = try Data(contentsOf: try XCTUnwrap(preparedH.archive?.extractedRootURL.appendingPathComponent(LocalBackupArchiveFormat.payloadFileName)))
        XCTAssertFalse((String(data: hPayload, encoding: .utf8) ?? "").contains("仅笔记文字"))

        let nURL = try await fixture.coordinator.exportBackup(selectedItems: [.notes])
        defer { try? FileManager.default.removeItem(at: nURL.deletingLastPathComponent()) }
        let preparedN = try await fixture.coordinator.inspectRestoreSource(at: nURL)
        defer { preparedN.cleanup() }
        let nPayload = try Data(contentsOf: try XCTUnwrap(preparedN.archive?.extractedRootURL.appendingPathComponent(LocalBackupArchiveFormat.payloadFileName)))
        let nJSON = String(data: nPayload, encoding: .utf8) ?? ""
        XCTAssertFalse(nJSON.contains("\"style\""))
        XCTAssertFalse(nJSON.contains("\"color\""))

        // 2. Bookmarks-only restore leaves sources/shelf/history/settings intact.
        fixture.saveSearchHistory.save(keyword: "原有搜索词")
        let bmURL = try await fixture.coordinator.exportBackup(selectedItems: [.bookmarks])
        defer { try? FileManager.default.removeItem(at: bmURL.deletingLastPathComponent()) }
        try await fixture.container.bookmarkRepository.removeBook(bookID: bookID)
        let preparedBM = try await fixture.coordinator.inspectRestoreSource(at: bmURL)
        defer { preparedBM.cleanup() }
        let bmReport = try await fixture.coordinator.executeRestore(prepared: preparedBM, selectedItems: [.bookmarks])
        XCTAssertEqual(bmReport.outcome, .completed)
        let restoredBMs = try await fixture.container.bookmarkRepository.fetch(bookID: bookID)
        XCTAssertEqual(restoredBMs.count, 1)
        XCTAssertEqual(fixture.fetchSearchHistory.execute().map(\.keyword), ["原有搜索词"])

        // 3. New `.mtskarchive` whitespace-only searchHistory MUST NOT clear existing keywords.
        var wsPayload = LocalBackupArchivePayload()
        wsPayload.searchHistory = ["   ", "\n\t"]
        let wsURL = FileManager.default.temporaryDirectory.appendingPathComponent("ws-\(UUID().uuidString).mtskarchive")
        defer { try? FileManager.default.removeItem(at: wsURL) }
        _ = try LocalBackupArchiveWriter.write(payload: wsPayload, includedItems: [.searchHistory], assets: [], to: wsURL)
        let preparedWS = try await fixture.coordinator.inspectRestoreSource(at: wsURL)
        defer { preparedWS.cleanup() }
        XCTAssertEqual(preparedWS.searchHistoryMode, .none)
        XCTAssertFalse(preparedWS.availableIDs.contains(.searchHistory))
        do {
            _ = try await fixture.coordinator.executeRestore(prepared: preparedWS, selectedItems: [.searchHistory])
            XCTFail("Expected emptySelection when whitespace-only searchHistory is omitted from availableIDs")
        } catch LocalBackupArchiveError.emptySelection {
            // Expected.
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
        XCTAssertEqual(fixture.fetchSearchHistory.execute().map(\.keyword), ["原有搜索词"])

        // 4. Corrupt layoutPresets MUST fail at inspectRestoreSource before any write.
        var badPresetPayload = LocalBackupArchivePayload()
        badPresetPayload.layoutPresetsSettings = [
            BackupSettingRecord(key: ReaderLayoutPresetStore.storageKey, kind: .string, value: "{invalid-json")
        ]
        let badPresetURL = FileManager.default.temporaryDirectory.appendingPathComponent("badpreset-\(UUID().uuidString).mtskarchive")
        defer { try? FileManager.default.removeItem(at: badPresetURL) }
        _ = try LocalBackupArchiveWriter.write(payload: badPresetPayload, includedItems: [.layoutPresets], assets: [], to: badPresetURL)
        do {
            _ = try await fixture.coordinator.inspectRestoreSource(at: badPresetURL)
            XCTFail("Expected corrupt layoutPresets archive to be rejected before preview")
        } catch {
            // Expected.
        }

        // 5. All-newer local progress restore MUST report `.skipped` instead of `.completed`.
        let newerProgress = ReadingProgressEntry(
            bookID: bookID,
            bookTitle: "第四轮测试书",
            author: "甲",
            coverURL: "",
            coverLocalPath: "",
            chapterURL: "https://example.com/c9",
            chapterTitle: "第 9 章",
            offset: 99,
            createdAt: t1,
            updatedAt: t2,
            isInBookshelf: true
        )
        try await fixture.container.progressRepository.saveReplacingNewer(newerProgress)
        var olderProgressPayload = LocalBackupArchivePayload()
        olderProgressPayload.readingProgress = BackupReadingProgressPayload(
            online: [
                BackupOnlineProgressRecord(
                    bookID: bookID,
                    bookTitle: "第四轮测试书",
                    author: "甲",
                    coverURL: "",
                    chapterURL: "https://example.com/c1",
                    chapterTitle: "第 1 章",
                    offset: 10,
                    createdAt: t1,
                    updatedAt: t1,
                    locator: nil
                )
            ],
            comic: [],
            local: []
        )
        let oldProgURL = FileManager.default.temporaryDirectory.appendingPathComponent("oldprog-\(UUID().uuidString).mtskarchive")
        defer { try? FileManager.default.removeItem(at: oldProgURL) }
        _ = try LocalBackupArchiveWriter.write(payload: olderProgressPayload, includedItems: [.readingProgress], assets: [], to: oldProgURL)
        let preparedOldProg = try await fixture.coordinator.inspectRestoreSource(at: oldProgURL)
        defer { preparedOldProg.cleanup() }
        let skipReport = try await fixture.coordinator.executeRestore(prepared: preparedOldProg, selectedItems: [.readingProgress])
        XCTAssertEqual(skipReport.outcome, .skipped)
        XCTAssertEqual(skipReport.writtenItemCount, 0)
        XCTAssertEqual(skipReport.skippedItemCount, 1)

        // 6. Bookmarks failure MUST NOT block independent notes restore.
        let failingBMStore = BackupBookDataStore(
            comicProgress: fixture.container.comicReadingProgressRepository,
            bookmarks: FailingBookmarkRepository(),
            bookExtras: fixture.container.bookExtraRepository,
            annotations: fixture.container.bookAnnotationRepository
        )
        let splitCoordinator = LocalBackupCoordinator(
            sourceRepository: fixture.container.sourceRepository,
            progressRepository: fixture.container.progressRepository,
            bookDataStore: failingBMStore,
            fetchSearchHistoryUseCase: fixture.fetchSearchHistory,
            saveSearchHistoryUseCase: fixture.saveSearchHistory,
            localLibrary: nil,
            userDefaults: fixture.defaults,
            appearanceLibrary: nil,
            premiumGate: fixture.premiumGate
        )
        let bothBMNoteURL = try await fixture.coordinator.exportBackup(selectedItems: [.bookmarks, .notes])
        defer { try? FileManager.default.removeItem(at: bothBMNoteURL.deletingLastPathComponent()) }
        try await fixture.container.bookAnnotationRepository.remove(id: "r4-ann")
        let preparedBothBMNote = try await splitCoordinator.inspectRestoreSource(at: bothBMNoteURL)
        defer { preparedBothBMNote.cleanup() }
        let splitReport = try await splitCoordinator.executeRestore(prepared: preparedBothBMNote, selectedItems: [.bookmarks, .notes])
        XCTAssertEqual(splitReport.outcome, .partial)
        let restoredNotes = try await fixture.container.bookAnnotationRepository.fetch(bookID: bookID)
        XCTAssertEqual(restoredNotes.first?.noteText, "仅笔记文字")

        // 7. RSS primary corrupt with intact recovery snapshot succeeds without destroying recovery.
        let rssToken = UUID().uuidString
        let rssSuite = "RSSRecoveryTest.\(rssToken)"
        let rssDefaults = try XCTUnwrap(UserDefaults(suiteName: rssSuite))
        defer { rssDefaults.removePersistentDomain(forName: rssSuite) }
        let rssMainURL = FileManager.default.temporaryDirectory.appendingPathComponent("rss-main-\(rssToken).json")
        let rssRecoveryURL = rssMainURL.appendingPathExtension("recovery")
        defer {
            removeFileIfExists(rssMainURL)
            removeFileIfExists(rssRecoveryURL)
        }
        let rssStore = RSSSubscriptionStore(userDefaults: rssDefaults, snapshotURL: rssMainURL)
        XCTAssertTrue(rssStore.replaceAll(
            subscriptions: [RSSSubscription(title: "主订阅", url: "https://example.com/rss")],
            articles: []
        ))
        try Data("corrupt-primary".utf8).write(to: rssMainURL)
        let recovered = try rssStore.loadSubscriptionsResult().get()
        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(recovered.first?.title, "主订阅")
    }

    @MainActor
    func testComicAppearanceAndDataSettingRoundTripViaArchive() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }

        let highlightData = Data("{\"style\":\"wave\"}".utf8)
        fixture.defaults.set("yelan", forKey: "app.skin")
        fixture.defaults.set(true, forKey: "comic_prefetchingEnabled")
        fixture.defaults.set(18.0, forKey: "comic.chapter.fontSize")
        fixture.defaults.set(highlightData, forKey: "reader.dialogueHighlightDefault")

        let archiveURL = try await fixture.coordinator.exportBackup(selectedItems: [.comicAndAppearanceSettings, .readingColors])
        defer { try? FileManager.default.removeItem(at: archiveURL.deletingLastPathComponent()) }

        fixture.defaults.removeObject(forKey: "app.skin")
        fixture.defaults.removeObject(forKey: "comic_prefetchingEnabled")
        fixture.defaults.removeObject(forKey: "comic.chapter.fontSize")
        fixture.defaults.removeObject(forKey: "reader.dialogueHighlightDefault")

        let prepared = try await fixture.coordinator.inspectRestoreSource(at: archiveURL)
        defer { prepared.cleanup() }
        XCTAssertEqual(prepared.availableIDs, [.comicAndAppearanceSettings, .readingColors])

        let report = try await fixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.comicAndAppearanceSettings, .readingColors])
        XCTAssertEqual(report.outcome, .completed)
        XCTAssertEqual(fixture.defaults.string(forKey: "app.skin"), "yelan")
        XCTAssertEqual(fixture.defaults.bool(forKey: "comic_prefetchingEnabled"), true)
        XCTAssertEqual(fixture.defaults.double(forKey: "comic.chapter.fontSize"), 18.0)
        XCTAssertEqual(fixture.defaults.data(forKey: "reader.dialogueHighlightDefault"), highlightData)
    }

    func testRestoreRejectsManifestMismatchCrossModuleKeysAndInvalidRanges() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchiveValidate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Manifest declares item missing from payload.
        var payload = LocalBackupArchivePayload()
        payload.searchHistory = ["a"]
        let mismatchURL = tempDir.appendingPathComponent("mismatch.mtskarchive")
        _ = try LocalBackupArchiveWriter.write(
            payload: payload,
            includedItems: [.searchHistory, .sources],
            assets: [],
            to: mismatchURL
        )
        XCTAssertThrowsError(try LocalBackupArchiveReader.readAndValidateArchive(at: mismatchURL))

        // 2. Cross-module setting key inside searchSettings.
        var crossPayload = LocalBackupArchivePayload()
        crossPayload.searchSettings = [BackupSettingRecord(key: "tr_fontSize", kind: .double, value: "20")]
        let crossURL = tempDir.appendingPathComponent("cross.mtskarchive")
        _ = try LocalBackupArchiveWriter.write(
            payload: crossPayload,
            includedItems: [.searchSettings],
            assets: [],
            to: crossURL
        )
        let crossArchive = try LocalBackupArchiveReader.readAndValidateArchive(at: crossURL)
        defer { crossArchive.cleanup() }
        XCTAssertThrowsError(try LocalBackupRestorePlanBuilder.validateAndNormalize(
            LocalBackupRestorePlanBuilder.adaptArchive(crossArchive)
        ))

        // 3. Out-of-range value inside currentLayout.
        var rangePayload = LocalBackupArchivePayload()
        rangePayload.currentLayout = BackupCurrentLayoutPayload(
            settings: [BackupSettingRecord(key: "reader.alignment", kind: .int, value: "9")],
            fontDisplayName: nil,
            globalDayLayoutJSON: nil,
            globalNightLayoutJSON: nil
        )
        let rangeURL = tempDir.appendingPathComponent("range.mtskarchive")
        _ = try LocalBackupArchiveWriter.write(
            payload: rangePayload,
            includedItems: [.currentLayout],
            assets: [],
            to: rangeURL
        )
        let rangeArchive = try LocalBackupArchiveReader.readAndValidateArchive(at: rangeURL)
        defer { rangeArchive.cleanup() }
        XCTAssertThrowsError(try LocalBackupRestorePlanBuilder.validateAndNormalize(
            LocalBackupRestorePlanBuilder.adaptArchive(rangeArchive)
        ))
    }

    func testWebDAVConnectionChangeGuardPausesAutoSyncOnlyWhenTargetChanges() {
        let suiteName = "WebDAVGuardTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("https://dav.example.com/backups/", forKey: "webdav.endpoint")
        defaults.set("alice", forKey: "webdav.username")
        defaults.set(true, forKey: "webdav.autoSync")
        defaults.set(1_720_000_000.0, forKey: "webdav.lastAutoSyncAt")

        // Equivalent URL (missing trailing slash) + interval change must NOT pause auto-sync.
        let pausedEquivalent = WebDAVConnectionChangeGuard.applyConnectionChange(
            endpoint: "https://dav.example.com/backups",
            username: "alice",
            intervalHours: 12,
            in: defaults
        )
        XCTAssertFalse(pausedEquivalent.targetChanged)
        XCTAssertFalse(pausedEquivalent.didPauseAutoSync)
        XCTAssertTrue(defaults.bool(forKey: "webdav.autoSync"))
        XCTAssertEqual(defaults.integer(forKey: "webdav.autoSyncIntervalHours"), 12)

        // Switching username on same server MUST pause auto-sync and clear timestamp.
        let pausedAccount = WebDAVConnectionChangeGuard.applyConnectionChange(
            endpoint: "https://dav.example.com/backups/",
            username: "bob",
            in: defaults
        )
        XCTAssertTrue(pausedAccount.targetChanged)
        XCTAssertTrue(pausedAccount.didPauseAutoSync)
        XCTAssertFalse(defaults.bool(forKey: "webdav.autoSync"))
        XCTAssertNil(defaults.object(forKey: "webdav.lastAutoSyncAt"))
    }

    // MARK: - A1 在线书自定义封面往返

    @MainActor
    func testOnlineCustomCoverRoundTripScopeAndFailureSafety() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("OnlineCoverBackup-\(UUID().uuidString)", isDirectory: true)
        let sourceCoversDir = tempRoot.appendingPathComponent("source-covers", isDirectory: true)
        let targetCoversDir = tempRoot.appendingPathComponent("target-covers", isDirectory: true)
        try fm.createDirectory(at: sourceCoversDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: targetCoversDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let coverAName = "\(UUID().uuidString).jpg"
        let coverAData = try makeTestJPEGData(red: 210, green: 60, blue: 40)
        try coverAData.write(to: sourceCoversDir.appendingPathComponent(coverAName), options: .atomic)

        let sourceFixture = try await makeFixture(customCoversRootURL: sourceCoversDir)
        defer { sourceFixture.cleanup() }
        let targetFixture = try await makeFixture(customCoversRootURL: targetCoversDir)
        defer { targetFixture.cleanup() }

        let now = Date(timeIntervalSince1970: 1_730_000_000)
        // 在架书 A 与换源后的在架书 B 共享同一封面文件
        try await sourceFixture.container.progressRepository.save(
            ReadingProgressEntry(
                bookID: "src::book-a", bookTitle: "在架A", author: "作者A",
                coverURL: "", coverLocalPath: "", chapterURL: "", chapterTitle: "",
                offset: 0, createdAt: now, updatedAt: now, locator: nil, isInBookshelf: true
            )
        )
        try await sourceFixture.container.progressRepository.save(
            ReadingProgressEntry(
                bookID: "src::book-b", bookTitle: "在架B", author: "作者B",
                coverURL: "", coverLocalPath: "", chapterURL: "", chapterTitle: "",
                offset: 0, createdAt: now, updatedAt: now, locator: nil, isInBookshelf: true
            )
        )
        // 非在架历史书 H：不得混入 `.bookshelf` 导出
        try await sourceFixture.container.progressRepository.save(
            ReadingProgressEntry(
                bookID: "src::history-only", bookTitle: "仅历史", author: "作者H",
                coverURL: "", coverLocalPath: "", chapterURL: "", chapterTitle: "",
                offset: 0, createdAt: now, updatedAt: now, locator: nil, isInBookshelf: false
            )
        )
        let extrasRepo = sourceFixture.container.backupBookDataStore.bookExtras
        try await extrasRepo.save(BookExtraEntry(bookID: "src::book-a", customCover: coverAName, customIntro: "简介A", groupID: nil, stopUpdate: false, totalChapterNum: 10, lastCheckTime: now, customTag: nil, extraJSON: nil))
        try await extrasRepo.save(BookExtraEntry(bookID: "src::book-b", customCover: coverAName, customIntro: "简介B", groupID: nil, stopUpdate: false, totalChapterNum: 20, lastCheckTime: now, customTag: nil, extraJSON: nil))
        try await extrasRepo.save(BookExtraEntry(bookID: "src::history-only", customCover: "https://example.com/h.jpg", customIntro: "历史简介", groupID: nil, stopUpdate: false, totalChapterNum: 5, lastCheckTime: now, customTag: nil, extraJSON: nil))

        // 1. 导出仅书架：只含在架书扩展资料，共享封面仅打包一次
        let archiveURL = try await sourceFixture.coordinator.exportBackup(selectedItems: [.bookshelf])
        defer { removeFileIfExists(archiveURL) }

        let prepared = try await targetFixture.coordinator.inspectRestoreSource(at: archiveURL)
        defer { prepared.cleanup() }
        XCTAssertEqual(prepared.normalized.payload.bookshelf?.onlineExtras.count, 2)
        XCTAssertFalse(prepared.normalized.payload.bookshelf?.onlineExtras.contains { $0.bookID == "src::history-only" } ?? true)
        let coverPathA = try XCTUnwrap(prepared.normalized.payload.bookshelf?.onlineExtras.first { $0.bookID == "src::book-a" }?.customCoverArchivePath)
        let coverPathB = try XCTUnwrap(prepared.normalized.payload.bookshelf?.onlineExtras.first { $0.bookID == "src::book-b" }?.customCoverArchivePath)
        XCTAssertEqual(coverPathA, coverPathB)

        // 2. 空白设备恢复：使用本机新生成的 UUID.jpg 文件名且可读出图片
        let report = try await targetFixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.bookshelf])
        XCTAssertEqual(report.outcome, .completed)
        let targetExtras = targetFixture.container.backupBookDataStore.bookExtras
        let restoredA = try await targetExtras.fetch(bookID: "src::book-a")
        let restoredB = try await targetExtras.fetch(bookID: "src::book-b")
        let restoredCoverA = try XCTUnwrap(restoredA?.customCover)
        let restoredCoverB = try XCTUnwrap(restoredB?.customCover)
        XCTAssertNotNil(UUID(uuidString: String(restoredCoverA.dropLast(4))))
        XCTAssertTrue(fm.fileExists(atPath: targetCoversDir.appendingPathComponent(restoredCoverA).path))
        XCTAssertTrue(fm.fileExists(atPath: targetCoversDir.appendingPathComponent(restoredCoverB).path))

        // 再次恢复后只清理不再使用的文件，其他书籍共用的封面仍可读取。
        try await targetExtras.save(BookExtraEntry(bookID: "other", customCover: restoredCoverA))
        let repeated = try await targetFixture.coordinator.executeRestore(prepared: prepared, selectedItems: [.bookshelf])
        XCTAssertTrue(repeated.failedItems.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: targetCoversDir.appendingPathComponent(restoredCoverA).path))
        XCTAssertFalse(fm.fileExists(atPath: targetCoversDir.appendingPathComponent(restoredCoverB).path))
        let replacement = try await targetExtras.fetch(bookID: "src::book-a")
        let replacementName = try XCTUnwrap(replacement?.customCover)

        // 3. 缺字段/空字符串旧包恢复：保留本机现有封面关联，不得误删
        var legacyPayload = LocalBackupArchivePayload()
        legacyPayload.bookshelf = BackupBookshelfPayload(
            onlineBooks: [],
            onlineExtras: [
                BackupShelfBookExtraRecord(bookID: "src::book-a", customCover: nil, customIntro: "更新简介A", stopUpdate: false, totalChapterNum: 11, lastCheckTime: now, customTag: nil, extraJSON: nil, customCoverArchivePath: nil)
            ],
            readingModeOverrideJSON: nil,
            localMetadata: []
        )
        let legacyPrepared = PreparedLocalBackupRestore(
            fileName: "legacy-cover.mtskarchive",
            exportedAt: now,
            sourceFormat: .archive,
            descriptors: LocalBackupRestorePlanBuilder.buildDescriptors(for: NormalizedLocalBackupData(payload: legacyPayload)),
            normalized: NormalizedLocalBackupData(payload: legacyPayload)
        )
        _ = try await targetFixture.coordinator.executeRestore(prepared: legacyPrepared, selectedItems: [.bookshelf])
        let afterLegacyA = try await targetExtras.fetch(bookID: "src::book-a")
        XCTAssertEqual(afterLegacyA?.customCover, replacementName)
        XCTAssertEqual(afterLegacyA?.customIntro, "更新简介A")

        // 4. 声明了附件但文件缺失：明确失败，不能清空现有封面
        var missingPayload = LocalBackupArchivePayload()
        missingPayload.bookshelf = BackupBookshelfPayload(
            onlineBooks: [],
            onlineExtras: [
                BackupShelfBookExtraRecord(bookID: "src::book-a", customCover: nil, customIntro: "不应写入", stopUpdate: false, totalChapterNum: 12, lastCheckTime: now, customTag: nil, extraJSON: nil, customCoverArchivePath: "covers/online/missing.jpg")
            ],
            readingModeOverrideJSON: nil,
            localMetadata: []
        )
        let missingPrepared = PreparedLocalBackupRestore(
            fileName: "missing-cover.mtskarchive",
            exportedAt: now,
            sourceFormat: .archive,
            descriptors: LocalBackupRestorePlanBuilder.buildDescriptors(for: NormalizedLocalBackupData(payload: missingPayload)),
            normalized: NormalizedLocalBackupData(payload: missingPayload)
        )
        let missingReport = try await targetFixture.coordinator.executeRestore(prepared: missingPrepared, selectedItems: [.bookshelf])
        XCTAssertFalse(missingReport.failedItems.isEmpty)
        let afterMissingA = try await targetExtras.fetch(bookID: "src::book-a")
        XCTAssertEqual(afterMissingA?.customCover, replacementName)

        // 5. DB 写入失败：清理本次创建的临时封面文件，保留原记录
        let failingCoverDir = tempRoot.appendingPathComponent("failing-db-covers", isDirectory: true)
        try fm.createDirectory(at: failingCoverDir, withIntermediateDirectories: true)
        let failingAssetDir = tempRoot.appendingPathComponent("failing-assets", isDirectory: true)
        try fm.createDirectory(at: failingAssetDir.appendingPathComponent("covers/online", isDirectory: true), withIntermediateDirectories: true)
        try coverAData.write(to: failingAssetDir.appendingPathComponent("covers/online/valid.jpg"))
        var failingPayload = LocalBackupArchivePayload()
        failingPayload.bookshelf = BackupBookshelfPayload(
            onlineBooks: [],
            onlineExtras: [
                BackupShelfBookExtraRecord(bookID: "src::book-a", customCover: nil, customIntro: nil, stopUpdate: false, totalChapterNum: 1, lastCheckTime: now, customTag: nil, extraJSON: nil, customCoverArchivePath: "covers/online/valid.jpg")
            ],
            readingModeOverrideJSON: nil,
            localMetadata: []
        )
        let failingPrepared = PreparedLocalBackupRestore(
            fileName: "failing-cover.mtskarchive",
            exportedAt: now,
            sourceFormat: .archive,
            descriptors: LocalBackupRestorePlanBuilder.buildDescriptors(for: NormalizedLocalBackupData(payload: failingPayload)),
            normalized: NormalizedLocalBackupData(payload: failingPayload),
            legacyLocalBooksStagingURL: failingAssetDir
        )
        let failingWriter = LocalBackupModuleWriter(
            sourceRepository: targetFixture.container.sourceRepository,
            progressRepository: targetFixture.container.progressRepository,
            bookDataStore: BackupBookDataStore(
                comicProgress: FailingComicProgressRepository(),
                bookmarks: FailingBookmarkRepository(),
                bookExtras: FailingBookExtraRepository(),
                annotations: FailingAnnotationRepository()
            ),
            saveSearchHistoryUseCase: targetFixture.saveSearchHistory,
            localLibrary: nil,
            userDefaults: targetFixture.defaults,
            appearanceLibrary: nil,
            customCoversRootURL: failingCoverDir
        )
        let failReport = await failingWriter.restore(prepared: failingPrepared, selectedItems: [.bookshelf])
        XCTAssertFalse(failReport.failedItems.isEmpty)
        let leftoverFiles = (try? fm.contentsOfDirectory(atPath: failingCoverDir.path)) ?? []
        XCTAssertTrue(leftoverFiles.isEmpty)

        // 6. 同机导出仅历史不包含书架封面
        let historyURL = try await sourceFixture.coordinator.exportBackup(selectedItems: [.readingHistory])
        defer { removeFileIfExists(historyURL) }
        let historyPrepared = try await targetFixture.coordinator.inspectRestoreSource(at: historyURL)
        defer { historyPrepared.cleanup() }
        XCTAssertNil(historyPrepared.normalized.payload.bookshelf)
    }

    // MARK: - A2 书架恢复合并书源阅读模式

    @MainActor
    func testBookshelfRestoreMergesReadingModeOverridesAndReportsConflicts() async throws {
        let fixture = try await makeFixture()
        defer { fixture.cleanup() }
        let liveStore = BookReadingModeOverrideStore(defaults: fixture.defaults)
        liveStore.set(.comic, sourceID: "sourceA")

        var backupPayload = LocalBackupArchivePayload()
        backupPayload.bookshelf = BackupBookshelfPayload(
            onlineBooks: [],
            onlineExtras: [],
            readingModeOverrideJSON: #"{"sourceA":"text","sourceB":"text"}"#,
            localMetadata: []
        )
        let prepared = PreparedLocalBackupRestore(
            fileName: "reading-mode.mtskarchive",
            exportedAt: Date(timeIntervalSince1970: 1_730_000_000),
            sourceFormat: .archive,
            descriptors: LocalBackupRestorePlanBuilder.buildDescriptors(for: NormalizedLocalBackupData(payload: backupPayload)),
            normalized: NormalizedLocalBackupData(payload: backupPayload)
        )
        let preview = LocalBackupRestorePlanBuilder.makeImpactPreview(for: prepared, selectedItems: [.bookshelf], userDefaults: fixture.defaults)
        XCTAssertTrue(preview.impacts.contains { $0.title == "书源阅读模式" && $0.isWarning })

        let writer = LocalBackupModuleWriter(
            sourceRepository: fixture.container.sourceRepository,
            progressRepository: fixture.container.progressRepository,
            bookDataStore: fixture.container.backupBookDataStore,
            saveSearchHistoryUseCase: fixture.saveSearchHistory,
            localLibrary: nil,
            userDefaults: fixture.defaults,
            appearanceLibrary: nil,
            readingModeOverrideStore: liveStore
        )
        let revisionBefore = liveStore.revision
        let report = await writer.restore(prepared: prepared, selectedItems: [.bookshelf])
        XCTAssertEqual(report.outcome, .partial)
        XCTAssertEqual(report.conflictingReadingModeSourceIDs, ["sourceA"])
        XCTAssertEqual(liveStore.mode(sourceID: "sourceA"), .comic)
        XCTAssertEqual(liveStore.mode(sourceID: "sourceB"), .text)
        XCTAssertEqual(liveStore.revision, revisionBefore &+ 1)

        // 冷启动重读一致
        let coldStore = BookReadingModeOverrideStore(defaults: fixture.defaults)
        XCTAssertEqual(coldStore.mode(sourceID: "sourceA"), .comic)
        XCTAssertEqual(coldStore.mode(sourceID: "sourceB"), .text)

        // 重复导入幂等：无新增写入
        let repeatReport = await writer.restore(prepared: prepared, selectedItems: [.bookshelf])
        XCTAssertEqual(repeatReport.conflictingReadingModeSourceIDs, ["sourceA"])
        XCTAssertEqual(repeatReport.writtenItemCount, 0)
    }

    // MARK: - B1 统一设置注册表与三类示例设置往返

    @MainActor
    func testAppSettingRegistryChannelScopesAndThreeRepresentativeSettings() throws {
        // 整机/云端备份作用域：旧别名键不进入；已纳入日夜/壁纸分离新键（含无壁纸版本标记及 4 个日夜壁纸槽位键）、更多/底部菜单配置键、漫画翻页方向与背景及 4 个四向手势键，以及抽屉菜单与书封自定义；并移除已下线的 `home.showReadingStatsTab`。
        // 漫画双页与超分新增 5 个键（comic.menu.configuration.v1、comic.spreadMode、
        // comic.spread.alignChapterFirstPage、comic.upscale.mode、comic.upscale.model），158 → 163。
        XCTAssertEqual(BackupSettingFormatLimits.settingKinds.count, 163)
        XCTAssertEqual(
            try LocalBackupSettingPartition.validateSettingRecords(
                [BackupSettingRecord(key: "home.showReadingStatsTab", kind: .bool, value: "false")],
                allowedKeys: LocalBackupSettingPartition.bookshelfAndHomeSettingKeys,
                rejectUnknownKeys: true
            ),
            []
        )
        XCTAssertEqual(BackupSettingFormatLimits.settingKinds["drawer.menu.configuration.v1"], .string)
        XCTAssertEqual(BackupSettingFormatLimits.settingKinds["bs_shelfCoverCustomization"], .string)
        XCTAssertFalse(LocalBackupSettingPartition.allSelectableSettingKeys.contains("discover.prefersCurated"))
        XCTAssertTrue(LocalBackupSettingPartition.allSelectableSettingKeys.contains("discover.displayMode"))
        XCTAssertFalse(LocalBackupSettingPartition.allSelectableSettingKeys.contains("yelan.appearance"))
        XCTAssertTrue(LocalBackupSettingPartition.allSelectableSettingKeys.contains("app.appearance"))
        XCTAssertFalse(BackupSettingFormatLimits.settingKinds.keys.contains("bs_autoAddOnRead"))

        let legacyAppearanceOnly = try LocalBackupSettingPartition.validateSettingRecords(
            [BackupSettingRecord(key: "yelan.appearance", kind: .string, value: "night")],
            allowedKeys: LocalBackupSettingPartition.comicAndAppearanceSettingKeys,
            rejectUnknownKeys: true
        )
        XCTAssertEqual(legacyAppearanceOnly, [BackupSettingRecord(key: "app.appearance", kind: .string, value: "night")])

        let coexistingAppearance = try LocalBackupSettingPartition.validateSettingRecords(
            [
                BackupSettingRecord(key: "yelan.appearance", kind: .string, value: "night"),
                BackupSettingRecord(key: "app.appearance", kind: .string, value: "day")
            ],
            allowedKeys: LocalBackupSettingPartition.comicAndAppearanceSettingKeys,
            rejectUnknownKeys: true
        )
        XCTAssertEqual(coexistingAppearance, [BackupSettingRecord(key: "app.appearance", kind: .string, value: "day")])

        // 旧别名归一：发现模式新旧共存时规范键优先；仅旧键时映射为字符串
        let legacyOnly = try LocalBackupSettingPartition.validateSettingRecords(
            [BackupSettingRecord(key: "discover.prefersCurated", kind: .bool, value: "true")],
            allowedKeys: LocalBackupSettingPartition.bookshelfAndHomeSettingKeys,
            rejectUnknownKeys: true
        )
        XCTAssertEqual(legacyOnly, [BackupSettingRecord(key: "discover.displayMode", kind: .string, value: "curated")])

        let coexisting = try LocalBackupSettingPartition.validateSettingRecords(
            [
                BackupSettingRecord(key: "discover.prefersCurated", kind: .bool, value: "true"),
                BackupSettingRecord(key: "discover.displayMode", kind: .string, value: "list")
            ],
            allowedKeys: LocalBackupSettingPartition.bookshelfAndHomeSettingKeys,
            rejectUnknownKeys: true
        )
        XCTAssertEqual(coexisting, [BackupSettingRecord(key: "discover.displayMode", kind: .string, value: "list")])

        // 显式关闭（false）与书架样式往返（区分缺失与显式 false）
        let suite = "B1RepresentativeSettings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(false, forKey: "reader.page.turn.followSystemReduceMotion")
        defaults.set("cover", forKey: "bookshelf.display.mode")
        defaults.set("curated", forKey: "discover.displayMode")
        defaults.set(true, forKey: "discover.prefersCurated")

        let collected = BackupPreferenceCodec.collectRecords(
            for: ["reader.page.turn.followSystemReduceMotion", "bookshelf.display.mode", "discover.displayMode"],
            from: defaults
        )
        XCTAssertTrue(collected.contains(BackupSettingRecord(key: "reader.page.turn.followSystemReduceMotion", kind: .bool, value: "false")))
        XCTAssertTrue(collected.contains(BackupSettingRecord(key: "bookshelf.display.mode", kind: .string, value: "cover")))
        XCTAssertTrue(collected.contains(BackupSettingRecord(key: "discover.displayMode", kind: .string, value: "curated")))

        // 损坏的 discover.displayMode 被拒绝
        XCTAssertThrowsError(try LocalBackupSettingPartition.validateSettingRecords(
            [BackupSettingRecord(key: "discover.displayMode", kind: .string, value: "invalid")],
            allowedKeys: LocalBackupSettingPartition.bookshelfAndHomeSettingKeys,
            rejectUnknownKeys: true
        ))

        // 恢复时删除残留旧键 discover.prefersCurated，且显式 false 保留
        let targetSuite = "B1RepresentativeSettingsTarget.\(UUID().uuidString)"
        let target = try XCTUnwrap(UserDefaults(suiteName: targetSuite))
        defer { target.removePersistentDomain(forName: targetSuite) }
        target.set(true, forKey: "discover.prefersCurated")
        try BackupSettingsTransfer.apply(collected, userDefaults: target, emitNotifications: false)
        XCTAssertEqual(target.object(forKey: "reader.page.turn.followSystemReduceMotion") as? Bool, false)
        XCTAssertEqual(target.string(forKey: "bookshelf.display.mode"), "cover")
        XCTAssertEqual(target.string(forKey: "discover.displayMode"), "curated")
        XCTAssertNil(target.object(forKey: "discover.prefersCurated"))
    }

    // MARK: - D2 单侧旧版全局外观兼容解码

    func testSingleSidedNightLayoutGlobalAppearanceSplits() throws {
        let nightOnlyJSON = """
        {
          "enabled": true,
          "mode": "system",
          "day": { "themeIndex": 12 },
          "night": { "themeIndex": 11, "layout": { "fontSize": 21, "lineSpacing": 10 } }
        }
        """
        let split = LocalBackupSettingPartition.splitGlobalAppearanceJSON(nightOnlyJSON)
        XCTAssertEqual(split.dayLayoutJSON, split.nightLayoutJSON)
        XCTAssertNotNil(split.dayLayoutJSON)
    }

    @MainActor
    func testSelectiveLocalProgressRestoreReportsMissingBookAndRecoversAfterImport() async throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-progress-missing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let bookAURL = baseDir.appendingPathComponent("bookA.txt")
        let bookBURL = baseDir.appendingPathComponent("bookB.txt")
        try "第一章 起点\n甲书第一章正文内容。\n\n第二章 远行\n甲书第二章正文内容。\n".write(to: bookAURL, atomically: true, encoding: .utf8)
        try "第一章 启程\n乙书第一章正文内容。\n\n第二章 重逢\n乙书第二章正文内容。\n".write(to: bookBURL, atomically: true, encoding: .utf8)

        let sourceLibrary = LocalBookLibrary(rootURL: baseDir.appendingPathComponent("source", isDirectory: true))
        try await sourceLibrary.importFile(bookAURL)
        try await sourceLibrary.importFile(bookBURL)
        let sourceBooks = try await sourceLibrary.snapshotForBackup()
        let bookA = try XCTUnwrap(sourceBooks.first(where: { $0.title == "bookA" }))
        let bookB = try XCTUnwrap(sourceBooks.first(where: { $0.title == "bookB" }))

        let backupTime = Date().addingTimeInterval(-3600)
        var payload = LocalBackupArchivePayload()
        payload.readingProgress = BackupReadingProgressPayload(
            online: [],
            comic: [],
            local: [
                BackupLocalProgressRecord(
                    bookID: bookA.id,
                    chapterIndex: 1,
                    progression: 0.45,
                    lastReadAt: backupTime,
                    lastResourcePath: nil,
                    textOffset: 12,
                    comicPageOffset: nil
                ),
                BackupLocalProgressRecord(
                    bookID: bookB.id,
                    chapterIndex: 1,
                    progression: 0.72,
                    lastReadAt: backupTime,
                    lastResourcePath: nil,
                    textOffset: 24,
                    comicPageOffset: nil
                )
            ]
        )
        let archiveURL = baseDir.appendingPathComponent("local-progress.mtskarchive")
        _ = try LocalBackupArchiveWriter.write(
            payload: payload,
            includedItems: [.readingProgress],
            assets: [],
            to: archiveURL
        )

        // 1. 目标书库仅有 A、缺少 B：结果必须为部分完成，单独统计缺书并提示导入原书后重试。
        let targetLibrary = LocalBookLibrary(rootURL: baseDir.appendingPathComponent("target", isDirectory: true))
        try await targetLibrary.importFile(bookAURL)
        let fixture = try await makeFixture(localLibrary: targetLibrary)
        defer { fixture.cleanup() }

        let prepared1 = try await fixture.coordinator.inspectRestoreSource(at: archiveURL)
        defer { prepared1.cleanup() }
        let report1 = try await fixture.coordinator.executeRestore(prepared: prepared1, selectedItems: [.readingProgress])
        XCTAssertEqual(report1.outcome, .partial)
        XCTAssertEqual(report1.writtenItemCount, 1)
        XCTAssertEqual(report1.skippedMissingBookItems, 1)
        XCTAssertEqual(report1.skippedItemCount, 0)
        XCTAssertTrue(report1.warnings.contains(where: { $0.contains("导入同一本原书") }))

        let afterFirst = try await targetLibrary.snapshotForBackup()
        let restoredA = try XCTUnwrap(afterFirst.first(where: { $0.id == bookA.id }))
        XCTAssertEqual(restoredA.chapterIndex, 1)
        XCTAssertEqual(restoredA.progression, 0.45, accuracy: 0.0001)
        XCTAssertEqual(restoredA.textOffset, 12)

        // 2. A 在本机继续推进（时间更新），导入原始 B 后重试：A 保留新进度且不报缺书，B 正常恢复。
        await targetLibrary.saveProgress(id: bookA.id, chapter: 1, progression: 0.9, resourcePath: nil, textOffset: 30, refreshShelf: true)
        try await targetLibrary.importFile(bookBURL)

        let prepared2 = try await fixture.coordinator.inspectRestoreSource(at: archiveURL)
        defer { prepared2.cleanup() }
        let report2 = try await fixture.coordinator.executeRestore(prepared: prepared2, selectedItems: [.readingProgress])
        XCTAssertEqual(report2.outcome, .completed)
        XCTAssertEqual(report2.writtenItemCount, 1)
        XCTAssertEqual(report2.skippedItemCount, 1)
        XCTAssertEqual(report2.skippedMissingBookItems, 0)
        XCTAssertTrue(report2.warnings.isEmpty)

        let afterSecond = try await targetLibrary.snapshotForBackup()
        let keptA = try XCTUnwrap(afterSecond.first(where: { $0.id == bookA.id }))
        let restoredB = try XCTUnwrap(afterSecond.first(where: { $0.id == bookB.id }))
        XCTAssertEqual(keptA.progression, 0.9, accuracy: 0.0001)
        XCTAssertEqual(keptA.textOffset, 30)
        XCTAssertEqual(restoredB.chapterIndex, 1)
        XCTAssertEqual(restoredB.progression, 0.72, accuracy: 0.0001)
        XCTAssertEqual(restoredB.textOffset, 24)

        // 3. 再次重试：两本书均已有不早于备份的进度，应报告 skipped 且无缺书提示。
        let prepared3 = try await fixture.coordinator.inspectRestoreSource(at: archiveURL)
        defer { prepared3.cleanup() }
        let report3 = try await fixture.coordinator.executeRestore(prepared: prepared3, selectedItems: [.readingProgress])
        XCTAssertEqual(report3.outcome, .skipped)
        XCTAssertEqual(report3.writtenItemCount, 0)
        XCTAssertEqual(report3.skippedItemCount, 2)
        XCTAssertEqual(report3.skippedMissingBookItems, 0)
        XCTAssertTrue(report3.warnings.isEmpty)
    }

    // MARK: - Fixture

    @MainActor
    private struct Fixture {
        let container: DependencyContainer
        let defaults: UserDefaults
        let premiumGate: PremiumGate
        let fetchSearchHistory: FetchSearchHistoryUseCase
        let saveSearchHistory: SaveSearchHistoryUseCase
        let coordinator: LocalBackupCoordinator
        let cleanup: () -> Void
    }

    @MainActor
    private func makeUnlockedPremiumGate(defaults: UserDefaults) async -> PremiumGate {
        let entitlementStore = EntitlementStore(
            client: UnlockedLocalBackupStoreClient(),
            buildPolicy: .storeKit
        )
        await entitlementStore.refreshEntitlements()
        return PremiumGate(entitlements: entitlementStore, defaults: defaults)
    }

    @MainActor
    private func makeFixture(
        localLibrary: LocalBookLibrary? = nil,
        deviceClass: ReaderLayoutPreset.DeviceClass? = nil,
        verticalSafeArea: BackupVerticalSafeArea? = nil,
        customCoversRootURL: URL = BookCustomCoverFiles.root
    ) async throws -> Fixture {
        let token = UUID().uuidString
        let suiteName = "LocalBackupSelectiveArchiveTests.\(token)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)

        let dbFilename = "selective-backup-\(token).sqlite"
        let rssSnapshotURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rss-selective-\(token).json")
        let appSupportDir = try XCTUnwrap(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ).appendingPathComponent("mtsk", isDirectory: true)

        let premiumGate = await makeUnlockedPremiumGate(defaults: defaults)
        let container = DependencyContainer(databaseFilename: dbFilename)
        let fetchSearch = FetchSearchHistoryUseCase(defaults: defaults)
        let saveSearch = SaveSearchHistoryUseCase(defaults: defaults)
        let coordinator = LocalBackupCoordinator(
            sourceRepository: container.sourceRepository,
            progressRepository: container.progressRepository,
            bookDataStore: container.backupBookDataStore,
            fetchSearchHistoryUseCase: fetchSearch,
            saveSearchHistoryUseCase: saveSearch,
            localLibrary: localLibrary,
            userDefaults: defaults,
            appearanceLibrary: nil,
            premiumGate: premiumGate,
            appLogger: nil,
            rssStoreFactory: { RSSSubscriptionStore(userDefaults: $0, snapshotURL: rssSnapshotURL) },
            deviceClass: deviceClass,
            verticalSafeArea: verticalSafeArea,
            customCoversRootURL: customCoversRootURL
        )

        let cleanup = {
            defaults.removePersistentDomain(forName: suiteName)
            removeFileIfExists(rssSnapshotURL)
            removeFileIfExists(rssSnapshotURL.appendingPathExtension("recovery"))
            for suffix in ["", "-wal", "-shm"] {
                removeFileIfExists(appSupportDir.appendingPathComponent(dbFilename + suffix))
            }
        }

        return Fixture(
            container: container,
            defaults: defaults,
            premiumGate: premiumGate,
            fetchSearchHistory: fetchSearch,
            saveSearchHistory: saveSearch,
            coordinator: coordinator,
            cleanup: cleanup
        )
    }
}

private func removeFileIfExists(_ url: URL) {
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    try? FileManager.default.removeItem(at: url)
}

private struct UnlockedLocalBackupStoreClient: PremiumStoreClient {
    func loadProducts(ids: [String]) async throws -> [PremiumProductInfo] { [] }

    func currentEntitlements() async -> [PremiumTransactionSnapshot] {
        [PremiumTransactionSnapshot(productID: PremiumProduct.proLifetime.rawValue)]
    }

    func purchase(productID: String) async throws -> PremiumPurchaseOutcome { .cancelled }

    func sync() async throws {}

    func transactionUpdates() -> AsyncStream<PremiumTransactionDelivery> {
        AsyncStream { $0.finish() }
    }
}

private enum SimulatedReadError: LocalizedError {
    case boom
    var errorDescription: String? { "模拟读取失败" }
}

private struct FailingComicProgressRepository: ComicReadingProgressRepositoryProtocol {
    func fetch(bookID: String) async throws -> ComicReaderLocator? { throw SimulatedReadError.boom }
    func fetchAll() async throws -> [ComicReaderLocator] { throw SimulatedReadError.boom }
    @discardableResult
    func saveAtomic(locator: ComicReaderLocator, generalProgress: ReadingProgressEntry?) async throws -> Bool { throw SimulatedReadError.boom }
    func remove(bookID: String) async throws { throw SimulatedReadError.boom }
}

private struct FailingBookmarkRepository: BookmarkRepositoryProtocol {
    func fetch(bookID: String) async throws -> [BookmarkEntry] { throw SimulatedReadError.boom }
    func fetchAll() async throws -> [BookmarkEntry] { throw SimulatedReadError.boom }
    func removeBook(bookID: String) async throws { throw SimulatedReadError.boom }
    func exists(bookID: String, chapterURL: String) async throws -> Bool { throw SimulatedReadError.boom }
    func save(_ entry: BookmarkEntry) async throws { throw SimulatedReadError.boom }
    func remove(bookID: String, chapterURL: String) async throws { throw SimulatedReadError.boom }
    func exists(bookID: String, chapterURL: String, pageIndex: Int) async throws -> Bool { throw SimulatedReadError.boom }
    func remove(bookID: String, chapterURL: String, pageIndex: Int, utf16Offset: Int) async throws { throw SimulatedReadError.boom }
    func remove(bookID: String, chapterURL: String, utf16Offset: Int) async throws { throw SimulatedReadError.boom }
}

private struct FailingAnnotationRepository: BookAnnotationRepositoryProtocol {
    func fetch(bookID: String) async throws -> [BookAnnotationEntry] { throw SimulatedReadError.boom }
    func fetchAll() async throws -> [BookAnnotationEntry] { throw SimulatedReadError.boom }
    func fetch(bookID: String, chapterURL: String, chapterID: String) async throws -> [BookAnnotationEntry] { throw SimulatedReadError.boom }
    func save(_ entry: BookAnnotationEntry) async throws { throw SimulatedReadError.boom }
    func remove(id: String) async throws { throw SimulatedReadError.boom }
    func removeBook(bookID: String) async throws { throw SimulatedReadError.boom }
}

private struct FailingBookExtraRepository: BookExtraRepositoryProtocol {
    func fetch(bookID: String) async throws -> BookExtraEntry? { throw SimulatedReadError.boom }
    func fetchAll() async throws -> [BookExtraEntry] { throw SimulatedReadError.boom }
    func save(_ entry: BookExtraEntry) async throws { throw SimulatedReadError.boom }
    func update(bookID: String, _ mutation: @Sendable (inout BookExtraEntry) throws -> Void) async throws -> BookExtraEntry {
        throw SimulatedReadError.boom
    }
    func remove(bookID: String) async throws { throw SimulatedReadError.boom }
}

private func makeTestJPEGData(red: UInt8, green: UInt8, blue: UInt8) throws -> Data {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let context = CGContext(
        data: nil,
        width: 8,
        height: 8,
        bitsPerComponent: 8,
        bytesPerRow: 32,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        throw SimulatedReadError.boom
    }
    context.setFillColor(CGColor(red: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    guard let image = context.makeImage() else { throw SimulatedReadError.boom }
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
        throw SimulatedReadError.boom
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw SimulatedReadError.boom }
    return data as Data
}
