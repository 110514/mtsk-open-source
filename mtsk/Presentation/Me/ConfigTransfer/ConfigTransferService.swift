//
//  ConfigTransferService.swift
//  mtsk
//
//  功能开关的导入 / 导出。
//
//  与「整机备份」的区别：
//  - 只处理 `ConfigTransferCatalog` 登记的开关，不碰书籍、书源、书架进度、书签、RSS。
//  - 不要求 Pro 权益（配置迁移是易用性功能）。
//  - 文件格式独立：`.mtskconfig`，版本号 + 开关列表。
//
//  安全边界（按顺序）：
//  1. 文件大小上限 —— 防止把几百 MB 的 JSON 塞进内存。
//  2. 解码 —— 结构不对直接拒绝。
//  3. 版本兼容 —— 来自更新版本 App 的文件拒绝导入，避免误解语义。
//  4. 逐条白名单 —— 未登记的键一律丢弃，不会写进 UserDefaults。
//  5. 逐条取值校验 —— 越界枚举值整包拒绝，不写入半个配置。
//  6. 先算差异再写入 —— 预览阶段的"将写入 N 项"与实际写入的项完全一致。
//

import CoreFoundation
import Foundation

// MARK: - 错误

enum ConfigTransferError: LocalizedError, Equatable {
    case fileTooLarge(limitBytes: Int)
    case malformed(String)
    case unsupportedVersion(found: Int, supported: Int)
    case invalidValue(key: String, title: String)
    case nothingToImport

    var errorDescription: String? {
        switch self {
        case .fileTooLarge(let limitBytes):
            let limit = max(1, limitBytes / 1_024)
            return String(localized: "配置文件超过 \(limit) KB，已拒绝导入。")
        case .malformed(let detail):
            return String(localized: "配置文件无法解析：\(detail)")
        case .unsupportedVersion(let found, let supported):
            return String(localized: "配置文件版本为 \(found)，当前 App 仅支持 \(supported)，请升级 App 后再导入。")
        case .invalidValue(let key, let title):
            return String(localized: "配置项「\(title)」的取值无效（键：\(key)），已拒绝导入以免破坏设置。")
        case .nothingToImport:
            return String(localized: "配置文件中没有可导入的开关。")
        }
    }
}

// MARK: - 线上格式

/// 写入文件的最小单元。
struct ConfigTransferEntry: Codable, Hashable, Sendable {
    let key: String
    let kind: ConfigTransferValueKind
    /// 统一用字符串承载，跨平台、跨版本都不会因为 JSON 数字精度漂移。
    let value: String

    init(key: String, kind: ConfigTransferValueKind, value: String) {
        self.key = key
        self.kind = kind
        self.value = value
    }

    init(switchKey: String, value: ConfigTransferValue) {
        self.key = switchKey
        self.kind = value.kind
        self.value = value.encodedString
    }

    /// 解码成本地取值；类型不符时返回 nil（由调用方判定为整包无效）。
    func decodedValue() -> ConfigTransferValue? {
        switch kind {
        case .bool:
            switch value {
            case "true", "1": return .bool(true)
            case "false", "0": return .bool(false)
            default: return nil
            }
        case .int:
            guard let number = Int(value) else { return nil }
            return .int(number)
        case .double:
            guard let number = Double(value), number.isFinite else { return nil }
            return .double(number)
        case .string:
            return .string(value)
        case .data:
            guard let data = Data(base64Encoded: value) else { return nil }
            return .data(data)
        }
    }
}

/// 配置文件本体。
struct ConfigTransferPackage: Codable, Hashable, Sendable {
    /// 当前格式版本。新增键时不必升版本；**改变语义**时才升。
    /// - v1：历史格式；漫画 `cr_pageType` 的四种旧值同时表达方向与间隔，没有独立方向键。
    /// - v2：漫画翻页方式与 `comic.pageTurn.reverseDirection` 为独立显式键；
    ///   部分导出仅含翻页方式时，导入不再推导或改写未导出的方向键。
    static let currentVersion = 2
    /// 仍使用旧 `cr_pageType` 联动方向语义的最后配置格式版本。
    static let legacyComicPageTurnSemanticsVersion = 1
    /// 单个文件的大小上限。开关清单撑死几十 KB，1 MB 是宽松上限。
    static let maximumBytes = 1 * 1_024 * 1_024
    /// 文件扩展名与 UTI。
    static let fileExtension = "mtskconfig"

