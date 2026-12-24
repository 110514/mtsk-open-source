import Foundation
import Combine

/// 列表行与书封卡片各自持有一个 Store 实例：存储键、草稿键、默认样式库独立，逻辑完全共用。
@MainActor
final class BookshelfRowCustomizationStore: ObservableObject {
    nonisolated static let storageKey = "bs_shelfRowCustomization"
    nonisolated static let draftStorageKey = "bs_shelfRowCustomization.draft"
    nonisolated static let coverStorageKey = "bs_shelfCoverCustomization"
    nonisolated static let coverDraftStorageKey = "bs_shelfCoverCustomization.draft"

    /// 列表模式：沿用原有存储与默认样式。
    static let shared = BookshelfRowCustomizationStore(
        storageKey: storageKey,
        draftKey: draftStorageKey,
        defaultLibrary: ShelfLayoutLibrary(mode: .list)
    )
    /// 书封模式：独立配置、独立样式库，与列表互不相通（决策 D：暂定）。
    static let forCover = BookshelfRowCustomizationStore(
        storageKey: coverStorageKey,
        draftKey: coverDraftStorageKey,
        defaultLibrary: ShelfLayoutLibrary(mode: .cover)
    )

    @Published private(set) var library: ShelfLayoutLibrary

    var configuration: BookshelfRowCustomizationConfiguration { library.current }

    private let defaults: UserDefaults
    private let appliedKey: String
    private let draftKey: String
    private let defaultLibrary: ShelfLayoutLibrary
    private var defaultsObserver: NSObjectProtocol?

    init(defaults: UserDefaults = .standard,
         storageKey: String = BookshelfRowCustomizationStore.storageKey,
         draftKey: String = BookshelfRowCustomizationStore.draftStorageKey,
         defaultLibrary: ShelfLayoutLibrary = ShelfLayoutLibrary()) {
        self.defaults = defaults
        self.appliedKey = storageKey
        self.draftKey = draftKey
        self.defaultLibrary = defaultLibrary
        self.library = Self.load(from: defaults, storageKey: storageKey, defaultLibrary: defaultLibrary)
        // 不能使用 `queue: .main`：后台线程（如 `cookiePersistenceQueue`）写入 UserDefaults 时，
        // `_CFXNotificationPost` 会用 `-[NSOperation waitUntilFinished]` 同步等待主线程执行该回调；
        // 若主线程正在同步等待该后台队列，会形成 AB-BA 死锁触发看门狗强杀。
        // 回调内部已通过 `Task { @MainActor ... }` 切回主执行域刷新状态。
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reloadFromDefaultsIfNeeded()
            }
        }
    }

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    /// 备份恢复等外部写入会直接改 UserDefaults，这里同步回内存中的发布状态。
    private func reloadFromDefaultsIfNeeded() {
        let next = Self.load(from: defaults, storageKey: appliedKey, defaultLibrary: defaultLibrary)
        guard next != library else { return }
        library = next
        // 已应用样式被外部恢复/导入替换后，旧草稿不再适用，避免下次进入编辑页时显示过期内容。
        defaults.removeObject(forKey: draftKey)
    }

    nonisolated static func loadDraft(from defaults: UserDefaults) -> ShelfLayoutLibrary? {
        loadDraft(from: defaults, key: draftStorageKey)
    }

    nonisolated static func loadDraft(from defaults: UserDefaults, key: String) -> ShelfLayoutLibrary? {
        guard let raw = defaults.string(forKey: key) else { return nil }
        return decode(raw)
    }

    /// 编辑页进入时恢复实时保存的当前编辑配置；个人样式库以已保存的 `library.saved` 为准。
    func editingLibrary() -> ShelfLayoutLibrary {
        var result = library
        if let draft = Self.loadDraft(from: defaults, key: draftKey) {
            result.current = draft.current
        }
        return result
    }

    /// 编辑状态自动保存；只写当前编辑配置（草稿），不改变书架正在使用的 `library.current`。
    func saveDraft(_ value: ShelfLayoutLibrary) {
        var draft = value
        draft.saved = library.saved
        draft.normalize()
        guard let encoded = Self.encode(draft) else { return }
        if defaults.string(forKey: draftKey) != encoded {
            defaults.set(encoded, forKey: draftKey)
        }
    }

    /// 保存、重命名、复制或删除个人样式后立即写入已保存样式库并落盘，不等待「应用」；
    /// 书架使用的 `library.current` 保持不变。
    @discardableResult
    func persistSavedStyles(_ saved: [ShelfLayoutEntry]) -> Bool {
        var next = library
        next.saved = saved
        next.normalize()
        guard next != library else { return true }
        guard let encoded = Self.encode(next) else { return false }
        library = next
        defaults.set(encoded, forKey: appliedKey)
        return true
    }

    /// 应用当前编辑布局，同时保留已保存样式库中最新的个人样式列表，避免旧草稿快照覆盖刚保存的样式。
    @discardableResult
    func applyConfiguration(_ configuration: BookshelfRowCustomizationConfiguration) -> Bool {
        var next = library
        next.current = configuration
        next.normalize()
        guard let encoded = Self.encode(next) else { return false }
        if next != library { library = next }
        if defaults.string(forKey: appliedKey) != encoded {
            defaults.set(encoded, forKey: appliedKey)
        }
        saveDraft(next)
        return true
    }

    nonisolated static func decode(_ raw: String) -> ShelfLayoutLibrary? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        return ShelfLayoutLibrary.decode(from: data)
    }

    /// 配置导入/备份恢复专用的严格校验，避免损坏记录被本地默认值兜底后覆盖原样式。
    nonisolated static func isValidImportRecord(_ raw: String) -> Bool {
        ShelfLayoutImportValidator.validate(raw)
    }

    nonisolated static func encode(_ library: ShelfLayoutLibrary) -> String? {
        var normalized = library
        normalized.normalize()
        guard let data = try? JSONEncoder().encode(normalized) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func load(from defaults: UserDefaults) -> ShelfLayoutLibrary {
        load(from: defaults, storageKey: storageKey, defaultLibrary: ShelfLayoutLibrary(mode: .list))
    }

    static func load(from defaults: UserDefaults, storageKey: String,
                     defaultLibrary: ShelfLayoutLibrary) -> ShelfLayoutLibrary {
        guard let raw = defaults.string(forKey: storageKey),
              let decoded = decode(raw) else {
            return defaultLibrary
        }
        return decoded
    }

    /// 写回书架和草稿中的个人样式。编码失败时不覆盖内存里的旧值。
    @discardableResult
    func replace(with next: ShelfLayoutLibrary) -> Bool {
        var normalized = next
        normalized.normalize()
        guard let encoded = Self.encode(normalized) else { return false }
        if normalized != library { library = normalized }
        // 即使内容等同于当前默认值，也在「应用」时落盘，并用新版格式替换旧备份字符串。
        if defaults.string(forKey: appliedKey) != encoded {
            defaults.set(encoded, forKey: appliedKey)
        }
        return true
    }

    @discardableResult
    func resetToDefault() -> Bool {
        replace(with: defaultLibrary)
    }
}
