import SwiftUI
import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 设置与配置

enum HomeDockMode: Int, CaseIterable {
    case automatic = 0, on, off

    var title: String {
        switch self {
        case .automatic: return String(localized: "自动（iOS 26+）")
        case .on: return String(localized: "始终开启")
        case .off: return String(localized: "关闭")
        }
    }
}

enum HomeDockSettings {
    static let modeKey = "ui.homeDock.mode.v2"
    static let showsTextKey = "ui.homeDock.showsText.v1"
    static let searchIndependentKey = "ui.homeDock.searchIndependent.v1"
    static let defaultMode: HomeDockMode = .automatic

    static var systemSupportsNewUI: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    static func isEnabled(mode: HomeDockMode) -> Bool { systemSupportsNewUI && mode != .off }
    static func mode(fromRaw raw: Int) -> HomeDockMode { HomeDockMode(rawValue: raw) ?? defaultMode }
}

enum HomeDockItemCategory: String, CaseIterable {
    case navigation, tools

    var title: String {
        switch self {
        case .navigation: return String(localized: "导航栏按键")
        case .tools: return String(localized: "工具")
        }
    }
}

enum HomeDockItemID: String, Codable, CaseIterable, Identifiable {
    case shelf, discover, stats, settings, importBooks, search

    var id: String { rawValue }

    var title: String {
        switch self {
        case .shelf: return String(localized: "书架")
        case .discover: return String(localized: "发现")
        case .stats: return String(localized: "统计")
        case .settings: return String(localized: "设置")
        case .importBooks: return String(localized: "添加书籍")
        case .search: return String(localized: "搜索")
        }
    }

    /// 统一采用新版主题（纸墨）的按键图标。
    var symbolName: String {
        switch self {
        case .shelf: return "book"
        case .discover: return "safari"
        case .stats: return "chart.bar.xaxis"
        case .settings: return "gearshape.fill"
        case .importBooks: return "plus"
        case .search: return "magnifyingglass"
        }
    }

    var page: HomeMode? {
        switch self {
        case .shelf: return .bookshelf
        case .discover: return .discover
        case .stats: return .stats
        case .settings: return .settings
        case .search, .importBooks: return nil
        }
    }

    var accessibilityID: String {
        if let page { return "home.dock.\(page.accessibilityKey)" }
        switch self {
        case .search: return "home.dock.search"
        case .importBooks: return "home.dock.add"
        case .settings: return "home.dock.settings"
        default: return "home.dock.\(rawValue)"
        }
    }

    var isAlwaysShown: Bool { self == .shelf || self == .discover }
    var isPinnedLast: Bool { self == .search }
    var requiresStatsEnabled: Bool { self == .stats }
    /// 工具候选：默认不占用导航栏位置，需要时在设置里开启。
    var category: HomeDockItemCategory {
        self == .importBooks ? .tools : .navigation
    }
    var isCandidateFeature: Bool { category == .tools }
    var isDefaultEnabled: Bool { !isCandidateFeature }
}

struct HomeDockConfiguration: Equatable {
    struct Entry: Codable, Equatable {
        var id: HomeDockItemID
        var isEnabled: Bool
    }

    private(set) var entries: [Entry]
    static let dockConfigStorageKey = "ui.homeDock.items.v2"
    static let maxVisible = 5
    static let standard = HomeDockConfiguration(entries: HomeDockItemID.allCases.map {
        Entry(id: $0, isEnabled: $0.isDefaultEnabled)
    })

    init(entries: [Entry]) { self.entries = Self.normalized(entries) }

    var visibleCount: Int { entries.filter(\.isEnabled).count }
    func isEnabled(_ id: HomeDockItemID) -> Bool { entries.first { $0.id == id }?.isEnabled ?? false }

    func visibleItems(showsStats: Bool) -> [HomeDockItemID] {
        entries.filter { $0.isEnabled && !($0.id.requiresStatsEnabled && !showsStats) }.map(\.id)
    }

