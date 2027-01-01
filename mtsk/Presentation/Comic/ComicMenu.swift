//
//  ComicMenu.swift
//  mtsk
//
//  漫画阅读器的菜单条目、分区配置与「自定义菜单」整理器。
//  与文字阅读器的「更多 / 底部菜单」同一套做法：条目池由代码给定，用户决定每一项是否显示、
//  以什么顺序显示；配置立即写入 UserDefaults（`comic.menu.configuration.v1`），随设置一起备份与恢复。
//  分区固定：底栏放高频入口（目录、翻页、缓存、设置、换源），「更多」放阅读开关与离线动作
//  （双页、超分、横屏、下载、加入书架、刷新当前章、批量缓存、自定义菜单）。
//

import SwiftUI

/// 菜单分区：底栏工具行与顶栏「更多」面板。
enum ComicMenuZone: String, CaseIterable, Identifiable, Hashable, Sendable {
    case bottom
    case more

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bottom: return "底部菜单"
        case .more: return "更多菜单"
        }
    }
}

/// 漫画阅读器的全部菜单条目。
///
/// 分区固定：一个条目只属于底栏或「更多」之一，用户在自己的分区里启用、隐藏与排序。
/// 顺序即枚举顺序，也就是默认顺序。
enum ComicMenuItem: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    // 底栏
    case catalog
    case pageTurn
    case cache
    case settings
    case sourceSwitch
    // 更多
    case spread
    case upscale
    case landscape
    case download
    case bookshelf
    case refresh
    case batchCache
    case customize

    var id: String { rawValue }

    var zone: ComicMenuZone {
        switch self {
        case .catalog, .pageTurn, .cache, .settings, .sourceSwitch: return .bottom
        case .spread, .upscale, .landscape, .download, .bookshelf, .refresh, .batchCache, .customize: return .more
        }
    }

    var title: String {
        switch self {
        case .catalog: return "目录"
        case .pageTurn: return "翻页"
        case .cache: return "缓存"
        case .settings: return "设置"
        case .sourceSwitch: return "换源"
        case .spread: return "双页阅读"
        case .upscale: return "超分"
        case .landscape: return "横屏阅读"
        case .download: return "下载"
        case .bookshelf: return String(localized: "加入书架")
        case .refresh: return "刷新当前章"
        case .batchCache: return "批量缓存"
        case .customize: return "自定义菜单"
        }
    }

    /// 经典皮肤底栏位图资源名（选中态为同名前缀加 `_hl`）；非底栏条目为空串。
    var assetName: String {
        switch self {
        case .catalog: return "target_mulu"
        case .cache: return "target_yudu"
        case .settings: return "target_zihao"
        case .sourceSwitch: return "target_shuaxin"
        case .pageTurn: return "target_fanye"
        case .spread, .upscale, .landscape, .download, .bookshelf, .refresh, .batchCache, .customize: return ""
        }
    }

    var selectedAssetName: String { assetName + "_hl" }

    /// 纸墨皮肤用文字代替图标（仅「设置」用 “A”），其余按资源名或 SF Symbol 解析。
    var inkText: String? { self == .settings ? "A" : nil }

    var systemImage: String {
        switch self {
        case .catalog: return "list.bullet"
        case .pageTurn: return "book.pages"
        case .cache: return "arrow.down.circle"
        case .settings: return "textformat.size"
        case .sourceSwitch: return "arrow.triangle.2.circlepath"
        case .spread: return "rectangle.split.2x1"
        case .upscale: return "sparkles"
        case .landscape: return "rectangle.landscape"
        case .download: return "square.and.arrow.down"
        case .bookshelf: return "plus"
        case .refresh: return "arrow.clockwise"
        case .batchCache: return "square.stack.3d.down.right"
        case .customize: return "slider.horizontal.3"
        }
    }

    var isDefaultEnabled: Bool { true }
}