    let format: String
    let version: Int
    let exportedAt: Date
    let appVersion: String
    let entries: [ConfigTransferEntry]

    static let formatIdentifier = "mtsk.config-transfer"

    init(
        entries: [ConfigTransferEntry],
        exportedAt: Date = Date(),
        appVersion: String = ConfigTransferPackage.bundleVersion,
        version: Int = ConfigTransferPackage.currentVersion
    ) {
        self.format = Self.formatIdentifier
        self.version = version
        self.exportedAt = exportedAt
        self.appVersion = appVersion
        self.entries = entries
    }

    /// 形如 `1.1.7 (36)`，仅作排查线索，不参与校验。
    static var bundleVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "\(short) (\(build))"
    }

    // MARK: 编码 / 解码

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        // 导出方可能是 App 的其它版本，日期串可能带也可能不带毫秒，
        // 少数情况还是 Unix 时间戳。这里一并接受，避免"文件明明是本 App
        // 导出的却解不开"。
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let timestamp = try? container.decode(Double.self) {
                return Date(timeIntervalSince1970: timestamp)
            }
            let text = try container.decode(String.self)
            if let date = parseISO8601Date(text) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "无法识别的日期格式：\(text)"
            )
        }
        return decoder
    }

    /// 依次尝试「带毫秒」与「不带毫秒」两种 ISO 8601 写法。
    static func parseISO8601Date(_ text: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: text) { return date }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text)
    }

    func encodedData() throws -> Data {
        try Self.makeEncoder().encode(self)
    }

    /// 严格解码：大小、格式标识与版本号全部核对。
    static func decode(from data: Data) throws -> ConfigTransferPackage {
        guard data.count <= maximumBytes else {
            throw ConfigTransferError.fileTooLarge(limitBytes: maximumBytes)
        }
        let package: ConfigTransferPackage
        do {
            package = try makeDecoder().decode(ConfigTransferPackage.self, from: data)
        } catch {
            throw ConfigTransferError.malformed(error.localizedDescription)
        }
        guard package.format == formatIdentifier else {
            throw ConfigTransferError.malformed(String(localized: "这不是红笺配置文件。"))
        }
        guard package.version <= currentVersion else {
            throw ConfigTransferError.unsupportedVersion(found: package.version, supported: currentVersion)
        }
        return package
    }
}

// MARK: - 取值编解码

extension ConfigTransferValue {
    /// 记录到文件里的字符串形式。
    var encodedString: String {
        switch self {
        case .bool(let value): return value ? "true" : "false"
        case .int(let value): return String(value)
        case .double(let value): return String(value)
        case .string(let value): return value
        case .data(let value): return value.base64EncodedString()
        }
    }

    /// 从 UserDefaults 读出的原始对象转换成取值。
    ///
    /// 不能直接用 `as? Bool` / `as? Int` 逐个试：UserDefaults 把 Bool 和
    /// 整数都存成 NSNumber，`NSNumber(1) as? Bool` 会成功，导致值为 0/1 的
    /// 枚举开关（如 `fanjianZi`、`tr_turnPageType`）被误判成 Bool 而导不出去。
    /// 所以先按 CFTypeID 区分布尔，再看 NSNumber 的 objCType 区分整数与浮点。
    init?(rawObject object: Any) {
        if let value = object as? Data {
            self = .data(value)
            return
        }
        if let value = object as? String {
            self = .string(value)
            return
        }
        guard let number = object as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            self = .bool(number.boolValue)
            return
        }
        let type = String(cString: number.objCType)
        if type == "d" || type == "f" {
            self = .double(number.doubleValue)
        } else {
            self = .int(number.intValue)
        }
    }

    /// 写回 UserDefaults 时需要保持的存储类型。
    func write(to defaults: UserDefaults, forKey key: String) {
        switch self {
        case .bool(let value): defaults.set(value, forKey: key)
        case .int(let value): defaults.set(value, forKey: key)
        case .double(let value): defaults.set(value, forKey: key)
        case .string(let value): defaults.set(value, forKey: key)
        case .data(let value): defaults.set(value, forKey: key)
        }
    }
}

// MARK: - 差异

/// 单个开关在"文件里"与"本机"之间的对比结果。
struct ConfigTransferDifference: Identifiable, Hashable, Sendable {
    enum Change: String, Sendable {
        /// 两边都有且不同，导入会改掉本机值。
        case changed
        /// 本机没有这个键，导入会写入。
        case added
        /// 两边一致，导入不会动手。
        case unchanged
    }

