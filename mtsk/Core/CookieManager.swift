//
//  CookieManager.swift
//  mtsk
//
//  Cookie management for legado book source JS extensions
//  Supports: cookie.getCookie(url), cookie.setCookie(url, cookie),
//           cookie.replaceCookie(url, cookie), cookie.removeCookie(url)
//

import Foundation

/// 网络 Cookie 的属主。书源只能读到自己分区里的 Cookie —— 有意偏离 Android
/// 按域名共享的 CookieStore：bookSourceUrl 是书源自己声明的，按「同源」共享
/// 的规则都能被伪造。`.unscoped` 存放来源未知的 Cookie。
enum CookieOwner: Hashable, Sendable {
    case source(String)
    case unscoped

    /// Same normalization as `CookieManager.normalizedSourceKey`; a blank
    /// key is unscoped.
    init(sourceKey: String?) {
        let key = sourceKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self = key.isEmpty ? .unscoped : .source(key)
    }

    /// Partition key: the trimmed source key, "" for unscoped.
    var partitionKey: String {
        switch self {
        case .source(let key):
            return key.trimmingCharacters(in: .whitespacesAndNewlines)
        case .unscoped:
            return ""
        }
    }
}

/// How far the owner-less v1 jar has been attributed to sources. Stages are
/// cumulative and persisted; a stage that is already reached never re-runs.
enum LegacyCookieJarAttributionStage: Int, Sendable {
    /// PR1: the v1 single jar was split per source.
    case legacyJar = 1
    /// PR2: call sites switched to the `owner:` APIs. Everything the owner-less
    /// APIs wrote into the unscoped partition since `.legacyJar` is attributed
    /// once more, so no source loses a login on the way over.
    case ownerRuntime = 2
}

/// Counts only — never cookie names or values.
struct LegacyCookieJarMigrationReport: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case migrated
        /// Already attributed earlier; nothing was touched.
        case alreadyMigrated
        /// Keychain rejected v2; memory was rolled back and the next launch retries.
        case persistFailed
    }

    var status: Status
    /// Cookies handed only to same-origin sources.
    var sameOriginCookies = 0
    /// Cookies handed to sources whose write ledger lists the cookie domain.
    var writeLedgerCookies = 0
    /// Cookies with no candidate owner, left in the unscoped partition.
    var unscopedCookies = 0
    /// Per-owner copies written (one cookie can go to several sources).
    var ownerCopies = 0
}

/// Keeps one serial persistence queue per credential store identity so async
/// cookie flushes stay isolated across parallel unit tests while multiple `CookieManager`
/// instances sharing the same Keychain service still serialize cleanly on reload.
private final class CookiePersistenceQueueRegistry: @unchecked Sendable {
    static let shared = CookiePersistenceQueueRegistry()

    private struct Entry {
        let queue: DispatchQueue
        var refCount: Int
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func retainQueue(forKey key: String) -> DispatchQueue {
        lock.lock()
        defer { lock.unlock() }
        if var existing = entries[key] {
            existing.refCount += 1
            entries[key] = existing
            return existing.queue
        }
        let queue = DispatchQueue(label: "com.mtsk.cookie.persistence.\(key)", qos: .utility)
        entries[key] = Entry(queue: queue, refCount: 1)
        return queue
    }

    func releaseQueue(forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        guard var existing = entries[key] else { return }
        existing.refCount -= 1
        if existing.refCount <= 0 {
            entries.removeValue(forKey: key)
        } else {
            entries[key] = existing
        }
    }
}

/// Manages persistent cookies for book source JS execution
/// Mirrors legado's cookie JS extension API
final class CookieManager: @unchecked Sendable {
    static let shared = CookieManager()
    static let cookieJarHeader = "CookieJar"

    // Strict acquisition order whenever multiple locks are needed:
    //   loginStateLock -> sourceVariablesLock -> cookieHostsLock -> syncCookieTransactionLock -> opaqueCookiesLock -> cookieStateLock
    // Never wait synchronously on `cookiePersistenceQueue` while holding `cookieStateLock`.
    private let loginStateLock = NSLock()
    private let sourceVariablesLock = NSLock()
    private let cookieHostsLock = NSLock()
    private let opaqueCookiesLock = NSLock()
    private let syncCookieTransactionLock = NSLock()
    private let cookieStateLock = NSLock()

    private let persistenceScopeKey: String
    private let cookiePersistenceQueue: DispatchQueue
    private var cookieRevision: UInt64 = 0
    private var persistedCookieRevision: UInt64 = 0
    private var isAsyncPersistWorkScheduled = false
    /// Only mutated/read on `cookiePersistenceQueue`; avoids 2 Keychain IPC reads
    /// (`SecItemCopyMatching`) per cookie write while preserving rollback fidelity.
    private var persistedLegacyData: Data?
    private var persistedPartitionData: Data?

    /// Merged view of every partition, i.e. the single jar the owner-less
    /// APIs have always used. They keep reading and writing it exactly as
    /// before PR1; per-owner copies live in `cookiePartitions`.
    private let cookieStorage: HTTPCookieStorage
    /// 按属主分区的 Cookie，key 为 `CookieOwner.partitionKey`（"" = unscoped）。
    /// 带 `owner:` 的 API 只读写自己的分区。
    private var cookiePartitions: [String: HTTPCookieStorage] = [:]
    /// 已完成的归属轮次（`LegacyCookieJarAttributionStage.rawValue`，0 = v1 单罐还没按书源
    /// 归属），见 `migrateLegacyCookieJar`。
    private var attributionStage = 0
    /// 属主 API 在迁移进行中等待的闸门，见 `beginPendingOwnerAttribution`。
    private let ownerAttributionGate: OwnerAttributionGate

    /// 新管理器的默认隔离模式：每个书源只读写自己的分区。PR2c 起为 true——所有调用点
    /// （传输层、WebView、登录、JS 桥）都已改走 `ScopedCookieJar`。关着时 jar 转发给无
    /// `owner:` 的旧接口，只留给测试对照旧行为用。
    static let isolatesByOwnerByDefault = true
    /// 为 true 时 `ScopedCookieJar` 只读写自己属主的分区；见 `isolatesByOwnerByDefault`。
    let isolatesByOwner: Bool
    private let secureStore: any SecureCredentialStoring
    // BaseSource stores the original string. Some aggregate sources store an
    // API key here and derive request headers themselves in source.header.
    private var loginHeaders: [String: String] = [:]
    private var loginInfo: [String: [String: String]] = [:]
    /// Source settings can contain account tokens; persist them in Keychain,
    /// alongside login state rather than in diagnostics or UserDefaults.
    private var sourceVariableValues: [String: String] = [:]
    /// Legado also uses bookSourceUrl as a logical cookie namespace for
    /// aggregate/local sources, e.g. "📖Lofter". Such keys are not URLs and
    /// cannot be represented by HTTPCookieStorage, so keep a separate secure
    /// jar while preserving the same JS cookie API.
    private var opaqueCookies: [String: String] = [:]
    /// Hosts each source has written cookies to through the JS `cookie.*`
    /// bridge, oldest first. JSRuntime only lets a source read cookies of its
    /// own origin or of hosts listed here, so the list must survive restarts:
    /// a source keyed by a non-URL name (e.g. "光遇聚合") that stores its login
    /// token on its API hosts would otherwise lose read access on every launch
    /// while the cookie itself is still stored.
    private var sourceCookieHosts: [String: [String]] = [:]
    private struct LoginHeaderCookieScope: Codable, Equatable {
        let value: String
        let hosts: [String]
    }
    private var loginHeaderCookieScopes: [String: [String: LoginHeaderCookieScope]] = [:]
    static let maxCookieHostsPerSource = 64
    private let userDefaults: UserDefaults

    init(
        userDefaults: UserDefaults = .standard,
        secureStore: (any SecureCredentialStoring)? = nil,
        cookieStorage: HTTPCookieStorage? = nil,
        ownerAttributionWaitLimit: TimeInterval = 5,
        isolatesByOwner: Bool = CookieManager.isolatesByOwnerByDefault
    ) {
        self.userDefaults = userDefaults
        self.isolatesByOwner = isolatesByOwner
        self.ownerAttributionGate = OwnerAttributionGate(waitLimit: ownerAttributionWaitLimit)
        if let secureStore {
            self.secureStore = secureStore
            self.persistenceScopeKey = "store.\(ObjectIdentifier(secureStore).hashValue)"
        } else if userDefaults === UserDefaults.standard {
            self.secureStore = KeychainCredentialStore.shared
            self.persistenceScopeKey = "keychain.shared"
        } else {
            self.secureStore = KeychainCredentialStore(
                service: "com.mtsk.credentials.test.\(ObjectIdentifier(userDefaults).hashValue)"
            )
            self.persistenceScopeKey = "keychain.test.\(ObjectIdentifier(userDefaults).hashValue)"
        }
        self.cookiePersistenceQueue = CookiePersistenceQueueRegistry.shared.retainQueue(forKey: persistenceScopeKey)
        self.cookieStorage = cookieStorage ?? URLSessionConfiguration.ephemeral.httpCookieStorage ?? .shared
        loadPersistedCookies()
        loadPersistedOpaqueCookies()
        loadPersistedLoginState()
        if let data = self.secureStore.data(for: SensitiveCredentialAccount.sourceVariables.rawValue),
           let values = try? JSONDecoder().decode([String: String].self, from: data) {
            sourceVariableValues = values
        }
        loadPersistedSourceCookieHosts()
        if let data = self.secureStore.data(for: SensitiveCredentialAccount.loginHeaderCookieScopes.rawValue),
           let scopes = try? JSONDecoder().decode([String: [String: LoginHeaderCookieScope]].self, from: data) {
            loginHeaderCookieScopes = scopes
        }
    }

    deinit {
        CookiePersistenceQueueRegistry.shared.releaseQueue(forKey: persistenceScopeKey)
    }

    /// Blocks until any coalesced background cookie persistence queued by HTTP responses
    /// or WebViews has finished writing to `secureStore`.
    func flushPersistence() {
        syncCookieTransactionLock.lock()
        defer { syncCookieTransactionLock.unlock() }
        cookiePersistenceQueue.sync {
            self.drainAsyncPersistence()
        }
    }

    // MARK: - Public API (called from JS runtime)
    //
    // Owner-less APIs, PR4 删除 — use the `owner:` overloads below. Reads see
    // the merged view of all partitions; writes land in the unscoped
    // partition and drop every other partition's copy of the same cookie
    // (the old single-slot jar); deletions apply to all partitions. Not
    // marked @available(deprecated) to keep the frozen JSRuntime warning-free.