    /// 固定项不可关闭；超过 `maxVisible` 时不可再开启。
    @discardableResult
    mutating func setEnabled(_ enabled: Bool, for id: HomeDockItemID) -> Bool {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return false }
        if !enabled, id.isAlwaysShown { return false }
        if enabled, !entries[index].isEnabled, visibleCount >= Self.maxVisible { return false }
        entries[index].isEnabled = enabled
        return true
    }

    /// 拖动排序；末尾固定项始终保持最后。
    @discardableResult
    mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) -> Bool {
        var moved = entries
        moved.move(fromOffsets: source, toOffset: destination)
        moved = moved.filter { !$0.id.isPinnedLast } + moved.filter(\.id.isPinnedLast)
        guard moved != entries else { return false }
        entries = moved
        return true
    }

    func encodedJSONString() -> String? {
        (try? JSONEncoder().encode(entries)).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func decoded(from raw: String?) -> HomeDockConfiguration {
        guard let raw, let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([Entry].self, from: data) else { return .standard }
        return HomeDockConfiguration(entries: decoded)
    }

    static func isValidEncodedJSON(_ raw: String) -> Bool {
        raw.data(using: .utf8).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } != nil
    }

    /// 去重、补齐缺失项、强制固定项开启、限制可见数量，并把固定末尾项挪到最后。
    /// 已显式存在的条目标记（如 `settings: false`）在此原样保留；旧版持久化默认四项的升级由
    /// `HomeDockLegacyPreferences.migrateIfNeeded(in:)` 执行一次性版本迁移。
    private static func normalized(_ raw: [Entry]) -> [Entry] {
        var seen: Set<HomeDockItemID> = []
        var result = raw.filter { seen.insert($0.id).inserted }
        result += HomeDockItemID.allCases
            .filter { !seen.contains($0) }
            .map { Entry(id: $0, isEnabled: $0.isDefaultEnabled) }
        result = result.map { entry in
            var entry = entry
            if entry.id.isAlwaysShown { entry.isEnabled = true }
            return entry
        }
        var visible = result.filter(\.isEnabled).count
        // 超出上限时优先裁掉非末尾固定项（如新增的默认项），避免旧局部配置补齐时把末尾搜索误关闭。
        for index in result.indices.reversed()
            where visible > maxVisible && result[index].isEnabled
                && !result[index].id.isAlwaysShown && !result[index].id.isPinnedLast {
            result[index].isEnabled = false
            visible -= 1
        }
        for index in result.indices.reversed()
            where visible > maxVisible && result[index].isEnabled && !result[index].id.isAlwaysShown {
            result[index].isEnabled = false
            visible -= 1
        }
        return result.filter { !$0.id.isPinnedLast } + result.filter(\.id.isPinnedLast)
    }
}

// MARK: - 旧自绘导航栏偏好迁移

/// 旧版自绘悬浮导航栏（`HomeDockLayout` 已由系统原生标签栏替代）的偏好键。
/// 升级安装与导入旧 `.mtskconfig` 时保留仍能表达的偏好：
/// - 按键顺序与开关 → `HomeDockConfiguration`（旧顺序里没有的按键视为关闭）；
/// - 仅图标显示方式 → `HomeDockSettings.showsTextKey`；
/// - 停靠位置（居左/居中/居右）与「滚动时自动收缩」开关依赖自绘底栏，系统 `TabView`
///   标签栏固定停在底部并由系统管理滚动最小化，不再有对应设置，迁移时清理。
enum HomeDockLegacyPreferences {
    static let orderKey = "ui.homeDock.items.order.v1"
    static let displayModeKey = "ui.homeDock.displayMode.v1"
    static let positionKey = "ui.homeDock.position.v1"
    static let autoShrinkKey = "ui.homeDock.autoShrink.v1"

    static let allKeys: [String] = [orderKey, displayModeKey, positionKey, autoShrinkKey]
    /// 一次性版本迁移标记：升级旧版默认四项配置（含基线完整 6 项编码中的 `settings: false`）为新版默认五项；
    /// 置位后即使用户在设置中主动关闭「设置」，后续启动也不会再次强制开启。
    static let settingsDefaultMigrationKey = "ui.homeDock.migration.settingsDefault.v1"

    /// 旧 `HomeDockDisplayMode.iconOnly` 的原始值；其余值按「图标 + 文字」处理。
    private static let iconOnlyDisplayModeRaw = 1
    private static let defaultOrder: [HomeDockItemID] = [.shelf, .discover, .stats, .search, .importBooks]
    private static let legacyDefaultVisibleItems: [HomeDockItemID] = [.shelf, .discover, .stats, .search]