    let key: String
    let title: String
    let group: ConfigTransferGroup
    let change: Change
    let incoming: ConfigTransferValue
    let local: ConfigTransferValue?

    var id: String { key }

    var changeTitle: String {
        switch change {
        case .changed: return String(localized: "将修改")
        case .added: return String(localized: "将写入")
        case .unchanged: return String(localized: "一致")
        }
    }
}

/// 导入预览：把「会动什么」在用户点确定之前全部算清楚。
struct ConfigTransferPreview: Sendable {
    let fileName: String
    let exportedAt: Date
    let sourceAppVersion: String
    let differences: [ConfigTransferDifference]
    /// 文件中未登记、被安全策略丢弃的键。仅用于提示，不会写入。
    let ignoredKeys: [String]

    var changes: [ConfigTransferDifference] { differences.filter { $0.change != .unchanged } }
    var changedCount: Int { differences.filter { $0.change == .changed }.count }
    var addedCount: Int { differences.filter { $0.change == .added }.count }
    var unchangedCount: Int { differences.filter { $0.change == .unchanged }.count }
    var isEmpty: Bool { changes.isEmpty }

    func differences(in group: ConfigTransferGroup) -> [ConfigTransferDifference] {
        differences.filter { $0.group == group }
    }

    var presentGroups: [ConfigTransferGroup] {
        ConfigTransferGroup.displayOrder.filter { group in
            differences.contains { $0.group == group }
        }
    }
}

// MARK: - 导入结果

struct ConfigTransferImportResult: Sendable {
    let writtenCount: Int
    let skippedCount: Int
    /// 导入前各键的原值，供「撤销上一次导入」使用。
    let undoSnapshot: [String: ConfigTransferValue?]
}

// MARK: - 服务

/// 无状态的服务：所有方法都接受 `UserDefaults`，方便单元测试注入。
enum ConfigTransferService {
    static let defaultsUserInfoKey = "defaults"

    /// 读取本机当前配置，只包含已经存在（用户真正设过）的键。
    static func collectCurrent(
        from defaults: UserDefaults,
        limitedTo keys: Set<String>? = nil
    ) -> [ConfigTransferEntry] {
        ConfigTransferCatalog.switches.compactMap { item in
            if let keys, !keys.contains(item.key) { return nil }
            guard let object = defaults.object(forKey: item.key),
                  let value = ConfigTransferValue(rawObject: object),
                  value.kind == item.kind else {
                if defaults.object(forKey: item.key) == nil {
                    if let legacy = AppSettingLegacyNormalizer.mappings.first(where: { $0.canonicalKey == item.key }),
                       let rawObject = defaults.object(forKey: legacy.legacyKey),
                       let val = ConfigTransferValue(rawObject: rawObject),
                       (legacy.legacyKind == .bool && (val.kind == .bool || val.kind == .string))
                           || (legacy.legacyKind == .string && val.kind == .string),
                       let mapped = legacy.mapValue(val.encodedString) {
                        return ConfigTransferEntry(
                            switchKey: item.key,
                            value: .string(mapped)
                        )
                    }
                    if let legacyValue = legacyHomeDockValue(for: item, in: defaults) {
                        return ConfigTransferEntry(switchKey: item.key, value: legacyValue)
                    }
                }
                return nil
            }
            // 设备绑定的值（如本机自定义背景的负数索引）在别的设备上没有意义，不导出。
            if item.isDeviceLocal, !Self.isPortable(value, for: item) { return nil }
            return ConfigTransferEntry(switchKey: item.key, value: value)
        }
    }

    /// 设备绑定的值是否仍能跨设备使用。
    ///
    /// 目前只有阅读背景索引是设备绑定的：`0` 及以上的内置主题各设备编号一致，
    /// 负数索引指向本机导入的自定义主题，换个设备就可能没有或用成另一张图。
    private static func isPortable(_ value: ConfigTransferValue, for item: ConfigTransferSwitch) -> Bool {
        switch value {
        case .int(let number):
            return number >= 0
        default:
            return true
        }
    }

