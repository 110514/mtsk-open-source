import Foundation
import XCTest
@testable import mtsk

final class BookReadingModeOverrideStoreTests: XCTestCase {
    @MainActor
    func testSaveReadPersistAndResetToAuto() throws {
        let suiteName = "reading-mode-override-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = BookReadingModeOverrideStore(defaults: defaults)
        let sourceID = "src-alpha"
        let otherSourceID = "src-beta"
        let detailURLA = "https://Example.COM/book/1001/"
        let bookIDA = "\(sourceID)::\(detailURLA)"
        let detailURLB = "https://example.com/book/2002"
        let bookIDB = "\(sourceID)::\(detailURLB)"

        XCTAssertEqual(store.mode(sourceID: sourceID, bookID: bookIDA, urls: [detailURLA]), .auto)
        XCTAssertNil(store.overrideSourceType(sourceID: sourceID, bookID: bookIDA, urls: [detailURLA]))

        for mode in [BookReadingModeOverride.text, .comic, .video, .audio] {
            store.set(mode, sourceID: sourceID, bookID: bookIDA, urls: [detailURLA])
            XCTAssertEqual(store.mode(sourceID: sourceID, bookID: bookIDA), mode)
            XCTAssertEqual(
                store.mode(sourceID: sourceID, bookID: bookIDB, urls: [detailURLB]),
                mode,
                "Setting override on book A should apply to book B in the same source"
            )
            XCTAssertEqual(
                store.mode(sourceID: sourceID),
                mode,
                "Lookup by sourceID alone should return the source-level override"
            )
            XCTAssertEqual(
                store.mode(sourceID: otherSourceID, bookID: bookIDB, urls: [detailURLB]),
                .auto,
                "Other sources must remain unaffected"
            )
            XCTAssertEqual(store.overrideSourceType(sourceID: sourceID, bookID: bookIDB), mode.sourceTypeValue)
        }

        // 模拟重启 App：新建 store 实例仍可读取持久化模式
        let restartedStore = BookReadingModeOverrideStore(defaults: defaults)
        XCTAssertEqual(restartedStore.mode(sourceID: sourceID, bookID: bookIDA), .audio)
        XCTAssertEqual(restartedStore.mode(sourceID: sourceID, bookID: bookIDB), .audio)

        // 在同源另一本书上恢复自动识别后，整源清空覆盖
        restartedStore.set(.auto, sourceID: sourceID, bookID: bookIDB, urls: [detailURLB])
        XCTAssertEqual(restartedStore.mode(sourceID: sourceID, bookID: bookIDA, urls: [detailURLA]), .auto)
        XCTAssertEqual(restartedStore.mode(sourceID: sourceID, bookID: bookIDB, urls: [detailURLB]), .auto)
        XCTAssertEqual(restartedStore.mode(sourceID: sourceID), .auto)
        XCTAssertNil(restartedStore.overrideSourceType(sourceID: sourceID, bookID: bookIDA, urls: [detailURLA]))
    }