    /// Get cookies for a given URL as a header string
    /// - Parameter urlString: the URL to get cookies for
    /// - Returns: cookies as "name=value; name2=value2" string
    func getCookie(for urlString: String) -> String {
        guard let url = URL(string: urlString), url.host != nil else {
            opaqueCookiesLock.lock()
            defer { opaqueCookiesLock.unlock() }
            return opaqueCookies[normalizedSourceKey(urlString)] ?? ""
        }

        cookieStateLock.lock()
        defer { cookieStateLock.unlock() }
        let cookies = retrieveCookies(for: url)
        return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    /// Set a cookie for a given URL
    /// - Parameters:
    ///   - urlString: the URL to set cookie for
    ///   - cookieString: cookie in "name=value" or "name=value; attributes..." format
    /// - Returns: true if successful
    @discardableResult
    func setCookie(for urlString: String, cookieString: String) -> Bool {
        guard let url = URL(string: urlString), url.host != nil else {
            return updateOpaqueCookie(
                for: normalizedSourceKey(urlString),
                cookieString: cookieString,
                replacing: false
            )
        }

        return performSyncCookieTransaction {
            self.setCookieLocked(for: urlString, cookieString: cookieString)
        }.persisted
    }

    /// 合并视图版的批量写入（隔离关闭时 `ScopedCookieJar` 走这里）：逐条与 `setCookie(for:cookieString:)` 相同，
    /// 只落盘一次，失败整批回滚。见 `setCookies(_:owner:)`。
    @discardableResult
    func setCookies(_ entries: [(urlString: String, cookieString: String)]) -> Bool {
        syncCookieTransactionLock.lock()
        defer { syncCookieTransactionLock.unlock() }

        var storedOpaque = false
        for entry in entries {
            guard URL(string: entry.urlString)?.host == nil else { continue }
            if updateOpaqueCookieWithLock(
                for: normalizedSourceKey(entry.urlString),
                cookieString: entry.cookieString,
                replacing: false
            ) {
                storedOpaque = true
            }
        }

        let networkEntries = entries.filter { URL(string: $0.urlString)?.host != nil }
        guard !networkEntries.isEmpty else { return storedOpaque }

        let outcome = performSyncCookieTransactionLocked {
            var stored = false
            for entry in networkEntries where self.setCookieLocked(for: entry.urlString, cookieString: entry.cookieString) {
                stored = true
            }
            return stored
        }
        return outcome.persisted || storedOpaque
    }

    /// Replace all cookies for a given URL
    /// - Parameters:
    ///   - urlString: the URL to replace cookies for
    ///   - cookieString: cookies in "name=value; name2=value2" format
    /// - Returns: true if successful
    @discardableResult
    func replaceCookie(for urlString: String, cookieString: String) -> Bool {
        guard let url = URL(string: urlString), url.host != nil else {
            return updateOpaqueCookie(
                for: normalizedSourceKey(urlString),
                cookieString: cookieString,
                replacing: true
            )
        }

        return performSyncCookieTransaction {
            var touched = Set<CookieIdentity>()
            for cookie in self.retrieveCookies(for: url) {
                self.cookieStorage.deleteCookie(cookie)
                touched.insert(CookieIdentity(cookie))
            }
            self.removePartitionCookiesLocked(for: url)

            for cookie in self.replacementCookies(from: cookieString, for: url) {
                self.cookieStorage.setCookie(cookie)
                touched.insert(CookieIdentity(cookie))
            }
            self.mirrorLegacyCookieWritesLocked(touched)
            return true
        }.persisted
    }

    /// Remove cookies for a given URL
    /// - Parameter urlString: the URL to remove cookies for
    /// - Returns: true if successful
    @discardableResult
    func removeCookie(for urlString: String) -> Bool {
        guard let url = URL(string: urlString), url.host != nil else {
            return removeOpaqueCookie(for: normalizedSourceKey(urlString))
        }

        return performSyncCookieTransaction {
            var touched = Set<CookieIdentity>()
            for cookie in self.retrieveCookies(for: url) {
                self.cookieStorage.deleteCookie(cookie)
                touched.insert(CookieIdentity(cookie))
            }
            self.removePartitionCookiesLocked(for: url)
            self.mirrorLegacyCookieWritesLocked(touched)
            return true
        }.persisted
    }

    /// Get all cookies for a URL as an array of dictionaries
    /// Used by some legado extensions that need full cookie objects
    func getCookies(for urlString: String) -> [[String: String]] {
        guard let url = URL(string: urlString), url.host != nil else {
            opaqueCookiesLock.lock()
            defer { opaqueCookiesLock.unlock() }
            return opaqueCookieDictionaries(for: normalizedSourceKey(urlString))
        }

        cookieStateLock.lock()
        defer { cookieStateLock.unlock() }
        return cookieDictionaries(retrieveCookies(for: url))
    }

    func httpCookies(for url: URL) -> [HTTPCookie] {
        guard url.host != nil else { return [] }
        cookieStateLock.lock()
        defer { cookieStateLock.unlock() }
        return retrieveCookies(for: url)
    }

    func storeCookies(_ receivedCookies: [HTTPCookie], for url: URL) {
        enqueueAsyncCookieMutation {
            self.storeCookiesLocked(receivedCookies)
        }
    }

    // MARK: - Owner-scoped API
    //
    // Each call reads or writes only `owner`'s partition, with the same
    // domain / path / Secure / expiry matching as the owner-less APIs.
    // Non-URL keys address the opaque jar, and only the owner's own key.
    // 不带 scheme 的主机名按 `resolveCookieAddress` 规范化，见 ScopedCookieJar.swift。
    // PR2 前提：调用点改用这些 API 之前，`.ownerRuntime` 轮次的归属必须跑完。
    // 迁移任务在开始前用 `beginPendingOwnerAttribution()` 登记，这些 API 会等它
    // （最多 `ownerAttributionWaitLimit`，超时后只读自己的分区），否则还没归属的旧
    // Cookie 仍在 unscoped 分区，书源会读不到自己的登录态。

    func getCookie(for urlString: String, owner: CookieOwner) -> String {
        ownerAttributionGate.waitUntilReady()

        switch Self.resolveCookieAddress(urlString, owner: owner) {
        case .network(let url):
            cookieStateLock.lock()
            defer { cookieStateLock.unlock() }
            let cookies = retrieveCookies(for: url, owner: owner)
            return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        case .opaque(let key):
            opaqueCookiesLock.lock()
            defer { opaqueCookiesLock.unlock() }
            return opaqueCookies[key] ?? ""
        case .rejected:
            return ""
        }
    }

    func getCookies(for urlString: String, owner: CookieOwner) -> [[String: String]] {
        ownerAttributionGate.waitUntilReady()

        switch Self.resolveCookieAddress(urlString, owner: owner) {
        case .network(let url):
            cookieStateLock.lock()
            defer { cookieStateLock.unlock() }
            return cookieDictionaries(retrieveCookies(for: url, owner: owner))
        case .opaque(let key):
            opaqueCookiesLock.lock()
            defer { opaqueCookiesLock.unlock() }
            return opaqueCookieDictionaries(for: key)
        case .rejected:
            return []
        }
    }

    @discardableResult
    func setCookie(for urlString: String, cookieString: String, owner: CookieOwner) -> Bool {
        ownerAttributionGate.waitUntilReady()

        let url: URL
        switch Self.resolveCookieAddress(urlString, owner: owner) {
        case .network(let resolved):
            url = resolved
        case .opaque(let key):
            return updateOpaqueCookie(for: key, cookieString: cookieString, replacing: false)
        case .rejected:
            return false
        }
        guard let host = url.host,
              let cookie = parseCookie(from: cookieString, for: url),
              cookieDomain(cookie.domain, accepts: host) else {
            return false
        }

        let key = owner.partitionKey
        return performSyncCookieTransaction {
            guard let partition = self.makeCookiePartitionLocked(key) else { return false }
            partition.setCookie(cookie)
            self.reconcileMergedViewLocked([CookieIdentity(cookie)], preferring: key)
            return true
        }.persisted
    }

    /// 一批 `name=value` 一次写入属主分区：逐条按 `setCookie(for:cookieString:owner:)` 的规则解析、校验，
    /// 但只合并一次视图、只落盘一次；落盘失败时整批回滚。返回是否至少写入了一条。
    /// WebView 抓完把 `document.cookie` 同步回来时一页常有几十条，原来逐条 `setCookie`，每条都把全部分区
    /// 排序、转 JSON、写钥匙串；SE 系统卡顿报告里主线程因此一次卡 2–4 秒（2026-10-31）。
    @discardableResult
    func setCookies(_ entries: [(urlString: String, cookieString: String)], owner: CookieOwner) -> Bool {
        ownerAttributionGate.waitUntilReady()

        var parsedCookies: [HTTPCookie] = []
        var opaqueEntries: [(key: String, cookieString: String)] = []
        for entry in entries {
            switch Self.resolveCookieAddress(entry.urlString, owner: owner) {
            case .network(let url):
                guard let host = url.host,
                      let cookie = parseCookie(from: entry.cookieString, for: url),
                      cookieDomain(cookie.domain, accepts: host) else { continue }
                parsedCookies.append(cookie)
            case .opaque(let opaqueKey):
                opaqueEntries.append((opaqueKey, entry.cookieString))
            case .rejected:
                continue
            }
        }

        syncCookieTransactionLock.lock()
        defer { syncCookieTransactionLock.unlock() }

        var storedOpaque = false
        for opaque in opaqueEntries where updateOpaqueCookieWithLock(
            for: opaque.key,
            cookieString: opaque.cookieString,
            replacing: false
        ) {
            storedOpaque = true
        }
        guard !parsedCookies.isEmpty else { return storedOpaque }

        let key = owner.partitionKey
        let outcome = performSyncCookieTransactionLocked {
            guard let partition = self.makeCookiePartitionLocked(key) else { return false }
            var touched = Set<CookieIdentity>()
            for cookie in parsedCookies {
                partition.setCookie(cookie)
                touched.insert(CookieIdentity(cookie))
            }
            guard !touched.isEmpty else { return false }
            self.reconcileMergedViewLocked(touched, preferring: key)
            return true
        }
        return outcome.persisted || storedOpaque
    }

    @discardableResult
    func replaceCookie(for urlString: String, cookieString: String, owner: CookieOwner) -> Bool {
        ownerAttributionGate.waitUntilReady()

        let url: URL
        switch Self.resolveCookieAddress(urlString, owner: owner) {
        case .network(let resolved):
            url = resolved
        case .opaque(let key):
            return updateOpaqueCookie(for: key, cookieString: cookieString, replacing: true)
        case .rejected:
            return false
        }

        let key = owner.partitionKey
        return performSyncCookieTransaction {
            guard let partition = self.makeCookiePartitionLocked(key) else { return false }
            var touched = Set<CookieIdentity>()
            for cookie in self.retrieveCookies(for: url, in: partition) {
                partition.deleteCookie(cookie)
                touched.insert(CookieIdentity(cookie))
            }
            for cookie in self.replacementCookies(from: cookieString, for: url) {
                partition.setCookie(cookie)
                touched.insert(CookieIdentity(cookie))
            }
            self.reconcileMergedViewLocked(touched, preferring: key)
            return true
        }.persisted
    }

    @discardableResult
    func removeCookie(for urlString: String, owner: CookieOwner) -> Bool {
        ownerAttributionGate.waitUntilReady()

        let url: URL
        switch Self.resolveCookieAddress(urlString, owner: owner) {
        case .network(let resolved):
            url = resolved
        case .opaque(let key):
            return removeOpaqueCookie(for: key)
        case .rejected:
            return false
        }

        let key = owner.partitionKey
        return performSyncCookieTransaction {
            var touched = Set<CookieIdentity>()
            if let partition = self.cookiePartitions[key] {
                for cookie in self.retrieveCookies(for: url, in: partition) {
                    partition.deleteCookie(cookie)
                    touched.insert(CookieIdentity(cookie))
                }
            }
            self.reconcileMergedViewLocked(touched, preferring: key)
            return true
        }.persisted
    }

    func httpCookies(for url: URL, owner: CookieOwner) -> [HTTPCookie] {
        ownerAttributionGate.waitUntilReady()
        guard url.host != nil else { return [] }

        cookieStateLock.lock()
        defer { cookieStateLock.unlock() }
        return retrieveCookies(for: url, owner: owner)
    }

    func storeCookies(_ receivedCookies: [HTTPCookie], for url: URL, owner: CookieOwner) {
        ownerAttributionGate.waitUntilReady()
        guard !receivedCookies.isEmpty else { return }

        enqueueAsyncCookieMutation {
            self.storeCookiesLocked(receivedCookies, owner: owner)
        }
    }

    func applyCookies(to request: inout URLRequest, for url: URL, owner: CookieOwner) {
        ownerAttributionGate.waitUntilReady()
        guard url.host != nil else { return }

        cookieStateLock.lock()
        defer { cookieStateLock.unlock() }
        applyCookieHeader(retrieveCookies(for: url, owner: owner), to: &request)
    }

    func extractAndStoreCookies(from response: URLResponse, for url: URL, owner: CookieOwner) {
        guard let httpResponse = response as? HTTPURLResponse else { return }
        ownerAttributionGate.waitUntilReady()
        let receivedCookies = responseCookies(httpResponse, for: url)
        guard !receivedCookies.isEmpty else { return }

        enqueueAsyncCookieMutation {
            self.storeCookiesLocked(receivedCookies, owner: owner)
        }
    }

    /// Drops `owner`'s whole partition, plus a source's own opaque jar.
    /// Other owners' copies of the same cookies stay.
    @discardableResult
    func removeAllCookies(owner: CookieOwner) -> Bool {
        ownerAttributionGate.waitUntilReady()
        syncCookieTransactionLock.lock()
        defer { syncCookieTransactionLock.unlock() }

        let key = owner.partitionKey
        let outcome = performSyncCookieTransactionLocked {
            let removed = Set((self.cookiePartitions.removeValue(forKey: key)?.cookies ?? []).map(CookieIdentity.init))
            self.reconcileMergedViewLocked(removed, preferring: nil)
            return true
        }
        guard outcome.persisted else { return false }

        guard !key.isEmpty else { return true }
        opaqueCookiesLock.lock()
        guard opaqueCookies[key] != nil else {
            opaqueCookiesLock.unlock()
            return true
        }
        var updatedOpaque = opaqueCookies
        updatedOpaque.removeValue(forKey: key)
        guard persistOpaqueCookies(updatedOpaque) else {
            opaqueCookiesLock.unlock()
            if let rollback = outcome.rollbackSnapshot {
                rollbackCommittedCookieTransactionLocked(rollback)
            }
            return false
        }
        opaqueCookies = updatedOpaque
        opaqueCookiesLock.unlock()
        return true
    }

    // MARK: - Legacy cookie jar migration

    /// 首轮（`.legacyJar`）已完成。语义同 PR1：新装机、或 v1 单罐已归属过的为 true。
    var hasMigratedLegacyCookieJar: Bool {
        cookieStateLock.lock()
        defer { cookieStateLock.unlock() }
        return attributionStage >= LegacyCookieJarAttributionStage.legacyJar.rawValue
    }

    /// `.ownerRuntime` 轮次已完成：旧接口在 PR1 之后写进 unscoped 的 Cookie 也已归属，
    /// 调用点可以放心改用属主 API。新装机在迁移任务跑完这一轮之前为 false。
    var hasAttributedForOwnerRuntime: Bool {
        cookieStateLock.lock()
        defer { cookieStateLock.unlock() }
        return attributionStage >= LegacyCookieJarAttributionStage.ownerRuntime.rawValue
    }

    /// 迁移任务开始前同步登记，结束后（成功或失败）必须 `finish()`。登记期间，属主
    /// API 会等待（超时后放行并只读自己的分区）；旧接口永远不等。
    func beginPendingOwnerAttribution() -> OwnerAttributionPending {
        ownerAttributionGate.begin()
    }

    /// Attribution of the owner-less jar (everything still in the unscoped
    /// partition) to the installed sources in `sourceKeys`, once per `stage`:
    /// a stage that is already reached returns `.alreadyMigrated` and touches
    /// nothing. `.legacyJar` is PR1's split of the v1 jar; `.ownerRuntime`
    /// repeats it for what the owner-less APIs wrote afterwards, right before
    /// call sites switch to the `owner:` APIs.
    ///
    /// Candidates are the URL sources whose host the cookie is sent to (same
    /// origin) plus the sources whose write ledger lists such a host: a
    /// host-only cookie matches only its exact host, a domain cookie
    /// (".example.com") also matches subdomains. Same-origin candidates, when
    /// there are any, are the only owners, so a source that wrote to someone
    /// else's site to gain read access ("先写后读") cannot inherit that site's
    /// login. Each owner gets its own copy; cookies with no candidate stay
    /// unscoped. The merged view, and so every owner-less API, is unchanged.
    /// v1 is left in place as a rollback backup but is never read again once
    /// v2 exists.
    @discardableResult
    func migrateLegacyCookieJar(
        sourceKeys: [String],
        stage: LegacyCookieJarAttributionStage = .legacyJar
    ) -> LegacyCookieJarMigrationReport {
        let hostsSnapshot: [String: [String]] = {
            cookieHostsLock.lock()
            defer { cookieHostsLock.unlock() }
            return sourceCookieHosts
        }()

        let installedKeys = Set(sourceKeys.map(normalizedSourceKey).filter { !$0.isEmpty }).sorted()
        let originHosts: [(key: String, host: String)] = installedKeys.compactMap { key in
            guard let host = URL(string: key)?.host.map(canonicalCookieDomain), !host.isEmpty else { return nil }
            return (key, host)
        }

        var report = LegacyCookieJarMigrationReport(status: .migrated)
        let outcome = performSyncCookieTransaction(writeLegacyJar: false) {
            guard self.attributionStage < stage.rawValue else { return false }

            let now = Date()
            if let unscoped = self.cookiePartitions[Self.unscopedPartitionKey] {
                for cookie in unscoped.cookies ?? [] {
                    if let expiry = cookie.expiresDate, expiry <= now { continue }
                    var owners = originHosts
                        .filter { self.storedCookie(cookie, isSentTo: $0.host) }
                        .map(\.key)
                    if !owners.isEmpty {
                        report.sameOriginCookies += 1
                    } else {
                        owners = installedKeys.filter { key in
                            hostsSnapshot[key]?.contains { self.storedCookie(cookie, isSentTo: $0) } == true
                        }
                        guard !owners.isEmpty else {
                            report.unscopedCookies += 1
                            continue
                        }
                        report.writeLedgerCookies += 1
                    }
                    let identity = CookieIdentity(cookie)
                    var attributed = false
                    for owner in owners {
                        guard let partition = self.makeCookiePartitionLocked(owner) else { continue }
                        attributed = true
                        // A copy the owner already wrote itself is newer; keep it.
                        guard !(partition.cookies ?? []).contains(where: { CookieIdentity($0) == identity }) else { continue }
                        partition.setCookie(cookie)
                        report.ownerCopies += 1
                    }
                    if attributed {
                        unscoped.deleteCookie(cookie)
                    }
                }
            }
            self.attributionStage = stage.rawValue
            return true
        }
        if !outcome.changed {
            return LegacyCookieJarMigrationReport(status: .alreadyMigrated)
        }
        return outcome.persisted ? report : LegacyCookieJarMigrationReport(status: .persistFailed)
    }

    func getLoginHeaderMap(for sourceKey: String) -> [String: String] {
        let key = normalizedSourceKey(sourceKey)
        guard !key.isEmpty else { return [:] }

        loginStateLock.lock()
        defer { loginStateLock.unlock() }
        return loginHeaderMap(from: loginHeaders[key] ?? "")
    }

    func getLoginHeader(for sourceKey: String) -> String {
        let key = normalizedSourceKey(sourceKey)
        guard !key.isEmpty else { return "" }
        loginStateLock.lock()
        defer { loginStateLock.unlock() }
        return loginHeaders[key] ?? ""
    }

    @discardableResult
    func putLoginHeader(for sourceKey: String, header: String) -> Bool {
        let key = normalizedSourceKey(sourceKey)
        guard !key.isEmpty else { return false }
        let map = loginHeaderMap(from: header)

        loginStateLock.lock()
        defer { loginStateLock.unlock() }

        var updatedHeaders = loginHeaders
        if header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updatedHeaders.removeValue(forKey: key)
        } else {
            updatedHeaders[key] = header
        }
        var derivedRollbackSnapshot: CookieTransactionRollbackSnapshot?
        if !map.isEmpty,
           let cookie = map.first(where: { $0.key.caseInsensitiveCompare("Cookie") == .orderedSame })?.value,
           !cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let outcome = performSyncCookieTransaction {
                self.isolatesByOwner
                    ? self.setCookieLocked(for: key, cookieString: cookie, owner: .source(key))
                    : self.setCookieLocked(for: key, cookieString: cookie)
            }
            if outcome.changed {
                guard outcome.persisted else { return false }
                derivedRollbackSnapshot = outcome.rollbackSnapshot
            }
        }