    /// 旧自绘悬浮导航栏偏好（已由原生标签栏替代）导出时归一成当前键；
    /// 停靠位置、自动收缩没有新对应项，不导出。
    private static func legacyHomeDockValue(
        for item: ConfigTransferSwitch,
        in defaults: UserDefaults
    ) -> ConfigTransferValue? {
        guard defaults.object(forKey: item.key) == nil else { return nil }
        switch item.key {
        case HomeDockConfiguration.dockConfigStorageKey:
            guard item.kind == .string,
                  let raw = defaults.object(forKey: HomeDockLegacyPreferences.orderKey) as? String,
                  HomeDockLegacyPreferences.isValidLegacyOrder(raw),
                  let json = HomeDockLegacyPreferences.configuration(fromLegacyOrder: raw).encodedJSONString() else {
                return nil
            }
            return .string(json)
        case HomeDockSettings.showsTextKey:
            guard item.kind == .bool,
                  let raw = defaults.object(forKey: HomeDockLegacyPreferences.displayModeKey) as? Int,
                  (0...1).contains(raw) else { return nil }
            return .bool(HomeDockLegacyPreferences.showsText(fromLegacyDisplayMode: raw))
        default:
            return nil
        }
    }

    /// 旧 `.mtskconfig` 里的旧自绘导航栏键 → 当前键取值；非法值返回 nil 由调用方拒绝整包。
    private static func legacyHomeDockTransferValue(
        for entry: ConfigTransferEntry,
        canonicalKey: String
    ) -> ConfigTransferValue? {
        switch entry.key {
        case HomeDockLegacyPreferences.orderKey:
            guard entry.kind == .string,
                  canonicalKey == HomeDockConfiguration.dockConfigStorageKey,
                  HomeDockLegacyPreferences.isValidLegacyOrder(entry.value),
                  let json = HomeDockLegacyPreferences.configuration(fromLegacyOrder: entry.value).encodedJSONString() else {
                return nil
            }
            return .string(json)
        case HomeDockLegacyPreferences.displayModeKey:
            guard entry.kind == .int,
                  canonicalKey == HomeDockSettings.showsTextKey,
                  let raw = Int(entry.value),
                  (0...1).contains(raw) else { return nil }
            return .bool(HomeDockLegacyPreferences.showsText(fromLegacyDisplayMode: raw))
        default:
            return nil
        }
    }

    /// 生成待导出的开关清单：只导出**用户真正设置过**的键。
    ///
    /// 未设置过的键不写入文件，这样在另一台设备上导入时不会把
    /// "你从没调过的默认值"固化成本地值。
    static func makePackage(
        from defaults: UserDefaults,
        limitedTo keys: Set<String>? = nil
    ) throws -> ConfigTransferPackage {
        let entries = collectCurrent(from: defaults, limitedTo: keys)
        guard !entries.isEmpty else { throw ConfigTransferError.nothingToImport }
        return ConfigTransferPackage(entries: entries)
    }

    /// 逐条校验文件内容，返回「已过滤 + 已校验」的条目与「被忽略的键」。
    static func validate(
        _ package: ConfigTransferPackage
    ) throws -> (entries: [(item: ConfigTransferSwitch, value: ConfigTransferValue)], ignoredKeys: [String]) {
        var accepted: [(item: ConfigTransferSwitch, value: ConfigTransferValue)] = []
        var ignored: [String] = []
        var seen = Set<String>()
        let presentKeys = Set(package.entries.map(\.key))

        for entry in package.entries {
            if let legacy = AppSettingLegacyNormalizer.mapping(forLegacyKey: entry.key) {
                if presentKeys.contains(legacy.canonicalKey) { continue }
                guard let item = ConfigTransferCatalog.switchesByKey[legacy.canonicalKey] else {
                    ignored.append(entry.key)
                    continue
                }
                guard seen.insert(entry.key).inserted else { continue }
                guard entry.kind.rawValue == legacy.legacyKind.rawValue,
                      let decoded = entry.decodedValue(),
                      let mapped = legacy.mapValue(decoded.encodedString) else {
                    throw ConfigTransferError.invalidValue(key: entry.key, title: item.title)
                }
                if seen.insert(item.key).inserted {
                    accepted.append((item, .string(mapped)))
                }
                continue
            }
            if let legacyCanonicalKey = HomeDockLegacyPreferences.canonicalKey(forLegacyTransferKey: entry.key) {
                if presentKeys.contains(legacyCanonicalKey) { continue }
                guard seen.insert(entry.key).inserted else { continue }
                guard let item = ConfigTransferCatalog.switchesByKey[legacyCanonicalKey],
                      let value = legacyHomeDockTransferValue(for: entry, canonicalKey: legacyCanonicalKey) else {
                    let title = ConfigTransferCatalog.switchesByKey[legacyCanonicalKey]?.title ?? entry.key
                    throw ConfigTransferError.invalidValue(key: entry.key, title: title)
                }
                if seen.insert(item.key).inserted {
                    accepted.append((item, value))
                }
                continue
            }
            // 同一键重复出现时以第一条为准，避免文件里靠重复项覆盖。
            guard seen.insert(entry.key).inserted else { continue }
            guard let item = ConfigTransferCatalog.switchesByKey[entry.key] else {
                ignored.append(entry.key)
                continue
            }
            guard entry.kind == item.kind,
                  let value = entry.decodedValue(),
                  value.kind == item.kind else {
                throw ConfigTransferError.invalidValue(key: entry.key, title: item.title)
            }
            if let validator = item.validator, !validator(value) {
                // 设备绑定的值（旧版本导出的自定义背景索引等）只跳过这一项，
                // 不因此拒绝整份文件；否则同一文件里的字号等设置也无法恢复。
                if item.isDeviceLocal {
                    ignored.append(entry.key)
                    continue
                }
                throw ConfigTransferError.invalidValue(key: entry.key, title: item.title)
            }
            accepted.append((item, value))
        }

        guard !accepted.isEmpty else { throw ConfigTransferError.nothingToImport }
        return (accepted, ignored.sorted())
    }