/// 宿主能力：决定哪些条目在当前这本书、这个格式下真的可用。
/// 不可用的条目不进场（既不渲染，也不出现在管理面板里），避免出现点了没反应的入口。
struct ComicMenuAvailability {
    var showsPageTurn = true
    var showsCache = true
    var showsSourceSwitch = true
    /// 下载复用离线缓存管线，只有能按章缓存的在线漫画才有。
    var showsDownload = true
    /// 双页只对平移与卡片生效，滚动翻页下没有意义。
    var showsSpreads = true
    var showsUpscale = true
    var showsBookshelf = false
    var showsRefresh = true
    var showsBatchCache = true

    func allows(_ item: ComicMenuItem) -> Bool {
        switch item {
        case .catalog, .settings, .landscape, .customize: return true
        case .pageTurn: return showsPageTurn
        case .cache: return showsCache
        case .sourceSwitch: return showsSourceSwitch
        case .download: return showsDownload
        case .spread: return showsSpreads
        case .upscale: return showsUpscale
        case .bookshelf: return showsBookshelf
        case .refresh: return showsRefresh
        case .batchCache: return showsBatchCache
        }
    }
}

/// 漫画菜单配置：每个分区内已显示项在前、隐藏项在后，各自保留自定义顺序。
/// 立即写入 UserDefaults，并随设置一起备份与恢复。
struct ComicMenuConfiguration: Codable, Equatable, Sendable {
    static let storageKey = "comic.menu.configuration.v1"

    struct Entry: Codable, Equatable, Identifiable, Sendable {
        let item: ComicMenuItem
        var isEnabled: Bool

        var id: ComicMenuItem { item }

        init(item: ComicMenuItem, isEnabled: Bool = true) {
            self.item = item
            self.isEnabled = isEnabled
        }
    }

    private(set) var entries: [Entry]

    static let `default` = ComicMenuConfiguration(
        entries: ComicMenuItem.allCases.map { Entry(item: $0, isEnabled: $0.isDefaultEnabled) }
    )

    init(entries: [Entry]) {
        self.entries = Self.normalized(entries)
    }

    private enum CodingKeys: String, CodingKey {
        case entries
    }

    private struct RawEntry: Decodable {
        let item: String
        let isEnabled: Bool
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawEntries = try container.decodeIfPresent([RawEntry].self, forKey: .entries) ?? []
        let parsed: [Entry] = rawEntries.compactMap { raw in
            guard let item = ComicMenuItem(rawValue: raw.item) else { return nil }
            return Entry(item: item, isEnabled: raw.isEnabled)
        }
        self.entries = Self.normalized(parsed)
    }

    /// 保证全部条目完整唯一、已显示项全部排在隐藏项之前；缺失的新条目按默认可见性追加到对应分区末尾。
    private static func normalized(_ raw: [Entry]) -> [Entry] {
        var seen = Set<ComicMenuItem>()
        var enabled: [Entry] = []
        var hidden: [Entry] = []
        for entry in raw where !seen.contains(entry.item) {
            seen.insert(entry.item)
            if entry.isEnabled {
                enabled.append(Entry(item: entry.item, isEnabled: true))
            } else {
                hidden.append(Entry(item: entry.item, isEnabled: false))
            }
        }
        for item in ComicMenuItem.allCases where !seen.contains(item) {
            if item.isDefaultEnabled {
                enabled.append(Entry(item: item, isEnabled: true))
            } else {
                hidden.append(Entry(item: item, isEnabled: false))
            }
        }
        return enabled + hidden
    }

    var enabledItems: [ComicMenuItem] { entries.filter(\.isEnabled).map(\.item) }
    var hiddenItems: [ComicMenuItem] { entries.filter { !$0.isEnabled }.map(\.item) }
    var enabledBottomItems: [ComicMenuItem] { enabledItems.filter { $0.zone == .bottom } }
    var enabledMoreItems: [ComicMenuItem] { enabledItems.filter { $0.zone == .more } }
    var isDefault: Bool { self == .default }

