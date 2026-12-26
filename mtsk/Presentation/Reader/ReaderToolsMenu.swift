import SwiftUI
import UniformTypeIdentifiers

/// 在线阅读器「更多」面板的内置功能（定义默认顺序、图标、标题与无障碍标识）。
enum ReaderToolsMenuItem: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case refresh
    case search
    case autoRead
    case filter
    case fanjian
    case exportTXT
    case exportEPUB
    case diagnostics
    // 默认顺序：选字工具在前，其后是重试目录与底部菜单。
    case selectionToolbar
    case retryCatalog
    case bottomMenu
    case addToBookshelf

    var id: String { rawValue }

    var title: String {
        switch self {
        case .autoRead: return String(localized: "自动阅读")
        case .refresh: return "刷新"
        case .search: return "全文搜索"
        case .filter: return "过滤"
        case .fanjian: return "繁简"
        case .exportTXT: return "TXT"
        case .exportEPUB: return "EPUB"
        case .diagnostics: return "诊断"
        case .bottomMenu: return "底部菜单"
        case .retryCatalog: return "重试目录"
        case .selectionToolbar: return "选字工具"
        case .addToBookshelf: return String(localized: "加入书架")
        }
    }

    var systemImage: String {
        switch self {
        case .autoRead: return "play.circle"
        case .refresh: return "arrow.clockwise"
        case .search: return "text.magnifyingglass"
        case .filter: return "line.3.horizontal.decrease"
        case .fanjian: return "character.book.closed"
        case .exportTXT: return "doc.text"
        case .exportEPUB: return "book"
        case .diagnostics: return "doc.on.clipboard"
        // 底部三分之一填充的矩形，表示「底部菜单」。
        case .bottomMenu: return "rectangle.bottomthird.inset.filled"
        case .retryCatalog: return "arrow.clockwise.circle"
        case .selectionToolbar: return "text.cursor"
        case .addToBookshelf: return "plus"
        }
    }

    var accessibilityIdentifier: String {
        switch self {
        case .autoRead: return "reader.autoRead.start"
        case .refresh: return "reader.toolsMenu.refresh"
        case .search: return "reader.toolsMenu.search"
        case .filter: return "reader.toolsMenu.filter"
        case .fanjian: return "reader.toolsMenu.fanjian"
        case .exportTXT: return "reader.toolsMenu.exportTXT"
        case .exportEPUB: return "reader.toolsMenu.exportEPUB"
        case .diagnostics: return "reader.toolsMenu.diagnostics"
        case .bottomMenu: return "reader.toolsMenu.bottomMenu"
        case .retryCatalog: return "reader.toolsMenu.retryCatalog"
        case .selectionToolbar: return "reader.toolsMenu.selectionToolbar"
        case .addToBookshelf: return "reader.addToBookshelf"
        }
    }
}

/// 「更多」面板功能配置：已显示项在前、隐藏项在后，各自保留自定义顺序。
/// 立即写入 UserDefaults，并随设置一起备份与恢复。
struct ReaderToolsMenuConfiguration: Codable, Equatable, Sendable {
    static let storageKey = "reader.toolsMenu.configuration.v1"
    /// 布局版本：v1 旧默认顺序里「底部菜单」在「重试目录」之前；v2 起「重试目录」在前、「底部菜单」在后；
    /// v3 起「选字工具」在「重试目录」前；v4 起「自动阅读」移到「全文搜索」后面。
    static let currentLayoutVersion = 4

    struct Entry: Codable, Equatable, Identifiable, Sendable {
        let item: ReaderToolsMenuItem
        var isEnabled: Bool

        var id: ReaderToolsMenuItem { item }

        init(item: ReaderToolsMenuItem, isEnabled: Bool = true) {
            self.item = item
            self.isEnabled = isEnabled
        }
    }

    private(set) var entries: [Entry]
    private(set) var layoutVersion: Int

    static let `default` = ReaderToolsMenuConfiguration(
        entries: ReaderToolsMenuItem.allCases.map { Entry(item: $0, isEnabled: true) }
    )

    init(entries: [Entry]) {
        self.entries = Self.normalized(entries)
        self.layoutVersion = Self.currentLayoutVersion
    }