    /// 漫画翻页方式与反转方向联合恢复：只有 v1 旧版配置把方向编码在 `cr_pageType` 的四种旧值中。
    /// v1 且含旧值时由 `ComicPageTurnPreference` 同时推导规范模式与方向；缺少方向键时补入推导出的方向项，
    /// 让预览、实际写入与撤销快照看到同一组落盘变化。v2 起两个键相互独立：部分导出只写实际包含的键，
    /// 不推导、不改写未导出的另一半；仅含其它开关或 `card` 等新版独有值时同样原样返回。
    private static func resolvingComicPageTurnRestore(
        _ entries: [(item: ConfigTransferSwitch, value: ConfigTransferValue)],
        packageVersion: Int
    ) -> [(item: ConfigTransferSwitch, value: ConfigTransferValue)] {
        guard packageVersion <= ConfigTransferPackage.legacyComicPageTurnSemanticsVersion else { return entries }
        let pageKey = ComicReaderSettings.Key.pageTurn
        let reverseKey = ComicReaderSettings.Key.reversePageTurnDirection
        guard let pageIndex = entries.firstIndex(where: { $0.item.key == pageKey }),
              case .string(let storedMode) = entries[pageIndex].value,
              ComicPageTurnPreference.legacyStoredValues.contains(storedMode) else { return entries }
        let reverseIndex = entries.firstIndex(where: { $0.item.key == reverseKey })
        let explicitReversed: Bool?
        if let reverseIndex, case .bool(let value) = entries[reverseIndex].value {
            explicitReversed = value
        } else {
            explicitReversed = nil
        }
        let preference = ComicPageTurnPreference(storedMode: storedMode, storedReversed: explicitReversed)
        var resolved = entries
        resolved[pageIndex].value = .string(preference.mode.rawValue)
        let directionValue = ConfigTransferValue.bool(preference.reversesDirection)
        if let reverseIndex {
            resolved[reverseIndex].value = directionValue
        } else if let item = ConfigTransferCatalog.switchesByKey[reverseKey] {
            resolved.insert((item: item, value: directionValue), at: pageIndex + 1)
        }
        return resolved
    }

    /// 对比文件与当前设置，得到导入预览。**不写入任何东西。**
    static func preview(
        _ package: ConfigTransferPackage,
        against defaults: UserDefaults,
        fileName: String
    ) throws -> ConfigTransferPreview {
        let (validatedEntries, ignored) = try validate(package)
        let entries = resolvingComicPageTurnRestore(validatedEntries, packageVersion: package.version)
        let differences = entries.map { entry -> ConfigTransferDifference in
            let local = defaults.object(forKey: entry.item.key).flatMap(ConfigTransferValue.init(rawObject:))
            let change: ConfigTransferDifference.Change
            if let local, local == entry.value {
                change = .unchanged
            } else if local == nil {
                change = .added
            } else {
                change = .changed
            }
            return ConfigTransferDifference(
                key: entry.item.key,
                title: entry.item.title,
                group: entry.item.group,
                change: change,
                incoming: entry.value,
                local: local
            )
        }
        return ConfigTransferPreview(
            fileName: fileName,
            exportedAt: package.exportedAt,
            sourceAppVersion: package.appVersion,
            differences: differences,
            ignoredKeys: ignored
        )
    }