    /// 旧 `HomeDockLayout.decode` 的等价实现：按旧存储顺序解码按键，去重、忽略未知值并补齐必需项。
    static func items(fromLegacyOrder raw: String) -> [HomeDockItemID] {
        var result: [HomeDockItemID] = []
        for part in raw.split(separator: ",") {
            guard let id = HomeDockItemID(rawValue: String(part)), !result.contains(id) else { continue }
            result.append(id)
        }
        for required in HomeDockItemID.allCases where required.isAlwaysShown && !result.contains(required) {
            result.insert(required, at: 0)
        }
        if result.isEmpty { return defaultOrder }
        return result
    }

    static func legacyOrderString(from items: [HomeDockItemID]) -> String {
        items.map(\.rawValue).joined(separator: ",")
    }

    /// 旧配置白名单只接受 `HomeDockLayout.encode(HomeDockLayout.decode(raw)) == raw` 的规范顺序串。
    static func isValidLegacyOrder(_ raw: String) -> Bool {
        legacyOrderString(from: items(fromLegacyOrder: raw)) == raw
    }

    /// 旧顺序 → 新按键配置：出现的按键按旧顺序启用，未出现的视为关闭（旧版移除即隐藏）。
    /// 候选功能（旧版默认显示的「添加书籍」）迁移后默认关闭，需要时由用户在新设置里开启。
    static func configuration(fromLegacyOrder raw: String) -> HomeDockConfiguration {
        let order = items(fromLegacyOrder: raw)
        let shown = Set(order)
        let entries = order.map { HomeDockConfiguration.Entry(id: $0, isEnabled: !$0.isCandidateFeature) }
            + HomeDockItemID.allCases
                .filter { !shown.contains($0) }
                .map { HomeDockConfiguration.Entry(id: $0, isEnabled: false) }
        return HomeDockConfiguration(entries: entries)
    }

    /// 旧 `HomeDockDisplayMode`：仅图标 → 不显示文字；其余（图标 + 文字或未知值）按显示文字。
    static func showsText(fromLegacyDisplayMode raw: Int) -> Bool {
        raw != iconOnlyDisplayModeRaw
    }

    /// 配置导入可识别的旧键与目标新键。
    static func canonicalKey(forLegacyTransferKey key: String) -> String? {
        switch key {
        case orderKey: return HomeDockConfiguration.dockConfigStorageKey
        case displayModeKey: return HomeDockSettings.showsTextKey
        default: return nil
        }
    }

    static func legacyTransferKey(forCanonicalKey key: String) -> String? {
        switch key {
        case HomeDockConfiguration.dockConfigStorageKey: return orderKey
        case HomeDockSettings.showsTextKey: return displayModeKey
        default: return nil
        }
    }

    /// 启动时把旧自绘导航栏偏好迁移到新键；新键已有值时以新键为准，并清理旧键。
    /// - Returns: 是否写入了至少一个新键。
    @discardableResult
    static func migrateIfNeeded(in defaults: UserDefaults = .standard) -> Bool {
        var didMigrate = false

        if let orderObject = defaults.object(forKey: orderKey) {
            if defaults.object(forKey: HomeDockConfiguration.dockConfigStorageKey) == nil,
               let raw = orderObject as? String,
               let encoded = configuration(fromLegacyOrder: raw).encodedJSONString() {
                defaults.set(encoded, forKey: HomeDockConfiguration.dockConfigStorageKey)
                didMigrate = true
            }
            defaults.removeObject(forKey: orderKey)
        }

        if let displayObject = defaults.object(forKey: displayModeKey) {
            if defaults.object(forKey: HomeDockSettings.showsTextKey) == nil,
               let raw = displayObject as? Int {
                defaults.set(showsText(fromLegacyDisplayMode: raw), forKey: HomeDockSettings.showsTextKey)
                didMigrate = true
            }
            defaults.removeObject(forKey: displayModeKey)
        }

        // 系统原生标签栏没有停靠位置与自动收缩开关，旧值直接清理。
        defaults.removeObject(forKey: positionKey)
        defaults.removeObject(forKey: autoShrinkKey)

        // 一次性版本迁移：仅在首次升级且本地配置仍为旧版默认四项（未改顺序也未增删开关）时补齐「设置」。
        if !defaults.bool(forKey: settingsDefaultMigrationKey) {
            if let raw = defaults.string(forKey: HomeDockConfiguration.dockConfigStorageKey),
               let upgraded = upgradedLegacyDefaultConfiguration(from: raw),
               let encoded = upgraded.encodedJSONString() {
                defaults.set(encoded, forKey: HomeDockConfiguration.dockConfigStorageKey)
                didMigrate = true
            }
            defaults.set(true, forKey: settingsDefaultMigrationKey)
        }
        return didMigrate
    }