        guard persistLoginState(
            updatedHeaders,
            account: .loginHeaders,
            legacyKey: Self.loginHeadersStorageKey
        ) else {
            if let derivedRollbackSnapshot {
                rollbackCommittedCookieTransaction(derivedRollbackSnapshot)
            }
            return false
        }
        loginHeaders = updatedHeaders
        let retainedScopes = loginHeaderCookieScopes[key]?.filter { name, scope in
            map.contains { $0.key.lowercased() == name && $0.value == scope.value }
        } ?? [:]
        let nextScopes = retainedScopes.isEmpty ? nil : retainedScopes
        if loginHeaderCookieScopes[key] != nextScopes {
            loginHeaderCookieScopes[key] = nextScopes
            persistLoginHeaderCookieScopes()
        }
        return true
    }

    @discardableResult
    func removeLoginHeader(for sourceKey: String) -> Bool {
        let key = normalizedSourceKey(sourceKey)
        guard !key.isEmpty else { return false }

        loginStateLock.lock()
        defer { loginStateLock.unlock() }
        var updatedHeaders = loginHeaders
        updatedHeaders.removeValue(forKey: key)
        guard persistLoginState(
            updatedHeaders,
            account: .loginHeaders,
            legacyKey: Self.loginHeadersStorageKey
        ) else {
            return false
        }
        loginHeaders = updatedHeaders
        if loginHeaderCookieScopes.removeValue(forKey: key) != nil {
            persistLoginHeaderCookieScopes()
        }
        return true
    }

