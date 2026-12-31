import Foundation
import Testing
@testable import mtsk

/// 新版本写入未知 TTSProviderKind 后旧版本读取：
/// 逐条解码跳过未知条目、保留已知配置；解码失败 / 有条目被跳过时不覆写磁盘原文。
@Suite("TTS profile store unknown kind tolerance", .serialized)
struct TTSProfileStoreUnknownKindTests {

    private final class InMemoryCredentialStore: SecureCredentialStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String: Data] = [:]

        func data(for account: String) -> Data? {
            lock.withLock { storage[account] }
        }

        func save(_ data: Data, for account: String, accessibility: SecureCredentialAccessibility) -> Bool {
            lock.withLock { storage[account] = data }
            return true
        }

        func remove(account: String) -> Bool {
            lock.withLock { storage.removeValue(forKey: account) }
            return true
        }
    }

    private static let profilesKey = "com.mtsk.tts.profiles.v2"

    @MainActor
    private func makeStore(defaults: UserDefaults, credentials: InMemoryCredentialStore) -> TTSProfileStore {
        let consentStore = CloudTTSConsentStore(defaults: defaults)
        let session = ReadAloudSessionStore(
            providerFactory: { profile in TTSProviderFactory.makeProvider(for: profile, environment: .current) },
            officialServiceConfiguredProvider: { false },
            profilesProvider: { [] },
            secureStore: credentials,
            consentStore: consentStore
        )
        let store = TTSProfileStore(
            defaults: defaults,
            premiumGateProvider: { nil },
            secureStore: credentials,
            consentStore: consentStore,
            officialServiceConfiguredProvider: { false }
        )
        store.bindSessionSync { [weak session] snapshot in session?.applyProfileSnapshot(snapshot) }
        return store
    }

    /// 把已编码的 profile 数组解成可改写的 JSON 对象数组，便于塞入未知 kind 条目。
    private func profileObjects(_ profiles: [TTSProviderProfile]) throws -> [[String: Any]] {
        let data = try JSONEncoder().encode(profiles)
        return try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    @MainActor
    @Test func unknownKindEntryIsSkippedWhileKnownProfilesSurvive() throws {
        let suite = "tts-unknown-kind-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = InMemoryCredentialStore()

        var customMiMo = TTSProviderProfile.defaultMiMo
        customMiMo.name = "我的 MiMo"
        #expect(customMiMo.saveCredential("custom-key", for: "apiKey", to: credentials))

        var objects = try profileObjects([.defaultSystem, customMiMo])
        var future = try #require(objects.first)
        future["id"] = UUID().uuidString
        future["kind"] = "futureProvider"
        future["name"] = "未来语音"
        objects.append(future)
        let rawData = try JSONSerialization.data(withJSONObject: objects)
        defaults.set(rawData, forKey: Self.profilesKey)

        let store = makeStore(defaults: defaults, credentials: credentials)

        // 已知条目保留（含用户改过的 MiMo 配置）；未知 kind 条目被跳过，不拖垮整份配置。
        #expect(store.profiles.contains(where: { $0.id == customMiMo.id && $0.name == "我的 MiMo" }))
        #expect(store.profiles.contains(where: { $0.kind == .system }))
        #expect(!store.profiles.contains(where: { $0.name == "未来语音" }))
        #expect(!store.profiles.contains(where: { $0.id.uuidString == (future["id"] as? String) }))

        // 磁盘原文保留：未知条目没有被旧版本覆盖掉，升级回新版本还能读回来。
        let onDiskData = try #require(defaults.data(forKey: Self.profilesKey))
        let onDisk = try #require(JSONSerialization.jsonObject(with: onDiskData) as? [[String: Any]])
        #expect(onDisk.contains(where: { ($0["kind"] as? String) == "futureProvider" }))
        #expect(onDisk.count == objects.count)
    }

    @MainActor
    @Test func allUnknownKindsStillSeedInMemoryAndKeepDisk() throws {
        let suite = "tts-all-unknown-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = InMemoryCredentialStore()

        var objects = try profileObjects([.defaultSystem])
        objects[0]["id"] = UUID().uuidString
        objects[0]["kind"] = "futureProvider"
        objects[0]["name"] = "未来语音"
        let rawData = try JSONSerialization.data(withJSONObject: objects)
        defaults.set(rawData, forKey: Self.profilesKey)

        let store = makeStore(defaults: defaults, credentials: credentials)

        // 全部条目未知：内存用内置预设兜底，磁盘原文不被默认预设覆盖。
        #expect(store.profiles.contains(where: { $0.kind == .system }))
        #expect(!store.profiles.contains(where: { $0.name == "未来语音" }))
        #expect(defaults.data(forKey: Self.profilesKey) == rawData)
    }

    @MainActor
    @Test func unreadableStoredProfilesFallBackInMemoryWithoutOverwritingDisk() throws {
        let suite = "tts-unreadable-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = InMemoryCredentialStore()

        let garbage = Data("{not-json".utf8)
        defaults.set(garbage, forKey: Self.profilesKey)

        let store = makeStore(defaults: defaults, credentials: credentials)

        // 整份数据损坏：内存回落内置预设可用，磁盘原文保持不变，便于恢复 / 诊断。
        #expect(store.profiles.contains(where: { $0.kind == .system }))
        #expect(defaults.data(forKey: Self.profilesKey) == garbage)
    }

    private func diskObjects(defaults: UserDefaults) throws -> [[String: Any]] {
        let data = try #require(defaults.data(forKey: Self.profilesKey))
        return try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    @MainActor
    @Test func knownModificationKeepsUnknownEntriesAcrossWritesAndReopen() throws {
        let suite = "tts-unknown-roundtrip-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = InMemoryCredentialStore()

        var customMiMo = TTSProviderProfile.defaultMiMo
        customMiMo.name = "我的 MiMo"
        var objects = try profileObjects([.defaultSystem, OfficialTTSConfig.profile, customMiMo])
        var future = try #require(objects.first)
        future["id"] = UUID().uuidString
        future["kind"] = "futureProvider"
        future["name"] = "未来语音"
        future["endpoint"] = "https://future.example/v1"
        objects.append(future)
        defaults.set(try JSONSerialization.data(withJSONObject: objects), forKey: Self.profilesKey)

        let store = makeStore(defaults: defaults, credentials: credentials)
        // 启动因未知条目跳过写盘，磁盘原文不变。
        #expect(try diskObjects(defaults: defaults).count == objects.count)

        // 修改已知配置（会触发 @Published profiles.didSet 写盘）：未知条目必须继续保留。
        store.updateSystemVoice("com.test.roundtrip")
        let afterWrite = try diskObjects(defaults: defaults)
        #expect(afterWrite.count == objects.count)
        #expect(afterWrite.contains(where: { ($0["kind"] as? String) == "futureProvider" && ($0["name"] as? String) == "未来语音" }))
        #expect(afterWrite.contains(where: { ($0["kind"] as? String) == "system" && ($0["voice"] as? String) == "com.test.roundtrip" }))

        // 重新打开：已知修改生效、未知条目仍不在内存但原文仍在磁盘。
        let reopened = makeStore(defaults: defaults, credentials: credentials)
        #expect(reopened.profiles.contains(where: { $0.kind == .system && $0.voice == "com.test.roundtrip" }))
        #expect(!reopened.profiles.contains(where: { $0.name == "未来语音" }))
        let afterReopen = try diskObjects(defaults: defaults)
        #expect(afterReopen.count == objects.count)
        #expect(afterReopen.contains(where: { ($0["kind"] as? String) == "futureProvider" }))

        // 再次修改并写盘：未知条目依旧不丢。
        reopened.updateSystemVoice("com.test.roundtrip.2")
        let afterSecond = try diskObjects(defaults: defaults)
        #expect(afterSecond.count == objects.count)
        #expect(afterSecond.contains(where: { ($0["kind"] as? String) == "futureProvider" }))
        #expect(afterSecond.contains(where: { ($0["kind"] as? String) == "system" && ($0["voice"] as? String) == "com.test.roundtrip.2" }))
    }

    @MainActor
    @Test func allUnknownKindsSurviveSubsequentWritesAndReopen() throws {
        let suite = "tts-all-unknown-write-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = InMemoryCredentialStore()

        var objects = try profileObjects([.defaultSystem])
        objects[0]["id"] = UUID().uuidString
        objects[0]["kind"] = "futureProvider"
        objects[0]["name"] = "未来语音"
        let rawData = try JSONSerialization.data(withJSONObject: objects)
        defaults.set(rawData, forKey: Self.profilesKey)

        let store = makeStore(defaults: defaults, credentials: credentials)
        #expect(defaults.data(forKey: Self.profilesKey) == rawData)
        // 启动未写盘时迁移标记不应置位。
        #expect(!defaults.bool(forKey: "com.mtsk.tts.system_voice_migrated.v1"))

        store.updateSystemVoice("com.test.after-all-unknown")
        let afterWrite = try diskObjects(defaults: defaults)
        #expect(afterWrite.contains(where: { ($0["kind"] as? String) == "futureProvider" }))
        #expect(afterWrite.contains(where: { ($0["kind"] as? String) == "system" && ($0["voice"] as? String) == "com.test.after-all-unknown" }))
        #expect(defaults.bool(forKey: "com.mtsk.tts.system_voice_migrated.v1"))

        let reopened = makeStore(defaults: defaults, credentials: credentials)
        #expect(reopened.profiles.contains(where: { $0.kind == .system && $0.voice == "com.test.after-all-unknown" }))
        #expect(!reopened.profiles.contains(where: { $0.name == "未来语音" }))
        #expect(try diskObjects(defaults: defaults).contains(where: { ($0["kind"] as? String) == "futureProvider" }))
    }

    @MainActor
    @Test func unreadableOriginalIsBackedUpBeforeFirstOverwrite() throws {
        let suite = "tts-unreadable-write-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = InMemoryCredentialStore()

        let garbage = Data("{not-json".utf8)
        defaults.set(garbage, forKey: Self.profilesKey)

        let store = makeStore(defaults: defaults, credentials: credentials)
        // 启动不覆写损坏原文。
        #expect(defaults.data(forKey: Self.profilesKey) == garbage)

        // 后续用户修改触发写盘：先把损坏原文备份，再写入可用配置。
        store.updateSystemVoice("com.test.after-corrupt")
        #expect(defaults.data(forKey: "com.mtsk.tts.profiles.v2.unreadable_backup") == garbage)
        let afterWrite = try diskObjects(defaults: defaults)
        #expect(afterWrite.contains(where: { ($0["kind"] as? String) == "system" && ($0["voice"] as? String) == "com.test.after-corrupt" }))

        // 重新打开：新配置可正常读取。
        let reopened = makeStore(defaults: defaults, credentials: credentials)
        #expect(reopened.profiles.contains(where: { $0.kind == .system && $0.voice == "com.test.after-corrupt" }))
        // 再次写盘不重复覆盖备份原文。
        reopened.updateSystemVoice("com.test.after-corrupt.2")
        #expect(defaults.data(forKey: "com.mtsk.tts.profiles.v2.unreadable_backup") == garbage)
    }
}
