import CoreFoundation
import Foundation
import SwiftUI

/// 全应用外观模式：适用于所有自适应日夜的主题（经典、纸墨、灯下、夜阑及自适应导入主题）。
/// 固定单色导入主题保留其系统状态栏明暗，避免文字不可读。
enum AppAppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system, day, night
    static let defaultsKey = "app.appearance"
    static let legacyYelanDefaultsKey = "yelan.appearance"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: return String(localized: "跟随系统")
        case .day: return String(localized: "日间")
        case .night: return String(localized: "夜间")
        }
    }
    var colorScheme: ColorScheme? {
        switch self { case .system: return nil; case .day: return .light; case .night: return .dark }
    }
    static func stored(_ rawValue: String) -> Self { Self(rawValue: rawValue) ?? .system }

    static func resolvedColorScheme(for theme: AppTheme, rawValue: String) -> ColorScheme? {
        if let fixed = theme.fixedColorSchemeForSystemChrome {
            return fixed
        }
        return stored(rawValue).colorScheme
    }

    @discardableResult
    static func migrateLegacyYelanIfNeeded(
        resolvedThemePresetID: String,
        in defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaults.object(forKey: legacyYelanDefaultsKey) != nil else { return false }
        defer { defaults.removeObject(forKey: legacyYelanDefaultsKey) }
        guard defaults.object(forKey: defaultsKey) == nil,
              resolvedThemePresetID == AppTheme.yelanID,
              let legacyRaw = defaults.string(forKey: legacyYelanDefaultsKey),
              let legacy = Self(rawValue: legacyRaw) else {
            return false
        }
        defaults.set(legacy.rawValue, forKey: defaultsKey)
        return true
    }
}

/// 发现页首屏展示模式。
enum DiscoverDisplayMode: String, CaseIterable, Sendable, Equatable {
    case list
    case curated
}

/// 书架页头排序入口位置。
enum BookshelfHeaderSortPlacement: String, CaseIterable, Sendable, Equatable {
    case header
    case settingsOnly
}

/// 主题声明的默认展示配置（后续可接入主题包 V2）。
/// 仅作为用户选择「跟随主题」时的解析默认值；主题不得直接修改持久化偏好。
struct ThemePresentationDefaults: Equatable, Sendable {
    var discoverDisplayMode: DiscoverDisplayMode
    var showsBookshelfResumeCard: Bool
    var bookshelfSortPlacement: BookshelfHeaderSortPlacement

    static let classic = ThemePresentationDefaults(
        discoverDisplayMode: .list,
        showsBookshelfResumeCard: false,
        bookshelfSortPlacement: .settingsOnly
    )

    static let refined = ThemePresentationDefaults(
        discoverDisplayMode: .list,
        showsBookshelfResumeCard: false,
        bookshelfSortPlacement: .settingsOnly
    )

    static let dengxia = ThemePresentationDefaults(
        discoverDisplayMode: .curated,
        showsBookshelfResumeCard: true,
        bookshelfSortPlacement: .settingsOnly
    )

    static let yelan = ThemePresentationDefaults(
        discoverDisplayMode: .curated,
        showsBookshelfResumeCard: false,
        bookshelfSortPlacement: .settingsOnly
    )

    static func builtin(_ skin: AppSkin) -> ThemePresentationDefaults {
        skin == .classic ? .classic : .refined
    }

    static var active: ThemePresentationDefaults {
        AppTheme.current.presentationDefaults
    }
}

/// 发现页展示模式的用户偏好（三态：跟随主题 / 始终列表 / 始终精选）。
enum DiscoverDisplayModePreference: String, CaseIterable, Identifiable, Sendable {
    case followTheme = "followTheme"
    case list = "list"
    case curated = "curated"