    @MainActor
    func testManualOverrideHasHighestPriorityOverRuntimeKindAndSourceDefault() throws {
        let suiteName = "reading-mode-priority-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let overrideStore = BookReadingModeOverrideStore(defaults: defaults)
        let runtimeStore = BookRuntimeKindStore(defaults: defaults, overrideStore: overrideStore)

        let sourceID = "agg-source"
        let detailURLA = "https://example.com/books/42"
        let bookIDA = "\(sourceID)::\(detailURLA)"
        let detailURLB = "https://example.com/books/99"
        let bookIDB = "\(sourceID)::\(detailURLB)"

        // 脚本运行时记录 A 为音频、B 为漫画，书源默认为文本
        runtimeStore.record(sourceType: "audio", sourceID: sourceID, urls: [detailURLA])
        runtimeStore.record(sourceType: "comic", sourceID: sourceID, urls: [detailURLB])
        XCTAssertEqual(
            runtimeStore.resolvedDestinationKind(
                sourceID: sourceID,
                bookID: bookIDA,
                urls: [detailURLA],
                fallbackSourceType: "text"
            ),
            .audio
        )
        XCTAssertEqual(
            runtimeStore.resolvedDestinationKind(
                sourceID: sourceID,
                bookID: bookIDB,
                urls: [detailURLB],
                fallbackSourceType: "text"
            ),
            .comic
        )

        // 在 A 上手动指定为文本：整源优先于运行时记录与书源默认类型
        overrideStore.set(.text, sourceID: sourceID, bookID: bookIDA, urls: [detailURLA])
        XCTAssertEqual(
            runtimeStore.resolvedDestinationKind(
                sourceID: sourceID,
                bookID: bookIDA,
                urls: [detailURLA],
                fallbackSourceType: "comic"
            ),
            .text
        )
        XCTAssertEqual(
            runtimeStore.resolvedDestinationKind(
                sourceID: sourceID,
                bookID: bookIDB,
                urls: [detailURLB],
                fallbackSourceType: "comic"
            ),
            .text
        )

        // 在 A 上手动指定为视频：整源最高优先级
        overrideStore.set(.video, sourceID: sourceID, bookID: bookIDA, urls: [detailURLA])
        XCTAssertEqual(
            runtimeStore.resolvedDestinationKind(
                sourceID: sourceID,
                bookID: bookIDA,
                urls: [detailURLA],
                fallbackSourceType: "text"
            ),
            .video
        )
        XCTAssertEqual(
            runtimeStore.resolvedDestinationKind(
                sourceID: sourceID,
                bookID: bookIDB,
                urls: [detailURLB],
                fallbackSourceType: "text"
            ),
            .video
        )

        // 在 B 上恢复自动识别后，整源各自回落到运行时记录（A=audio，B=comic）
        overrideStore.set(.auto, sourceID: sourceID, bookID: bookIDB, urls: [detailURLB])
        XCTAssertEqual(
            runtimeStore.resolvedDestinationKind(
                sourceID: sourceID,
                bookID: bookIDA,
                urls: [detailURLA],
                fallbackSourceType: "text"
            ),
            .audio
        )
        XCTAssertEqual(
            runtimeStore.resolvedDestinationKind(
                sourceID: sourceID,
                bookID: bookIDB,
                urls: [detailURLB],
                fallbackSourceType: "text"
            ),
            .comic
        )
    }

    @MainActor
    func testLegacyPerBookOverrideCompatibilityAndMigration() throws {
        let suiteName = "reading-mode-legacy-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = BookReadingModeOverrideStore(defaults: defaults)
        let sourceID = "legacy-src"

        // 旧版单书记录且模式一致：同源其他书也生效
        let uniformLegacyJSON = "{\"legacy-src\\u001fhttps://example.com/1\":\"video\"}"
        defaults.set(uniformLegacyJSON, forKey: BookReadingModeOverrideStore.storageKey)
        XCTAssertEqual(store.mode(sourceID: sourceID, bookID: "\(sourceID)::https://example.com/1"), .video)
        XCTAssertEqual(store.mode(sourceID: sourceID, bookID: "\(sourceID)::https://example.com/2"), .video)
        XCTAssertEqual(store.mode(sourceID: sourceID), .video)

        // 重新设置后会清理旧键并迁移为书源级键
        store.set(.audio, sourceID: sourceID, bookID: "\(sourceID)::https://example.com/2")
        XCTAssertEqual(store.exportJSON(), "{\"legacy-src\":\"audio\"}")
        XCTAssertEqual(store.mode(sourceID: sourceID, bookID: "\(sourceID)::https://example.com/1"), .audio)

        // 旧版同源存在冲突记录：各自按旧键命中，未命中的书回落 .auto
        let conflictLegacyJSON = "{\"legacy-src\\u001fhttps://example.com/1\":\"comic\",\"legacy-src\\u001fhttps://example.com/2\":\"video\"}"
        defaults.set(conflictLegacyJSON, forKey: BookReadingModeOverrideStore.storageKey)
        store.reloadFromDefaults()
        XCTAssertEqual(store.mode(sourceID: sourceID, bookID: "\(sourceID)::https://example.com/1"), .comic)
        XCTAssertEqual(store.mode(sourceID: sourceID, bookID: "\(sourceID)::https://example.com/2"), .video)
        XCTAssertEqual(store.mode(sourceID: sourceID, bookID: "\(sourceID)::https://example.com/3"), .auto)

        // 任一书切回 .auto 后清理全部旧键
        store.set(.auto, sourceID: sourceID, bookID: "\(sourceID)::https://example.com/1")
        XCTAssertNil(store.exportJSON())
        XCTAssertEqual(store.mode(sourceID: sourceID, bookID: "\(sourceID)::https://example.com/1"), .auto)
        XCTAssertEqual(store.mode(sourceID: sourceID, bookID: "\(sourceID)::https://example.com/2"), .auto)
    }