    func isEnabled(_ item: ComicMenuItem) -> Bool {
        entries.first(where: { $0.item == item })?.isEnabled ?? item.isDefaultEnabled
    }

    /// 是否允许隐藏指定项：「自定义菜单」是回到本面板的唯一入口，不能隐藏；
    /// 每个分区至少保留 1 项，否则底栏或「更多」会整个消失。
    func canDisable(_ item: ComicMenuItem) -> Bool {
        guard isEnabled(item) else { return true }
        guard item != .customize else { return false }
        let pool = enabledItems.filter { $0.zone == item.zone }
        return pool.count > 1
    }

    /// 显示或隐藏条目：隐藏项追加到候选区末尾，重新显示的项追加到已显示区末尾。
    @discardableResult
    mutating func setEnabled(_ enabled: Bool, for item: ComicMenuItem) -> Bool {
        guard let current = entries.first(where: { $0.item == item }), current.isEnabled != enabled else { return false }
        if !enabled && !canDisable(item) { return false }
        appendToEnd(item, enabled: enabled)
        return true
    }

    /// 拖动排序：把 `item` 放到 `target` 之前；目标所在分区决定拖动后显示还是隐藏。
    @discardableResult
    mutating func move(_ item: ComicMenuItem, before target: ComicMenuItem) -> Bool {
        guard item != target,
              item.zone == target.zone,
              let targetEntry = entries.first(where: { $0.item == target }),
              entries.contains(where: { $0.item == item }) else { return false }
        if !targetEntry.isEnabled && isEnabled(item) && !canDisable(item) { return false }
        let before = self
        entries.removeAll { $0.item == item }
        guard let targetIndex = entries.firstIndex(where: { $0.item == target }) else { return false }
        entries.insert(Entry(item: item, isEnabled: targetEntry.isEnabled), at: targetIndex)
        return self != before
    }

    /// 拖动到分区空白处：把 `item` 移到已显示区或候选区末尾。
    @discardableResult
    mutating func moveToEnd(_ item: ComicMenuItem, enabled: Bool) -> Bool {
        guard entries.contains(where: { $0.item == item }) else { return false }
        if !enabled && isEnabled(item) && !canDisable(item) { return false }
        let before = self
        appendToEnd(item, enabled: enabled)
        return self != before
    }

    mutating func resetToDefault() {
        self = .default
    }

    private mutating func appendToEnd(_ item: ComicMenuItem, enabled: Bool) {
        entries.removeAll { $0.item == item }
        let entry = Entry(item: item, isEnabled: enabled)
        if enabled {
            let index = entries.firstIndex(where: { !$0.isEnabled }) ?? entries.count
            entries.insert(entry, at: index)
        } else {
            entries.append(entry)
        }
    }

    func encodedJSONString() -> String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decoded(from jsonString: String?) -> Self {
        guard let jsonString,
              let data = jsonString.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(Self.self, from: data) else {
            return .default
        }
        return decoded
    }

    static func current(defaults: UserDefaults = .standard) -> Self {
        decoded(from: defaults.string(forKey: storageKey))
    }

    func save(to defaults: UserDefaults = .standard) {
        if let json = encodedJSONString() {
            defaults.set(json, forKey: Self.storageKey)
        }
    }
}

// MARK: - 自定义菜单

/// 漫画「自定义菜单」整理器：按分区复用文字阅读器的 `ReaderMenuOrganizerGrid`，
/// 一个分区一个池，轻点切换显示、长按拖动排序。
@MainActor
struct ComicMenuOrganizerContent: View {
    @AppStorage(ComicMenuConfiguration.storageKey) private var storedConfiguration = ""
    @State private var configuration: ComicMenuConfiguration = .default
    @State private var zone: ComicMenuZone = .bottom

