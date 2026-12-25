import Foundation
import SwiftUI

enum DrawerMenuSection: String, CaseIterable, Codable, Identifiable, Sendable {
    case shelves, tools, more

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shelves: return String(localized: "藏书")
        case .tools: return String(localized: "工具")
        case .more: return String(localized: "更多")
        }
    }
}

enum DrawerMenuEntryID {
    static let defaultShelf = "defaultShelf"
    static let manageGroups = "manageGroups"
    static let shelfCustomization = "shelfCustomization"
    static let readingHistory = "readingHistory"
    static let siteManager = "siteManager"
    static let rssSubscriptions = "rssSubscriptions"
    static let cloudBackup = "cloudBackup"
    static let readingStats = "readingStats"
    static let cacheManagement = "cacheManagement"
    static let themeManager = "themeManager"
    static let settings = "settings"
    static let about = "about"
    static let lanReading = "lanReading"
    static let wifiTransfer = "wifiTransfer"

    static let customGroupPrefix = "customShelf."

    static func customGroup(_ groupID: String) -> String { customGroupPrefix + groupID }

    static func customGroupID(from entryID: String) -> String? {
        guard entryID.hasPrefix(customGroupPrefix) else { return nil }
        let groupID = String(entryID.dropFirst(customGroupPrefix.count))
        return groupID.isEmpty ? nil : groupID
    }
}

struct DrawerMenuEntry: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: String
    var isEnabled: Bool

    init(id: String, isEnabled: Bool = true) {
        self.id = id
        self.isEnabled = isEnabled
    }
}

/// 侧滑菜单偏好（JSON）：菜单项可位于任意分组，分组标题固定为 藏书 / 工具 / 更多。
struct DrawerMenuConfiguration: Codable, Equatable, Sendable {
    struct Section: Codable, Equatable, Identifiable, Sendable {
        let section: DrawerMenuSection
        var entries: [DrawerMenuEntry]

        var id: DrawerMenuSection { section }

        init(section: DrawerMenuSection, entries: [DrawerMenuEntry]) {
            self.section = section
            self.entries = entries
        }
    }

    enum FlatRow: Hashable, Sendable {
        case section(DrawerMenuSection)
        case entry(DrawerMenuEntry)
    }

    static let storageKey = "drawer.menu.configuration.v1"

    private static let defaultOrder: [DrawerMenuSection: [String]] = [
        .shelves: [
            DrawerMenuEntryID.defaultShelf,
            DrawerMenuEntryID.manageGroups,
            DrawerMenuEntryID.shelfCustomization
        ],
        .tools: [
            DrawerMenuEntryID.readingStats,
            DrawerMenuEntryID.readingHistory,
            DrawerMenuEntryID.siteManager,
            DrawerMenuEntryID.themeManager,
            DrawerMenuEntryID.rssSubscriptions,
            DrawerMenuEntryID.cloudBackup,
            DrawerMenuEntryID.cacheManagement,
            DrawerMenuEntryID.lanReading,
            DrawerMenuEntryID.wifiTransfer
        ],
        .more: [DrawerMenuEntryID.settings, DrawerMenuEntryID.about]
    ]

    /// 旧版默认工具顺序；仅当工具分组仍是这套未调整过的顺序时迁移到新默认顺序。
    private static let legacyToolOrder: [String] = [
        DrawerMenuEntryID.readingHistory,
        DrawerMenuEntryID.siteManager,
        DrawerMenuEntryID.rssSubscriptions,
        DrawerMenuEntryID.cloudBackup,
        DrawerMenuEntryID.readingStats,
        DrawerMenuEntryID.cacheManagement,
        DrawerMenuEntryID.themeManager
    ]

    static var fixedEntryIDs: [String] {
        DrawerMenuSection.allCases.flatMap { defaultOrder[$0] ?? [] }
    }

    /// 候选菜单默认隐藏，在编辑页开启。
    static let candidateEntryIDs: Set<String> = [
        DrawerMenuEntryID.cacheManagement,
        DrawerMenuEntryID.wifiTransfer
    ]

    /// 一次性版本迁移标记：升级历史已保存的侧滑菜单配置，默认开启「阅读统计」与「主题广场」；
    /// 置位后即使用户后续主动关闭，重启也不会再次强制开启。
    static let defaultToolsMigrationKey = "drawer.menu.migration.statsAndThemeDefault.v1"

    private(set) var sections: [Section]

    init(sections: [Section]) {
        self.sections = Self.normalized(sections)
    }

    // MARK: - 默认值

    static var standard: DrawerMenuConfiguration { standard(customGroups: []) }