    private enum CodingKeys: String, CodingKey {
        case entries
        case layoutVersion
    }

    private struct RawEntry: Decodable {
        let item: String
        let isEnabled: Bool
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let storedVersion = try container.decodeIfPresent(Int.self, forKey: .layoutVersion) ?? 1
        let rawEntries = try container.decodeIfPresent([RawEntry].self, forKey: .entries) ?? []
        let parsed: [Entry] = rawEntries.compactMap { raw in
            guard let item = ReaderToolsMenuItem(rawValue: raw.item) else { return nil }
            return Entry(item: item, isEnabled: raw.isEnabled)
        }
        let normalized = Self.normalized(parsed)
        var migrated = normalized
        if storedVersion < 2 {
            migrated = Self.migratingLegacyBottomMenuOrder(migrated)
        }
        if storedVersion < 3 {
            migrated = Self.migratingSelectionToolbarOrder(migrated)
        }
        if storedVersion < 4 {
            migrated = Self.migratingAutoReadOrder(migrated)
        }
        self.entries = migrated
        self.layoutVersion = Self.currentLayoutVersion
    }

    /// v1 → v2 一次性迁移：旧版保存的顺序里「底部菜单」在「重试目录」之前，
    /// 升级后把「底部菜单」移到「重试目录」后面（仅同一分区内）。
    private static func migratingLegacyBottomMenuOrder(_ entries: [Entry]) -> [Entry] {
        guard let retryIndex = entries.firstIndex(where: { $0.item == .retryCatalog }),
              let bottomIndex = entries.firstIndex(where: { $0.item == .bottomMenu }),
              bottomIndex < retryIndex,
              entries[retryIndex].isEnabled == entries[bottomIndex].isEnabled else { return entries }
        var result = entries
        let bottom = result.remove(at: bottomIndex)
        guard let movedRetryIndex = result.firstIndex(where: { $0.item == .retryCatalog }) else { return entries }
        result.insert(bottom, at: movedRetryIndex + 1)
        return result
    }

    /// v2 → v3 一次性迁移：把「选字工具」移到「重试目录」前面（仅同一分区内）。
    /// 迁移后写入 v3，之后的用户自定义顺序不再改动。
    private static func migratingSelectionToolbarOrder(_ entries: [Entry]) -> [Entry] {
        guard let toolbarIndex = entries.firstIndex(where: { $0.item == .selectionToolbar }),
              let retryIndex = entries.firstIndex(where: { $0.item == .retryCatalog }),
              toolbarIndex > retryIndex,
              entries[retryIndex].isEnabled == entries[toolbarIndex].isEnabled else { return entries }
        var result = entries
        let toolbar = result.remove(at: toolbarIndex)
        guard let movedRetryIndex = result.firstIndex(where: { $0.item == .retryCatalog }) else { return entries }
        result.insert(toolbar, at: movedRetryIndex)
        return result
    }

    /// v3 → v4 一次性迁移：把「自动阅读」移到「全文搜索」后面（仅同一分区内）。
    /// 迁移后写入 v4，之后的用户自定义顺序不再改动。
    private static func migratingAutoReadOrder(_ entries: [Entry]) -> [Entry] {
        guard let readIndex = entries.firstIndex(where: { $0.item == .autoRead }),
              let searchIndex = entries.firstIndex(where: { $0.item == .search }),
              readIndex < searchIndex,
              entries[searchIndex].isEnabled == entries[readIndex].isEnabled else { return entries }
        var result = entries
        let read = result.remove(at: readIndex)
        guard let movedSearchIndex = result.firstIndex(where: { $0.item == .search }) else { return entries }
        result.insert(read, at: movedSearchIndex + 1)
        return result
    }

    /// 保证全部功能完整唯一、已显示项全部排在隐藏项之前；缺失的新功能默认显示在已显示区末尾。
    private static func normalized(_ raw: [Entry]) -> [Entry] {
        var seen = Set<ReaderToolsMenuItem>()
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
        for item in ReaderToolsMenuItem.allCases where !seen.contains(item) {
            enabled.append(Entry(item: item, isEnabled: true))
        }
        return enabled + hidden
    }