    @MainActor
    func testBackupCollectAndRestoreRoundTrip() throws {
        let suiteName = "reading-mode-backup-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = BookReadingModeOverrideStore(defaults: defaults)
        store.set(.comic, sourceID: "src-1", bookID: "src-1::https://a.example/1")
        store.set(.video, sourceID: "src-2", bookID: "src-2::https://b.example/2")

        let records = try MeViewModel.collectBackupSettings(userDefaults: defaults)
        let encoded = try JSONEncoder().encode(records)

        defaults.removePersistentDomain(forName: suiteName)
        let revisionBeforeReload = store.revision
        store.reloadFromDefaults()
        XCTAssertEqual(store.revision, revisionBeforeReload &+ 1)
        XCTAssertEqual(store.mode(sourceID: "src-1", bookID: "src-1::https://a.example/1"), .auto)

        let decoded = try JSONDecoder().decode([BackupSettingRecord].self, from: encoded)
        try MeViewModel.applyBackupSettings(BackupPackage.validatedSettings(decoded), userDefaults: defaults)
        store.reloadFromDefaults()

        XCTAssertEqual(store.mode(sourceID: "src-1"), .comic)
        XCTAssertEqual(store.mode(sourceID: "src-1", bookID: "src-1::https://a.example/other"), .comic)
        XCTAssertEqual(store.mode(sourceID: "src-2"), .video)
        XCTAssertEqual(store.mode(sourceID: "src-2", bookID: "src-2::https://b.example/other"), .video)

        // 旧版单书键备份仍可合法恢复并生效
        let legacyRecord = [
            BackupSettingRecord(
                key: BookReadingModeOverrideStore.storageKey,
                kind: .string,
                value: "{\"src-legacy\\u001fbook\":\"audio\"}"
            )
        ]
        try MeViewModel.applyBackupSettings(BackupPackage.validatedSettings(legacyRecord), userDefaults: defaults)
        store.reloadFromDefaults()
        XCTAssertEqual(store.mode(sourceID: "src-legacy"), .audio)
        XCTAssertEqual(store.mode(sourceID: "src-legacy", bookID: "src-legacy::another"), .audio)
    }

    func testBackupJSONValidationRejectsInvalidModes() {
        XCTAssertTrue(BookReadingModeOverrideStore.isValidBackupJSON("{\"src\":\"video\"}"))
        XCTAssertTrue(BookReadingModeOverrideStore.isValidBackupJSON("{\"src\\u001fbook\":\"comic\"}"))
        XCTAssertFalse(BookReadingModeOverrideStore.isValidBackupJSON("{\"src\":\"auto\"}"))
        XCTAssertFalse(BookReadingModeOverrideStore.isValidBackupJSON("{\"src\\u001fbook\":\"auto\"}"))
        XCTAssertFalse(BookReadingModeOverrideStore.isValidBackupJSON("{\"src\\u001fbook\":\"unknown\"}"))
        XCTAssertFalse(BookReadingModeOverrideStore.isValidBackupJSON("not-json"))
    }