    private var zonePool: [ComicMenuItem] { ComicMenuItem.allCases.filter { $0.zone == zone } }
    private var enabledItems: [ComicMenuItem] { zonePool.filter { configuration.isEnabled($0) } }
    private var hiddenItems: [ComicMenuItem] { zonePool.filter { !configuration.isEnabled($0) } }

    var body: some View {
        VStack(spacing: 0) {
            AppSegmentedControl(
                options: ComicMenuZone.allCases.map { (value: $0, title: $0.title) },
                selection: $zone,
                accessibilityIdentifier: "comic.menu.zone"
            )
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            ReaderMenuOrganizerGrid(
                enabledTitle: zone.title,
                enabledHint: enabledItems.count <= 1
                    ? "至少保留 1 项；轻点可隐藏，长按拖动可调整顺序。"
                    : "轻点隐藏；长按拖动可调整顺序，拖到下方候选区可隐藏。",
                enabledItems: enabledItems,
                hiddenTitle: "候选功能",
                hiddenHint: "轻点加入；长按拖动可拖回上方或调整顺序。",
                hiddenItems: hiddenItems,
                spacePrefix: "comic.menu.section.\(zone.rawValue)",
                itemIdentifierPrefix: "comic.menu.manager.item",
                emptyEnabledText: "把功能拖到这里显示",
                emptyHiddenText: { $0 ? "把功能拖到这里隐藏" : "暂无可加入的候选功能" },
                title: \.title,
                systemImage: \.systemImage,
                isLocked: { item, isEnabled in isEnabled && !configuration.canDisable(item) },
                accessibilityValue: { $0 ? "已显示" : "未显示" },
                accessibilityHint: { isEnabled, isLocked in
                    isEnabled
                        ? (isLocked ? "此项不能隐藏" : "轻点隐藏，长按拖动排序")
                        : "轻点加入，长按拖动排序"
                },
                onToggle: { item, isEnabled in
                    var next = configuration
                    guard next.setEnabled(!isEnabled, for: item) else { return }
                    apply(next)
                },
                onMoveBefore: { dragged, target in
                    var next = configuration
                    guard next.move(dragged, before: target) else { return false }
                    apply(next)
                    return true
                },
                onMoveToEnd: { dragged, enabled in
                    var next = configuration
                    guard next.moveToEnd(dragged, enabled: enabled) else { return false }
                    apply(next)
                    return true
                }
            )
        }
        .onAppear {
            configuration = ComicMenuConfiguration.decoded(from: storedConfiguration)
        }
        .onChangeCompat(of: storedConfiguration) { newValue in
            let decoded = ComicMenuConfiguration.decoded(from: newValue)
            if decoded != configuration { configuration = decoded }
        }
    }

    private func apply(_ next: ComicMenuConfiguration) {
        guard next != configuration else { return }
        configuration = next
        storedConfiguration = next.encodedJSONString() ?? ""
    }
}

/// 漫画「自定义菜单」半屏。
@MainActor
struct ComicMenuManagementSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(ComicMenuConfiguration.storageKey) private var storedConfiguration = ""

    var body: some View {
        CompatibleNavigationRoot {
            ComicMenuOrganizerContent()
                .navigationTitle("自定义菜单")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button {
                            dismiss()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.backward")
                                    .appChromeFont(size: 17, weight: .semibold)
                                Text("返回")
                                    .appChromeFont(size: 17)
                            }
                            .foregroundStyle(XiangseStyle.accent)
                        }
                        .accessibilityIdentifier("comic.menu.manager.back")
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("恢复默认") {
                            storedConfiguration = ComicMenuConfiguration.default.encodedJSONString() ?? ""
                        }
                        .foregroundStyle(XiangseStyle.accent)
                        .accessibilityIdentifier("comic.menu.manager.reset")
                    }
                }
        }
        .readerNativeSheetPresentation(.half)
    }
}