    var enabledItems: [ReaderToolsMenuItem] { entries.filter(\.isEnabled).map(\.item) }
    var hiddenItems: [ReaderToolsMenuItem] { entries.filter { !$0.isEnabled }.map(\.item) }
    var isDefault: Bool { self == .default }

    func isEnabled(_ item: ReaderToolsMenuItem) -> Bool {
        entries.first(where: { $0.item == item })?.isEnabled ?? true
    }

    /// 显示或隐藏功能：隐藏项追加到候选区末尾，重新显示的项追加到已显示区末尾。
    mutating func setEnabled(_ enabled: Bool, for item: ReaderToolsMenuItem) {
        guard let current = entries.first(where: { $0.item == item }), current.isEnabled != enabled else { return }
        appendToEnd(item, enabled: enabled)
    }

    /// 拖动排序：把 `item` 放到 `target` 之前；目标所在分区决定拖动后立即显示还是隐藏。
    mutating func move(_ item: ReaderToolsMenuItem, before target: ReaderToolsMenuItem) {
        guard item != target,
              let targetEntry = entries.first(where: { $0.item == target }),
              entries.contains(where: { $0.item == item }) else { return }
        entries.removeAll { $0.item == item }
        guard let targetIndex = entries.firstIndex(where: { $0.item == target }) else { return }
        entries.insert(Entry(item: item, isEnabled: targetEntry.isEnabled), at: targetIndex)
    }

    /// 拖动到分区空白处：把 `item` 移到已显示区或候选区末尾。
    mutating func moveToEnd(_ item: ReaderToolsMenuItem, enabled: Bool) {
        guard entries.contains(where: { $0.item == item }) else { return }
        appendToEnd(item, enabled: enabled)
    }

    mutating func resetToDefault() {
        self = .default
    }