    func testMergePreservesDisjointSourcesLegacyKeysAndEmptyBackups() {
        // 不相交 A/B 合并，均保留
        let disjoint = BookReadingModeOverrideStore.merge(
            existingJSON: #"{"sourceA":"comic"}"#,
            incomingJSON: #"{"sourceB":"text"}"#
        )
        XCTAssertEqual(disjoint?.mergedCount, 1)
        XCTAssertEqual(disjoint?.conflicts.isEmpty, true)
        XCTAssertEqual(disjoint?.mergedMap["sourceA"], .comic)
        XCTAssertEqual(disjoint?.mergedMap["sourceB"], .text)

        // 空表/缺字段不清空本机
        let empty = BookReadingModeOverrideStore.merge(existingJSON: #"{"sourceA":"comic"}"#, incomingJSON: "{}")
        XCTAssertEqual(empty?.didChange, false)
        XCTAssertEqual(empty?.mergedMap["sourceA"], .comic)
        let missing = BookReadingModeOverrideStore.merge(existingJSON: #"{"sourceA":"comic"}"#, incomingJSON: nil)
        XCTAssertEqual(missing?.didChange, false)
        XCTAssertEqual(missing?.mergedMap["sourceA"], .comic)

        // 同源冲突保留本机并报告
        let conflict = BookReadingModeOverrideStore.merge(
            existingJSON: #"{"sourceA":"comic"}"#,
            incomingJSON: #"{"sourceA":"text"}"#
        )
        XCTAssertEqual(conflict?.didChange, false)
        XCTAssertEqual(conflict?.mergedMap["sourceA"], .comic)
        XCTAssertEqual(conflict?.conflicts.map(\.sourceID), ["sourceA"])

        // 旧版单书键混合：未涉及旧键保留，同源冲突保留本机
        let mixed = BookReadingModeOverrideStore.merge(
            existingJSON: "{\"legacyA\\u001fbook1\":\"comic\"}",
            incomingJSON: "{\"legacyA\":\"text\",\"legacyB\\u001fhttps://example.com/2/\":\"video\"}"
        )
        XCTAssertEqual(mixed?.mergedCount, 1)
        XCTAssertEqual(mixed?.conflicts.map(\.sourceID), ["legacyA"])
        XCTAssertEqual(mixed?.mergedMap["legacyA\u{1f}book1"], .comic)
        XCTAssertNil(mixed?.mergedMap["legacyA"])
        XCTAssertEqual(mixed?.mergedMap[BookReadingModeOverrideStore.canonicalKey(sourceID: "legacyB", identifier: "https://example.com/2/") ?? ""], .video)

        let mixedLocal = BookReadingModeOverrideStore.merge(
            existingJSON: #"{"a\u001f1":"comic","a\u001f2":"video"}"#,
            incomingJSON: #"{"a":"text","b\u001f3":"audio","b":"video"}"#
        )
        XCTAssertEqual(mixedLocal?.conflicts.map(\.sourceID), ["a"])
        XCTAssertNil(mixedLocal?.mergedMap["a"])
        XCTAssertEqual(mixedLocal?.mergedMap["b"], .video)
        XCTAssertNil(mixedLocal?.mergedMap["b\u{1f}3"])
        XCTAssertEqual(mixedLocal?.mergedCount, 1)

        // 非法数据拒绝
        XCTAssertNil(BookReadingModeOverrideStore.merge(existingJSON: #"{"sourceA":"comic"}"#, incomingJSON: #"{"sourceB":"auto"}"#))
    }

    @MainActor
    func testAutomaticSourceTypeIgnoresManualOverrideWhileKeepingConfirmedAndScriptKinds() throws {
        let suiteName = "reading-mode-auto-only-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let overrideStore = BookReadingModeOverrideStore(defaults: defaults)
        let confirmedStore = ConfirmedBookContentKindStore(defaults: defaults)
        let runtimeStore = BookRuntimeKindStore(
            defaults: defaults,
            overrideStore: overrideStore,
            confirmedStore: confirmedStore
        )

        let sourceID = "agg-check-source"
        let novelURL = "https://example.com/novel/1"
        let comicURL = "https://example.com/comic/2"
        let audioURL = "https://example.com/audio/3"

        // 手动将整源切到漫画
        overrideStore.set(.comic, sourceID: sourceID)

        // 无已确认或脚本声明时：正常阅读返回漫画，检测用自动解析返回 nil
        XCTAssertEqual(runtimeStore.sourceType(sourceID: sourceID, urls: [novelURL]), "comic")
        XCTAssertNil(runtimeStore.automaticSourceType(sourceID: sourceID, urls: [novelURL]))

        // 脚本声明音频时：正常阅读仍返回漫画，检测用自动解析返回脚本声明的音频
        runtimeStore.record(sourceType: "audio", sourceID: sourceID, urls: [audioURL])
        XCTAssertEqual(runtimeStore.sourceType(sourceID: sourceID, urls: [audioURL]), "comic")
        XCTAssertEqual(runtimeStore.automaticSourceType(sourceID: sourceID, urls: [audioURL]), "audio")

        // 已确认正文为文本时：优先于脚本动态声明，且不受手动覆盖干扰
        runtimeStore.record(sourceType: "video", sourceID: sourceID, urls: [comicURL])
        confirmedStore.record(.text, sourceID: sourceID, bookID: comicURL)
        XCTAssertEqual(runtimeStore.sourceType(sourceID: sourceID, urls: [comicURL]), "comic")
        XCTAssertEqual(runtimeStore.automaticSourceType(sourceID: sourceID, urls: [comicURL]), "text")
    }

    func testSourceCheckProbeReadabilityHandlesAggregateAndMislabeledSources() {
        let novelParagraph = String(repeating: "夜色渐沉，远处的山峦在雾气中若隐若现，书房里的油灯轻轻摇曳。", count: 6)
        let novelContent = ChapterContentModel(
            sourceID: "agg",
            title: "第一章",
            rawContent: "<p>\(novelParagraph)</p>",
            cleanContent: novelParagraph,
            nextPageUrl: nil,
            finalURL: "https://example.com/novel/ch1"
        )
        XCTAssertTrue(
            SourceCheckService.isProbeChapterContentReadable(
                novelContent,
                chapterURL: "https://example.com/novel/ch1",
                expectedKind: "text"
            )
        )

        let mislabeledVideo = ChapterContentModel(
            sourceID: "video-as-text",
            title: "第1集",
            rawContent: "https://cdn.example.com/play/123.m3u8",
            cleanContent: "https://cdn.example.com/play/123.m3u8",
            nextPageUrl: nil,
            finalURL: "https://cdn.example.com/play/123.m3u8"
        )
        XCTAssertTrue(
            SourceCheckService.isProbeChapterContentReadable(
                mislabeledVideo,
                chapterURL: "https://example.com/ep/1",
                expectedKind: "text"
            )
        )

        let comicHTML = """
        <div class="comic">
        <img src="https://cdn.example.com/comic/ch1/001.webp">
        <img src="https://cdn.example.com/comic/ch1/002.webp">
        <img src="https://cdn.example.com/comic/ch1/003.webp">
        <img src="https://cdn.example.com/comic/ch1/004.webp">
        </div>
        """
        let mislabeledComic = ChapterContentModel(
            sourceID: "comic-as-text",
            title: "第1话",
            rawContent: comicHTML,
            cleanContent: "",
            nextPageUrl: nil,
            finalURL: "https://comic.example.com/ch1"
        )
        XCTAssertTrue(
            SourceCheckService.isProbeChapterContentReadable(
                mislabeledComic,
                chapterURL: "https://comic.example.com/ch1",
                expectedKind: "text"
            )
        )

        let loginGate = ChapterContentModel(
            sourceID: "broken",
            title: "第一章",
            rawContent: "<div>请先登录后继续阅读</div>",
            cleanContent: "请先登录后继续阅读",
            nextPageUrl: nil,
            finalURL: "https://example.com/ch1"
        )
        XCTAssertFalse(
            SourceCheckService.isProbeChapterContentReadable(
                loginGate,
                chapterURL: "https://example.com/ch1",
                expectedKind: "text"
            )
        )

        // 明确标记为漫画的书源返回无图文本错误页时仍判定失效
        XCTAssertFalse(
            SourceCheckService.isProbeChapterContentReadable(
                novelContent,
                chapterURL: "https://example.com/comic/ch1",
                expectedKind: "comic"
            )
        )
    }

    @MainActor
    func testDetailViewModelStaleAutoResolutionDoesNotOverwriteLaterManualMode() async throws {
        let filename = "detail-reading-mode-race-\(UUID().uuidString).sqlite"
        let directory = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
            .appendingPathComponent("mtsk")
        let suiteName = "detail-reading-mode-race-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(filename + suffix))
            }
        }

        let container = DependencyContainer(databaseFilename: filename)
        let overrideStore = BookReadingModeOverrideStore(defaults: defaults)
        let confirmedStore = ConfirmedBookContentKindStore(defaults: defaults)
        let runtimeStore = BookRuntimeKindStore(
            defaults: defaults,
            overrideStore: overrideStore,
            confirmedStore: confirmedStore
        )
        let lookup = DelayedSourceTypeLookup()

        let sourceID = "race-source"
        overrideStore.set(.video, sourceID: sourceID)

        let item = SearchBookItem(
            sourceID: sourceID,
            sourceName: "竞态测试源",
            sourceType: "text",
            weight: 1,
            bookName: "测试作品",
            author: "作者",
            detailUrl: "https://example.com/book/1#bookWorld-1",
            url: "https://example.com/book/1#bookWorld-1",
            cover: nil,
            desc: nil,
            category: nil,
            status: nil,
            lastChapterTitle: nil,
            wordCount: nil
        )

        let viewModel = BookDetailViewModel(
            item: item,
            searchBooksUseCase: container.searchBooksUseCase,
            fetchBookDetailUseCase: container.fetchBookDetailUseCase,
            fetchChapterListUseCase: container.fetchChapterListUseCase,
            fetchChapterContentUseCase: container.fetchChapterContentUseCase,
            saveReadingProgressUseCase: container.saveReadingProgressUseCase,
            progressRepository: container.progressRepository,
            bookExtraRepository: container.bookExtraRepository,
            removeBookFromBookshelfUseCase: container.removeBookFromBookshelfUseCase,
            sourceRepository: container.sourceRepository,
            switchBookSourceUseCase: container.switchBookSourceUseCase,
            commitPreparedSourceSwitchUseCase: container.commitPreparedSourceSwitchUseCase,
            readingModeOverrideStore: overrideStore,
            runtimeKindStore: runtimeStore,
            sourceDefaultTypeLookup: { sourceID in
                await lookup.fetchDefaultSourceType(sourceID: sourceID)
            }
        )

        await viewModel.load()
        XCTAssertNotNil(viewModel.detail)
        XCTAssertEqual(viewModel.readingModeOverride, .video)
        XCTAssertEqual(viewModel.currentSourceType, "video")
        XCTAssertNil(viewModel.chapterListViewModel)

        // 场景 A：syncReadingModeOverrideFromStore 收到 `.auto` 并挂起查询，期间收到 `.comic`，释放旧查询后不得回退为文本。
        overrideStore.set(.auto, sourceID: sourceID)
        let autoSyncTask = Task {
            await viewModel.syncReadingModeOverrideFromStore()
        }
        await lookup.waitForPendingFetch()

        overrideStore.set(.comic, sourceID: sourceID)
        await viewModel.syncReadingModeOverrideFromStore()
        XCTAssertEqual(viewModel.readingModeOverride, .comic)
        XCTAssertEqual(viewModel.currentSourceType, "comic")
        // 漫画详情页复用小说的目录卡片与目录页，同样准备目录视图模型。
        XCTAssertEqual(viewModel.chapterListViewModel?.sourceType, "comic")

        await lookup.resumePendingFetch(returning: "text")
        await autoSyncTask.value

        XCTAssertEqual(viewModel.readingModeOverride, .comic)
        XCTAssertEqual(viewModel.currentSourceType, "comic")
        XCTAssertTrue(viewModel.supportsComicReader)
        XCTAssertEqual(viewModel.chapterListViewModel?.sourceType, "comic")

        // 场景 B：setReadingModeOverride(.auto) 与 setReadingModeOverride(.video) 共用版本保护。
        let setAutoTask = Task {
            await viewModel.setReadingModeOverride(.auto)
        }
        await lookup.waitForPendingFetch()

        await viewModel.setReadingModeOverride(.video)
        XCTAssertEqual(viewModel.readingModeOverride, .video)
        XCTAssertEqual(viewModel.currentSourceType, "video")
        XCTAssertNil(viewModel.chapterListViewModel)

        await lookup.resumePendingFetch(returning: "text")
        await setAutoTask.value

        XCTAssertEqual(viewModel.readingModeOverride, .video)
        XCTAssertEqual(viewModel.currentSourceType, "video")
        XCTAssertTrue(viewModel.supportsVideoReader)
        XCTAssertNil(viewModel.chapterListViewModel)
    }

    func testUserFacingMessageSanitizerFiltersDebugReportsAndPreservesNecessaryNotices() {
        XCTAssertTrue(SourceUserFacingMessage.isTechnicalDiagnostic("pages=1"))
        XCTAssertTrue(SourceUserFacingMessage.isTechnicalDiagnostic("legado.search page=1 items=20"))
        XCTAssertTrue(
            SourceUserFacingMessage.isTechnicalDiagnostic(
                "legado.bookWorld category=all, nodes=0, items=0, parseFailureKind=emptyNodes"
            )
        )
        XCTAssertEqual(
            SourceUserFacingMessage.sanitize("page=1 items=0", fallback: "加载失败"),
            "加载失败"
        )

        let loginNotice = "该站点需要登录后才能访问，请先完成登录验证。"
        XCTAssertFalse(SourceUserFacingMessage.isTechnicalDiagnostic(loginNotice))
        XCTAssertEqual(
            SourceUserFacingMessage.sanitize(loginNotice, fallback: "加载失败"),
            loginNotice
        )

        let networkNotice = "网络连接超时，请检查网络后重试。"
        XCTAssertFalse(SourceUserFacingMessage.isTechnicalDiagnostic(networkNotice))
        XCTAssertEqual(
            SourceUserFacingMessage.sanitize(networkNotice, fallback: "加载失败"),
            networkNotice
        )
    }

    @MainActor
    func testConfirmedComicKindIsFoundByBookIDWhenShelfLookupHasNoMatchingURL() throws {
        let suiteName = "reading-mode-confirmed-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let confirmedStore = ConfirmedBookContentKindStore(defaults: defaults)
        let runtimeStore = BookRuntimeKindStore(defaults: defaults, confirmedStore: confirmedStore)
        let sourceID = "agg-comic-source"
        // 混合源：书源默认类型是 text，实际正文确认是漫画，但书架行拿不到与确认时一致的 URL。
        let bookID = "\(sourceID)::book-uid-42"
        let shelfDetailURL = "https://example.com/book/42?from=shelf"
        confirmedStore.record(.comic, sourceID: sourceID, bookID: bookID)
        confirmedStore.record(.comic, sourceID: sourceID, bookID: "https://example.com/book/42")

        // 不带 bookID 只按书架详情地址查：查不到 → RootView 之前会退回书源默认类型 text。
        XCTAssertNil(runtimeStore.sourceType(sourceID: sourceID, urls: [shelfDetailURL]))
        // 带上 bookID（书架行本来就有）：命中已确认的漫画类型。
        XCTAssertEqual(
            runtimeStore.sourceType(sourceID: sourceID, bookID: bookID, urls: [shelfDetailURL]),
            "comic"
        )
    }

    @MainActor
    func testAliasScriptDeclaredTypeCopiesKnownKindToShelfLookupURLs() throws {
        let suiteName = "reading-mode-alias-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = BookRuntimeKindStore(
            defaults: defaults,
            overrideStore: BookReadingModeOverrideStore(defaults: defaults),
            confirmedStore: ConfirmedBookContentKindStore(defaults: defaults)
        )
        let sourceID = "agg-catalog-comic"
        let shelfDetailURL = "https://example.com/book/42"
        let shelfCatalogURL = "https://example.com/catalog/42"
        let bookID = "\(sourceID)::\(shelfDetailURL)"
        // 目录脚本把漫画类型记在它自己请求的目录地址与重定向后的详情地址上；
        // 书架行的详情地址与已缓存目录地址都查不到。
        store.record(
            sourceType: "comic",
            sourceID: sourceID,
            urls: ["https://catalog.example.com/api/toc?id=42", "https://www.example.com/book/42/"]
        )
        XCTAssertNil(store.sourceType(sourceID: sourceID, bookID: bookID, urls: [shelfDetailURL, shelfCatalogURL]))

        // 书架打开前带上详情与目录候选地址探测：命中后应补挂到书架的查询地址上，书架上才认得是漫画。
        let probeURLs: [String?] = [
            shelfDetailURL, shelfCatalogURL, "https://catalog.example.com/api/toc?id=42", nil
        ]
        XCTAssertEqual(store.aliasScriptDeclaredType(sourceID: sourceID, urls: probeURLs), "comic")
        XCTAssertEqual(
            store.sourceType(sourceID: sourceID, bookID: bookID, urls: [shelfDetailURL, shelfCatalogURL]),
            "comic"
        )

        // 没有脚本声明时不写入任何东西，也不把手动覆盖写进脚本声明表。
        XCTAssertNil(store.aliasScriptDeclaredType(sourceID: "other-source", urls: [shelfDetailURL]))
    }

    func testDeclaresBookTypeCoversCatalogScriptsAndJSSources() throws {
        let base: [String: Any] = ["bookSourceUrl": "https://example.com", "bookSourceName": "测试源"]
        func legado(adding extra: [String: Any]) throws -> LegadoBookSource {
            try LegadoSourceAdapter.decodeLegadoSource(from: base.merging(extra) { _, new in new })
        }

        // 声明式目录规则直接写 book.type
        XCTAssertTrue(BookMediaTypeAutoResolver.declaresBookType(in: try legado(adding: [
            "ruleToc": ["chapterList": "@js: book.type = 64; result"]
        ])))
        // 目录前置脚本用 setType 声明类型（规则原文里没有 book.type 字面量）
        XCTAssertTrue(BookMediaTypeAutoResolver.declaresBookType(in: try legado(adding: [
            "ruleToc": ["chapterList": "class.toc@li", "preUpdateJs": "book.setType(64)"]
        ])))
        // 单文件 JS 源：目录函数里按书设置 book.type
        XCTAssertTrue(BookMediaTypeAutoResolver.declaresBookType(in: try legado(adding: [
            "mainJs": "function getChapters(book) { book.type = 64; return [] }"
        ])))
        // 普通文字源不命中，不为它发起类型探测请求
        XCTAssertFalse(BookMediaTypeAutoResolver.declaresBookType(in: try legado(adding: [
            "ruleToc": ["chapterList": "class.toc@li"]
        ])))
    }

    @MainActor
    func testDeclaredTextIsPersistedOnlyWhenSourceDefaultIsNotText() throws {
        let suiteName = "reading-mode-declared-text-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = BookRuntimeKindStore(
            defaults: defaults,
            overrideStore: BookReadingModeOverrideStore(defaults: defaults),
            confirmedStore: ConfirmedBookContentKindStore(defaults: defaults)
        )
        let sourceID = "comic-default-mixed"
        let textURL = "https://example.com/book/text-1"
        let comicURL = "https://example.com/book/comic-2"
        // 书源默认漫画：按书声明为文字的书必须落表，才能压过书源默认类型
        store.record(sourceType: "text", sourceID: sourceID, urls: [textURL], sourceDefaultType: "comic")
        XCTAssertEqual(store.scriptDeclaredSourceType(sourceID: sourceID, urls: [textURL]), "text")
        XCTAssertEqual(
            store.resolvedDestinationKind(sourceID: sourceID, urls: [textURL], fallbackSourceType: "comic"),
            .text
        )
        // 补挂别名时复制已存的文字声明，不能按“文字不落表”把它删掉
        XCTAssertEqual(store.aliasScriptDeclaredType(sourceID: sourceID, urls: [textURL, comicURL]), "text")
        XCTAssertEqual(store.scriptDeclaredSourceType(sourceID: sourceID, urls: [comicURL]), "text")

        // 书源默认文字时，文字仍不落表（避免文字结果挤占有限记录）
        let textDefaultURL = "https://example.com/book/text-2"
        store.record(sourceType: "text", sourceID: "text-default", urls: [textDefaultURL], sourceDefaultType: "text")
        XCTAssertNil(store.scriptDeclaredSourceType(sourceID: "text-default", urls: [textDefaultURL]))

        // 不带书源默认类型的旧调用保持“文字删除”语义
        store.record(sourceType: "text", sourceID: sourceID, urls: [textURL])
        XCTAssertNil(store.scriptDeclaredSourceType(sourceID: sourceID, urls: [textURL]))
    }