    static let discoverModeStorageKey = "discover.displayMode"
    static let legacyBoolKey = "discover.prefersCurated"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .followTheme: return String(localized: "跟随主题")
        case .list: return String(localized: "始终列表")
        case .curated: return String(localized: "始终精选")
        }
    }

    static func fromRaw(_ raw: String?) -> Self {
        raw.flatMap(Self.init(rawValue:)) ?? .followTheme
    }

    static func legacyBoolValue(in defaults: UserDefaults) -> Bool? {
        guard let raw = defaults.object(forKey: legacyBoolKey) else { return nil }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue
            }
            return nil
        }
        if let string = raw as? String {
            switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes":
                return true
            case "false", "0", "no":
                return false
            default:
                return nil
            }
        }
        return nil
    }

    static func stored(in defaults: UserDefaults = .standard) -> Self {
        if let raw = defaults.string(forKey: discoverModeStorageKey) {
            return fromRaw(raw)
        }
        if let legacy = legacyBoolValue(in: defaults) {
            return legacy ? .curated : .list
        }
        return .followTheme
    }

    func resolved(themeDefault: DiscoverDisplayMode) -> DiscoverDisplayMode {
        switch self {
        case .followTheme: return themeDefault
        case .list: return .list
        case .curated: return .curated
        }
    }

    static func resolved(
        in defaults: UserDefaults = .standard,
        themeDefault: DiscoverDisplayMode = ThemePresentationDefaults.active.discoverDisplayMode
    ) -> DiscoverDisplayMode {
        stored(in: defaults).resolved(themeDefault: themeDefault)
    }

    @discardableResult
    static func migrateLegacyIfNeeded(in defaults: UserDefaults = .standard) -> Bool {
        let hasCanonical = defaults.object(forKey: discoverModeStorageKey) != nil
        let hasLegacy = defaults.object(forKey: legacyBoolKey) != nil
        guard hasLegacy else { return false }

        if hasCanonical {
            defaults.removeObject(forKey: legacyBoolKey)
            return false
        }

        guard let legacy = legacyBoolValue(in: defaults) else { return false }
        let migrated: Self = legacy ? .curated : .list
        defaults.set(migrated.rawValue, forKey: discoverModeStorageKey)
        defaults.removeObject(forKey: legacyBoolKey)
        return true
    }
}

/// 书架顶部续读卡片的用户偏好（三态：跟随主题 / 始终显示 / 始终隐藏）。
enum BookshelfResumeCardPreference: String, CaseIterable, Identifiable, Sendable {
    case followTheme = "followTheme"
    case show = "show"
    case hide = "hide"

    static let resumeCardStorageKey = "bookshelf.resumeCardMode"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .followTheme: return String(localized: "跟随主题")
        case .show: return String(localized: "始终显示")
        case .hide: return String(localized: "始终隐藏")
        }
    }

    static func fromRaw(_ raw: String?) -> Self {
        raw.flatMap(Self.init(rawValue:)) ?? .followTheme
    }

    static func stored(in defaults: UserDefaults = .standard) -> Self {
        fromRaw(defaults.string(forKey: resumeCardStorageKey))
    }

    func resolved(themeDefault: Bool) -> Bool {
        switch self {
        case .followTheme: return themeDefault
        case .show: return true
        case .hide: return false
        }
    }

    static func resolved(
        in defaults: UserDefaults = .standard,
        themeDefault: Bool = ThemePresentationDefaults.active.showsBookshelfResumeCard
    ) -> Bool {
        stored(in: defaults).resolved(themeDefault: themeDefault)
    }
}

/// 阅读器全屏目录退出方向（按屏幕物理方向命名：目录层移向该侧露出下方正文，打开为其逆过程）。
public enum ReaderCatalogDismissDirection: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case right
    case left
    case up
    case down

    /// 四套内置主题及未设置本地偏好时的默认退出方向。
    public static let defaultDirection: Self = .right

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .right: return String(localized: "向右")
        case .left: return String(localized: "向左")
        case .up: return String(localized: "向上")
        case .down: return String(localized: "向下")
        }
    }

    public var previewSummary: String {
        switch self {
        case .right: return String(localized: "从右侧打开，向右返回正文")
        case .left: return String(localized: "从左侧打开，向左返回正文")
        case .up: return String(localized: "从顶部打开，向上返回正文")
        case .down: return String(localized: "从底部打开，向下返回正文")
        }
    }

    /// 与退出方向一致的系统图标名。
    public var symbolName: String {
        switch self {
        case .right: return "arrow.right"
        case .left: return "arrow.left"
        case .up: return "arrow.up"
        case .down: return "arrow.down"
        }
    }

    public var isHorizontal: Bool {
        self == .right || self == .left
    }

    public var isVertical: Bool {
        self == .up || self == .down
    }

    public static func fromRaw(_ raw: String?) -> Self? {
        raw.flatMap(Self.init(rawValue:))
    }

    public static func fromRawOrDefault(_ raw: String?) -> Self {
        fromRaw(raw) ?? .defaultDirection
    }
}