    private mutating func appendToEnd(_ item: ReaderToolsMenuItem, enabled: Bool) {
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

/// 在线阅读器「更多」面板：按配置的显示项与顺序渲染，底部提供「管理」入口。
struct ReaderToolsToolbarPanel: View {
    let canStartAutoRead: Bool
    let onAutoRead: () -> Void
    let onRefresh: () -> Void
    let onSearch: () -> Void
    let onFilter: () -> Void
    let onFanjian: () -> Void
    let onExportTXT: () -> Void
    let onExportEPUB: () -> Void
    let onDiagnostics: () -> Void
    let onRetryCatalog: () -> Void
    let onAddToBookshelf: () -> Void
    let isPersistedBookshelfEntry: Bool
    let isAddingToBookshelf: Bool
    let isSwitchingSource: Bool

    @AppStorage(ReaderToolsMenuConfiguration.storageKey) private var storedConfiguration = ""
    @State private var activeManager: ManagerSheet?

    /// 「更多」面板可弹出的管理页：功能管理（本面板）、底部菜单管理与选字工具管理。
    private enum ManagerSheet: String, Identifiable {
        case tools
        case bottomMenu
        case selectionToolbar

        var id: String { rawValue }
    }

    private var configuration: ReaderToolsMenuConfiguration {
        ReaderToolsMenuConfiguration.decoded(from: storedConfiguration)
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 4)

    var body: some View {
        // Outer overlay owns the only scroller; this content lays out flat.
        VStack(spacing: 0) {
            let enabledItems = configuration.enabledItems
            if enabledItems.isEmpty {
                Text("已隐藏全部功能，点「管理」可重新显示")
                    .appChromeFont(size: 13)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.56))
                    .frame(maxWidth: .infinity, minHeight: 66)
            } else {
                LazyVGrid(columns: columns, spacing: 0) {
                    ForEach(enabledItems) { item in
                        actionButton(for: item)
                    }
                }
                .padding(.vertical, AppSpacing.small)
            }

            ReaderToolbarTextButton(title: "管理", isSelected: false) {
                AppHaptics.light()
                activeManager = .tools
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .accessibilityIdentifier("reader.toolsMenu.manage")
        }
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ReadingChromeStyle.wellFill)
                .frame(height: 1)
        }
        .sheet(item: $activeManager) { manager in
            switch manager {
            case .tools:
                ReaderToolsMenuManagementSheet()
            case .bottomMenu:
                ReaderBottomMenuManagementSheet()
            case .selectionToolbar:
                CompatibleNavigationRoot {
                    ReaderSelectionMenuEditorView(showsDoneButton: true)
                }
            }
        }
    }

    private func actionButton(for item: ReaderToolsMenuItem) -> some View {
        let button: ReaderToolbarActionButton
        switch item {
        case .autoRead:
            button = ReaderToolbarActionButton(title: item.title, systemImage: item.systemImage, action: onAutoRead)
        case .refresh:
            button = ReaderToolbarActionButton(title: item.title, systemImage: item.systemImage, action: onRefresh)
        case .search:
            button = ReaderToolbarActionButton(title: item.title, systemImage: item.systemImage, action: onSearch)
        case .filter:
            button = ReaderToolbarActionButton(title: item.title, systemImage: item.systemImage, action: onFilter)
        case .fanjian:
            button = ReaderToolbarActionButton(title: item.title, systemImage: item.systemImage, action: onFanjian)
        case .exportTXT:
            button = ReaderToolbarActionButton(title: item.title, systemImage: item.systemImage, action: onExportTXT)
        case .exportEPUB:
            button = ReaderToolbarActionButton(title: item.title, systemImage: item.systemImage, action: onExportEPUB)
        case .diagnostics:
            button = ReaderToolbarActionButton(title: item.title, systemImage: item.systemImage, action: onDiagnostics)
        case .bottomMenu:
            button = ReaderToolbarActionButton(title: item.title, systemImage: item.systemImage, action: {
                AppHaptics.light()
                activeManager = .bottomMenu
            })
        case .retryCatalog:
            button = ReaderToolbarActionButton(title: item.title, systemImage: item.systemImage, action: onRetryCatalog)
        case .selectionToolbar:
            button = ReaderToolbarActionButton(title: item.title, systemImage: item.systemImage, action: {
                AppHaptics.light()
                activeManager = .selectionToolbar
            })
        case .addToBookshelf:
            button = ReaderToolbarActionButton(
                title: bookshelfActionTitle,
                systemImage: bookshelfActionSystemImage,
                action: onAddToBookshelf
            )
        }
        return button
            .accessibilityIdentifier(item.accessibilityIdentifier)
            .disabled((item == .autoRead && !canStartAutoRead)
                || (item == .addToBookshelf && (isPersistedBookshelfEntry || isAddingToBookshelf || isSwitchingSource)))
    }

    private var bookshelfActionTitle: String {
        if isPersistedBookshelfEntry { return String(localized: "已加入书架") }
        if isAddingToBookshelf { return String(localized: "正在加入…") }
        return String(localized: "加入书架")
    }

    private var bookshelfActionSystemImage: String {
        isPersistedBookshelfEntry ? "checkmark" : "plus"
    }
}