    func testXBSSourceTypeAliasesNormalizeToCanonicalKinds() throws {
        func sourceType(_ rawType: String) throws -> String {
            let json = #"{"sourceName":"测试源","sourceUrl":"https://example.com","sourceType":"\#(rawType)"}"#
            return try XCTUnwrap(XBSSource(rawJSON: json)).sourceType
        }
        XCTAssertEqual(try sourceType("2"), "comic")
        XCTAssertEqual(try sourceType("image"), "comic")
        XCTAssertEqual(try sourceType("manga"), "comic")
        XCTAssertEqual(try sourceType("1"), "audio")
        XCTAssertEqual(try sourceType("tts"), "audio")
        XCTAssertEqual(try sourceType("4"), "video")
        XCTAssertEqual(try sourceType("0"), "text")
        XCTAssertEqual(try sourceType("text"), "text")
    }
}

private actor DelayedSourceTypeLookup {
    private var fetchContinuation: CheckedContinuation<String?, Never>?
    private var readyWaiter: CheckedContinuation<Void, Never>?

    func fetchDefaultSourceType(sourceID: String) async -> String? {
        await withCheckedContinuation { continuation in
            fetchContinuation = continuation
            readyWaiter?.resume()
            readyWaiter = nil
        }
    }

    func waitForPendingFetch() async {
        if fetchContinuation != nil { return }
        await withCheckedContinuation { continuation in
            readyWaiter = continuation
        }
    }

    func resumePendingFetch(returning value: String?) {
        let continuation = fetchContinuation
        fetchContinuation = nil
        continuation?.resume(returning: value)
    }
}