/// 按稳定主题 ID 持久化的本机阅读器目录返回方向偏好。
///
/// 规则：
/// - 仅保存 `[canonicalThemeID: direction.rawValue]`，不写入颜色、标题、动画时长、手势代码或主题副本。
/// - 本机选择优先级最高，同 ID 重装或覆盖主题包不会清除用户本机选择。
/// - 四套内置主题缺省 `.right`，不得根据合并后的 `AppSkinBehavior.readerCatalogSlidesUp` 推断用户选择。
/// - 核对旧主题包时仅检查原始 `theme.json` 是否显式声明 `behavior.readerCatalogSlidesUp`，
///   保留旧包原文及其他行为，有冲突时通过 `Resolution.legacyConflict` 单独报告。
enum ReaderCatalogDismissDirectionPreference {
    static let storageKey = "reader.catalog.dismissDirectionByThemeID"

    enum ResolutionSource: Equatable, Sendable {
        case localPreference
        case defaultValue
    }

    struct LegacyDeclaration: Equatable, Sendable {
        let slidesUp: Bool

        /// 旧包显式声明 `readerCatalogSlidesUp` 对应的物理退出方向。
        var impliedDirection: ReaderCatalogDismissDirection {
            slidesUp ? .down : .left
        }
    }

    struct LegacyConflict: Equatable, Sendable {
        let themeID: String
        let declaredSlidesUp: Bool
        let impliedDirection: ReaderCatalogDismissDirection
        let effectiveDirection: ReaderCatalogDismissDirection

        var message: String {
            let legacyText = declaredSlidesUp
                ? String(localized: "底部弹出（readerCatalogSlidesUp = true）")
                : String(localized: "左侧滑入（readerCatalogSlidesUp = false）")
            return String(localized: "旧主题包显式声明了\(legacyText)，当前目录返回方向为「\(effectiveDirection.title)」。")
        }
    }

    struct Resolution: Equatable, Sendable {
        let themeID: String
        let direction: ReaderCatalogDismissDirection
        let source: ResolutionSource
        let legacyConflict: LegacyConflict?
    }

