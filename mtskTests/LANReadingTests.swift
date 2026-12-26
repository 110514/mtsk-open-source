import Foundation
import Testing
@testable import mtsk

@Suite("LAN reading protocol and text coordinates")
struct LANReadingTests {
    @Test func filteredDisplayOffsetMapsBackToNativeSourceOffset() throws {
        var rule = ReaderFilterRule()
        rule.pattern = "广告"
        rule.replacement = ""
        var config = ReaderFilterConfig()
        config.rules = [rule]
        let source = "前文广告正文😀后文"
        let filtered = ReaderContentFilter(config: config).forBook(nil).apply(to: source, mappingAnchors: [:])
        #expect(filtered.text == "前文正文😀后文")
        let content = LANReadingContent(projection: filtered, identity: "book|chapter")
        #expect(try content.nativeOffset(forDisplayOffset: 2) == 4)
        #expect(try content.displayOffset(forNativeOffset: 4) == 2)
        #expect(try content.nativeOffset(forDisplayOffset: filtered.text.utf16.count) == source.utf16.count)
    }

    @Test func rejectsSplitSurrogateAndOutOfBoundsOffsets() throws {
        let content = LANReadingContent(projection: .init(text: "甲😀乙", anchors: [:]), identity: "emoji")
        #expect(try content.nativeOffset(forDisplayOffset: 3) == 3)
        for invalid in [-1, 2, 5] {
            do {
                _ = try content.nativeOffset(forDisplayOffset: invalid)
                Issue.record("不应接受位置 \(invalid)")
            } catch is LANReadingError {}
        }
    }

    @Test func onlineCoordinatesAddressDisplayedTextDirectly() throws {
        let content = LANReadingContent(text: "过滤后的正文", identity: "online")
        #expect(try content.nativeOffset(forDisplayOffset: 3) == 3)
        #expect(try content.displayOffset(forNativeOffset: 3) == 3)
        #expect(content.revision != LANReadingContent(text: "过滤后的正文", identity: "另一本").revision)
    }

    @Test func permitRevocationIsSerializedWithCommit() throws {
        let permit = LANReadPermit()
        let committed = try permit.withActive { 42 }
        #expect(committed == 42)
        permit.revoke()
        do {
            _ = try permit.withActive { 0 }
            Issue.record("撤销后不应再允许提交")
        } catch is LANReadingError {}
    }

    @Test func networkBoundaryRejectsForeignHostsOriginsAndOversizeWrites() {
        let authority = "192.168.1.23:8080"
        let valid = ["host": authority, "origin": "http://" + authority, "content-type": "application/json; charset=utf-8", "content-length": "32"]
        #expect(LANHTTP.validate(method: "POST", path: "/api/v1/session", headers: valid, authority: authority) == nil)
        #expect(LANHTTP.validate(method: "GET", path: "/reader.js", headers: ["host": authority], authority: authority) == nil)
        #expect(LANHTTP.validate(method: "GET", path: "/api/v1/session", headers: ["host": authority], authority: authority)?.status == 404)
        var foreignHost = valid; foreignHost["host"] = "192.168.1.99:8080"
        #expect(LANHTTP.validate(method: "POST", path: "/api/v1/session", headers: foreignHost, authority: authority)?.status == 403)
        var foreignOrigin = valid; foreignOrigin["origin"] = "http://192.168.1.99:8080"
        #expect(LANHTTP.validate(method: "POST", path: "/api/v1/session", headers: foreignOrigin, authority: authority)?.status == 403)
        var form = valid; form["content-type"] = "application/x-www-form-urlencoded"
        #expect(LANHTTP.validate(method: "POST", path: "/api/v1/session", headers: form, authority: authority)?.status == 403)
        var large = valid; large["content-length"] = String(LANHTTP.maxBody + 1)
        #expect(LANHTTP.validate(method: "POST", path: "/api/v1/progress", headers: large, authority: authority)?.status == 413)
        var chunked = valid; chunked["transfer-encoding"] = "chunked"
        #expect(LANHTTP.validate(method: "POST", path: "/api/v1/progress", headers: chunked, authority: authority)?.status == 403)
    }

    @Test func embeddedReaderCarriesNoRemoteAssetsOrRawHTMLInjection() {
        let html = String(data: LANWebPage.html().body, encoding: .utf8) ?? ""
        #expect(html.contains("/reader.css") && html.contains("/reader.js"))
        #expect(!html.contains("http://") && !html.contains("https://"))
        #expect(!LANWebPage.page.text.contains("url(http"))
        #expect(LANWebPage.script.text.contains("textContent"))
        #expect(!LANWebPage.script.text.contains("innerHTML"))
        #expect(!LANWebPage.script.text.contains("eval("))
        #expect(LANWebPage.script.text.contains("side-rail") && LANWebPage.script.text.contains("settings-card"))
        #expect(LANWebPage.page.text.contains(".reader-paper") && LANWebPage.page.text.contains(".pref-row"))
    }