    /// 识别旧版默认四项配置并一次性升级为新版 `.standard`（五项，含「设置」）：
    /// - 基线 `37c6ac7` 完整 6 项默认编码（`shelf/discover/stats/search` 开启，`importBooks/settings` 关闭）→ 升级为 `.standard`；
    /// - 更早省略 `settings` 字段的 5 项默认编码（`importBooks` 关闭）→ 规范化写入 `.standard` 顺序；
    /// - 满 5 项自定义、关闭了统计/搜索、调整过顺序或已开启「设置」的配置均返回 `nil` 原样保留。
    private static func upgradedLegacyDefaultConfiguration(from raw: String) -> HomeDockConfiguration? {
        guard let data = raw.data(using: .utf8),
              let rawEntries = try? JSONDecoder().decode([HomeDockConfiguration.Entry].self, from: data) else {
            return nil
        }
        let decoded = HomeDockConfiguration(entries: rawEntries)
        if decoded.visibleItems(showsStats: true) == legacyDefaultVisibleItems,
           !decoded.isEnabled(.importBooks),
           !decoded.isEnabled(.settings) {
            return .standard
        }
        let omittedSettings = !rawEntries.contains { $0.id == .settings }
        if omittedSettings,
           decoded.visibleItems(showsStats: true) == HomeDockConfiguration.standard.visibleItems(showsStats: true),
           !decoded.isEnabled(.importBooks),
           decoded != .standard {
            return .standard
        }
        return nil
    }
}

// MARK: - 系统标签栏

/// 每个页面都是 TabView 的真实内容；滚动最小化、拖动透镜、松手选中和搜索圆钮由系统协调。
@available(iOS 26.0, *)
struct HomeDockView<Page: View>: View {
    @Binding var mode: HomeMode
    let items: [HomeDockItemID]
    let barVisible: Bool
    let barFade: CGFloat
    let barFadeFollowsGesture: Bool
    /// 主题切换标识：原地同步 `UITabBar.tintColor`，避免整树重建 `TabView` 触发选区从首项滑回。
    var themeIdentity: String = ""
    let onSearch: () -> Void
    var onSettings: () -> Void = {}
    let importActions: HomeImportActions
    @ViewBuilder let page: (HomeMode) -> Page

    @AppStorage(HomeDockSettings.showsTextKey) private var showsText = true
    @AppStorage(HomeDockSettings.searchIndependentKey) private var searchIndependent = true
    @Environment(\.horizontalSizeClass) private var pageSizeClass
    @State private var pendingAction: HomeDockItemID?
    @State private var showsImportMenu = false
    @State private var pendingImport: (() -> Void)?

    private var selection: Binding<HomeDockItemID> {
        Binding(get: { items.first { $0.page == mode } ?? .shelf }, set: { item in
            if let page = item.page {
                mode = page
                return
            }
            // 动作项不改变选中页；关闭隐式动画，抑制系统底栏高光先滑向动作项再弹出的闪动。
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { pendingAction = item }
        })
    }

    /// 标签集合/文案/独立搜索变化时整组重建，避免原生底栏动态增删到 5 项触发系统布局异常。
    private var structureIdentity: String {
        "\(showsText)|\(searchIndependent)|\(items.map(\.rawValue).joined(separator: ","))"
    }

    var body: some View {
        TabView(selection: selection) {
            ForEach(items) { item in
                if item == .importBooks {
                    tab(item).popover(isPresented: $showsImportMenu) { importMenu }
                } else {
                    tab(item)
                }
            }
        }
        .tabViewStyle(.tabBarOnly)
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewSearchActivation(.searchTabSelection)
        // 仅标签栏用紧凑布局，iPad 也留在底部，页面继续使用窗口原本的尺寸类别。
        .environment(\.horizontalSizeClass, .compact)
        // 跟随当前主题的 appTint；经典主题为 .none，回落到系统蓝色强调色。
        .tint(AppSkinPalette.active.optional(.appTint))
        .onChange(of: items, initial: true) { _, visible in
            if !visible.contains(where: { $0.page == mode }) { mode = .bookshelf }
        }
        .onChange(of: pendingAction) { _, action in
            guard let action else { return }
            pendingAction = nil
            if action == .search {
                onSearch()
            } else if action == .importBooks {
                showsImportMenu = true
            } else if action == .settings {
                onSettings()
            }
        }
        .id(structureIdentity)
    }