    func getLoginInfoMap(for sourceKey: String) -> [String: String] {
        let key = normalizedSourceKey(sourceKey)
        guard !key.isEmpty else { return [:] }

        loginStateLock.lock()
        defer { loginStateLock.unlock() }
        return loginInfo[key] ?? [:]
    }

    func getSourceVariable(for sourceKey: String) -> String? {
        let key = normalizedSourceKey(sourceKey)
        guard !key.isEmpty else { return nil }
        sourceVariablesLock.lock()
        defer { sourceVariablesLock.unlock() }
        return sourceVariableValues[key]
    }

    @discardableResult
    func putSourceVariable(for sourceKey: String, value: String?) -> Bool {
        let key = normalizedSourceKey(sourceKey)
        guard !key.isEmpty else { return false }
        sourceVariablesLock.lock()
        defer { sourceVariablesLock.unlock() }
        if sourceVariableValues[key] == value {
            return true
        }
        var updated = sourceVariableValues
        updated[key] = value
        guard let data = try? JSONEncoder().encode(updated),
              secureStore.save(data, for: SensitiveCredentialAccount.sourceVariables.rawValue,
                               accessibility: .afterFirstUnlockThisDeviceOnly) else { return false }
        sourceVariableValues = updated
        return true
    }

    func getLoginInfo(for sourceKey: String) -> String {
        let map = getLoginInfoMap(for: sourceKey)
        guard !map.isEmpty,
              let json = JSONSafeValue.string(from: map, options: [.sortedKeys]) else {
            return ""
        }
        return json
    }

    @discardableResult
    func putLoginInfo(for sourceKey: String, info: String) -> Bool {
        let key = normalizedSourceKey(sourceKey)
        guard !key.isEmpty else { return false }
        let map = parseHeaderMap(info)

        loginStateLock.lock()
        defer { loginStateLock.unlock() }
        var updatedInfo = loginInfo
        if map.isEmpty {
            updatedInfo.removeValue(forKey: key)
        } else {
            updatedInfo[key] = map
        }
        guard persistLoginState(
            updatedInfo,
            account: .loginInfo,
            legacyKey: Self.loginInfoStorageKey
        ) else {
            return false
        }
        loginInfo = updatedInfo
        return true
    }

    @discardableResult
    func removeLoginInfo(for sourceKey: String) -> Bool {
        let key = normalizedSourceKey(sourceKey)
        guard !key.isEmpty else { return false }

        loginStateLock.lock()
        defer { loginStateLock.unlock() }
        var updatedInfo = loginInfo
        updatedInfo.removeValue(forKey: key)
        guard persistLoginState(
            updatedInfo,
            account: .loginInfo,
            legacyKey: Self.loginInfoStorageKey
        ) else {
            return false
        }
        loginInfo = updatedInfo
        return true
    }

    // MARK: - Source cookie hosts

    /// Records that `sourceKey` wrote (set/replace/remove) cookies for `host`.
    /// The in-memory entry is kept even if persisting fails, so the current
    /// session still reads back what the source just wrote.
    @discardableResult
    func recordCookieHost(_ host: String, writtenBy sourceKey: String) -> Bool {
        let key = normalizedSourceKey(sourceKey)
        let normalizedHost = canonicalCookieDomain(host)
        guard !key.isEmpty, !normalizedHost.isEmpty else { return false }

        cookieHostsLock.lock()
        defer { cookieHostsLock.unlock() }
        var hosts = sourceCookieHosts[key] ?? []
        guard !hosts.contains(normalizedHost) else { return true }
        hosts.append(normalizedHost)
        if hosts.count > Self.maxCookieHostsPerSource {
            hosts.removeFirst(hosts.count - Self.maxCookieHostsPerSource)
        }
        sourceCookieHosts[key] = hosts
        return persistSourceCookieHosts(sourceCookieHosts)
    }

    func cookieHosts(writtenBy sourceKey: String) -> [String] {
        let key = normalizedSourceKey(sourceKey)
        guard !key.isEmpty else { return [] }

        cookieHostsLock.lock()
        defer { cookieHostsLock.unlock() }
        return sourceCookieHosts[key] ?? []
    }

    /// Infer the domain of login headers extracted from a site cookie. Keep
    /// the binding in Keychain even after that cookie expires or is removed,
    /// so a later restart cannot widen the token's destination scope.
    func loginHeaderCookieHosts(for sourceKey: String, headerName: String, value: String) -> [String]? {
        let key = normalizedSourceKey(sourceKey)
        let name = headerName.lowercased()
        guard !key.isEmpty, !value.isEmpty, name != "cookie" else { return nil }
        // Attribution needs the manager lock, so never hold any lock while waiting.
        if isolatesByOwner { ownerAttributionGate.waitUntilReady() }

        loginStateLock.lock()
        defer { loginStateLock.unlock() }
        if let scope = loginHeaderCookieScopes[key]?[name], scope.value == value {
            return scope.hosts
        }
        let token = value.lowercased().hasPrefix("bearer ") ? String(value.dropFirst(7)) : value
        let ownedHosts: Set<String> = {
            cookieHostsLock.lock()
            defer { cookieHostsLock.unlock() }
            return Set(sourceCookieHosts[key] ?? [])
        }()

        cookieStateLock.lock()
        // Isolated: only this source's own cookies can bind its token to a host;
        // another source holding the same value proves nothing about this one.
        let candidates = isolatesByOwner ? (cookiePartitions[key]?.cookies ?? []) : (cookieStorage.cookies ?? [])
        let sourceHost = URL(string: key)?.host?.lowercased()
        let hosts = Set(candidates.compactMap { cookie -> String? in
            let host = canonicalCookieDomain(cookie.domain)
            guard cookie.value == token,
                  ownedHosts.contains(host) || sourceHost == host else { return nil }
            return host
        }).sorted()
        let pendingUnscopedMatch: Bool
        if hosts.isEmpty,
           isolatesByOwner,
           attributionStage < LegacyCookieJarAttributionStage.ownerRuntime.rawValue {
            pendingUnscopedMatch = (cookiePartitions[Self.unscopedPartitionKey]?.cookies ?? []).contains { cookie in
                let host = canonicalCookieDomain(cookie.domain)
                return cookie.value == token && (ownedHosts.contains(host) || sourceHost == host)
            }
        } else {
            pendingUnscopedMatch = false
        }
        cookieStateLock.unlock()

        guard !hosts.isEmpty else {
            if pendingUnscopedMatch {
                // A matching legacy cookie is still awaiting ownership. It
                // cannot authorize a host, but must not become an unrestricted
                // header after timeout/failure. Unrelated raw API keys stay usable.
                return []
            }
            return nil
        }
        loginHeaderCookieScopes[key, default: [:]][name] = LoginHeaderCookieScope(value: value, hosts: hosts)
        persistLoginHeaderCookieScopes()
        return hosts
    }

    private func persistLoginHeaderCookieScopes() {
        if loginHeaderCookieScopes.isEmpty {
            _ = secureStore.remove(account: SensitiveCredentialAccount.loginHeaderCookieScopes.rawValue)
        } else if let data = try? JSONEncoder().encode(loginHeaderCookieScopes) {
            _ = secureStore.save(data, for: SensitiveCredentialAccount.loginHeaderCookieScopes.rawValue,
                                 accessibility: .afterFirstUnlockThisDeviceOnly)
        }
    }

    func sourceHasWrittenCookies(to host: String, sourceKey: String) -> Bool {
        cookieHosts(writtenBy: sourceKey).contains(canonicalCookieDomain(host))
    }

    @discardableResult
    func removeCookieHosts(writtenBy sourceKey: String) -> Bool {
        let key = normalizedSourceKey(sourceKey)
        guard !key.isEmpty else { return false }

        cookieHostsLock.lock()
        defer { cookieHostsLock.unlock() }
        guard sourceCookieHosts[key] != nil else { return true }
        var updated = sourceCookieHosts
        updated.removeValue(forKey: key)
        guard persistSourceCookieHosts(updated) else { return false }
        sourceCookieHosts = updated
        return true
    }

    // MARK: - Private Helpers

    private func retrieveCookies(for url: URL) -> [HTTPCookie] {
        retrieveCookies(for: url, in: cookieStorage)
    }

    private func retrieveCookies(for url: URL, owner: CookieOwner) -> [HTTPCookie] {
        guard let partition = cookiePartitions[owner.partitionKey] else { return [] }
        return retrieveCookies(for: url, in: partition)
    }

    private func retrieveCookies(for url: URL, in storage: HTTPCookieStorage) -> [HTTPCookie] {
        (storage.cookies(for: url) ?? []).filter { cookie in
            guard let expiry = cookie.expiresDate else { return true }
            return expiry > Date()
        }
    }

    private func cookieDictionaries(_ cookies: [HTTPCookie]) -> [[String: String]] {
        cookies.map { cookie -> [String: String] in
            var dict: [String: String] = [
                "name": cookie.name,
                "value": cookie.value
            ]
            if let expiresDate = cookie.expiresDate {
                dict["expires"] = String(Int(expiresDate.timeIntervalSince1970 * 1000))
            }
            dict["domain"] = cookie.domain
            dict["path"] = cookie.path
            dict["httpOnly"] = cookie.isHTTPOnly ? "true" : "false"
            dict["secure"] = cookie.isSecure ? "true" : "false"
            return dict
        }
    }

    private func opaqueCookieDictionaries(for key: String) -> [[String: String]] {
        cookieMap(from: opaqueCookies[key] ?? "").map { key, value in
            ["name": key, "value": value]
        }
    }

    /// The host-only `name=value` cookies `replaceCookie` stores for `url`.
    private func replacementCookies(from cookieString: String, for url: URL) -> [HTTPCookie] {
        let cookieStrings = cookieString.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        return cookieStrings.compactMap { cookieStr in
            guard !cookieStr.isEmpty else { return nil }
            let pair = cookieStr.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, let host = url.host else { return nil }
            return HTTPCookie(properties: [
                .name: String(pair[0]).trimmingCharacters(in: .whitespacesAndNewlines),
                .value: String(pair[1]).trimmingCharacters(in: .whitespacesAndNewlines),
                .domain: canonicalCookieDomain(host),
                .path: "/"
            ])
        }
    }