    /// 网页基于章节 3 打开后，手机在网页提交前保存了章节 5。
    /// 事务内重新读取当前版本必须拒绝网页的旧版本提交（服务层映射为 409），并完整保留手机进度；
    /// 无论网页拟生成的 updatedAt 比手机更晚（旧实现会覆盖）还是更早（旧实现按时间忽略写入）。
    @Test func onlineConditionalSaveConflictsWhenPhoneWritesAnotherChapterBeforeCommit() async throws {
        let database = Database(filename: "lan-progress-\(UUID().uuidString).sqlite")
        let progress = SQLiteProgressRepository(database: database)
        let bookID = "https://example.com/book/1"
        let seededAt = Date(timeIntervalSince1970: 1_000)
        try await progress.saveReplacingNewer(makeOnlineProgress(
            bookID: bookID, chapterIndex: 2, chapterURL: "https://example.com/ch3",
            chapterTitle: "第三章", textOffset: 120, updatedAt: seededAt
        ))
        let openedEntry = try await progress.fetch(bookID: bookID)
        let opened = try #require(openedEntry)
        let baseRevision = LANOnlineReading.revision(opened)

        try await progress.save(makeOnlineProgress(
            bookID: bookID, chapterIndex: 4, chapterURL: "https://example.com/ch5",
            chapterTitle: "第五章", textOffset: 640, updatedAt: seededAt.addingTimeInterval(60)
        ))
        let phoneEntry = try await progress.fetch(bookID: bookID)
        let phoneStored = try #require(phoneEntry)
        let phoneRevision = LANOnlineReading.revision(phoneStored)

        for proposedUpdatedAt in [seededAt.addingTimeInterval(120), seededAt.addingTimeInterval(30)] {
            let outcome = try await progress.save(
                bookID: bookID,
                ifRevisionMatches: baseRevision,
                revision: { LANOnlineReading.revision($0) },
                replacingWith: { current in
                    makeOnlineProgress(
                        bookID: current.bookID, chapterIndex: 2, chapterURL: "https://example.com/ch3",
                        chapterTitle: "第三章", textOffset: 200, updatedAt: proposedUpdatedAt, from: current
                    )
                }
            )
            #expect(outcome == .conflict)
            let storedEntry = try await progress.fetch(bookID: bookID)
            let stored = try #require(storedEntry)
            #expect(LANOnlineReading.revision(stored) == phoneRevision)
            #expect(stored.chapterURL == "https://example.com/ch5")
            #expect(stored.chapterTitle == "第五章")
            #expect(stored.locator?.chapterIndex == 4)
            #expect(stored.locator?.textOffset == 640)
        }

        // 网页层同样必须收到冲突错误（LANReadingService 会映射为 409），而不是成功版本。
        do {
            _ = try await LANOnlineReading.saveProgress(
                using: progress, bookID: bookID, sourceID: "src",
                chapterURL: "https://example.com/ch3", chapterTitle: "第三章",
                index: 2, nativeOffset: 200, chapterProgress: 0.5, expectedRevision: baseRevision
            )
            Issue.record("网页用旧版本提交应收到冲突")
        } catch let error as LANReadingError {
            #expect(error == .conflict)
        } catch {
            Issue.record("应抛出 LANReadingError.conflict，实际为 \(error)")
        }
        let storedAfterWeb = try await progress.fetch(bookID: bookID)
        #expect(storedAfterWeb == phoneStored)
    }

    @Test func onlineConditionalSaveReturnsStoredEntryAndRejectsReusedRevision() async throws {
        let database = Database(filename: "lan-progress-\(UUID().uuidString).sqlite")
        let progress = SQLiteProgressRepository(database: database)
        let bookID = "https://example.com/book/2"
        let seededAt = Date(timeIntervalSince1970: 2_000)
        try await progress.saveReplacingNewer(makeOnlineProgress(
            bookID: bookID, chapterIndex: 2, chapterURL: "https://example.com/ch3",
            chapterTitle: "第三章", textOffset: 120, updatedAt: seededAt
        ))
        let openedEntry = try await progress.fetch(bookID: bookID)
        let opened = try #require(openedEntry)
        let baseRevision = LANOnlineReading.revision(opened)
        let proposedUpdatedAt = seededAt.addingTimeInterval(1)

        let outcome = try await progress.save(
            bookID: bookID,
            ifRevisionMatches: baseRevision,
            revision: { LANOnlineReading.revision($0) },
            replacingWith: { current in
                makeOnlineProgress(
                    bookID: current.bookID, chapterIndex: 3, chapterURL: "https://example.com/ch4",
                    chapterTitle: "第四章", textOffset: 320, updatedAt: proposedUpdatedAt, from: current
                )
            }
        )
        guard case .saved(let saved) = outcome else {
            Issue.record("版本匹配时应成功保存")
            return
        }
        let storedEntry = try await progress.fetch(bookID: bookID)
        let stored = try #require(storedEntry)
        #expect(saved == stored)
        #expect(stored.chapterURL == "https://example.com/ch4")
        #expect(stored.chapterTitle == "第四章")
        #expect(stored.locator?.chapterIndex == 3)
        #expect(stored.locator?.textOffset == 320)
        #expect(LANOnlineReading.revision(saved) == LANOnlineReading.revision(stored))
        #expect(LANOnlineReading.revision(saved) != baseRevision)
        #expect(abs(saved.updatedAt.timeIntervalSince(proposedUpdatedAt)) < 0.0005)

        let reused = try await progress.save(
            bookID: bookID,
            ifRevisionMatches: baseRevision,
            revision: { LANOnlineReading.revision($0) },
            replacingWith: { current in
                makeOnlineProgress(
                    bookID: current.bookID, chapterIndex: 2, chapterURL: "https://example.com/ch3",
                    chapterTitle: "第三章", textOffset: 200,
                    updatedAt: proposedUpdatedAt.addingTimeInterval(10), from: current
                )
            }
        )
        #expect(reused == .conflict)
        let afterReused = try await progress.fetch(bookID: bookID)
        #expect(afterReused == stored)

        let missing = try await progress.save(
            bookID: "https://example.com/missing",
            ifRevisionMatches: baseRevision,
            revision: { LANOnlineReading.revision($0) },
            replacingWith: { $0 }
        )
        #expect(missing == .missing)
    }