/// 「更多」功能管理半屏：上方为已显示功能矩阵，下方为隐藏的候选区。
/// 轻点功能可隐藏/重新显示；长按拖动可在区内排序，或在两个分区之间来回拖动。
struct ReaderToolsMenuManagementSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(ReaderToolsMenuConfiguration.storageKey) private var storedConfiguration = ""
    @State private var configuration: ReaderToolsMenuConfiguration = .default
    @State private var draggingItem: ReaderToolsMenuItem?
    @State private var dropTargetItem: ReaderToolsMenuItem?
    @State private var sectionDropTarget: Bool?
    @State private var enabledTileFrames: [String: CGRect] = [:]
    @State private var hiddenTileFrames: [String: CGRect] = [:]

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)

    private func sectionSpaceName(_ isEnabled: Bool) -> String {
        isEnabled ? "reader.toolsMenu.section.enabled" : "reader.toolsMenu.section.hidden"
    }

    private func tileFrames(for isEnabled: Bool, items: [ReaderToolsMenuItem]) -> [ReaderToolsMenuItem: CGRect] {
        let raw = isEnabled ? enabledTileFrames : hiddenTileFrames
        var frames: [ReaderToolsMenuItem: CGRect] = [:]
        for item in items {
            if let rect = raw[item.rawValue] { frames[item] = rect }
        }
        return frames
    }

    var body: some View {
        CompatibleNavigationRoot {
            VStack(spacing: 0) {
                AppChromeBar(title: "管理更多功能", leading: {
                    Button("关闭") { dismiss() }
                        .buttonStyle(AppPressableButtonStyle())
                        .appChromeFont(size: 16, weight: .regular)
                        .foregroundStyle(XiangseStyle.accent)
                        .frame(minWidth: 44, minHeight: AppControlMetrics.minimumTouchTarget)
                        .accessibilityIdentifier("reader.toolsMenu.manager.close")
                }, trailing: {
                    Button("恢复默认") {
                        AppHaptics.light()
                        apply(.default)
                    }
                    .buttonStyle(AppPressableButtonStyle())
                    .appChromeFont(size: 15, weight: .regular)
                    .foregroundStyle(configuration.isDefault ? Color.secondary : XiangseStyle.accent)
                    .disabled(configuration.isDefault)
                    .frame(minWidth: 44, minHeight: AppControlMetrics.minimumTouchTarget)
                    .accessibilityIdentifier("reader.toolsMenu.manager.reset")
                })
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        toolSection(
                            title: "已显示的功能",
                            hint: "轻点隐藏；长按拖动可调整顺序，拖到下方候选区可隐藏。",
                            isEnabled: true,
                            items: configuration.enabledItems
                        )
                        toolSection(
                            title: "候选区（已隐藏）",
                            hint: "轻点重新显示；长按拖动可拖回上方。",
                            isEnabled: false,
                            items: configuration.hiddenItems
                        )
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 24)
                }
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .hidesNavigationBarCompat(isNavigationRoot: true)
        }
        .tint(XiangseStyle.accent)
        .modifier(ReaderToolsMenuSheetDetents())
        .onAppear {
            configuration = ReaderToolsMenuConfiguration.decoded(from: storedConfiguration)
        }
        .onChangeCompat(of: storedConfiguration) { newValue in
            let decoded = ReaderToolsMenuConfiguration.decoded(from: newValue)
            if decoded != configuration { configuration = decoded }
        }
        .onDisappear {
            draggingItem = nil
            dropTargetItem = nil
            sectionDropTarget = nil
        }
    }

    private func toolSection(
        title: String,
        hint: String,
        isEnabled: Bool,
        items: [ReaderToolsMenuItem]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.headline)
                Spacer(minLength: 8)
                Text("\(items.count) 项")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(hint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if items.isEmpty {
                emptyDropZone(isEnabled: isEnabled)
            } else {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(items) { item in
                        tile(item, isEnabled: isEnabled)
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(.secondarySystemGroupedBackground))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            sectionDropTarget == isEnabled && draggingItem != nil
                                ? XiangseStyle.accent
                                : Color.clear,
                            lineWidth: 1.5
                        )
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .coordinateSpace(name: sectionSpaceName(isEnabled))
        .onPreferenceChange(ReaderMenuTileFramesKey.self) { frames in
            if isEnabled {
                enabledTileFrames = frames
            } else {
                hiddenTileFrames = frames
            }
        }
        .onDrop(of: [.plainText], delegate: ReaderMenuSectionDropDelegate(
            isEnabled: isEnabled,
            tileFrames: tileFrames(for: isEnabled, items: items),
            draggingItem: $draggingItem,
            dropTargetItem: $dropTargetItem,
            sectionDropTarget: $sectionDropTarget,
            moveBefore: moveByDrag,
            moveToEnd: moveToEndByDrag
        ))
    }

    private func tile(_ item: ReaderToolsMenuItem, isEnabled: Bool) -> some View {
        let isDropTarget = dropTargetItem == item
        return Button {
            AppHaptics.light()
            var next = configuration
            next.setEnabled(!next.isEnabled(item), for: item)
            apply(next)
        } label: {
            VStack(spacing: 6) {
                Image(systemName: item.systemImage)
                    .font(.system(size: 21, weight: .regular))
                    .frame(width: 30, height: 30)
                Text(item.title)
                    .font(.system(size: 12, weight: .regular))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 72)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isEnabled ? XiangseStyle.accent.opacity(0.12) : Color(.tertiarySystemFill))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isDropTarget
                            ? XiangseStyle.accent
                            : (isEnabled ? XiangseStyle.accent.opacity(0.3) : Color.clear),
                        lineWidth: isDropTarget ? 2 : 1
                    )
            )
            .overlay(alignment: .topTrailing) {
                Image(systemName: isEnabled ? "minus.circle.fill" : "plus.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isEnabled ? XiangseStyle.accent : Color.secondary.opacity(0.8))
                    .padding(5)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityValue(isEnabled ? "已显示" : "已隐藏")
        .accessibilityIdentifier("reader.toolsMenu.manager.item.\(item.rawValue)")
        .onDrag {
            draggingItem = item
            return NSItemProvider(object: item.rawValue as NSString)
        }
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: ReaderMenuTileFramesKey.self,
                    value: [item.rawValue: proxy.frame(in: .named(sectionSpaceName(isEnabled)))]
                )
            }
        )
    }

    private func emptyDropZone(isEnabled: Bool) -> some View {
        let isTargeted = sectionDropTarget == isEnabled && draggingItem != nil
        return RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(
                isTargeted ? XiangseStyle.accent : Color.secondary.opacity(0.35),
                style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])
            )
            .frame(height: 96)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
            )
            .overlay(
                Text(isEnabled ? "把功能拖到这里显示" : "把功能拖到这里隐藏")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            )
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func moveByDrag(_ dragged: ReaderToolsMenuItem, before target: ReaderToolsMenuItem) -> Bool {
        var next = configuration
        next.move(dragged, before: target)
        guard next != configuration else { return false }
        AppHaptics.light()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            apply(next)
        }
        return true
    }

    private func moveToEndByDrag(_ dragged: ReaderToolsMenuItem, enabled: Bool) -> Bool {
        var next = configuration
        next.moveToEnd(dragged, enabled: enabled)
        guard next != configuration else { return false }
        AppHaptics.light()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            apply(next)
        }
        return true
    }

    private func apply(_ next: ReaderToolsMenuConfiguration) {
        guard next != configuration else { return }
        configuration = next
        storedConfiguration = next.encodedJSONString() ?? ""
    }
}