    private func applyCookieHeader(_ cookies: [HTTPCookie], to request: inout URLRequest) {
        guard !cookies.isEmpty else { return }

        let cookieHeader = HTTPCookie.requestHeaderFields(with: cookies)
        if let cookieValue = cookieHeader["Cookie"] {
            let merged = mergeCookieHeaders(
                storedCookieHeader: cookieValue,
                explicitCookieHeader: request.value(forHTTPHeaderField: "Cookie")
            )
            request.setValue(merged, forHTTPHeaderField: "Cookie")
        }
    }

    private func responseCookies(_ httpResponse: HTTPURLResponse, for url: URL) -> [HTTPCookie] {
        let headerFields = httpResponse.allHeaderFields.reduce(into: [String: String]()) { result, pair in
            if let key = pair.key as? String, let value = pair.value as? String {
                result[key] = value
            }
        }
        return HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: url)
    }

    private func parseCookie(from string: String, for url: URL) -> HTTPCookie? {
        let trimmed = string.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        if let cookie = HTTPCookie.cookies(
            withResponseHeaderFields: ["Set-Cookie": trimmed],
            for: url
        ).first {
            return cookie
        }

        // Split into name=value and optional attributes
        let parts = trimmed.components(separatedBy: ";")
        guard let firstPart = parts.first else { return nil }

        let nameValue = firstPart.components(separatedBy: "=")
        guard nameValue.count >= 2 else { return nil }

        let name = nameValue[0].trimmingCharacters(in: .whitespaces)
        let value = nameValue[1...].joined(separator: "=").trimmingCharacters(in: .whitespaces)

        guard !name.isEmpty else { return nil }

        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: canonicalCookieDomain(url.host ?? ""),
            .path: "/"
        ]

        // Parse attributes
        for i in 1..<parts.count {
            let attr = parts[i].trimmingCharacters(in: .whitespaces)
            let attrParts = attr.components(separatedBy: "=")
            let attrName = attrParts[0].lowercased().trimmingCharacters(in: .whitespaces)
            let attrValue = attrParts.count > 1 ? attrParts[1].trimmingCharacters(in: .whitespaces) : ""

            switch attrName {
            case "path":
                properties[.path] = attrValue
            case "domain":
                if !attrValue.isEmpty {
                    properties[.domain] = ".\(canonicalCookieDomain(attrValue))"
                }
            case "expires":
                if let milliseconds = Double(attrValue) {
                    let expiresDate = Date(timeIntervalSince1970: milliseconds / 1000)
                    properties[.expires] = expiresDate
                }
            case "max-age":
                if let seconds = Double(attrValue) {
                    let expiresDate = Date().addingTimeInterval(seconds)
                    properties[.expires] = expiresDate
                }
            case "secure":
                properties[.secure] = attrValue.lowercased() == "true" || attrValue.isEmpty
            case "httponly":
                break // HTTPCookie doesn't expose an HTTPOnly property key
            default:
                break
            }
        }

        // Set default path if not specified
        if properties[.path] == nil {
            properties[.path] = "/"
        }

        return HTTPCookie(properties: properties)
    }

    private func setCookieLocked(for urlString: String, cookieString: String) -> Bool {
        guard let url = URL(string: urlString),
              let host = url.host,
              let cookie = parseCookie(from: cookieString, for: url) else {
            return false
        }

        guard cookieDomain(cookie.domain, accepts: host) else { return false }
        cookieStorage.setCookie(cookie)
        mirrorLegacyCookieWritesLocked([CookieIdentity(cookie)])
        return true
    }

    /// The owner-scoped counterpart of `setCookieLocked(for:cookieString:)`,
    /// for cookies derived inside CookieManager (a login header's `Cookie`).
    private func setCookieLocked(for urlString: String, cookieString: String, owner: CookieOwner) -> Bool {
        guard case .network(let url) = Self.resolveCookieAddress(urlString, owner: owner),
              let host = url.host,
              let cookie = parseCookie(from: cookieString, for: url),
              cookieDomain(cookie.domain, accepts: host),
              let partition = makeCookiePartitionLocked(owner.partitionKey) else {
            return false
        }
        partition.setCookie(cookie)
        reconcileMergedViewLocked([CookieIdentity(cookie)], preferring: owner.partitionKey)
        return true
    }

    private func storeCookiesLocked(_ receivedCookies: [HTTPCookie]) -> Bool {
        guard !receivedCookies.isEmpty else { return false }
        let beforeMerged = cookiesByIdentity(cookieStorage.cookies ?? [])
        let beforeUnscoped = cookiesByIdentity(cookiePartitions[Self.unscopedPartitionKey]?.cookies ?? [])
        let now = Date()
        var touchedIDs = Set<CookieIdentity>()

        for receivedCookie in receivedCookies {
            let id = CookieIdentity(receivedCookie)
            let isExpired = receivedCookie.expiresDate.map { $0 <= now } ?? false
            if isExpired {
                let hasAnyCopy = beforeMerged[id] != nil || cookiePartitions.values.contains { partition in
                    (partition.cookies ?? []).contains { CookieIdentity($0) == id }
                }
                if hasAnyCopy {
                    cookieStorage.setCookie(receivedCookie)
                    touchedIDs.insert(id)
                }
            } else {
                let hasOtherOwnerCopy = cookiePartitions.contains { key, storage in
                    key != Self.unscopedPartitionKey && (storage.cookies ?? []).contains { CookieIdentity($0) == id }
                }
                if let existing = beforeMerged[id],
                   sameCookieContent(existing, receivedCookie),
                   let unscopedExisting = beforeUnscoped[id],
                   sameCookieContent(unscopedExisting, receivedCookie),
                   !hasOtherOwnerCopy {
                    continue
                }
                cookieStorage.setCookie(receivedCookie)
                touchedIDs.insert(id)
            }
        }
        guard !touchedIDs.isEmpty else { return false }
        mirrorLegacyCookieWritesLocked(touchedIDs)
        return true
    }

    private func storeCookiesLocked(_ receivedCookies: [HTTPCookie], owner: CookieOwner) -> Bool {
        guard !receivedCookies.isEmpty else { return false }
        let key = owner.partitionKey
        let existedBefore = cookiePartitions[key] != nil
        guard let partition = makeCookiePartitionLocked(key) else { return false }
        let beforePartition = cookiesByIdentity(partition.cookies ?? [])
        let beforeMerged = cookiesByIdentity(cookieStorage.cookies ?? [])
        let now = Date()
        var changedIDs = Set<CookieIdentity>()
        var changed = false

        for receivedCookie in receivedCookies {
            let id = CookieIdentity(receivedCookie)
            let isExpired = receivedCookie.expiresDate.map { $0 <= now } ?? false
            if isExpired {
                if beforePartition[id] != nil {
                    changed = true
                    changedIDs.insert(id)
                }
                partition.setCookie(receivedCookie)
            } else {
                if let existing = beforePartition[id],
                   sameCookieContent(existing, receivedCookie),
                   let shown = beforeMerged[id],
                   sameCookieContent(shown, receivedCookie) {
                    continue
                }
                partition.setCookie(receivedCookie)
                changed = true
                changedIDs.insert(id)
            }
        }
        if !existedBefore, (partition.cookies ?? []).isEmpty {
            cookiePartitions.removeValue(forKey: key)
        }
        guard changed else { return false }
        reconcileMergedViewLocked(changedIDs, preferring: key)
        return true
    }

    // MARK: - Partitions

    private static let unscopedPartitionKey = CookieOwner.unscoped.partitionKey

    /// HTTPCookieStorage's own replacement key; domain compares case-insensitively.
    private struct CookieIdentity: Hashable {
        let name: String
        let domain: String
        let path: String

        init(_ cookie: HTTPCookie) {
            name = cookie.name
            domain = cookie.domain.lowercased()
            path = cookie.path
        }
    }

    /// Every ephemeral configuration carries its own in-memory jar, so each
    /// partition is isolated from the others and from `HTTPCookieStorage.shared`.
    static func makeCookiePartitionStorage() -> HTTPCookieStorage? {
        guard let storage = URLSessionConfiguration.ephemeral.httpCookieStorage else { return nil }
        storage.cookieAcceptPolicy = .always
        return storage
    }

    private func makeCookiePartitionLocked(_ key: String) -> HTTPCookieStorage? {
        if let partition = cookiePartitions[key] { return partition }
        guard let partition = Self.makeCookiePartitionStorage() else { return nil }
        cookiePartitions[key] = partition
        return partition
    }

    private func cookiesByIdentity(_ cookies: [HTTPCookie]) -> [CookieIdentity: HTTPCookie] {
        Dictionary(cookies.map { (CookieIdentity($0), $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func sameCookieContent(_ lhs: HTTPCookie, _ rhs: HTTPCookie) -> Bool {
        lhs.value == rhs.value
            && lhs.expiresDate == rhs.expiresDate
            && lhs.isSecure == rhs.isSecure
            && lhs.isHTTPOnly == rhs.isHTTPOnly
    }

    /// Owner-less deletions reach every partition.
    private func removePartitionCookiesLocked(for url: URL) {
        for partition in cookiePartitions.values {
            for cookie in retrieveCookies(for: url, in: partition) {
                partition.deleteCookie(cookie)
            }
        }
    }

    /// Owner-less writes keep the old single-slot jar semantics: whatever the
    /// merged view now holds for each touched cookie becomes the unscoped
    /// copy, and every owner's copy of that cookie is dropped.
    private func mirrorLegacyCookieWritesLocked(_ identities: Set<CookieIdentity>) {
        guard !identities.isEmpty else { return }
        let merged = cookiesByIdentity(cookieStorage.cookies ?? [])
        for partition in cookiePartitions.values {
            for cookie in partition.cookies ?? [] where identities.contains(CookieIdentity(cookie)) {
                partition.deleteCookie(cookie)
            }
        }
        let resulting = identities.compactMap { merged[$0] }
        guard !resulting.isEmpty, let unscoped = makeCookiePartitionLocked(Self.unscopedPartitionKey) else { return }
        for cookie in resulting {
            unscoped.setCookie(cookie)
        }
    }

    /// Keeps the merged view equal to the union of the partitions after an
    /// owner-scoped write. The writer's copy wins, as the latest write did in
    /// the single jar. Otherwise the copy already shown stays while some
    /// partition still holds it; failing that unscoped, then owners in key
    /// order; with no copy left the cookie leaves the merged view.
    private func reconcileMergedViewLocked(_ identities: Set<CookieIdentity>, preferring key: String?) {
        guard !identities.isEmpty else { return }
        let merged = cookiesByIdentity(cookieStorage.cookies ?? [])
        let preferred = key.flatMap { cookiePartitions[$0] }.map { cookiesByIdentity($0.cookies ?? []) } ?? [:]
        let partitions = cookiePartitions.keys.sorted().compactMap { cookiePartitions[$0] }
            .map { cookiesByIdentity($0.cookies ?? []) }

        for identity in identities {
            if let cookie = preferred[identity] {
                cookieStorage.setCookie(cookie)
                continue
            }
            let copies = partitions.compactMap { $0[identity] }
            let shown = merged[identity]
            if let shown, copies.contains(where: { sameCookieContent($0, shown) }) {
                continue
            }
            if let copy = copies.first {
                if let shown { cookieStorage.deleteCookie(shown) }
                cookieStorage.setCookie(copy)
            } else if let shown {
                cookieStorage.deleteCookie(shown)
            }
        }
    }

    // MARK: - Cookie transactions

    private struct CookieMemoryState {
        let mergedCookies: [HTTPCookie]
        let partitions: [String: [HTTPCookie]]
        let attributionStage: Int
    }

    private struct CookieTransactionRollbackSnapshot {
        let memory: CookieMemoryState
        /// v1 merged jar.
        let persistedData: Data?
        /// v2 partitions.
        let persistedPartitionData: Data?
    }

    private struct CookieTransactionOutcome<Result> {
        let changed: Bool
        let persisted: Bool
        let result: Result
        let rollbackSnapshot: CookieTransactionRollbackSnapshot?
    }

    private struct CookiePersistPayload {
        let attributionStage: Int
        /// Shadowed partition records first, shown records last.
        let orderedPartitionRecords: [(owner: String, cookie: HTTPCookie)]
        let mergedCookies: [HTTPCookie]
    }

    private func enqueueAsyncCookieMutation(_ mutate: () -> Bool) {
        var shouldDispatch = false
        cookieStateLock.lock()
        if mutate() {
            cookieRevision &+= 1
            if !isAsyncPersistWorkScheduled {
                isAsyncPersistWorkScheduled = true
                shouldDispatch = true
            }
        }
        cookieStateLock.unlock()

        if shouldDispatch {
            cookiePersistenceQueue.async {
                self.drainAsyncPersistence()
            }
        }
    }

    private func drainAsyncPersistence() {
        dispatchPrecondition(condition: .onQueue(cookiePersistenceQueue))
        var lastAttemptedRevision: UInt64 = 0
        while let batch = nextAsyncPersistBatch(afterAttemptedRevision: lastAttemptedRevision) {
            lastAttemptedRevision = batch.revision
            let outcome = persistCookiePayload(
                batch.payload,
                writeLegacyJar: true,
                allowByteDeduplication: true
            )
            if outcome.persisted {
                cookieStateLock.lock()
                if batch.revision > persistedCookieRevision {
                    persistedCookieRevision = batch.revision
                }
                cookieStateLock.unlock()
            }
        }
    }

    private func nextAsyncPersistBatch(
        afterAttemptedRevision lastAttemptedRevision: UInt64
    ) -> (revision: UInt64, payload: CookiePersistPayload)? {
        cookieStateLock.lock()
        defer { cookieStateLock.unlock() }
        guard cookieRevision > lastAttemptedRevision,
              cookieRevision > persistedCookieRevision else {
            isAsyncPersistWorkScheduled = false
            return nil
        }
        return (cookieRevision, buildCookiePersistPayloadLocked())
    }

    private func performSyncCookieTransaction(
        writeLegacyJar: Bool = true,
        mutate: () -> Bool
    ) -> CookieTransactionOutcome<Void> {
        syncCookieTransactionLock.lock()
        defer { syncCookieTransactionLock.unlock() }
        return performSyncCookieTransactionLocked(writeLegacyJar: writeLegacyJar, mutate: mutate)
    }

    private func performSyncCookieTransactionLocked(
        writeLegacyJar: Bool = true,
        mutate: () -> Bool
    ) -> CookieTransactionOutcome<Void> {
        cookiePersistenceQueue.sync {
            self.drainAsyncPersistence()
        }

        cookieStateLock.lock()
        let memoryBefore = captureCookieStateLocked()
        guard mutate() else {
            cookieStateLock.unlock()
            return CookieTransactionOutcome(changed: false, persisted: false, result: (), rollbackSnapshot: nil)
        }
        cookieRevision &+= 1
        let targetRevision = cookieRevision
        let payload = buildCookiePersistPayloadLocked()
        cookieStateLock.unlock()

        let outcome = cookiePersistenceQueue.sync {
            self.persistCookiePayload(
                payload,
                writeLegacyJar: writeLegacyJar,
                allowByteDeduplication: false
            )
        }
        guard outcome.persisted else {
            // persistCookiePayload restores v2 when v1 fails. If even that failed,
            // v2 (what the next launch loads) holds the mutation: keep memory in step with it.
            if secureStore.data(for: SensitiveCredentialAccount.cookiesV2.rawValue) == outcome.previousPartitionData {
                cookieStateLock.lock()
                restoreCookieStateLocked(memoryBefore)
                cookieStateLock.unlock()
            }
            return CookieTransactionOutcome(changed: true, persisted: false, result: (), rollbackSnapshot: nil)
        }

        cookieStateLock.lock()
        if targetRevision > persistedCookieRevision {
            persistedCookieRevision = targetRevision
        }
        cookieStateLock.unlock()

        let rollback = CookieTransactionRollbackSnapshot(
            memory: memoryBefore,
            persistedData: outcome.previousLegacyData,
            persistedPartitionData: outcome.previousPartitionData
        )
        return CookieTransactionOutcome(changed: true, persisted: true, result: (), rollbackSnapshot: rollback)
    }

    private func captureCookieStateLocked() -> CookieMemoryState {
        CookieMemoryState(
            mergedCookies: cookieStorage.cookies ?? [],
            partitions: cookiePartitions.mapValues { $0.cookies ?? [] },
            attributionStage: attributionStage
        )
    }

    private func buildCookiePersistPayloadLocked() -> CookiePersistPayload {
        let now = Date()
        let merged = cookiesByIdentity(cookieStorage.cookies ?? [])
        var shadowedEntries: [(owner: String, cookie: HTTPCookie)] = []
        var shownEntries: [(owner: String, cookie: HTTPCookie)] = []
        for key in cookiePartitions.keys.sorted() {
            guard let partition = cookiePartitions[key] else { continue }
            for cookie in partition.cookies ?? [] {
                if let expiry = cookie.expiresDate, expiry <= now {
                    partition.deleteCookie(cookie)
                    continue
                }
                if let shown = merged[CookieIdentity(cookie)], sameCookieContent(shown, cookie) {
                    shownEntries.append((key, cookie))
                } else {
                    shadowedEntries.append((key, cookie))
                }
            }
            if partition.cookies?.isEmpty ?? true {
                cookiePartitions.removeValue(forKey: key)
            }
        }
        return CookiePersistPayload(
            attributionStage: attributionStage,
            orderedPartitionRecords: shadowedEntries + shownEntries,
            mergedCookies: cookieStorage.cookies ?? []
        )
    }

    private func rollbackCommittedCookieTransaction(_ snapshot: CookieTransactionRollbackSnapshot) {
        syncCookieTransactionLock.lock()
        defer { syncCookieTransactionLock.unlock() }
        rollbackCommittedCookieTransactionLocked(snapshot)
    }

    /// Undoes a cookie mutation that already reached the Keychain. v1, v2 and
    /// memory must end up describing the same state: when either account
    /// cannot be put back, the one that was is rolled forward again and the
    /// committed state stays. Otherwise a restored v2 (what the next launch
    /// loads) would resurrect cookies this session already shows as gone.
    private func rollbackCommittedCookieTransactionLocked(_ snapshot: CookieTransactionRollbackSnapshot) {
        cookiePersistenceQueue.sync {
            let committedPartitionData = self.persistedPartitionData
                ?? self.secureStore.data(for: SensitiveCredentialAccount.cookiesV2.rawValue)
            let committedLegacyData = self.persistedLegacyData
                ?? self.secureStore.data(for: SensitiveCredentialAccount.cookies.rawValue)

            let didRestorePartitions = self.restorePersistedCookieData(snapshot.persistedPartitionData, account: .cookiesV2)
            let didRestoreLegacyJar = self.restorePersistedCookieData(snapshot.persistedData, account: .cookies)
            if didRestorePartitions && didRestoreLegacyJar {
                self.persistedPartitionData = snapshot.persistedPartitionData
                self.persistedLegacyData = snapshot.persistedData
                self.cookieStateLock.lock()
                self.restoreCookieStateLocked(snapshot.memory)
                self.cookieStateLock.unlock()
                return
            }

            if didRestorePartitions,
               !self.restorePersistedCookieData(committedPartitionData, account: .cookiesV2) {
                // v2 is stuck at the snapshot and wins on the next launch; follow it.
                self.persistedPartitionData = snapshot.persistedPartitionData
                self.cookieStateLock.lock()
                self.restoreCookieStateLocked(snapshot.memory)
                self.cookieStateLock.unlock()
                return
            }
            if didRestorePartitions {
                self.persistedPartitionData = committedPartitionData
            }
            if didRestoreLegacyJar {
                _ = self.restorePersistedCookieData(committedLegacyData, account: .cookies)
                self.persistedLegacyData = committedLegacyData
            }
        }
    }

    private func restorePersistedCookieData(_ data: Data?, account: SensitiveCredentialAccount) -> Bool {
        if let data {
            return secureStore.save(data, for: account.rawValue, accessibility: .afterFirstUnlockThisDeviceOnly)
        }
        return secureStore.remove(account: account.rawValue)
    }

    private func restoreCookieStateLocked(_ state: CookieMemoryState) {
        restoreCookieSnapshotLocked(state.mergedCookies, in: cookieStorage)
        var partitions: [String: HTTPCookieStorage] = [:]
        for (key, cookies) in state.partitions {
            guard let partition = cookiePartitions[key] ?? Self.makeCookiePartitionStorage() else { continue }
            restoreCookieSnapshotLocked(cookies, in: partition)
            partitions[key] = partition
        }
        cookiePartitions = partitions
        attributionStage = state.attributionStage
    }

    private func restoreCookieSnapshotLocked(_ snapshot: [HTTPCookie], in storage: HTTPCookieStorage) {
        for cookie in storage.cookies ?? [] {
            storage.deleteCookie(cookie)
        }
        for cookie in snapshot {
            storage.setCookie(cookie)
        }
    }

    /// HTTPCookieStorage's send rule: a host-only cookie (domain without a
    /// leading dot) goes to its exact host only, a domain cookie also to subdomains.
    private func storedCookie(_ cookie: HTTPCookie, isSentTo host: String) -> Bool {
        guard cookie.domain.hasPrefix(".") else {
            return canonicalCookieDomain(host) == canonicalCookieDomain(cookie.domain)
        }
        return cookieDomain(cookie.domain, accepts: host)
    }

    private func cookieDomain(_ cookieDomain: String, accepts host: String) -> Bool {
        let domain = canonicalCookieDomain(cookieDomain)
        let normalizedHost = canonicalCookieDomain(host)
        return normalizedHost == domain || normalizedHost.hasSuffix(".\(domain)")
    }

    private func canonicalCookieDomain(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
    }

    private func normalizedSourceKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func updateOpaqueCookie(
        for key: String,
        cookieString: String,
        replacing: Bool
    ) -> Bool {
        syncCookieTransactionLock.lock()
        defer { syncCookieTransactionLock.unlock() }
        return updateOpaqueCookieWithLock(for: key, cookieString: cookieString, replacing: replacing)
    }

    private func updateOpaqueCookieWithLock(
        for key: String,
        cookieString: String,
        replacing: Bool
    ) -> Bool {
        guard !key.isEmpty else { return false }
        let incoming = cookieMap(from: cookieString)
        guard !incoming.isEmpty else { return false }

        opaqueCookiesLock.lock()
        defer { opaqueCookiesLock.unlock() }
        var updated = opaqueCookies
        if replacing {
            var merged = cookieMap(from: updated[key] ?? "")
            incoming.forEach { merged[$0.key] = $0.value }
            updated[key] = cookieHeader(from: merged)
        } else {
            updated[key] = cookieHeader(from: incoming)
        }
        guard persistOpaqueCookies(updated) else { return false }
        opaqueCookies = updated
        return true
    }

    private func removeOpaqueCookie(for key: String) -> Bool {
        guard !key.isEmpty else { return false }
        syncCookieTransactionLock.lock()
        defer { syncCookieTransactionLock.unlock() }
        opaqueCookiesLock.lock()
        defer { opaqueCookiesLock.unlock() }
        guard opaqueCookies[key] != nil else { return false }
        var updated = opaqueCookies
        updated.removeValue(forKey: key)
        guard persistOpaqueCookies(updated) else { return false }
        opaqueCookies = updated
        return true
    }

    private func parseHeaderMap(_ raw: String) -> [String: String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [:] }
        if let data = trimmed.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return object.reduce(into: [String: String]()) { partial, entry in
                let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
                let value = String(describing: entry.value).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, !value.isEmpty else { return }
                partial[key] = value
            }
        }

        return trimmed.components(separatedBy: .newlines).reduce(into: [String: String]()) { partial, line in
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let separator = text.firstIndex(of: ":") ?? text.firstIndex(of: "=")
            guard let separator else { return }
            let key = text[..<separator].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = text[text.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !value.isEmpty else { return }
            partial[String(key)] = String(value)
        }
    }

    private func mergeCookieHeaders(storedCookieHeader: String, explicitCookieHeader: String?) -> String {
        var values = cookieMap(from: storedCookieHeader)
        for (key, value) in cookieMap(from: explicitCookieHeader ?? "") {
            values[key] = value
        }
        return values.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    private func cookieMap(from raw: String) -> [String: String] {
        raw.split(separator: ";").reduce(into: [String: String]()) { partial, part in
            let text = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let separator = text.firstIndex(of: "=") else { return }
            let key = text[..<separator].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = text[text.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { return }
            partial[String(key)] = String(value)
        }
    }

    private func cookieHeader(from values: [String: String]) -> String {
        values
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
    }

    // MARK: - Persistence

    /// 仅在旧版 UserDefaults 迁移键确实存在时才删除。
    /// `UserDefaults.removeObject(forKey:)` 即使键不存在也会广播 `UserDefaults.didChangeNotification`，
    /// 在 `cookiePersistenceQueue` 上频繁触发会唤醒主线程观察者，并带来跨队列互等风险。
    private func removeLegacyUserDefaultsValueIfPresent(forKey key: String) {
        guard userDefaults.object(forKey: key) != nil else { return }
        userDefaults.removeObject(forKey: key)
    }

    private static let storageKey = "mtsk.cookie.store"
    private static let opaqueCookiesStorageKey = "mtsk.opaque.cookie.store"
    private static let loginHeadersStorageKey = "mtsk.login.headers"
    private static let loginInfoStorageKey = "mtsk.login.info"

    private static let partitionRecordOwnerKey = "owner"
    private static let partitionRecordCookieKey = "cookie"
    private static let partitionPayloadRecordsKey = "records"
    /// Kept as `attributionStage >= 1` for builds that only know the boolean.
    private static let partitionPayloadAttributedKey = "legacyJarAttributed"
    private static let partitionPayloadStageKey = "attributionStage"

    /// Writes v2 first, then the v1 merged jar when requested. When v1 fails, v2
    /// is restored to `persistedPartitionData` so both accounts describe the same state.
    /// Always runs on `cookiePersistenceQueue` (without holding `cookieStateLock`).
    private func persistCookiePayload(
        _ payload: CookiePersistPayload,
        writeLegacyJar: Bool,
        allowByteDeduplication: Bool
    ) -> (persisted: Bool, previousLegacyData: Data?, previousPartitionData: Data?) {
        dispatchPrecondition(condition: .onQueue(cookiePersistenceQueue))

        let previousPartitionData = persistedPartitionData
        let previousLegacyData = persistedLegacyData

        let v2Payload: [String: Any] = [
            Self.partitionPayloadAttributedKey: payload.attributionStage >= LegacyCookieJarAttributionStage.legacyJar.rawValue,
            Self.partitionPayloadStageKey: payload.attributionStage,
            Self.partitionPayloadRecordsKey: payload.orderedPartitionRecords.map { entry in
                [
                    Self.partitionRecordOwnerKey: entry.owner,
                    Self.partitionRecordCookieKey: persistedCookieDictionary(for: entry.cookie)
                ]
            }
        ]
        guard let v2Data = JSONSafeValue.data(from: v2Payload) else {
            return (false, previousLegacyData, previousPartitionData)
        }

        let v1Data: Data?
        if writeLegacyJar && !payload.mergedCookies.isEmpty {
            let v1Dicts = payload.mergedCookies.map { persistedCookieDictionary(for: $0) }
            guard let encoded = JSONSafeValue.data(from: v1Dicts) else {
                return (false, previousLegacyData, previousPartitionData)
            }
            v1Data = encoded
        } else {
            v1Data = nil
        }

        if allowByteDeduplication,
           v2Data == previousPartitionData,
           (!writeLegacyJar || v1Data == previousLegacyData) {
            return (true, previousLegacyData, previousPartitionData)
        }

        guard secureStore.save(
            v2Data,
            for: SensitiveCredentialAccount.cookiesV2.rawValue,
            accessibility: .afterFirstUnlockThisDeviceOnly
        ) else {
            return (false, previousLegacyData, previousPartitionData)
        }

        if writeLegacyJar {
            let didWriteLegacy: Bool
            if let v1Data {
                didWriteLegacy = secureStore.save(
                    v1Data,
                    for: SensitiveCredentialAccount.cookies.rawValue,
                    accessibility: .afterFirstUnlockThisDeviceOnly
                )
            } else {
                didWriteLegacy = secureStore.remove(account: SensitiveCredentialAccount.cookies.rawValue)
            }
            guard didWriteLegacy else {
                if restorePersistedCookieData(previousPartitionData, account: .cookiesV2) {
                    persistedPartitionData = previousPartitionData
                } else {
                    persistedPartitionData = v2Data
                }
                return (false, previousLegacyData, previousPartitionData)
            }
            removeLegacyUserDefaultsValueIfPresent(forKey: Self.storageKey)
            persistedLegacyData = v1Data
        }

        persistedPartitionData = v2Data
        return (true, previousLegacyData, previousPartitionData)
    }

    private func loadPersistedCookies() {
        cookiePersistenceQueue.sync {
            cookieStateLock.lock()
            defer { cookieStateLock.unlock() }
            loadPersistedCookiesOnQueueAndLocked()
        }
    }

    private func loadPersistedCookiesOnQueueAndLocked() {
        dispatchPrecondition(condition: .onQueue(cookiePersistenceQueue))

        let existingV2Data = secureStore.data(for: SensitiveCredentialAccount.cookiesV2.rawValue)
        let existingV1Data = secureStore.data(for: SensitiveCredentialAccount.cookies.rawValue)
        persistedPartitionData = existingV2Data
        persistedLegacyData = existingV1Data

        // v2 is authoritative once it exists; v1 is then only a rollback backup.
        if let data = existingV2Data,
           let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let records = payload[Self.partitionPayloadRecordsKey] as? [[String: Any]] {
            // PR1 payloads only carry the boolean, which means stage 1.
            let legacyAttributed = payload[Self.partitionPayloadAttributedKey] as? Bool ?? false
            attributionStage = payload[Self.partitionPayloadStageKey] as? Int
                ?? (legacyAttributed ? LegacyCookieJarAttributionStage.legacyJar.rawValue : 0)
            for record in records {
                guard let dict = record[Self.partitionRecordCookieKey] as? [String: Any],
                      let cookie = HTTPCookie(properties: restoredCookieProperties(from: dict)) else {
                    continue
                }
                let key = normalizedSourceKey(record[Self.partitionRecordOwnerKey] as? String ?? "")
                makeCookiePartitionLocked(key)?.setCookie(cookie)
                cookieStorage.setCookie(cookie)
            }
            removeLegacyUserDefaultsValueIfPresent(forKey: Self.storageKey)
            return
        }

        let legacyData = userDefaults.data(forKey: Self.storageKey)
        let decodedSecureCookies = existingV1Data.flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]]
        }
        let decodedLegacyCookies = legacyData.flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]]
        }
        guard let cookieData = decodedSecureCookies ?? decodedLegacyCookies else {
            // Nothing from before v2, so nothing to attribute for `.legacyJar`.
            // `.ownerRuntime` still runs once, because the owner-less APIs may
            // write unscoped cookies before the call sites switch.
            attributionStage = LegacyCookieJarAttributionStage.legacyJar.rawValue
            return
        }

        for dict in cookieData {
            if let cookie = HTTPCookie(properties: restoredCookieProperties(from: dict)) {
                cookieStorage.setCookie(cookie)
            }
        }
        // Owner unknown until migrateLegacyCookieJar runs.
        if let unscoped = makeCookiePartitionLocked(Self.unscopedPartitionKey) {
            for cookie in cookieStorage.cookies ?? [] {
                unscoped.setCookie(cookie)
            }
        }
        if decodedSecureCookies != nil {
            removeLegacyUserDefaultsValueIfPresent(forKey: Self.storageKey)
        } else {
            let payload = buildCookiePersistPayloadLocked()
            _ = persistCookiePayload(
                payload,
                writeLegacyJar: true,
                allowByteDeduplication: false
            )
        }
    }

    private func persistOpaqueCookies(_ state: [String: String]) -> Bool {
        let didPersist: Bool
        if state.isEmpty {
            didPersist = secureStore.remove(account: SensitiveCredentialAccount.opaqueCookies.rawValue)
        } else if let data = JSONSafeValue.data(from: state) {
            didPersist = secureStore.save(
                data,
                for: SensitiveCredentialAccount.opaqueCookies.rawValue,
                accessibility: .afterFirstUnlockThisDeviceOnly
            )
        } else {
            return false
        }
        if didPersist {
            removeLegacyUserDefaultsValueIfPresent(forKey: Self.opaqueCookiesStorageKey)
        }
        return didPersist
    }

    private func loadPersistedOpaqueCookies() {
        opaqueCookiesLock.lock()
        defer { opaqueCookiesLock.unlock() }

        if let data = secureStore.data(for: SensitiveCredentialAccount.opaqueCookies.rawValue),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            opaqueCookies = object
            removeLegacyUserDefaultsValueIfPresent(forKey: Self.opaqueCookiesStorageKey)
            return
        }

        guard let data = userDefaults.data(forKey: Self.opaqueCookiesStorageKey),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return
        }
        opaqueCookies = object
        _ = persistOpaqueCookies(object)
    }

    private func persistSourceCookieHosts(_ state: [String: [String]]) -> Bool {
        if state.isEmpty {
            return secureStore.remove(account: SensitiveCredentialAccount.sourceCookieHosts.rawValue)
        }
        guard let data = JSONSafeValue.data(from: state) else { return false }
        return secureStore.save(
            data,
            for: SensitiveCredentialAccount.sourceCookieHosts.rawValue,
            accessibility: .afterFirstUnlockThisDeviceOnly
        )
    }

    private func loadPersistedSourceCookieHosts() {
        cookieHostsLock.lock()
        defer { cookieHostsLock.unlock() }

        guard let data = secureStore.data(for: SensitiveCredentialAccount.sourceCookieHosts.rawValue),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: [String]] else {
            return
        }
        sourceCookieHosts = object
    }

    private func persistedCookieDictionary(for cookie: HTTPCookie) -> [String: Any] {
        var dictionary = cookie.properties?.reduce(into: [String: Any]()) { partial, entry in
            partial[entry.key.rawValue] = jsonSafeCookiePropertyValue(entry.value)
        } ?? [:]

        dictionary[HTTPCookiePropertyKey.name.rawValue] = cookie.name
        dictionary[HTTPCookiePropertyKey.value.rawValue] = cookie.value
        dictionary[HTTPCookiePropertyKey.domain.rawValue] = cookie.domain
        dictionary[HTTPCookiePropertyKey.path.rawValue] = cookie.path
        if let expiresDate = cookie.expiresDate {
            dictionary[HTTPCookiePropertyKey.expires.rawValue] = expiresDate.timeIntervalSince1970
        }
        if cookie.isSecure {
            dictionary[HTTPCookiePropertyKey.secure.rawValue] = true
        }
        if cookie.isHTTPOnly {
            dictionary["HttpOnly"] = true
        }
        return dictionary
    }

    private func jsonSafeCookiePropertyValue(_ value: Any) -> Any {
        switch value {
        case let date as Date:
            return date.timeIntervalSince1970
        case let string as String:
            return string
        case let number as NSNumber:
            return number
        case let bool as Bool:
            return bool
        case is NSNull:
            return NSNull()
        default:
            return String(describing: value)
        }
    }

    private func restoredCookieProperties(from dictionary: [String: Any]) -> [HTTPCookiePropertyKey: Any] {
        dictionary.reduce(into: [HTTPCookiePropertyKey: Any]()) { partial, entry in
            let key = HTTPCookiePropertyKey(entry.key)
            if key == .expires {
                if let date = restoredCookieExpiry(from: entry.value) {
                    partial[key] = date
                }
                return
            }
            partial[key] = entry.value
        }
    }

    private func restoredCookieExpiry(from value: Any) -> Date? {
        switch value {
        case let date as Date:
            return date
        case let number as NSNumber:
            return Date(timeIntervalSince1970: number.doubleValue)
        case let text as String:
            if let timestamp = Double(text) {
                return Date(timeIntervalSince1970: timestamp)
            }
            return nil
        default:
            return nil
        }
    }

    private func persistLoginState<Value>(
        _ state: [String: Value],
        account: SensitiveCredentialAccount,
        legacyKey: String
    ) -> Bool {
        let didPersist: Bool
        if state.isEmpty {
            didPersist = secureStore.remove(account: account.rawValue)
        } else if let data = JSONSafeValue.data(from: state) {
            didPersist = secureStore.save(
                data,
                for: account.rawValue,
                accessibility: .afterFirstUnlockThisDeviceOnly
            )
        } else {
            return false
        }
        if didPersist {
            removeLegacyUserDefaultsValueIfPresent(forKey: legacyKey)
        }
        return didPersist
    }

    private func loadPersistedLoginState() {
        loginStateLock.lock()
        defer { loginStateLock.unlock() }

        loginHeaders = loadPersistedLoginHeaders()
        loginInfo = loadPersistedLoginState(
            account: .loginInfo,
            legacyKey: Self.loginInfoStorageKey
        )
    }

    private func loadPersistedLoginState(
        account: SensitiveCredentialAccount,
        legacyKey: String
    ) -> [String: [String: String]] {
        if let data = secureStore.data(for: account.rawValue),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: [String: String]] {
            removeLegacyUserDefaultsValueIfPresent(forKey: legacyKey)
            return object
        }

        guard let data = userDefaults.data(forKey: legacyKey),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: [String: String]] else {
            return [:]
        }
        if persistLoginState(object, account: account, legacyKey: legacyKey) {
            removeLegacyUserDefaultsValueIfPresent(forKey: legacyKey)
        }
        return object
    }

    private func loadPersistedLoginHeaders() -> [String: String] {
        let secureData = secureStore.data(for: SensitiveCredentialAccount.loginHeaders.rawValue)
        let data = secureData ?? userDefaults.data(forKey: Self.loginHeadersStorageKey)
        guard let data else { return [:] }
        let headers: [String: String]
        if let raw = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            headers = raw
        } else if let legacy = try? JSONSerialization.jsonObject(with: data) as? [String: [String: String]] {
            // Older versions persisted only the decoded map. Preserve those
            // headers while upgrading the same Keychain account atomically.
            headers = legacy.reduce(into: [:]) { values, entry in
                values[entry.key] = JSONSafeValue.string(from: entry.value, options: [.sortedKeys])
            }
        } else {
            return [:]
        }
        if persistLoginState(headers, account: .loginHeaders, legacyKey: Self.loginHeadersStorageKey) {
            removeLegacyUserDefaultsValueIfPresent(forKey: Self.loginHeadersStorageKey)
        }
        return headers
    }

    /// Android getLoginHeaderMap only accepts a JSON object. A raw key (even
    /// one containing ':' or Base64 padding '=') must never become a header.
    private func loginHeaderMap(from raw: String) -> [String: String] {
        guard let data = raw.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { return [:] }
        return parseHeaderMap(raw)
    }

    /// Clear all stored cookies
    func clearAllCookies() {
        loginStateLock.lock()
        defer { loginStateLock.unlock() }
        cookieHostsLock.lock()
        defer { cookieHostsLock.unlock() }
        syncCookieTransactionLock.lock()
        defer { syncCookieTransactionLock.unlock() }

        loginHeaders.removeAll()
        loginInfo.removeAll()
        loginHeaderCookieScopes.removeAll()
        sourceCookieHosts.removeAll()
        _ = secureStore.remove(account: SensitiveCredentialAccount.loginHeaders.rawValue)
        _ = secureStore.remove(account: SensitiveCredentialAccount.loginInfo.rawValue)
        _ = secureStore.remove(account: SensitiveCredentialAccount.sourceCookieHosts.rawValue)
        _ = secureStore.remove(account: SensitiveCredentialAccount.loginHeaderCookieScopes.rawValue)

        opaqueCookiesLock.lock()
        opaqueCookies.removeAll()
        _ = secureStore.remove(account: SensitiveCredentialAccount.opaqueCookies.rawValue)
        opaqueCookiesLock.unlock()

        cookiePersistenceQueue.sync {
            self.cookieStateLock.lock()
            for cookie in self.cookieStorage.cookies ?? [] {
                self.cookieStorage.deleteCookie(cookie)
            }
            self.cookiePartitions.removeAll()
            // Nothing left to attribute; later writes are post-v2 anyway. A stage
            // that was already reached stays reached.
            self.attributionStage = max(self.attributionStage, LegacyCookieJarAttributionStage.legacyJar.rawValue)
            self.cookieRevision &+= 1
            let revision = self.cookieRevision
            let payload = self.buildCookiePersistPayloadLocked()
            self.cookieStateLock.unlock()

            _ = self.secureStore.remove(account: SensitiveCredentialAccount.cookies.rawValue)
            self.persistedLegacyData = nil
            // Keep the completed attribution stage across a clear and restart.
            // If saving the empty jar fails, prefer losing stage metadata over
            // leaving the old persisted account cookies behind.
            let v2Outcome = self.persistCookiePayload(
                payload,
                writeLegacyJar: false,
                allowByteDeduplication: false
            )
            if !v2Outcome.persisted {
                _ = self.secureStore.remove(account: SensitiveCredentialAccount.cookiesV2.rawValue)
                self.persistedPartitionData = self.secureStore.data(for: SensitiveCredentialAccount.cookiesV2.rawValue)
            }
            self.cookieStateLock.lock()
            if revision > self.persistedCookieRevision {
                self.persistedCookieRevision = revision
            }
            self.isAsyncPersistWorkScheduled = false
            self.cookieStateLock.unlock()
        }
        removeLegacyUserDefaultsValueIfPresent(forKey: Self.storageKey)
        removeLegacyUserDefaultsValueIfPresent(forKey: Self.opaqueCookiesStorageKey)
        removeLegacyUserDefaultsValueIfPresent(forKey: Self.loginHeadersStorageKey)
        removeLegacyUserDefaultsValueIfPresent(forKey: Self.loginInfoStorageKey)
    }

    /// Apply cookies from cookie store to a URLRequest
    func applyCookies(to request: inout URLRequest, for url: URL) {
        guard url.host != nil else { return }
        cookieStateLock.lock()
        defer { cookieStateLock.unlock() }

        applyCookieHeader(retrieveCookies(for: url), to: &request)
    }

    /// Extract and store cookies from a URLResponse
    func extractAndStoreCookies(from response: URLResponse, for url: URL) {
        guard let httpResponse = response as? HTTPURLResponse else { return }
        let receivedCookies = responseCookies(httpResponse, for: url)
        guard !receivedCookies.isEmpty else { return }

        enqueueAsyncCookieMutation {
            self.storeCookiesLocked(receivedCookies)
        }
    }
}