    static func standard(customGroups: [BookshelfCustomGroup]) -> DrawerMenuConfiguration {
        var shelves = (defaultOrder[.shelves] ?? []).map(makeDefaultEntry)
        // 自定义分组保持原有顺序，紧跟在默认书架之后。
        shelves.insert(
            contentsOf: customGroups.map { DrawerMenuEntry(id: DrawerMenuEntryID.customGroup($0.id)) },
            at: min(1, shelves.count)
        )
        return DrawerMenuConfiguration(sections: [
            Section(section: .shelves, entries: shelves),
            Section(section: .tools, entries: (defaultOrder[.tools] ?? []).map(makeDefaultEntry)),
            Section(section: .more, entries: (defaultOrder[.more] ?? []).map(makeDefaultEntry))
        ])
    }

    private static func makeDefaultEntry(_ entryID: String) -> DrawerMenuEntry {
        DrawerMenuEntry(id: entryID, isEnabled: defaultEnabled(for: entryID))
    }

    static func defaultSection(for entryID: String) -> DrawerMenuSection {
        if DrawerMenuEntryID.customGroupID(from: entryID) != nil { return .shelves }
        return DrawerMenuSection.allCases.first { defaultOrder[$0]?.contains(entryID) == true } ?? .more
    }

    static func defaultEnabled(for entryID: String) -> Bool {
        !candidateEntryIDs.contains(entryID)
    }

    static func isKnownEntryID(_ entryID: String) -> Bool {
        fixedEntryIDs.contains(entryID) || DrawerMenuEntryID.customGroupID(from: entryID) != nil
    }

    // MARK: - 持久化

    static func current(
        customGroups: [BookshelfCustomGroup] = [],
        defaults: UserDefaults = .standard
    ) -> DrawerMenuConfiguration {
        decoded(from: defaults.string(forKey: storageKey), customGroups: customGroups)
    }

    private static func decode(_ jsonString: String?) -> DrawerMenuConfiguration? {
        guard let jsonString, let data = jsonString.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(DrawerMenuConfiguration.self, from: data)
    }

    static func decoded(
        from jsonString: String?,
        customGroups: [BookshelfCustomGroup] = []
    ) -> DrawerMenuConfiguration {
        guard let decoded = decode(jsonString) else { return standard(customGroups: customGroups) }
        return DrawerMenuConfiguration(sections: decoded.sections)
            .migratingLegacyToolOrder()
            .resolved(customGroups: customGroups)
    }

    /// 配置迁移导入前校验，拒绝无法解码的 JSON。
    static func isValidEncodedJSON(_ jsonString: String) -> Bool {
        decode(jsonString) != nil
    }

    func encodedJSONString() -> String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func save(to defaults: UserDefaults = .standard) {
        if let json = encodedJSONString() {
            defaults.set(json, forKey: Self.storageKey)
        }
    }

    /// 为升级前已持久化侧滑菜单的用户一次性开启「阅读统计」与「主题广场」。
    /// 注意：不得调用 `.resolved(customGroups: [])`，否则会清除已保存的自定义书架分组顺序与开关。
    @discardableResult
    static func migrateDefaultToolsIfNeeded(in defaults: UserDefaults = .standard) -> Bool {
        guard !defaults.bool(forKey: defaultToolsMigrationKey) else { return false }
        defer { defaults.set(true, forKey: defaultToolsMigrationKey) }

        guard let raw = defaults.string(forKey: storageKey),
              let decoded = decode(raw) else {
            return false
        }
        var migrated = DrawerMenuConfiguration(sections: decoded.sections)
            .migratingLegacyToolOrder()
        var changed = false
        for entryID in [DrawerMenuEntryID.readingStats, DrawerMenuEntryID.themeManager]
            where !migrated.isEnabled(entryID) {
            if migrated.setEnabled(true, forEntryID: entryID) {
                changed = true
            }
        }
        guard changed else { return false }
        migrated.save(to: defaults)
        return true
    }

    private func migratingLegacyToolOrder() -> DrawerMenuConfiguration {
        guard let toolsIndex = sections.firstIndex(where: { $0.section == .tools }),
              let toolsOrder = Self.defaultOrder[.tools] else { return self }
        let newToolIDs: Set<String> = [DrawerMenuEntryID.lanReading, DrawerMenuEntryID.wifiTransfer]
        let existingLegacyOrder = sections[toolsIndex].entries.map(\.id).filter { !newToolIDs.contains($0) }
        guard existingLegacyOrder == Self.legacyToolOrder else { return self }
        var migrated = self
        let entriesByID = Dictionary(uniqueKeysWithValues: migrated.sections[toolsIndex].entries.map { ($0.id, $0) })
        migrated.sections[toolsIndex].entries = toolsOrder.compactMap { entriesByID[$0] }
        return migrated
    }