    @MainActor
    @Test func lanReadingRequiresProEntitlementAndStopsOnDowngrade() async {
        #expect(PremiumFeature.lanReading.requiredEntitlement == .pro)
        #expect(PremiumFeature.marketedFeatures(for: .pro).contains(.lanReading))

        let client = LANEntitlementTestClient()
        let store = EntitlementStore(client: client, buildPolicy: .storeKit)
        await store.refreshEntitlements()
        let suite = "lan-pro-gate-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: PremiumAvailability.entryVisibleKey)
        let gate = PremiumGate(entitlements: store, defaults: defaults)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lan-pro-lib-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LocalBookLibrary(rootURL: root)
        let service = LANReadingService(library: library, makeOnlineReading: { nil }, premiumGate: gate)

        #expect(!gate.allows(.lanReading))
        #expect(!service.isEntitlementAllowed)
        service.start()
        #expect(!service.isSharing)
        #expect(service.errorMessage?.contains("Pro") == true)

        var stoppedCount = 0
        let skinStore = AppSkinStore(defaults: defaults)
        PremiumDowngradeActions.register(
            on: gate,
            skinStore: skinStore,
            onStopLANReading: { stoppedCount += 1 },
            defaults: defaults
        )
        gate.applyDowngradeIfNeeded()
        #expect(stoppedCount == 1)

        await client.setSnapshots([.init(productID: PremiumProduct.proLifetime.rawValue)])
        await store.refreshEntitlements()
        #expect(gate.allows(.lanReading))
        #expect(service.isEntitlementAllowed)
    }
}

private actor LANEntitlementTestClient: PremiumStoreClient {
    private var snapshots: [PremiumTransactionSnapshot] = []
    func setSnapshots(_ next: [PremiumTransactionSnapshot]) { snapshots = next }
    func currentEntitlements() async -> [PremiumTransactionSnapshot] { snapshots }
    func loadProducts(ids: [String]) async throws -> [PremiumProductInfo] { [] }
    func sync() async throws {}
    func purchase(productID: String) async throws -> PremiumPurchaseOutcome { .cancelled }
    nonisolated func transactionUpdates() -> AsyncStream<PremiumTransactionDelivery> { AsyncStream { $0.finish() } }
}

private func makeOnlineProgress(
    bookID: String,
    chapterIndex: Int,
    chapterURL: String,
    chapterTitle: String,
    textOffset: Int,
    updatedAt: Date,
    from base: ReadingProgressEntry? = nil
) -> ReadingProgressEntry {
    let locator = ReaderLocator(
        bookID: bookID,
        sourceID: "src",
        chapterID: chapterURL,
        chapterURL: chapterURL,
        chapterTitle: chapterTitle,
        chapterIndex: chapterIndex,
        paragraphIndex: 0,
        textOffset: textOffset,
        scrollOffset: 0,
        pageIndex: 0,
        totalPages: 1,
        progressPercent: 0.5,
        fontSize: 0,
        lineHeight: 0,
        screenSize: .zero,
        readingMode: .verticalScroll,
        updatedAt: updatedAt
    )
    return ReadingProgressEntry(
        bookID: bookID,
        bookTitle: base?.bookTitle ?? "在线测试书",
        author: base?.author ?? "作者",
        coverURL: base?.coverURL ?? "",
        coverLocalPath: base?.coverLocalPath ?? "",
        chapterURL: chapterURL,
        chapterTitle: chapterTitle,
        offset: 0,
        createdAt: base?.createdAt ?? updatedAt,
        updatedAt: updatedAt,
        locator: locator,
        isInBookshelf: true
    )
}