    /// 应用配置。
    ///
    /// - Parameter package: 已通过 `validate` 的文件内容。
    /// - Parameter selectedKeys: 用户在预览里勾选的键；`nil` 表示全部。
    ///   未被勾选的键保持本机原值不动。
    /// - Parameter defaults: 目标存储。
    /// - Returns: 实际写入数量与撤销快照。
    @discardableResult
    static func apply(
        _ package: ConfigTransferPackage,
        to defaults: UserDefaults,
        selectedKeys: Set<String>? = nil
    ) throws -> ConfigTransferImportResult {
        let (validatedEntries, _) = try validate(package)
        let sourceHadReverseDirection = validatedEntries.contains {
            $0.item.key == ComicReaderSettings.Key.reversePageTurnDirection
        }
        let entries = resolvingComicPageTurnRestore(validatedEntries, packageVersion: package.version)
        var targets = selectedKeys.map { keys in entries.filter { keys.contains($0.item.key) } } ?? entries
        // v1 旧包的方向由翻页方式本身决定、没有独立方向项：只要导入选择了翻页方式，
        // 就必须同时写入推导方向；只勾选其它设置项时不追加方向项。v2 新包没有追加的方向项。
        if !sourceHadReverseDirection,
           targets.contains(where: { $0.item.key == ComicReaderSettings.Key.pageTurn }),
           !targets.contains(where: { $0.item.key == ComicReaderSettings.Key.reversePageTurnDirection }),
           let derivedDirection = entries.first(where: {
               $0.item.key == ComicReaderSettings.Key.reversePageTurnDirection
           }) {
            targets.append(derivedDirection)
        }
        guard !targets.isEmpty else { throw ConfigTransferError.nothingToImport }
        if targets.contains(where: { Self.isWebDAVAccountSetting($0.item.key) }) {
            WebDAVCredentialStore.rememberLegacyScope(in: defaults)
        }

        var undo: [String: ConfigTransferValue?] = [:]
        var written = 0
        var skipped = 0

        // 安全约束：统一经由 `WebDAVConnectionChangeGuard` 计算连接变更并前置暂停自动上传与清理旧调度时间。
        let preImportAutoSync = defaults.object(forKey: "webdav.autoSync").flatMap(ConfigTransferValue.init(rawObject:))
        let preImportLastAutoSyncAt = defaults.object(forKey: "webdav.lastAutoSyncAt").flatMap(ConfigTransferValue.init(rawObject:))
        let preImportEndpoint = defaults.object(forKey: "webdav.endpoint").flatMap(ConfigTransferValue.init(rawObject:))
        let preImportUsername = defaults.object(forKey: "webdav.username").flatMap(ConfigTransferValue.init(rawObject:))
        let incomingEndpoint = targets.first(where: { $0.item.key == "webdav.endpoint" }).flatMap { entry -> String? in
            if case .string(let s) = entry.value { return s }; return nil
        }
        let incomingUsername = targets.first(where: { $0.item.key == "webdav.username" }).flatMap { entry -> String? in
            if case .string(let s) = entry.value { return s }; return nil
        }
        let touchesWebDAVAccount = targets.contains(where: { Self.isWebDAVAccountSetting($0.item.key) })
        let webDAVPlan = touchesWebDAVAccount
            ? WebDAVConnectionChangeGuard.evaluate(endpoint: incomingEndpoint, username: incomingUsername, in: defaults)
            : nil
        let webDAVTargetChanged = webDAVPlan?.targetChanged == true

        if webDAVTargetChanged {
            undo["webdav.autoSync"] = preImportAutoSync
            undo["webdav.lastAutoSyncAt"] = preImportLastAutoSyncAt
            let hadNonFalseAutoSync = defaults.object(forKey: "webdav.autoSync") as? Bool != false
            let hadLastSync = defaults.object(forKey: "webdav.lastAutoSyncAt") != nil
            _ = WebDAVConnectionChangeGuard.applyConnectionChange(
                endpoint: incomingEndpoint,
                username: incomingUsername,
                writeFalseAutoSyncWhenUnset: true,
                in: defaults,
                scheduleWhenStandard: false
            )
            if hadNonFalseAutoSync { written += 1 }
            if hadLastSync { written += 1 }
        }

        for entry in targets {
            // 连接目标已实质变更时，自动上传已前置关闭且新地址/用户名已按统一顺序写入，忽略同包 `webdav.autoSync`。
            if webDAVTargetChanged && entry.item.key == "webdav.autoSync" {
                skipped += 1
                continue
            }
            if webDAVTargetChanged && (entry.item.key == "webdav.endpoint" || entry.item.key == "webdav.username") {
                let prior = entry.item.key == "webdav.endpoint" ? preImportEndpoint : preImportUsername
                if prior != entry.value {
                    undo[entry.item.key] = prior
                    written += 1
                } else {
                    skipped += 1
                }
                continue
            }
            let current = defaults.object(forKey: entry.item.key).flatMap(ConfigTransferValue.init(rawObject:))
            let legacyKey = AppSettingLegacyNormalizer.legacyKey(forCanonicalKey: entry.item.key)
                ?? HomeDockLegacyPreferences.legacyTransferKey(forCanonicalKey: entry.item.key)
            let hasLegacy = legacyKey.map { defaults.object(forKey: $0) != nil } ?? false
            let currentLegacy = hasLegacy
                ? legacyKey.flatMap { defaults.object(forKey: $0).flatMap(ConfigTransferValue.init(rawObject:)) }
                : nil
            if current == entry.value {
                if let legacyKey, hasLegacy {
                    if let currentLegacy { undo[legacyKey] = currentLegacy }
                    defaults.removeObject(forKey: legacyKey)
                    written += 1
                } else {
                    skipped += 1
                }
                continue
            }
            undo[entry.item.key] = current
            entry.value.write(to: defaults, forKey: entry.item.key)
            if entry.item.key == ICloudBackupController.includeBooksKey,
               case .bool(let includeBooks) = entry.value,
               let previousSelected = ICloudBackupController.applyLegacyIncludeLocalBooks(includeBooks, in: defaults),
               let encodedPrevious = try? JSONEncoder().encode(previousSelected) {
                undo[ICloudBackupController.selectedItemsKey] = .data(encodedPrevious)
            }
            if let legacyKey, hasLegacy {
                if let currentLegacy { undo[legacyKey] = currentLegacy }
                defaults.removeObject(forKey: legacyKey)
            }
            written += 1
        }
        defaults.synchronize()

        if written > 0 || webDAVTargetChanged {
            NotificationCenter.default.post(
                name: .appConfigurationDidImport,
                object: nil,
                userInfo: [defaultsUserInfoKey: defaults]
            )
        }
        return ConfigTransferImportResult(writtenCount: written, skippedCount: skipped, undoSnapshot: undo)
    }