    /// 规范化稳定主题 ID（兼容已退役内置主题 ID 迁移）。
    static func normalizedThemeID(_ themeID: String) -> String {
        AppTheme.canonicalID(themeID.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 读取全部合法的本机按主题 ID 方向映射（自动忽略非法值，读取不修改存储）。
    static func storedDirections(in defaults: UserDefaults = .standard) -> [String: ReaderCatalogDismissDirection] {
        guard let rawMap = defaults.dictionary(forKey: storageKey) else { return [:] }
        var result: [String: ReaderCatalogDismissDirection] = [:]
        for (key, value) in rawMap {
            let canonical = normalizedThemeID(key)
            guard !canonical.isEmpty,
                  let rawString = value as? String,
                  let direction = ReaderCatalogDismissDirection.fromRaw(rawString) else {
                continue
            }
            if key == canonical || result[canonical] == nil {
                result[canonical] = direction
            }
        }
        return result
    }

    /// 读取某个主题的本机显式选择；未设置或存储非法值时返回 `nil`。
    static func stored(
        forThemeID themeID: String,
        in defaults: UserDefaults = .standard
    ) -> ReaderCatalogDismissDirection? {
        let canonical = normalizedThemeID(themeID)
        guard !canonical.isEmpty else { return nil }
        return storedDirections(in: defaults)[canonical]
    }

    /// 该主题是否存在有效的本机自定义方向。
    static func hasCustomDirection(
        forThemeID themeID: String,
        in defaults: UserDefaults = .standard
    ) -> Bool {
        stored(forThemeID: themeID, in: defaults) != nil
    }

    /// 保存单个主题的本机目录返回方向，不影响其他主题。
    static func set(
        _ direction: ReaderCatalogDismissDirection,
        forThemeID themeID: String,
        in defaults: UserDefaults = .standard
    ) {
        let canonical = normalizedThemeID(themeID)
        guard !canonical.isEmpty else { return }
        var map = sanitizedRawMap(in: defaults)
        map[canonical] = direction.rawValue
        defaults.set(map, forKey: storageKey)
    }

    /// 重置单个主题的本机目录返回方向为默认（`.right`），不影响其他主题。
    static func reset(forThemeID themeID: String, in defaults: UserDefaults = .standard) {
        let canonical = normalizedThemeID(themeID)
        guard !canonical.isEmpty else { return }
        var map = sanitizedRawMap(in: defaults)
        map.removeValue(forKey: canonical)
        if map.isEmpty {
            defaults.removeObject(forKey: storageKey)
        } else {
            defaults.set(map, forKey: storageKey)
        }
    }

    /// 单一解析入口：在线与本地阅读器打开目录时读取一次。
    static func resolved(
        for theme: AppTheme = AppTheme.current,
        in defaults: UserDefaults = .standard
    ) -> ReaderCatalogDismissDirection {
        resolved(forThemeID: theme.id, in: defaults)
    }

    /// 按稳定主题 ID 解析当前生效方向（本机选择最高优先级，否则默认 `.right`）。
    static func resolved(
        forThemeID themeID: String,
        in defaults: UserDefaults = .standard
    ) -> ReaderCatalogDismissDirection {
        stored(forThemeID: themeID, in: defaults) ?? .defaultDirection
    }

    /// 完整解析结果，可选核对旧主题包原始 `theme.json` 是否显式声明 `behavior.readerCatalogSlidesUp`。
    /// 绝不从合并后的 `AppSkinBehavior.readerCatalogSlidesUp` 推断，也不会改写旧包原文。
    static func resolve(
        forThemeID themeID: String,
        in defaults: UserDefaults = .standard,
        rawManifestData: Data? = nil
    ) -> Resolution {
        let canonical = normalizedThemeID(themeID)
        let local = stored(forThemeID: canonical, in: defaults)
        let effective = local ?? .defaultDirection
        let source: ResolutionSource = local != nil ? .localPreference : .defaultValue

        let conflict: LegacyConflict?
        if let legacy = explicitLegacyDeclaration(in: rawManifestData),
           legacy.impliedDirection != effective {
            conflict = LegacyConflict(
                themeID: canonical,
                declaredSlidesUp: legacy.slidesUp,
                impliedDirection: legacy.impliedDirection,
                effectiveDirection: effective
            )
        } else {
            conflict = nil
        }

        return Resolution(
            themeID: canonical,
            direction: effective,
            source: source,
            legacyConflict: conflict
        )
    }

    /// 检查旧主题包原始 JSON 是否显式声明了布尔型 `behavior.readerCatalogSlidesUp`。
    static func explicitLegacyDeclaration(in rawManifestData: Data?) -> LegacyDeclaration? {
        guard let rawManifestData,
              let root = try? JSONSerialization.jsonObject(with: rawManifestData) as? [String: Any],
              let behavior = root["behavior"] as? [String: Any],
              let number = behavior["readerCatalogSlidesUp"] as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else {
            return nil
        }
        return LegacyDeclaration(slidesUp: number.boolValue)
    }

    private static func sanitizedRawMap(in defaults: UserDefaults) -> [String: String] {
        var result: [String: String] = [:]
        for (id, direction) in storedDirections(in: defaults) {
            result[id] = direction.rawValue
        }
        return result
    }
}