/// 管理半屏分区共用的拖拽落点委托（整个分区作为落点，按手指位置实时让位）：
/// 悬停在方块上立即把被拖条目插到该方块之前；悬停在标题/空白处立即移到该分区末尾。
/// 目标所在分区决定显示/隐藏，由调用方传入的 `moveBefore` / `moveToEnd` 完成状态变更与动画。
struct ReaderMenuSectionDropDelegate<Item: Hashable>: DropDelegate {
    let isEnabled: Bool
    let tileFrames: [Item: CGRect]
    @Binding var draggingItem: Item?
    @Binding var dropTargetItem: Item?
    @Binding var sectionDropTarget: Bool?
    let moveBefore: (_ dragged: Item, _ target: Item) -> Bool
    let moveToEnd: (_ dragged: Item, _ enabled: Bool) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        draggingItem != nil
    }

    func dropEntered(info: DropInfo) {
        updateHover(at: info.location)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard draggingItem != nil else { return nil }
        updateHover(at: info.location)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if sectionDropTarget == isEnabled { sectionDropTarget = nil }
        dropTargetItem = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingItem = nil
        dropTargetItem = nil
        sectionDropTarget = nil
        return true
    }

    /// 手指坐标落在方块上 → 插到该方块前；落在标题/间距/空白区 → 移到分区末尾。
    /// 被拖条目自身占位处不重复移动，保持当前顺序。
    private func updateHover(at location: CGPoint) {
        guard let draggingItem else { return }
        if let hovered = tileFrames.first(where: { $0.value.contains(location) })?.key {
            if hovered == draggingItem {
                dropTargetItem = nil
                sectionDropTarget = isEnabled
                return
            }
            sectionDropTarget = nil
            if dropTargetItem != hovered {
                dropTargetItem = hovered
                _ = moveBefore(draggingItem, hovered)
            }
        } else {
            dropTargetItem = nil
            sectionDropTarget = isEnabled
            _ = moveToEnd(draggingItem, isEnabled)
        }
    }
}

/// 管理半屏方块坐标采集：以方块 rawValue 为键，向所在分区的 onPreferenceChange 提供命中的落点区域。
struct ReaderMenuTileFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// 管理类半屏共用的 detent：iOS 16+ 默认半屏、可上拉放大；低版本退回系统默认 sheet。
struct ReaderToolsMenuSheetDetents: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        } else {
            content
        }
    }
}