    private func tab(_ item: HomeDockItemID) -> some TabContent<HomeDockItemID> {
        Tab(value: item, role: item == .search && searchIndependent ? .search : nil) {
            if let destination = item.page {
                page(destination)
                    .environment(\.horizontalSizeClass, pageSizeClass)
                    .background(
                        HomeDockTabBarFadeBridge(
                            fade: barFade,
                            followsGesture: barFadeFollowsGesture,
                            themeIdentity: themeIdentity
                        )
                            .frame(width: 1, height: 1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    )
                    .toolbar(barVisible ? .visible : .hidden, for: .tabBar)
                    // 所有主题共用：标签页根铺到屏幕底，避免被系统标签栏安全区裁掉底部内容。
                    .ignoresSafeArea(.container, edges: .bottom)
            } else {
                ProgressView(item.title)
            }
        } label: {
            if showsText {
                Label(item.title, systemImage: item.symbolName)
            } else {
                Image(systemName: item.symbolName)
            }
        }
        .accessibilityLabel(Text(item.title))
        .accessibilityIdentifier(item.accessibilityID)
    }

    private var importMenu: some View {
        VStack(alignment: .leading, spacing: 16) {
            HomeImportMenuItems(actions: importActions.deferred(selectImport))
        }
        .padding()
        .presentationCompactAdaptation(.popover)
        .onDisappear {
            // 等菜单退出后再让根视图展示导入面板。点空白处关闭时不触发任何操作。
            guard let action = pendingImport else { return }
            pendingImport = nil
            action()
        }
    }

    private func selectImport(_ action: @escaping () -> Void) {
        pendingImport = action
        showsImportMenu = false
    }
}

#if canImport(UIKit)
/// 通过 `UITabBar.alpha` 实现系统标签栏渐隐/渐显；原生 TabView 只有 visible/hidden 布尔切换。
private struct HomeDockTabBarFadeBridge: UIViewRepresentable {
    let fade: CGFloat
    let followsGesture: Bool
    let themeIdentity: String

    func makeUIView(context: Context) -> HomeDockTabBarFadeView {
        let view = HomeDockTabBarFadeView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: HomeDockTabBarFadeView, context: Context) {
        view.setFade(fade, followsGesture: followsGesture)
        view.syncThemeTintIfNeeded(themeIdentity)
    }
}

private final class HomeDockTabBarFadeView: UIView {
    private var fade: CGFloat = 1
    private var themeIdentity = ""
    private var appliedThemeIdentity = ""
    private var tabBar: UITabBar? { nearestTabBarController?.tabBar }

    func setFade(_ fade: CGFloat, followsGesture: Bool) {
        self.fade = min(max(fade, 0), 1)
        let animate = !followsGesture && abs((tabBar?.alpha ?? self.fade) - self.fade) > 0.001
        apply(self.fade, followsGesture: followsGesture, animate: animate)
        // 系统工具栏布局可能在下一轮 runloop 重置 alpha，补一次同值写入。
        DispatchQueue.main.async { [weak self] in
            guard let self, self.tabBar != nil else { return }
            self.apply(self.fade, followsGesture: true, animate: false)
        }
    }

    /// 主题切换时不重建 `UITabBarController`，这里原地同步 `tintColor`（含切回经典主题清回 nil 系统蓝）。
    func syncThemeTintIfNeeded(_ identity: String) {
        themeIdentity = identity
        guard !identity.isEmpty, appliedThemeIdentity != identity, let bar = tabBar else { return }
        appliedThemeIdentity = identity
        let palette = AppSkinPalette.active
        bar.tintColor = palette.optional(.appTint) == nil ? nil : palette.ui(.appTint)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            setFade(fade, followsGesture: true)
            syncThemeTintIfNeeded(themeIdentity)
        }
    }

    private func apply(_ fade: CGFloat, followsGesture: Bool, animate: Bool) {
        guard let bar = tabBar else { return }
        let changes = {
            bar.alpha = fade
            bar.isUserInteractionEnabled = fade > 0.05
            bar.accessibilityElementsHidden = fade < 0.05
        }
        if animate {
            UIView.animate(
                withDuration: 0.26,
                delay: 0,
                options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseInOut],
                animations: changes
            )
        } else if followsGesture {
            UIView.performWithoutAnimation(changes)
        } else {
            changes()
        }
    }
}
#endif

// MARK: - 沉浸式顶栏（标题 + 操作区 + 可选问候副标题）

