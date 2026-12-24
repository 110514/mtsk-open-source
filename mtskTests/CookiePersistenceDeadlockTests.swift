import Foundation
import XCTest
@testable import mtsk

final class CookiePersistenceDeadlockTests: XCTestCase {
    private static let legacyCookieStoreKey = "mtsk.cookie.store"

    private final class GatedMemoryCredentialStore: SecureCredentialStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String: Data] = [:]
        private var saveEnteredSemaphore: DispatchSemaphore?
        private var saveReleaseSemaphore: DispatchSemaphore?
        private var gatedAccount: String?

        func armNextSaveGate(account: String) -> (entered: DispatchSemaphore, release: DispatchSemaphore) {
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            lock.withLock {
                gatedAccount = account
                saveEnteredSemaphore = entered
                saveReleaseSemaphore = release
            }
            return (entered, release)
        }

        func data(for account: String) -> Data? {
            lock.withLock { storage[account] }
        }

        @discardableResult
        func save(_ data: Data, for account: String, accessibility: SecureCredentialAccessibility) -> Bool {
            let gate: (entered: DispatchSemaphore, release: DispatchSemaphore)? = lock.withLock {
                guard gatedAccount == account,
                      let entered = saveEnteredSemaphore,
                      let release = saveReleaseSemaphore else {
                    return nil
                }
                gatedAccount = nil
                saveEnteredSemaphore = nil
                saveReleaseSemaphore = nil
                return (entered, release)
            }
            if let gate {
                gate.entered.signal()
                _ = gate.release.wait(timeout: .now() + .seconds(5))
            }
            lock.withLock { storage[account] = data }
            return true
        }

        @discardableResult
        func remove(account: String) -> Bool {
            lock.withLock { storage.removeValue(forKey: account) }
            return true
        }
    }

    private final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func increment() {
            lock.withLock { value += 1 }
        }

        func snapshot() -> Int {
            lock.withLock { value }
        }
    }

    @MainActor
    func testAsyncAndSyncCookiePersistenceDoesNotDeadlockMainThreadWithBookshelfObserver() throws {
        let suiteName = "cookie.deadlock.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let bookshelfStore = BookshelfRowCustomizationStore(defaults: defaults)
        withExtendedLifetime(bookshelfStore) {
            let secureStore = GatedMemoryCredentialStore()
            let manager = CookieManager(userDefaults: defaults, secureStore: secureStore)
            let url = URL(string: "https://example.com/")!
            let jar = manager.jar(forSourceKey: "https://example.com")

            // 模拟旧版迁移键仍存在时，后台 cookiePersistenceQueue 清理旧键并触发 UserDefaults.didChangeNotification。
            defaults.set(Data("legacy".utf8), forKey: Self.legacyCookieStoreKey)

            let cookieA = HTTPCookie(properties: [
                .name: "a",
                .value: "1",
                .domain: "example.com",
                .path: "/"
            ])!
            let gate = secureStore.armNextSaveGate(account: SensitiveCredentialAccount.cookiesV2.rawValue)

            jar.storeCookies([cookieA], for: url)
            XCTAssertEqual(gate.entered.wait(timeout: .now() + .seconds(2)), .success)

            // 放行后台持久化线程后立即在主线程执行同步 Cookie 事务。
            // 修复前：主线程等待 cookiePersistenceQueue.sync，后台队列在 _CFXNotificationPost 中
            // 同步等待 queue: .main 的观察者，必然形成 AB-BA 死锁。
            gate.release.signal()
            XCTAssertTrue(jar.setCookies([(urlString: url.absoluteString, cookieString: "b=2")]))

            let cookieHeader = jar.getCookie(for: url.absoluteString)
            XCTAssertTrue(cookieHeader.contains("a=1"))
            XCTAssertTrue(cookieHeader.contains("b=2"))
            XCTAssertNil(defaults.object(forKey: Self.legacyCookieStoreKey))
        }
    }

    func testCookiePersistenceDoesNotPostSpuriousUserDefaultsNotificationsWhenLegacyKeyAbsent() throws {
        let suiteName = "cookie.notifications.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let secureStore = GatedMemoryCredentialStore()
        let manager = CookieManager(userDefaults: defaults, secureStore: secureStore)
        let url = URL(string: "https://example.com/")!
        let jar = manager.jar(forSourceKey: "https://example.com")

        let counter = LockedCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { _ in
            counter.increment()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let cookie = HTTPCookie(properties: [
            .name: "session",
            .value: "abc",
            .domain: "example.com",
            .path: "/"
        ])!

        XCTAssertTrue(jar.setCookie(for: url.absoluteString, cookieString: "k=v"))
        jar.storeCookies([cookie], for: url)
        manager.flushPersistence()
        XCTAssertTrue(manager.putLoginHeader(for: "https://example.com", header: "{\"Authorization\":\"Bearer t\"}"))
        manager.clearAllCookies()
        XCTAssertEqual(counter.snapshot(), 0)

        // 存在旧键时，初始化迁移会将其清除；清理后的后续写入不再广播 UserDefaults.didChangeNotification。
        defaults.set(Data("[]".utf8), forKey: Self.legacyCookieStoreKey)
        let migratedManager = CookieManager(userDefaults: defaults, secureStore: secureStore)
        XCTAssertNil(defaults.object(forKey: Self.legacyCookieStoreKey))

        let countAfterMigration = counter.snapshot()
        XCTAssertTrue(migratedManager.jar(forSourceKey: "https://example.com").setCookie(for: url.absoluteString, cookieString: "m=1"))
        XCTAssertEqual(counter.snapshot(), countAfterMigration)
    }

    @MainActor
    func testBookshelfRowCustomizationStoreReloadsFromBackgroundUserDefaultsWrite() async throws {
        let suiteName = "bookshelf.background.reload.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = BookshelfRowCustomizationStore(defaults: defaults)
        var updated = store.library
        updated.current.lines = ShelfLayoutPreset.compact.lines
        let encoded = try XCTUnwrap(BookshelfRowCustomizationStore.encode(updated))
        defaults.set("stale-draft", forKey: BookshelfRowCustomizationStore.draftStorageKey)

        await Task.detached(priority: .utility) {
            defaults.set(encoded, forKey: BookshelfRowCustomizationStore.storageKey)
        }.value

        let deadline = Date().addingTimeInterval(2)
        while store.library.current.lines != ShelfLayoutPreset.compact.lines && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(store.library.current.lines, ShelfLayoutPreset.compact.lines)
        XCTAssertNil(defaults.object(forKey: BookshelfRowCustomizationStore.draftStorageKey))
    }
}