    /// 撤销一次导入：把每个键还原成导入前的值；原本不存在的键则移除。
    /// 先恢复服务器/用户名等其他键，最后再恢复 `webdav.autoSync`，避免自动备份开关在新地址仍未回退时被重新打开。
    static func revert(undoSnapshot: [String: ConfigTransferValue?], in defaults: UserDefaults) {
        if undoSnapshot.keys.contains(where: Self.isWebDAVAccountSetting) {
            WebDAVCredentialStore.rememberLegacyScope(in: defaults)
        }
        for (key, value) in undoSnapshot where key != "webdav.autoSync" {
            if key == ICloudBackupController.selectedItemsKey {
                if case .data(let rawData) = value,
                   let previousItems = try? JSONDecoder().decode([String].self, from: rawData) {
                    defaults.set(previousItems, forKey: key)
                } else if value == nil {
                    defaults.removeObject(forKey: key)
                }
                continue
            }
            if let value {
                value.write(to: defaults, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        if let autoSyncEntry = undoSnapshot["webdav.autoSync"] {
            if let autoSyncEntry {
                autoSyncEntry.write(to: defaults, forKey: "webdav.autoSync")
            } else {
                defaults.removeObject(forKey: "webdav.autoSync")
            }
        }
        defaults.synchronize()
        if !undoSnapshot.isEmpty {
            NotificationCenter.default.post(
                name: .appConfigurationDidImport,
                object: nil,
                userInfo: [defaultsUserInfoKey: defaults]
            )
        }
    }

    /// 清除清单里所有已登记开关的自定义值，让它们回到 App 当前默认值。
    /// 新安装下改为开启的键写入当前默认值，其余键删除后使用运行时兜底值。
    ///
    /// 只处理配置白名单里的键：书籍、书源、进度、书签、登录凭据等其它 UserDefaults
    /// 数据不受影响。返回实际被重置的键数量。
    @discardableResult
    static func resetToDefaults(in defaults: UserDefaults) -> Int {
        WebDAVCredentialStore.rememberLegacyScope(in: defaults)
        let replacements = AppInstallDefaults.currentValues
        var changed = 0
        for item in ConfigTransferCatalog.switches {
            let current = defaults.object(forKey: item.key).flatMap(ConfigTransferValue.init(rawObject:))
            if let replacement = replacements[item.key] {
                guard current != replacement else { continue }
                replacement.write(to: defaults, forKey: item.key)
                changed += 1
            } else {
                guard current != nil else { continue }
                defaults.removeObject(forKey: item.key)
                changed += 1
            }
        }
        for mapping in AppSettingLegacyNormalizer.mappings where defaults.object(forKey: mapping.legacyKey) != nil {
            defaults.removeObject(forKey: mapping.legacyKey)
            changed += 1
        }
        for key in HomeDockLegacyPreferences.allKeys where defaults.object(forKey: key) != nil {
            defaults.removeObject(forKey: key)
            changed += 1
        }
        if defaults.object(forKey: ICloudBackupController.selectedItemsKey) != nil {
            defaults.removeObject(forKey: ICloudBackupController.selectedItemsKey)
            changed += 1
        }
        defaults.synchronize()

        if changed > 0 {
            NotificationCenter.default.post(
                name: .appConfigurationDidReset,
                object: nil,
                userInfo: [defaultsUserInfoKey: defaults]
            )
        }
        return changed
    }
    /// 把偏好恢复成新安装状态，但保留书籍内容、凭据和官方试听额度。
    /// 调用方随后退出 App，让所有内存中的设置仓库在下次冷启动按默认值重建。
    @discardableResult
    static func resetAllSettingsToInstallDefaults(
        in defaults: UserDefaults,
        domainName: String = Bundle.main.bundleIdentifier ?? ""
    ) -> Int {
        // 在清空偏好前记录当前 WebDAV 账号范围，并随「仅重置设置」保留；
        // 否则重置后先用空地址/用户名初始化会把范围记为空，原账号再也迁移不到旧密码。
        WebDAVCredentialStore.rememberLegacyScope(in: defaults)
        let domain = !domainName.isEmpty ? defaults.persistentDomain(forName: domainName) : nil
        let keys = Set(domain?.keys ?? defaults.dictionaryRepresentation().keys)
        var removed = 0
        for key in keys where !isPreservedContentKey(key) {
            guard defaults.object(forKey: key) != nil else { continue }
            defaults.removeObject(forKey: key)
            removed += 1
        }
        defaults.removeObject(forKey: AppInstallDefaults.profileKey)
        AppInstallDefaults.applyIfNeeded(defaults: defaults, legacyInstallExists: false)
        defaults.synchronize()
        if defaults === UserDefaults.standard, let cacheDefaults = UserDefaults(suiteName: "xbs.jscache") {
            cacheDefaults.removePersistentDomain(forName: "xbs.jscache")
            cacheDefaults.synchronize()
        }
        NotificationCenter.default.post(
            name: .appConfigurationDidReset,
            object: nil,
            userInfo: [defaultsUserInfoKey: defaults]
        )
        return removed
    }

    private static func isPreservedContentKey(_ key: String) -> Bool {
        if key == "tr_speechHTTPAuthToken"
            || key == "mtsk.search.history"
            || key == "reader.bookmarks"
            || key == "mtsk.detailRequestURL.v1"
            || key == "com.mtsk.speech.official_listening_quota.v1"
            || key == WebDAVCredentialStore.legacyScopeKey {
            return true
        }
        return key.hasPrefix("rss.")
            || key.hasPrefix("mtsk.cookie.")
            || key.hasPrefix("mtsk.opaque.cookie.")
            || key.hasPrefix("mtsk.login.")
    }

    private static func isWebDAVAccountSetting(_ key: String) -> Bool {
        key == "webdav.endpoint" || key == "webdav.username"
    }
}

// MARK: - 通知

extension Notification.Name {
    /// 配置被导入（或被撤销）后广播。
    ///
    /// `@AppStorage` 的视图会自己刷新，但后台调度器（WebDAV / 书架刷新 / 皮肤）
    /// 不会——它们需要监听这个通知重读设置。
    static let appConfigurationDidImport = Notification.Name("mtsk.configuration.didImport")

    /// 配置被恢复为默认值后广播，让后台调度器按默认设置重新安排任务。
    static let appConfigurationDidReset = Notification.Name("mtsk.configuration.didReset")
}