private let homeDockHeaderRowHeight: CGFloat = 38
private let homeDockHeaderTitleSize: CGFloat = 32

/// 首页书架顶栏的时段问候。
///
/// 一天分七段，深夜跨零点。文案统一由共享层决定，四个内置主题和导入主题显示同一句问候。
enum HomeShelfGreeting: CaseIterable, Equatable {
    /// 23:00–04:59
    case lateNight
    /// 05:00–08:59
    case morning
    /// 09:00–11:59
    case forenoon
    /// 12:00–13:59
    case noon
    /// 14:00–16:59
    case afternoon
    /// 17:00–17:59
    case dusk
    /// 18:00–22:59
    case evening

    /// 按一天中的小时（0–23）取时段；深夜跨零点。
    static func period(forHour hour: Int) -> HomeShelfGreeting {
        switch hour {
        case 5...8: return .morning
        case 9...11: return .forenoon
        case 12...13: return .noon
        case 14...16: return .afternoon
        case 17: return .dusk
        case 18...22: return .evening
        default: return .lateNight
        }
    }

    static func period(at date: Date, calendar: Calendar = .autoupdatingCurrent) -> HomeShelfGreeting {
        period(forHour: calendar.component(.hour, from: date))
    }

    static func subtitle(at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> String {
        period(at: date, calendar: calendar).subtitle
    }

    var subtitle: String {
        switch self {
        case .lateNight: return String(localized: "夜深了，读完这章就休息吧")
        case .morning: return String(localized: "早上好，读几页吧")
        case .forenoon: return String(localized: "上午好，接着读吧")
        case .noon: return String(localized: "中午好，午休前读几页吧")
        case .afternoon: return String(localized: "下午好，接着读吧")
        case .dusk: return String(localized: "傍晚好，暮色里读几页吧")
        case .evening: return String(localized: "晚上好，接着读吧")
        }
    }
}

/// 四页（书架/发现/统计/设置）共用的沉浸式顶栏：
/// 第一行固定 38pt 高度并垂直居中对齐 32pt 大标题与右侧 38pt 玻璃操作区；副标题独立位于第一行下方，不再拉偏右侧按钮。
struct HomeDockHeader<Trailing: View>: View {
    let title: String
    let subtitle: String?
    let showsDynamicGreeting: Bool
    let horizontalPadding: CGFloat
    @ViewBuilder let trailing: () -> Trailing

    init(
        title: String,
        subtitle: String? = nil,
        showsDynamicGreeting: Bool = false,
        horizontalPadding: CGFloat = 24,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.showsDynamicGreeting = showsDynamicGreeting
        self.horizontalPadding = horizontalPadding
        self.trailing = trailing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                titleText
                    .foregroundStyle(InkPaper.primaryText)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                trailing()
            }
            .frame(minHeight: homeDockHeaderRowHeight)

            if showsDynamicGreeting {
                TimelineView(.everyMinute) { context in
                    subtitleText(HomeShelfGreeting.subtitle(at: context.date))
                }
            } else if let subtitle, !subtitle.isEmpty {
                subtitleText(subtitle)
            }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.top, 8)
    }

    @ViewBuilder
    private var titleText: some View {
        if HomeHeaderAppearanceKind.active.usesSerifHomeTitle {
            Text(title).dengxiaChromeTitle(size: homeDockHeaderTitleSize, bold: true)
        } else {
            Text(title).appChromeFont(size: homeDockHeaderTitleSize, weight: .bold)
        }
    }

    private func subtitleText(_ text: String) -> some View {
        Text(text)
            .appChromeFont(size: 12.5)
            .foregroundStyle(InkPaper.secondaryText)
    }
}

extension HomeDockHeader where Trailing == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        showsDynamicGreeting: Bool = false,
        horizontalPadding: CGFloat = 24
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            showsDynamicGreeting: showsDynamicGreeting,
            horizontalPadding: horizontalPadding
        ) { EmptyView() }
    }
}

/// 悬浮顶栏右侧 38×38 圆形液态玻璃图标（与发现页 38pt 顶栏胶囊统一高度，点击区扩至 44×44）。
struct HomeDockHeaderCircleIcon: View {
    let systemImage: String

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(InkPaper.primaryText)
            .frame(width: homeDockHeaderRowHeight, height: homeDockHeaderRowHeight)
            .appGlass(in: Circle(), interactive: true)
            .appExpandedHitArea(visibleSize: homeDockHeaderRowHeight)
    }
}