    // MARK: - 归一化 / 自定义分组

    private static func normalized(_ rawSections: [Section]) -> [Section] {
        var entriesBySection: [DrawerMenuSection: [DrawerMenuEntry]] = [:]
        var seen = Set<String>()

        for section in rawSections {
            for var entry in section.entries {
                guard isKnownEntryID(entry.id), !seen.contains(entry.id) else { continue }
                if entry.id == DrawerMenuEntryID.settings { entry.isEnabled = true }
                seen.insert(entry.id)
                entriesBySection[section.section, default: []].append(entry)
            }
        }

        for entryID in fixedEntryIDs where !seen.contains(entryID) {
            entriesBySection[defaultSection(for: entryID), default: []].append(makeDefaultEntry(entryID))
        }

        return DrawerMenuSection.allCases.map { section in
            Section(section: section, entries: entriesBySection[section] ?? [])
        }
    }

    /// 移除已删除自定义分组的入口；新分组追加到藏书分组现有自定义分组之后。
    func resolved(customGroups: [BookshelfCustomGroup]) -> DrawerMenuConfiguration {
        var next = self
        let validGroupIDs = Set(customGroups.map(\.id))

        for index in next.sections.indices {
            next.sections[index].entries.removeAll { entry in
                guard let groupID = DrawerMenuEntryID.customGroupID(from: entry.id) else { return false }
                return !validGroupIDs.contains(groupID)
            }
        }

        let existingIDs = Set(next.sections.flatMap { $0.entries.map(\.id) })
        let missingEntries = customGroups.compactMap { group -> DrawerMenuEntry? in
            let entryID = DrawerMenuEntryID.customGroup(group.id)
            return existingIDs.contains(entryID) ? nil : DrawerMenuEntry(id: entryID)
        }
        if !missingEntries.isEmpty,
           let shelvesIndex = next.sections.firstIndex(where: { $0.section == .shelves }) {
            var entries = next.sections[shelvesIndex].entries
            let customIndex = entries.lastIndex(where: { DrawerMenuEntryID.customGroupID(from: $0.id) != nil })
            let defaultIndex = entries.firstIndex(where: { $0.id == DrawerMenuEntryID.defaultShelf })
            let insertIndex = max(customIndex ?? -1, defaultIndex ?? -1) + 1
            entries.insert(contentsOf: missingEntries, at: min(insertIndex, entries.count))
            next.sections[shelvesIndex].entries = entries
        }

        return DrawerMenuConfiguration(sections: next.sections)
    }

    // MARK: - 查询与修改

    var flatRows: [FlatRow] {
        sections.flatMap { [FlatRow.section($0.section)] + $0.entries.map(FlatRow.entry) }
    }

    func entry(for entryID: String) -> DrawerMenuEntry? {
        sections.flatMap(\.entries).first { $0.id == entryID }
    }

    func isEnabled(_ entryID: String) -> Bool {
        entry(for: entryID)?.isEnabled ?? true
    }

    /// 设置项始终开启；未知项返回 false。
    @discardableResult
    mutating func setEnabled(_ enabled: Bool, forEntryID entryID: String) -> Bool {
        for sectionIndex in sections.indices {
            guard let entryIndex = sections[sectionIndex].entries.firstIndex(where: { $0.id == entryID }) else {
                continue
            }
            if entryID == DrawerMenuEntryID.settings && !enabled { return false }
            sections[sectionIndex].entries[entryIndex].isEnabled = enabled
            return true
        }
        return false
    }

    /// 按打平后的编辑列表移动菜单项（分组标题行不可移动）。
    /// 菜单项归属其上方最近的分组标题；标题顺序保持固定。
    @discardableResult
    mutating func applyFlattenedMove(fromOffsets source: IndexSet, toOffset destination: Int) -> Bool {
        let original = flatRows
        let headerIndices = Set(original.indices.filter { index in
            if case .section = original[index] { return true }
            return false
        })
        guard !source.isEmpty, source.allSatisfy({ !headerIndices.contains($0) }) else { return false }

        var moved = original
        moved.move(fromOffsets: source, toOffset: destination)

        let headerOrder = moved.compactMap { row -> DrawerMenuSection? in
            if case .section(let section) = row { return section }
            return nil
        }
        guard headerOrder == DrawerMenuSection.allCases else { return false }

        var grouped: [DrawerMenuSection: [DrawerMenuEntry]] = [:]
        var current = sections.first?.section ?? .shelves
        for row in moved {
            switch row {
            case .section(let section): current = section
            case .entry(let entry): grouped[current, default: []].append(entry)
            }
        }

        sections = Self.normalized(sections.map { section in
            Section(section: section.section, entries: grouped[section.section] ?? [])
        })
        return true
    }
}
