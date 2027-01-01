//
//  MeTabView.swift
//  mtsk
//
//  Created by Codex on 2026/3/20.
//

import SwiftUI
import Combine
import UniformTypeIdentifiers
import UIKit

struct MeTabView: View {
    @EnvironmentObject private var container: DependencyContainer
    @StateObject var viewModel: MeViewModel
    let initialDestination: MeDestination?
    /// 云备份页里的「本地书库」用；为 nil 时不显示该分区。
    let localLibrary: LocalBookLibrary?
    /// 书源调试器注入的共享书源状态：与站点管理页同一实例，检测进度和导入结果跨入口一致。
    let sourceLibrary: SourceLibraryViewModel
    /// iOS 16.x（path 驱动根栈）上的二级页面推入入口：走根路由值注册，页面内不再挂隐藏 `NavigationLink`（混用会让设置页点按即卡死）。
    var onNavigate: ((AppRoute) -> Void)? = nil
    /// 作为 iOS 26 底部悬浮导航栏的独立标签页嵌入首页时为 true，保留底栏与统一沉浸顶栏。
    let embedsInHome: Bool
    let bottomSafeAreaInset: CGFloat
    let topContentInset: CGFloat
    let showsDockHeader: Bool
    @State private var selectedDestination: MeDestination?
    @State private var settingsQuery = ""
    @AppStorage(AppHaptics.userDefaultsKey) private var hapticsEnabled = true
    @State private var showsDictionaryRules = false
    @ObservedObject private var ttsProfiles = TTSProfileStore.shared
    @AppStorage("bs_sortType") private var sortTypeRaw = BookshelfSortMode.mixed.rawValue
    @AppStorage("bs_updateType") private var updateTypeRaw = BookshelfUpdatePolicy.everyHalfHour.rawValue
    @AppStorage("autoRead") private var autoRead = false
    @AppStorage(HomeImportMenuConfiguration.storageKey) private var importMenuConfigRaw = ""
    @AppStorage("tr_fontName") private var readerFontName = ""
    @AppStorage(ComicReaderSettings.Key.comicBackground) private var comicBackgroundRaw = ComicBackgroundColor.system.rawValue
    @AppStorage("search_filterSourceT") private var searchSourceTypeRaw = SearchSourceTypeFilter.all.rawValue
    @AppStorage(ICloudBackupController.automaticKey) private var iCloudAutoBackup = false
    @AppStorage("webdav.autoSync") private var webDAVAutoBackup = false


    init(
        viewModel: MeViewModel,
        initialDestination: MeDestination? = nil,
        localLibrary: LocalBookLibrary? = nil,
        sourceLibrary: SourceLibraryViewModel,
        onNavigate: ((AppRoute) -> Void)? = nil,
        embedsInHome: Bool = false,
        bottomSafeAreaInset: CGFloat = 0,
        topContentInset: CGFloat = 0,
        showsDockHeader: Bool = false
    ) {
        _viewModel = StateObject(wrappedValue: viewModel)
        self.initialDestination = initialDestination
        self.localLibrary = localLibrary
        self.sourceLibrary = sourceLibrary
        self.onNavigate = onNavigate
        self.embedsInHome = embedsInHome
        self.bottomSafeAreaInset = bottomSafeAreaInset
        self.topContentInset = topContentInset
        self.showsDockHeader = showsDockHeader
    }

    /// iOS 16.x path 根栈，或作为 iOS 26 悬浮导航栏标签页嵌入首页时，子页面统一经根路由推入：
    /// 避免设置内改动悬浮栏配置触发外层 `TabView` 重建时把正在编辑的子页面（如悬浮导航栏设置）意外弹出。
    private var usesRootRouteNavigation: Bool {
        (RootNavigationMechanism.usesPathDrivenStack || embedsInHome) && onNavigate != nil
    }

    private func openRoute(_ route: AppRoute) { onNavigate?(route) }

    private func openDestination(_ destination: MeDestination) {
        if usesRootRouteNavigation { openRoute(.meDestination(destination)) } else { selectedDestination = destination }
    }

    private func openExtraRoute(_ route: MeExtraRoute) {
        if usesRootRouteNavigation { openRoute(.meExtra(route)) }
    }

    /// 灯下等透明底主题嵌入悬浮标签页时透出首页山水底，其余主题沿用常规列表画布。
    private var settingsSurfaceTransparent: Bool {
        showsDockHeader && HomeHeaderAppearanceKind.active.hasTransparentPageBackground
    }

    /// 嵌入设置页的表层底色：灯下透明透出首页底图，其余主题沿用列表画布色（顶栏区域与 List 同底色）。
    private var settingsSurfaceBackground: Color {
        if settingsSurfaceTransparent { return .clear }
        return AppSkinLayout.active.listSurface.isInk ? InkPaper.canvas : InkPaper.groupedCanvas
    }

    var body: some View {
        Group {
            if showsDockHeader {
                VStack(spacing: 0) {
                    // 与书架 / 发现 / 统计页同一个 HomeDockHeader：左边距 24pt、安全区顶部 + 8pt，保证大字对齐。
                    HomeDockHeader(title: String(localized: "设置"), horizontalPadding: 24)
                        .padding(.bottom, 6)
                    settingsListContent
                }
            } else {
                settingsListContent
            }
        }
        .background(settingsSurfaceBackground)
        .compatibleNestedNavigationDestination(item: $selectedDestination) { destination in
            destinationView(for: destination)
        }
        .sheet(isPresented: $showsDictionaryRules) { ReaderDictionaryRulesView() }
        .task {
            await viewModel.loadSummary()
        }
        .onReceive(NotificationCenter.default.publisher(for: .appConfigurationDidImport)) { _ in
            // 导入配置只改了 UserDefaults，后台任务不会自己重排——这里补一次。
            rescheduleBackgroundTasksAfterConfigurationChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .appConfigurationDidReset)) { _ in
            // 恢复默认配置后，后台任务同样需要按新的设置重新安排。
            rescheduleBackgroundTasksAfterConfigurationChange()
        }
        .onAppear {
            guard let initialDestination = initialDestination else { return }
            if usesRootRouteNavigation { openRoute(.meDestination(initialDestination)) }
            else if selectedDestination == nil { selectedDestination = initialDestination }
        }
        .alert("提示", isPresented: Binding(
            get: {
                selectedDestination != .cloudBackup
                    && selectedDestination != .cacheManagement
                    && viewModel.actionMessage != nil
            },
            set: { newValue in
                if !newValue {
                    viewModel.dismissMessage()
                }
            }
        )) {
            Button("知道了", role: .cancel) {
                viewModel.dismissMessage()
            }
        } message: {
            Text(viewModel.actionMessage ?? "")
        }
        .pageLifecycleLog("MeTabView") {
            "destination=\(selectedDestination?.rawValue ?? "root")"
        }
    }

    private var settingsListContent: some View {
        let search = SettingsSearch(settingsQuery)
        let showsMembership = PremiumAvailability.isEntryVisible() && search.contains(.premium)
        return List {
            AppSearchBar(text: $settingsQuery, placeholder: "搜索设置",
                         textFieldAccessibilityIdentifier: "settings.search",
                         clearAccessibilityIdentifier: "settings.search.clear")
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

            if search.isSearching && !showsMembership && !search.hasOtherResults {
                Text("没有找到相关设置").foregroundStyle(.secondary)
            }
            if search.isSearching && search.contains(.readerShortcuts) {
                Section("阅读器内") {
                    Label("打开小说，轻点正文唤出底栏，再点「设置」调节亮度、翻页方式或纸张。", systemImage: "book")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .inkListRowSurface()
            }
            if showsMembership {
                PremiumEntrySection(store: container.entitlementStore)
            }

            if search.contains(.skin) || search.contains(.mode) || search.contains(.plaza)
                || search.contains(.icon) || search.contains(.dock) || search.contains(.dockItems)
                || search.contains(.drawer) {
                AppearanceSettingsSection(
                    store: container.skinStore,
                    premiumGate: container.premiumGate,
                    search: search,
                    editDrawer: { openRoute(.drawerMenuEditor) },
                    openExtraRoute: usesRootRouteNavigation ? { route in openRoute(.meExtra(route)) } : nil
                )
            }

            if search.contains(.sort) || search.contains(.shelfSettings) || search.contains(.custom)
                || search.contains(.groups) || search.contains(.plus) {
                Section("书架") {
                    if search.contains(.sort) {
                        BookshelfSortModeMenuRow(
                            selectionRaw: $sortTypeRaw,
                            title: "书架排序",
                            systemImage: "arrow.up.arrow.down"
                        )
                    }
                    if search.contains(.shelfSettings) {
                        settingsRow(
                            title: String(localized: "书架设置"),
                            systemImage: "books.vertical",
                            detail: search.hint(.shelfSettings) ?? bookshelfUpdatePolicySummary,
                            destination: .bookshelfSettings
                        )
                        .accessibilityIdentifier("settings.bookshelf.settings")
                    }
                    if search.contains(.custom) {
                        settingsRow(
                            title: String(localized: "书架样式"),
                            systemImage: "rectangle.grid.2x2",
                            destination: .shelfCustomization
                        )
                        .accessibilityIdentifier("settings.bookshelf.customization")
                    }
                    if search.contains(.groups) {
                        libraryToolRow(.manageGroups, route: .shelfGroups)
                    }
                    if search.contains(.plus) {
                        MeRouteRow(
                            usesRootRoute: usesRootRouteNavigation,
                            identifier: "settings.bookshelf.importMenu",
                            action: { openExtraRoute(.homeImportMenuSettings) },
                            label: {
                                SettingsRowLabel(
                                    title: String(localized: "书架加号菜单"),
                                    systemImage: "plus.square",
                                    detail: "\(importMenuEnabledCount) 项"
                                )
                            },
                            destination: { HomeImportMenuSettingsView() }
                        )
                    }
                }
                .inkListRowSurface()
            }

            if search.contains(.text) || search.contains(.comic) || search.contains(.gestures)
                || search.contains(.tts) || search.contains(.dictionary)
                || search.contains(.history) || search.contains(.stats) {
                Section("阅读与听书") {
                    if search.contains(.text) {
                        settingsRow(
                            title: String(localized: "文本阅读"),
                            systemImage: "book",
                            detail: search.hint(.text) ?? readerFontSummary,
                            destination: .readerSettings
                        )
                    }
                    if search.contains(.comic) {
                        settingsRow(
                            title: String(localized: "漫画阅读"),
                            systemImage: "rectangle.split.2x1",
                            detail: search.hint(.comic) ?? ComicBackgroundColor.fromStoredValue(comicBackgroundRaw).title,
                            destination: .comicReaderSettings
                        )
                    }
                    if search.contains(.gestures) {
                        MeRouteRow(
                            usesRootRoute: usesRootRouteNavigation,
                            identifier: "reader.settings.interaction",
                            action: { openExtraRoute(.readerInteraction) },
                            label: {
                                SettingsRowLabel(title: String(localized: "阅读交互"), systemImage: "hand.draw", detail: search.hint(.gestures))
                            },
                            destination: { ReaderInteractionSettingsPage() }
                        )
                    }
                    if search.contains(.tts) {
                        MeRouteRow(
                            usesRootRoute: usesRootRouteNavigation,
                            identifier: "settings.tts",
                            action: { openExtraRoute(.ttsConfig) },
                            label: {
                                SettingsRowLabel(
                                    title: String(localized: "听书设置"),
                                    systemImage: "headphones",
                                    detail: search.hint(.tts) ?? ttsProfiles.activeProfile.name
                                )
                            },
                            destination: { TTSConfigSettingsView() }
                        )
                    }
                    if search.contains(.dictionary) {
                        Button {
                            showsDictionaryRules = true
                        } label: {
                            HStack(spacing: AppSpacing.compact) {
                                SettingsRowLabel(title: String(localized: "词典规则"), systemImage: "character.book.closed")
                                Spacer(minLength: 8)
                                MeDisclosureChevron()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(AppRowHighlightButtonStyle())
                    }
                    if search.contains(.history) {
                        libraryToolRow(.readingHistory, route: .readingHistory)
                    }
                    if search.contains(.stats) {
                        settingsRow(
                            title: String(localized: "阅读统计"),
                            systemImage: "chart.bar",
                            destination: .readingStats
                        )
                    }
                }
                .inkListRowSurface()
            }

            if search.contains(.sources) || search.contains(.searchSettings) || search.contains(.rss) || search.contains(.debugger) {
                Section("书源与探索") {
                    if search.contains(.sources) {
                        libraryToolRow(.siteManager, route: .siteManager)
                    }
                    if search.contains(.searchSettings) {
                        settingsRow(
                            title: String(localized: "搜索设置"),
                            systemImage: "magnifyingglass",
                            detail: search.hint(.searchSettings) ?? SearchSourceTypeFilter.fromPersistedValue(searchSourceTypeRaw).title,
                            destination: .searchSettings
                        )
                    }
                    if search.contains(.rss) {
                        settingsRow(
                            title: String(localized: "RSS 订阅"),
                            systemImage: "dot.radiowaves.up.forward",
                            destination: .rssSubscriptions
                        )
                    }
                    if search.contains(.debugger) {
                        settingsRow(
                            title: String(localized: "书源调试器"),
                            systemImage: "wrench.and.screwdriver",
                            destination: .sourceDebugger
                        )
                    }
                }
                .inkListRowSurface()
            }

            if search.contains(.wifi) || search.contains(.lan) || search.contains(.downloads)
                || search.contains(.backup) || search.contains(.export) || search.contains(.storage) {
                Section("传输与数据") {
                    if search.contains(.wifi) {
                        libraryToolRow(.wifiTransfer, route: .wifiTransfer)
                    }
                    if search.contains(.lan) {
                        libraryToolRow(.lanReading, route: .lanReading)
                    }
                    if search.contains(.downloads) {
                        libraryToolRow(.downloadManagement, route: .downloadManagement())
                    }
                    if search.contains(.backup) {
                        settingsRow(
                            title: String(localized: "备份与同步"),
                            systemImage: "icloud",
                            detail: search.hint(.backup) ?? backupSummaryText,
                            destination: .cloudBackup
                        )
                        .accessibilityIdentifier("settings.cloudBackup")
                    }
                    if search.contains(.export) {
                        MeRouteRow(
                            usesRootRoute: usesRootRouteNavigation,
                            identifier: "settings.bookshelfBatchExport",
                            action: { openExtraRoute(.bookshelfBatchExport) },
                            label: {
                                SettingsRowLabel(
                                    title: String(localized: "书架批量导出"),
                                    systemImage: "square.and.arrow.up",
                                    proFeature: .backupExport,
                                    premiumGate: container.premiumGate
                                )
                            },
                            destination: { BookshelfBatchExportPage(viewModel: viewModel) }
                        )
                    }
                    if search.contains(.storage) {
                        settingsRow(
                            title: String(localized: "存储与缓存管理"),
                            systemImage: "internaldrive",
                            detail: search.hint(.storage),
                            destination: .cacheManagement
                        )
                    }
                }
                .inkListRowSurface()
            }

            if search.contains(.resume) || search.contains(.haptics) || search.contains(.about) {
                Section("通用") {
                    if search.contains(.resume) {
                        Toggle(isOn: $autoRead) {
                            SettingsRowLabel(title: String(localized: "启动后继续上次阅读"), systemImage: "play.circle")
                        }
                        .reservesHomeSwipe()
                    }
                    if search.contains(.haptics) {
                        Toggle(isOn: $hapticsEnabled) {
                            SettingsRowLabel(title: String(localized: "振动反馈"), systemImage: "waveform")
                        }
                        .reservesHomeSwipe()
                        .accessibilityIdentifier("settings.haptics.enabled")
                    }
                    if search.contains(.about) {
                        settingsRow(
                            title: String(localized: "关于我们"),
                            systemImage: "info.circle",
                            destination: .about
                        )
                        .accessibilityIdentifier("settings.about")
                    }
                }
                .inkListRowSurface()
            }
        }
        .modifier(SettingsKeyboardDismissal())
        .modifier(MeTabChromeModifier(
            embedsInHome: embedsInHome,
            hasScrollHeader: showsDockHeader,
            topContentInset: topContentInset,
            bottomSafeAreaInset: bottomSafeAreaInset,
            transparentSurface: settingsSurfaceTransparent
        ))
    }

    private func rescheduleBackgroundTasksAfterConfigurationChange() {
        WebDAVBackgroundSyncScheduler.shared.scheduleFromCurrentSettings()
        BookshelfBackgroundRefreshScheduler.shared.scheduleFromCurrentSettings()
    }

    private var bookshelfUpdatePolicySummary: String {
        (BookshelfUpdatePolicy(rawValue: updateTypeRaw) ?? .everyHalfHour).title
    }

    private var importMenuEnabledCount: Int {
        HomeImportMenuConfiguration.decoded(from: importMenuConfigRaw).visibleItems.count
    }

    private var readerFontSummary: String {
        ReaderSettingsSummary.fontTitle(
            for: ReaderFontOption.normalizedFontName(readerFontName),
            in: ReaderAppearanceLibrary.shared.fontOptions
        )
    }

    private var backupSummaryText: String {
        let channels = [iCloudAutoBackup ? "iCloud" : nil, webDAVAutoBackup ? "WebDAV" : nil].compactMap { $0 }
        return channels.isEmpty ? String(localized: "手动") : channels.joined(separator: " · ")
    }

    private func libraryToolRow(_ item: DrawerMenuItem, route: AppRoute) -> some View {
        Button {
            openRoute(route)
        } label: {
            HStack(spacing: AppSpacing.compact) {
                SettingsRowLabel(
                    title: item.title,
                    systemImage: item.symbolName,
                    proFeature: item == .lanReading ? .lanReading : nil,
                    premiumGate: container.premiumGate
                )
                Spacer(minLength: 8)
                MeDisclosureChevron()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(AppRowHighlightButtonStyle())
        .accessibilityIdentifier("settings." + item.id)
    }

    private func settingsRow(
        title: String,
        systemImage: String,
        detail: String? = nil,
        destination: MeDestination
    ) -> some View {
        Button {
            openDestination(destination)
        } label: {
            HStack(spacing: AppSpacing.compact) {
                SettingsRowLabel(title: title, systemImage: systemImage, detail: detail)
                if detail == nil { Spacer(minLength: 0) }
                MeDisclosureChevron()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(AppRowHighlightButtonStyle())
    }

    @ViewBuilder
    private func destinationView(for destination: MeDestination) -> some View {
        MeRoutePage(route: .meDestination(destination), viewModel: viewModel, localLibrary: localLibrary,
                    sourceLibrary: sourceLibrary, onNavigate: onNavigate)
    }
}

private struct MeTabChromeModifier: ViewModifier {
    let embedsInHome: Bool
    let hasScrollHeader: Bool
    let topContentInset: CGFloat
    let bottomSafeAreaInset: CGFloat
    let transparentSurface: Bool
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    func body(content: Content) -> some View {
        applyNav(applySurface(applyEmbed(content)))
            .appThemeTint()
    }

    @ViewBuilder
    private func applyEmbed<V: View>(_ view: V) -> some View {
        if hasScrollHeader {
            // 沿用合并前设置页的 List 布局：让 List 遵循系统安全区，不再叠 ignoresSafeArea / 顶部 contentMargins；
            // 否则嵌入 TabView 的 List 在抽屉推挤（offset / scaleEffect）时会反复重排内容，而不是整页一起移动。
            applyScrollMargins(view)
        } else {
            view
        }
    }

    @ViewBuilder
    private func applyScrollMargins<V: View>(_ view: V) -> some View {
        if #available(iOS 17.0, *) {
            view
                .contentMargins(.bottom, bottomSafeAreaInset, for: .scrollContent)
        } else {
            view
        }
    }

    @ViewBuilder
    private func applySurface<V: View>(_ view: V) -> some View {
        if transparentSurface {
            // 隐藏滚动背景直接作用在 List 上，再交给宽度约束与裁剪，避免嵌入 TabView 页面后行卡片向右侧溢出。
            widthCapped(hidingScrollBackground(view))
        } else if AppSkinLayout.active.listSurface.isInk {
            widthCapped(hidingScrollBackground(view))
                .appCanvasBackgroundCompat(InkPaper.canvas, legacyOnIOS15: false)
        } else {
            widthCapped(view)
                .appCanvasBackgroundCompat(InkPaper.groupedCanvas, legacyOnIOS15: false)
        }
    }

    /// 嵌入首页的主题列表隐藏系统滚动背景（iOS 16+）；低版本保持系统默认背景。
    @ViewBuilder
    private func hidingScrollBackground<V: View>(_ view: V) -> some View {
        if #available(iOS 16.0, *) {
            view.scrollContentBackground(.hidden)
        } else {
            view
        }
    }

    /// 宽屏（iPad）用共享的可读宽度约束并居中，再裁剪防止嵌入 TabView 时行卡片向右溢出；手机等紧凑宽度直接填满。
    @ViewBuilder
    private func widthCapped<V: View>(_ view: V) -> some View {
        if horizontalSizeClass == .regular {
            view
                .appReadableWidth(AppWideLayout.listWidth)
                .clipped()
        } else {
            view
                .frame(maxWidth: .infinity)
                .clipped()
        }
    }

    @ViewBuilder
    private func applyNav<V: View>(_ view: V) -> some View {
        if embedsInHome {
            view
        } else {
            view
                .navigationTitle("设置")
                .navigationBarTitleDisplayMode(.inline)
                .immersiveNavigationBarCompat()
        }
    }
}

/// 设置首页（L1）统一单色极简细线图标，跟随主题次级前景色，跨内置与自定义主题零撞色。
private struct SettingsRowIcon: View {
    let systemImage: String
    var color: Color = .secondary

    var body: some View {
        Image(systemName: systemImage)
            .appChromeFont(size: 16.5, weight: .regular)
            .foregroundStyle(color)
            .frame(width: 24, alignment: .center)
            .accessibilityHidden(true)
    }
}

/// 设置首页行内容：左侧单色细线图标 + 主标题 + 可选右侧摘要值。
/// 不在无摘要的 Picker/Toggle 中强塞 Spacer，确保系统原生菜单选择器和开关行自然对齐。
private struct SettingsRowLabel: View {
    let title: String
    let systemImage: String
    var detail: String? = nil
    var proFeature: PremiumFeature? = nil
    var premiumGate: PremiumGate? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: AppSpacing.compact) {
            SettingsRowIcon(systemImage: systemImage)
            Text(title)
                .foregroundStyle(.primary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.88)
                .layoutPriority(1)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if let proFeature {
                PremiumLockedBadge(proFeature, gate: premiumGate)
            }
            if let detail, !detail.isEmpty {
                Spacer(minLength: 8)
                Text(detail)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
    }
}

/// 设置页路由行：走根路由推入时用按钮 + 披露箭头，其余沿用页面内 NavigationLink。
private struct MeDisclosureChevron: View {
    var body: some View {
        Image(systemName: "chevron.forward")
            .font(.caption.weight(.semibold))
            .foregroundStyle(InkPaper.tertiaryText)
            .accessibilityHidden(true)
    }
}

private struct MeRouteRow<Label: View, Destination: View>: View {
    let usesRootRoute: Bool; var identifier: String? = nil; let action: () -> Void
    @ViewBuilder let label: () -> Label; @ViewBuilder let destination: () -> Destination

    var body: some View {
        if usesRootRoute {
            Button(action: action) {
                HStack(spacing: AppSpacing.compact) {
                    label()
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    MeDisclosureChevron()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(AppRowHighlightButtonStyle())
            .accessibilityIdentifier(identifier ?? "")
        } else {
            NavigationLink(destination: destination, label: label).accessibilityIdentifier(identifier ?? "")
        }
    }
}

/// 设置页推入页：一级目的地（`MeDestination`）与二级页面（`MeExtraRoute`），`MeTabView` 二级推入与 `RootView` 的根路由共用。
struct MeRoutePage: View {
    let route: AppRoute
    @ObservedObject var viewModel: MeViewModel
    let localLibrary: LocalBookLibrary?
    let sourceLibrary: SourceLibraryViewModel
    var onNavigate: ((AppRoute) -> Void)? = nil
    @EnvironmentObject private var container: DependencyContainer

    var body: some View {
        Group {
            switch route {
            case .meDestination(.readerSettings): ReaderSettingsPage()
            case .meDestination(.searchSettings): SearchSettingsPage()
            case .meDestination(.bookshelfSettings): BookshelfSettingsPage()
            case .meDestination(.shelfCustomization): BookshelfCustomizationView()
            case .meDestination(.comicReaderSettings): ComicReaderSettingsPage()
            case .meDestination(.rssSubscriptions): RSSSubscriptionsPage(container: container)
            case .meDestination(.sourceDebugger): SourceDebuggerSettingsPage(container: container, library: sourceLibrary)
            case .meDestination(.cacheManagement): CacheManagementPage(viewModel: viewModel)
            case .meDestination(.cloudBackup): CloudBackupPage(viewModel: viewModel, localLibrary: localLibrary)
            case .meDestination(.about): AboutPage()
            case .meDestination(.readingStats): ReadingStatsPage(viewModel: ReadingStatsViewModel(repository: container.readingStatsRepository))
            case .meExtra(.themeManager): ThemeManagerView(store: container.skinStore)
            case .meExtra(.appIconSettings): AppIconSettingsView(gate: container.premiumGate)
            case .meExtra(.homeDockSettings): HomeDockSettingsView()
            case .meExtra(.homeImportMenuSettings): HomeImportMenuSettingsView()
            case .meExtra(.bookshelfBatchExport): BookshelfBatchExportPage(viewModel: viewModel)
            case .meExtra(.ttsConfig): TTSConfigSettingsView(onOpenVoicePackManager: { onNavigate?(.meExtra(.voicePackManager)) })
            case .meExtra(.readerInteraction): ReaderInteractionSettingsPage()
            case .meExtra(.voicePackManager): VoicePackManagerView()
            case .meExtra(.configTransfer): ConfigTransferView(onResetAllData: { try await AppDataReset.perform(using: container) })
            default: EmptyView()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .immersiveNavigationBarCompat()
    }
}

private struct ReaderSettingsPage: View {
    private struct TypographyEditorPresentation: Identifiable {
        let id = UUID()
        let context: ReaderLivePreviewContext
    }

    private enum ActiveSheet: Identifiable {
        case appearanceManager(ReaderAppearanceManagerMode)
        case backgroundPicker(isDark: Bool)
        case dialogueHighlight

        var id: String {
            switch self {
            case .appearanceManager(let mode): return "appearanceManager.\(mode.id)"
            case .backgroundPicker(let isDark): return "backgroundPicker.\(isDark ? "night" : "day")"
            case .dialogueHighlight: return "dialogueHighlight"
            }
        }
    }

    @ObservedObject private var appearance = ReaderAppearanceLibrary.shared
    @ObservedObject private var presetStore = ReaderLayoutPresetStore.shared
    @StateObject private var appearancePreferences = ReaderPreferencesStore()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.readerSystemColorScheme) private var readerSystemColorScheme
    @Environment(\.windowMetrics) private var windowMetrics
    @State private var activeSheet: ActiveSheet?
    @State private var typographyEditorPresentation: TypographyEditorPresentation?
    @State private var allowsDialogueHighlight = PremiumGate.current?.allows(.dialogueHighlight) ?? true
    @State private var paywallFeature: PremiumFeature?
    @State private var sheetPaywallFeature: PremiumFeature?
    @State private var backgroundSheetError: String?
    @State private var themeSelectionTask: Task<Void, Never>?
    @AppStorage("fanjianZi") private var fanjianMode = 0
    @AppStorage("tr_iPadDoubleCol") private var iPadDoubleCol = false
    @AppStorage("changLiang") private var keepScreenOn = false
    @AppStorage(ReaderTimedKeepScreenOn.storageKey) private var keepScreenOnMinutes = 0
    @AppStorage("tr_autoHomeIndicator") private var autoHideHomeIndicator = true
    @AppStorage("reader.page.turn.animation") private var pageTurnAnimationEnabled = true
    @AppStorage(ReaderPreferencesStore.followsSystemReduceMotionKey) private var followsSystemReduceMotion = true
    @AppStorage(ReaderPrefetchPolicy.forwardCountKey) private var prefetchForwardCount = ReaderPrefetchPolicy.normalForwardCount

    /// 阅读外观的系统明暗以真实显示外观为准（外壳外观模式被固定为日间/夜间时，
    /// `colorScheme` 是外壳明暗而非系统明暗）；无探针值时回退当前环境明暗。
    private var readingSystemColorScheme: ColorScheme {
        readerSystemColorScheme ?? colorScheme
    }

    /// 「阅读时屏幕常亮」下方的限时常亮选项：与常亮开关互斥，开关开启时置灰不可交互。
    private var keepScreenOnDurationRow: some View {
        let isDisabled = keepScreenOn
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ForEach(ReaderTimedKeepScreenOn.minuteChoices, id: \.self) { minutes in
                    let isSelected = !isDisabled && keepScreenOnMinutes == minutes
                    Button {
                        AppHaptics.light()
                        if keepScreenOnMinutes == minutes {
                            keepScreenOnMinutes = 0
                        } else {
                            keepScreenOn = false
                            keepScreenOnMinutes = minutes
                        }
                    } label: {
                        Text("\(minutes) 分钟")
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? AppPalette.interactiveAccent : Color.primary)
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(isSelected ? AppPalette.interactiveAccent.opacity(0.14) : Color(.secondarySystemFill))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(isSelected ? AppPalette.interactiveAccent.opacity(0.45) : Color.clear, lineWidth: 1)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isDisabled)
                    .accessibilityIdentifier("reader.settings.keepScreenOn.minutes.\(minutes)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .opacity(isDisabled ? 0.38 : 1)
            Text(isDisabled
                 ? "已开启「阅读时屏幕常亮」，限时选项暂不生效。"
                 : "限时保持屏幕常亮，到时间后恢复自动锁屏；再点一次可取消。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private var activePresetSummary: String {
        switch presetStore.matchState(for: appearancePreferences.currentLayoutPreferences, deviceClass: windowMetrics.readerDeviceClass) {
        case .exact(let entry):
            return entry.name
        case .modified(let entry):
            return "\(entry.name) · 已修改"
        case .unsaved:
            return "自定义排版"
        }
    }

    private var typographyDetailSummary: String {
        let headerStatus = appearancePreferences.showChapterTitle ? "页眉开" : "页眉关"
        let footerStatus = appearancePreferences.pageInfoVisibility.showsFooter ? "页脚开" : "页脚关"
        return "字号 \(Int(appearancePreferences.fontSize)) · 行距 \(Int(appearancePreferences.lineSpacing)) · \(headerStatus) · \(footerStatus)"
    }

    private func openTypographyEditor() {
        appearancePreferences.syncStandardPreferencesFromDefaults()
        let context = ReaderLivePreviewContextFactory.sample(
            viewportSize: windowMetrics.size,
            safeAreaInsets: ReaderViewportLayout.currentWindowSafeAreaInsets(),
            theme: appearance.readingTheme(for: appearancePreferences, systemScheme: readingSystemColorScheme),
            allowsDoubleColumn: iPadDoubleCol,
            turnPageType: appearancePreferences.turnPageType
        )
        typographyEditorPresentation = TypographyEditorPresentation(context: context)
    }

    private func selectDefaultBackground(_ action: @escaping @MainActor () async throws -> Void) {
        themeSelectionTask?.cancel()
        themeSelectionTask = Task {
            do {
                try await action()
            } catch is CancellationError {
            } catch let required as PremiumRequiredError {
                sheetPaywallFeature = required.feature
            } catch {
                backgroundSheetError = error.localizedDescription
            }
        }
    }

    private func backgroundSlotRow(title: String, isDark: Bool, accessibilityID: String) -> some View {
        let resolved = appearance.resolvedAppearance(
            for: appearancePreferences.activeAppearanceSelection,
            isDark: isDark
        )
        let option = resolved.option
        let displayTitle = resolved.wallpaper?.title ?? resolved.palette.title
        return Button {
            activeSheet = .backgroundPicker(isDark: isDark)
        } label: {
            HStack(spacing: 10) {
                Text(title)
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 8)
                ReaderAppearanceSlotThumbnail(
                    option: option,
                    width: 22,
                    height: 28,
                    cornerRadius: 5,
                    fontSize: 10
                )
                Text(displayTitle)
                    .font(.subheadline)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                MeDisclosureChevron()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(AppRowHighlightButtonStyle())
        .accessibilityIdentifier(accessibilityID)
    }

    private var fontNameBinding: Binding<String> {
        Binding(
            get: { appearancePreferences.fontName },
            set: { newValue in
                appearancePreferences.fontName = newValue
                ReaderPreferencesStore.notifyStandardLayoutReloaded(in: .standard)
            }
        )
    }

    var body: some View {
        Form {
            Section {
                Picker("明暗模式", selection: Binding(
                    get: { appearancePreferences.standardAppearanceMode },
                    set: { nextMode in
                        guard nextMode != appearancePreferences.standardAppearanceMode else { return }
                        appearancePreferences.setAppearanceMode(nextMode)
                    }
                )) {
                    ForEach(ReaderDayNightMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("reader.settings.appearanceMode")
                backgroundSlotRow(title: String(localized: "日间背景"), isDark: false, accessibilityID: "reader.settings.defaultBackground")
                backgroundSlotRow(title: String(localized: "夜间背景"), isDark: true, accessibilityID: "reader.settings.defaultNightBackground")
                Button("自定义背景与 XMS 主题") { activeSheet = .appearanceManager(.backgrounds) }
                    .accessibilityIdentifier("reader.settings.manageBackgrounds")
            } header: {
                Text("阅读背景")
            }
            .inkListRowSurface()

            Section {
                Picker("字体", selection: fontNameBinding) {
                    ForEach(appearance.fontOptions.filter { $0.fontName.isEmpty || UIFont(name: $0.fontName, size: 20) != nil }) { option in
                        Text(option.title).tag(option.fontName)
                    }
                }
                .pickerStyle(.menu)
                Button("字体管理") { activeSheet = .appearanceManager(.fonts) }
                    .accessibilityIdentifier("reader.settings.manageFonts")
                Button {
                    openTypographyEditor()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("排版设置")
                                .foregroundStyle(Color.primary)
                            Text(typographyDetailSummary)
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer(minLength: 8)
                        Text(activePresetSummary)
                            .font(.subheadline)
                            .foregroundStyle(Color.secondary)
                        MeDisclosureChevron()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(AppRowHighlightButtonStyle())
                .accessibilityIdentifier("reader.settings.typographyEditor")
            } header: {
                Text("字体与排版")
            }
            .inkListRowSurface()

            Section("正文处理") {
                Picker("繁简转换", selection: $fanjianMode) {
                    ForEach(ReaderChineseConversionMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.menu)
                Button {
                    if allowsDialogueHighlight {
                        activeSheet = .dialogueHighlight
                    } else {
                        themeSelectionTask?.cancel()
                        themeSelectionTask = Task {
                            do {
                                try await PremiumGate.current?.requireResolved(.dialogueHighlight)
                                allowsDialogueHighlight = true
                                activeSheet = .dialogueHighlight
                            } catch is CancellationError {
                            } catch let required as PremiumRequiredError {
                                paywallFeature = required.feature
                            } catch {}
                        }
                    }
                } label: {
                    HStack {
                        Text("对话高亮")
                            .foregroundStyle(Color.primary)
                        Spacer(minLength: 8)
                        ReaderDialogueHighlightStatusBadge(
                            settings: appearancePreferences.globalDialogueHighlight,
                            isLocked: !allowsDialogueHighlight,
                            usesFormSurface: true
                        )
                        MeDisclosureChevron()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(AppRowHighlightButtonStyle())
                .accessibilityIdentifier("reader.settings.dialogueHighlight")
                Picker("小说自动预缓存", selection: $prefetchForwardCount) {
                    ForEach(ReaderPrefetchPolicy.forwardCountChoices, id: \.self) { count in
                        Text("后续 \(count) 章").tag(count)
                    }
                }
                .pickerStyle(.menu)
            }
            .inkListRowSurface()

            Section("屏幕显示") {
                Toggle("阅读时屏幕常亮", isOn: $keepScreenOn)
                keepScreenOnDurationRow
                ReaderStatusBarSettings()
                Toggle("阅读时自动隐藏小横条", isOn: $autoHideHomeIndicator)
            }
            .inkListRowSurface()

            Section("阅读行为") {
                Toggle("轻点翻页动画", isOn: $pageTurnAnimationEnabled)
                Toggle("跟随系统减弱动态效果", isOn: $followsSystemReduceMotion)
                    .accessibilityIdentifier("reader.settings.followSystemReduceMotion")
                Toggle("宽屏时双栏阅读", isOn: $iPadDoubleCol)
            }
            .inkListRowSurface()
        }
        .appSettingsSurface()
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .appearanceManager(let mode):
                ReaderAppearanceManager(
                    fontName: fontNameBinding,
                    preferences: appearancePreferences,
                    isDark: appearance.readingTheme(for: appearancePreferences, systemScheme: readingSystemColorScheme).isDark,
                    mode: mode
                )
            case .backgroundPicker(let initialDark):
                CompatibleNavigationRoot {
                    ReaderThemePanel(
                        appearance: appearance,
                        preferences: appearancePreferences,
                        isDark: appearance.readingTheme(for: appearancePreferences, systemScheme: readingSystemColorScheme).isDark,
                        onSelectColorTheme: { theme, targetIsDark in
                            selectDefaultBackground {
                                _ = try await appearance.selectColorTheme(
                                    theme,
                                    for: appearancePreferences,
                                    systemScheme: readingSystemColorScheme,
                                    targetIsDark: targetIsDark
                                )
                            }
                        },
                        onSelectWallpaper: { wallpaper, targetIsDark in
                            selectDefaultBackground {
                                _ = try await appearance.selectWallpaper(
                                    wallpaper,
                                    for: appearancePreferences,
                                    targetIsDark: targetIsDark
                                )
                            }
                        },
                        onError: { message in backgroundSheetError = message },
                        initialSlotDark: initialDark,
                        usesFormSurface: true
                    )
                    .appSettingsSurface()
                    .navigationTitle("阅读背景")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { activeSheet = nil }
                        }
                    }
                }
                .premiumPaywallSheet(feature: $sheetPaywallFeature)
                .alert(
                    "阅读背景",
                    isPresented: Binding(get: { backgroundSheetError != nil }, set: { if !$0 { backgroundSheetError = nil } })
                ) {
                    Button("确定", role: .cancel) { backgroundSheetError = nil }
                } message: {
                    Text(backgroundSheetError ?? "")
                }
            case .dialogueHighlight:
                CompatibleNavigationRoot {
                    ReaderDialogueHighlightControls(
                        preferences: appearancePreferences,
                        bookID: nil,
                        theme: appearance.readingTheme(for: appearancePreferences, systemScheme: readingSystemColorScheme),
                        usesFormSurface: true
                    )
                    .appSettingsSurface()
                    .navigationTitle("对话高亮")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { activeSheet = nil }
                        }
                    }
                }
                .readerNativeSheetPresentation(.large)
            }
        }
        .onReceive(PremiumGate.observedAccess(for: .dialogueHighlight)) { allowsDialogueHighlight = $0 }
        .onReceive(PremiumGate.observedAccess(for: .readerBookAppearance)) { _ in
            appearancePreferences.migrateEnabledGlobalAppearanceToStandardIfNeeded(using: appearance)
        }
        .premiumPaywallSheet(feature: $paywallFeature) { feature in
            if feature == .dialogueHighlight {
                allowsDialogueHighlight = true
                activeSheet = .dialogueHighlight
            }
        }
        .background(
            Color.clear
                .fullScreenCover(item: $typographyEditorPresentation) { presentation in
                    ReaderUnifiedTypographyEditorView(
                        preferences: appearancePreferences,
                        presetStore: presetStore,
                        appearance: appearance,
                        previewContext: presentation.context,
                        forceStandardScope: true,
                        onDidCommit: { _ in
                            ReaderPreferencesStore.notifyStandardLayoutReloaded(in: .standard)
                        },
                        onDidCancel: {}
                    )
                }
        )
        .onAppear {
            appearancePreferences.syncStandardPreferencesFromDefaults()
            appearancePreferences.migrateEnabledGlobalAppearanceToStandardIfNeeded(using: appearance)
        }
        .onDisappear { themeSelectionTask?.cancel() }
        .navigationTitle("文本阅读")
        .pageLifecycleLog("ReaderSettingsPage") {
            "fontSize=\(Int(appearancePreferences.fontSize)) lineSpacing=\(Int(appearancePreferences.lineSpacing)) headIndent=\(Int(appearancePreferences.headIndentCharacters))"
        }
    }
}

private struct SearchSettingsPage: View {
    @AppStorage("search_showHis") private var showSearchHistory = true
    @AppStorage("search_showRel") private var showSearchRel = true
    @AppStorage("search_filterResultT") private var resultFilterRaw = SearchResultFilterMode.noFilter.rawValue
    @AppStorage("search_filterSourceT") private var sourceTypeFilterRaw = SearchSourceTypeFilter.all.rawValue
    @AppStorage("search.prioritizeUsedSources") private var prioritizeUsedSources = true
    @AppStorage("search.autoVariantFallback") private var autoVariantFallback = true

    var body: some View {
        Form {
            Section("展示内容") {
                Toggle("显示搜索历史", isOn: $showSearchHistory)
                Toggle("输入时显示联想词", isOn: $showSearchRel)
            }
            .inkListRowSurface()

            Section {
                Picker("书源类型筛选", selection: $sourceTypeFilterRaw) {
                    ForEach(SearchSourceTypeFilter.allCases) { filter in
                        Text(filter.title).tag(filter.rawValue)
                    }
                }
                .pickerStyle(.menu)
                Picker("搜索结果过滤方式", selection: $resultFilterRaw) {
                    ForEach(SearchResultFilterMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.menu)
            } header: {
                Text("过滤方式")
            } footer: {
                Text("重要提示：书太多或找不到书时请尝试更改过滤方式")
            }
            .inkListRowSurface()

            Section {
                Toggle("优先常用书源", isOn: $prioritizeUsedSources)
            } header: {
                Text("搜索顺序")
            } footer: {
                Text("先按书源权重，同权重时优先本机阅读过书籍较多的书源；不缩减搜索范围。此排序不使用其他用户的数据。")
            }
            .inkListRowSurface()

            Section {
                Toggle("简繁自动补搜", isOn: $autoVariantFallback)
            } header: {
                Text("简繁匹配")
            } footer: {
                Text("书源没有搜到结果时，自动用繁体或简体异体字再搜一次（如「绝望教室」→「絕望教室」）。关闭后只按输入的原词搜索。")
            }
            .inkListRowSurface()
        }
        .appSettingsSurface()
        .navigationTitle("搜索设置")
        .pageLifecycleLog("SearchSettingsPage") {
            "history=\(showSearchHistory) related=\(showSearchRel)"
        }
    }
}

private struct BookshelfSettingsPage: View {
    @AppStorage(BookshelfResumeCardPreference.resumeCardStorageKey)
    private var resumeCardModeRaw = BookshelfResumeCardPreference.followTheme.rawValue
    @AppStorage(DiscoverDisplayModePreference.discoverModeStorageKey)
    private var discoverDisplayModeRaw = DiscoverDisplayModePreference.followTheme.rawValue
    @AppStorage("bs_showUpdateBadge") private var showsUpdateBadge = true
    @AppStorage("sourceCheck.showBanner") private var showSourceCheckBanner = false
    @AppStorage("bs_updateType") private var updateTypeRaw = BookshelfUpdatePolicy.everyHalfHour.rawValue
    @AppStorage("bs_notifyOnUpdate") private var notifyOnUpdate = false
    @AppStorage("bs_autoAddOnRead") private var autoAddOnRead = false
    @AppStorage("bs_tapCoverOpensDetail") private var tapCoverOpensDetail = false
    @AppStorage(BookOpenAnimationPreference.key) private var bookOpenAnimation = true

    var body: some View {
        Form {
            Section {
                Picker("书架顶部续读卡", selection: $resumeCardModeRaw) {
                    ForEach(BookshelfResumeCardPreference.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("settings.bookshelf.resumeCardMode")

                Picker("发现页展示模式", selection: $discoverDisplayModeRaw) {
                    ForEach(DiscoverDisplayModePreference.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("settings.discover.displayMode")

                Toggle("显示书架更新标记", isOn: $showsUpdateBadge)
                    .accessibilityIdentifier("settings.bookshelf.updateBadge")
                Toggle("显示书源检测进度条", isOn: $showSourceCheckBanner)
            } header: {
                Text("展示与发现")
            }
            .inkListRowSurface()

            Section {
                Picker("书架更新策略", selection: $updateTypeRaw) {
                    ForEach(BookshelfUpdatePolicy.allCases) { policy in
                        Text(policy.title).tag(policy.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .onChangeCompat(of: updateTypeRaw) { _ in
                    BookshelfBackgroundRefreshScheduler.shared.scheduleFromCurrentSettings()
                }
                Toggle("新章节通知", isOn: $notifyOnUpdate)
                    .accessibilityIdentifier("settings.bookshelf.notifyOnUpdate")
                    .onChangeCompat(of: notifyOnUpdate) { enabled in
                        if enabled { BookshelfUpdateNotificationService.shared.requestAuthorizationIfNeeded() }
                    }
            } header: {
                Text("更新与提醒")
            }
            .inkListRowSurface()

            Section {
                Toggle("开始阅读自动加入书架", isOn: $autoAddOnRead)
                Toggle("点击书封进入详情页", isOn: $tapCoverOpensDetail)
                    .accessibilityIdentifier("settings.bookshelf.tapDetail")
                Toggle("打开书籍时播放翻书动画", isOn: $bookOpenAnimation)
                    .accessibilityIdentifier("settings.bookshelf.openAnimation")
            } header: {
                Text("阅读入口")
            }
            .inkListRowSurface()
        }
        .appSettingsSurface()
        .navigationTitle("书架设置")
        .pageLifecycleLog("BookshelfSettingsPage") {
            "update=\(updateTypeRaw) notify=\(notifyOnUpdate) badge=\(showsUpdateBadge)"
        }
    }
}

@MainActor private struct ComicReaderSettingsPage: View {
    /// 与阅读器面板共用同一个设置对象：默认值只在 `ComicReaderSettings.init` 一处定义，
    /// 这里不再逐个声明 `@AppStorage` 默认值（两处默认值曾经出现不一致）。
    @StateObject private var settings = ComicReaderSettings()

    var body: some View {
        Form {
            Section("章节标题样式") {
                Stepper(value: $settings.chapterFontSize,
                        in: ReaderPageHeaderStyle.fontSizeRange,
                        step: 1) {
                    Text("字号 \(Int(settings.chapterHeaderStyle.fontSize))")
                }
                ComicChapterWeightGrid(
                    weight: $settings.chapterFontWeight,
                    titleColor: .secondary,
                    fillColor: Color.primary.opacity(0.06)
                )
            }
            .inkListRowSurface()

            Section("缓存") {
                Toggle(ComicReaderSettings.title(for: ComicReaderSettings.Key.prefetchingEnabled), isOn: $settings.prefetchingEnabled)
                Text(ComicReaderSettings.prefetchingDescription)
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .inkListRowSurface()

            Section("进度信息") {
                Toggle(ComicReaderSettings.title(for: ComicReaderSettings.Key.showChapterTitle), isOn: $settings.showChapterTitle)
                Toggle(ComicReaderSettings.title(for: ComicReaderSettings.Key.showPageProgress), isOn: $settings.showPageProgress)
                Toggle(ComicReaderSettings.title(for: ComicReaderSettings.Key.showFullProgress), isOn: $settings.showFullProgress)
            }
            .inkListRowSurface()

            Section(ComicReaderSettings.title(for: ComicReaderSettings.Key.comicBackground)) {
                ComicBackgroundPalettePicker(
                    selection: $settings.comicBackground,
                    captionColor: .secondary,
                    ringColor: Color.primary.opacity(0.18),
                    selectedTitleColor: .primary
                )
                Text(ComicReaderSettings.comicBackgroundDescription)
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .inkListRowSurface()

            Section("滚动") {
                Toggle(ComicReaderSettings.title(for: ComicReaderSettings.Key.fastScroll), isOn: $settings.fastScroll)
                Text("开启后，松手滑行距离更长，适合快速浏览长条漫画。")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle(ComicReaderSettings.title(for: ComicReaderSettings.Key.showDividers), isOn: $settings.showDividers)
                Toggle(ComicReaderSettings.title(for: ComicReaderSettings.Key.showScrollIndicator), isOn: $settings.showScrollIndicator)
            }
            .inkListRowSurface()
        }
        .appSettingsSurface()
        .navigationTitle("漫画阅读")
        .pageLifecycleLog("ComicReaderSettingsPage") {
            "fastScroll=\(settings.fastScroll) showDivider=\(settings.showDividers)"
        }
    }
}

private struct CacheManagementPage: View {
    @ObservedObject var viewModel: MeViewModel
    @State private var pendingClear: CacheClearAction?

    /// 清理前先确认：正文与漫画缓存里含离线下载的内容，误点一下就要重新下载。
    private enum CacheClearAction: String, Identifiable {
        case chapters, covers, comicImages, speechAudio, searchHistory, all
        var id: String { rawValue }

        var title: String {
            switch self {
            case .chapters: return String(localized: "清理正文缓存？")
            case .covers: return String(localized: "清理封面缓存？")
            case .comicImages: return String(localized: "清理漫画图片缓存？")
            case .speechAudio: return String(localized: "清理朗读音频缓存？")
            case .searchHistory: return String(localized: "清理搜索历史？")
            case .all: return String(localized: "全部清理？")
            }
        }

        var message: String {
            switch self {
            case .chapters: return String(localized: "已缓存和离线下载的章节正文（含正文里的图片）都会删除，之后阅读需要重新联网下载。")
            case .covers: return String(localized: "封面会在下次显示时重新下载。")
            case .comicImages: return String(localized: "已缓存和离线下载的漫画图片都会删除，之后阅读需要重新联网下载。")
            case .speechAudio: return String(localized: "正在使用的音频会保留。其余音频会在需要时重新生成，在线音色需要联网。")
            case .searchHistory: return String(localized: "搜索历史将被清空。")
            case .all: return String(localized: "将清理正文、封面、漫画图片、朗读音频缓存和搜索历史，其中包括离线下载内容。正在使用的朗读音频会保留。")
            }
        }
    }

    var body: some View {
        List {
            Section {
                statRow(
                    String(localized: "封面缓存"),
                    value: String(localized: "\(viewModel.cacheSummary.coverCacheCount) 张 · \(ByteCountFormatter.string(fromByteCount: viewModel.cacheSummary.coverCacheBytes, countStyle: .file))")
                )
                statRow(
                    String(localized: "朗读音频缓存"),
                    value: ByteCountFormatter.string(fromByteCount: viewModel.cacheSummary.speechCacheBytes, countStyle: .file)
                )
                actionButton(String(localized: "清理封面缓存"), role: .destructive) { pendingClear = .covers }
                actionButton(String(localized: "清理朗读音频缓存"), role: .destructive) { pendingClear = .speechAudio }
            } header: {
                Text("临时缓存")
            } footer: {
                Text("封面和朗读音频为临时缓存，清理后会在需要时重新下载或生成（正在使用的朗读音频会保留）。")
            }
            .inkListRowSurface()

            Section {
                statRow(
                    String(localized: "正文缓存"),
                    value: String(localized: "\(viewModel.cacheSummary.chapterCacheCount) 章 · \(ByteCountFormatter.string(fromByteCount: viewModel.cacheSummary.chapterCacheBytes, countStyle: .file))")
                )
                statRow(
                    String(localized: "正文图片"),
                    value: ByteCountFormatter.string(fromByteCount: viewModel.cacheSummary.contentImageBytes, countStyle: .file)
                )
                statRow(
                    String(localized: "漫画图片"),
                    value: ByteCountFormatter.string(fromByteCount: viewModel.cacheSummary.comicImageBytes, countStyle: .file)
                )
                actionButton(
                    String(localized: "清理正文缓存"),
                    subtitle: String(localized: "含离线下载章节与正文图片"),
                    role: .destructive
                ) { pendingClear = .chapters }
                actionButton(
                    String(localized: "清理漫画图片缓存"),
                    subtitle: String(localized: "含离线下载漫画图片"),
                    role: .destructive
                ) { pendingClear = .comicImages }
            } header: {
                Text("离线下载与阅读缓存")
            } footer: {
                Text("正文与漫画缓存同时包含离线下载内容，清理后再次阅读需要重新联网下载。漫画图片缓存超过 512 MB 会自动清理较早的页。")
            }
            .inkListRowSurface()

            Section {
                statRow(
                    String(localized: "搜索历史"),
                    value: String(localized: "\(viewModel.cacheSummary.searchHistoryCount) 条")
                )
                actionButton(String(localized: "清理搜索历史"), role: .destructive) { pendingClear = .searchHistory }
            } header: {
                Text("搜索历史")
            } footer: {
                Text("仅清空本机搜索记录，不影响书架、书源与离线下载内容。")
            }
            .inkListRowSurface()

            Section {
                actionButton(
                    String(localized: "全部清理"),
                    subtitle: String(localized: "包含临时缓存、离线下载与搜索历史"),
                    role: .destructive
                ) { pendingClear = .all }
            } header: {
                Text("一键清理")
            } footer: {
                Text("将一次性清理临时缓存（封面、朗读音频）、离线下载（正文与漫画图片）以及搜索历史；正在使用的朗读音频会保留。")
            }
            .inkListRowSurface()
        }
        .appSettingsSurface()
        .navigationTitle("存储与缓存")
        .task { await viewModel.loadSummary() }
        .alert(
            pendingClear?.title ?? "",
            isPresented: Binding(get: { pendingClear != nil }, set: { if !$0 { pendingClear = nil } }),
            presenting: pendingClear
        ) { action in
            Button("取消", role: .cancel) { pendingClear = nil }
            Button("清理", role: .destructive) {
                pendingClear = nil
                Task { await perform(action) }
            }
        } message: { action in
            Text(action.message)
        }
        .alert("提示", isPresented: Binding(
            get: { viewModel.actionMessage != nil },
            set: { if !$0 { viewModel.dismissMessage() } }
        )) {
            Button("知道了", role: .cancel) { viewModel.dismissMessage() }
        } message: {
            Text(viewModel.actionMessage ?? "")
        }
        .overlay {
            if viewModel.isClearing {
                ProgressView("处理中…")
                    .padding(AppSpacing.standard)
                    .appBlurBackground(in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .pageLifecycleLog("CacheManagementPage") {
            "chapterCache=\(viewModel.cacheSummary.chapterCacheCount) coverCache=\(viewModel.cacheSummary.coverCacheCount) clearing=\(viewModel.isClearing)"
        }
    }

    private func statRow(_ title: String, value: String) -> some View {
        AppAdaptivePair {
            Text(title)
        } second: {
            Text(value)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func perform(_ action: CacheClearAction) async {
        switch action {
        case .chapters: await viewModel.clearChapterCache()
        case .covers: await viewModel.clearCoverCache()
        case .comicImages: await viewModel.clearComicImageCache()
        case .speechAudio: await viewModel.clearSpeechCache()
        case .searchHistory: await viewModel.clearSearchHistory()
        case .all: await viewModel.clearAllCache()
        }
    }

    @ViewBuilder
    private func actionButton(_ title: String, subtitle: String? = nil, role: ButtonRole?, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if viewModel.isClearing {
                    ProgressView()
                        .scaleEffect(0.75)
                }
            }
        }
        .disabled(viewModel.isClearing)
    }
}

/// 「主题与外观」分区：内置主题（灯下/夜阑需要 Pro）、全主题外观模式、已安装的导入主题、应用图标与悬浮导航栏。
private struct AppearanceSettingsSection: View {
    @ObservedObject var store: AppSkinStore
    let premiumGate: PremiumGate
    @ObservedObject private var entitlements: EntitlementStore
    let search: SettingsSearch
    let editDrawer: () -> Void
    /// iOS 16.x path 根栈上的二级页面出口；为 nil 时沿用页面内 NavigationLink。
    var openExtraRoute: ((MeExtraRoute) -> Void)? = nil
    @AppStorage(AppAppearanceMode.defaultsKey) private var appAppearanceRaw = AppAppearanceMode.system.rawValue
    @AppStorage(HomeDockSettings.modeKey) private var homeDockModeRaw = HomeDockSettings.defaultMode.rawValue
    @AppStorage(HomeDockConfiguration.dockConfigStorageKey) private var dockConfigRaw = ""
    @State private var isSwitching = false
    @State private var switchTask: Task<Void, Never>?
    @State private var applyError: String?
    @State private var paywallFeature: PremiumFeature?
    /// 被付费拦下的主题：在付费页解锁后直接切过去。
    @State private var blockedThemeID: String?

    init(
        store: AppSkinStore,
        premiumGate: PremiumGate,
        search: SettingsSearch,
        editDrawer: @escaping () -> Void,
        openExtraRoute: ((MeExtraRoute) -> Void)? = nil
    ) {
        self.store = store
        self.premiumGate = premiumGate
        _entitlements = ObservedObject(wrappedValue: premiumGate.entitlements)
        self.search = search
        self.editDrawer = editDrawer
        self.openExtraRoute = openExtraRoute
    }

    private struct Option: Identifiable {
        let id: String
        let title: String
    }

    private var options: [Option] {
        AppTheme.builtins.map { theme in
            let locked = theme.requiredFeature.map { premiumGate.isEnforced && !entitlements.isUnlocked($0) } ?? false
            return Option(id: theme.id, title: locked ? "\(theme.title)（Pro）" : theme.title)
        } + store.installed.filter(\.isUsable).map { Option(id: $0.id, title: $0.title) }
    }

    private var currentTitle: String { store.theme.title }

    private var brokenThemes: [ThemeLibrary.Entry] { store.installed.filter { !$0.isUsable } }

    private func switchTheme(to themeID: String) {
        guard !isSwitching else { return }
        // 权益已有结论（含启动时读到的本机快照）：同步切换，点击即生效。
        do {
            if try store.applyIfResolved(themeID: themeID) { return }
        } catch {
            handleSwitchFailure(error, themeID: themeID)
            return
        }
        // 仅首次安装且没有本机快照、StoreKit 尚未返回时才会走到这里；静默等待，不显示提示。
        isSwitching = true
        switchTask = Task {
            defer { isSwitching = false }
            do {
                try await store.applyResolved(themeID: themeID)
            } catch is CancellationError {
                return
            } catch {
                handleSwitchFailure(error, themeID: themeID)
            }
        }
    }

    private func handleSwitchFailure(_ error: Error, themeID: String) {
        if let feature = error.premiumRequiredFeature {
            blockedThemeID = themeID
            paywallFeature = feature
        } else {
            applyError = error.localizedDescription
        }
    }

    private var themePlazaRowLabel: some View {
        HStack(spacing: AppSpacing.compact) {
            SettingsRowIcon(systemImage: "sparkles")
            Text("主题广场").lineLimit(1)
            Spacer(minLength: 8)
            if store.isReadingImport { ProgressView() }
            else if !store.installed.isEmpty { Text("已导入 \(store.installed.count) 个").foregroundStyle(.secondary).lineLimit(1) }
        }
    }

    private var homeDockRowLabel: some View {
        SettingsRowLabel(
            title: String(localized: "悬浮栏按键"),
            systemImage: "slider.horizontal.3",
            detail: "\(HomeDockConfiguration.decoded(from: dockConfigRaw).visibleCount) 项"
        )
    }

    var body: some View {
        let usesRootRoute = openExtraRoute != nil
        let showsDockManageRow = HomeDockSettings.mode(fromRaw: homeDockModeRaw) != .off
        Section {
            if search.contains(.skin) {
                Picker(selection: Binding(
                    get: { store.theme.id },
                    set: { selection in
                        guard selection != store.theme.id else { return }
                        switchTheme(to: selection)
                    }
                )) {
                    ForEach(options) { option in
                        Text(option.title).tag(option.id)
                    }
                } label: {
                    SettingsRowLabel(title: String(localized: "界面风格"), systemImage: "paintpalette")
                }
                .pickerStyle(.menu)
                .disabled(isSwitching)
                .onDisappear { switchTask?.cancel() }
                .accessibilityIdentifier("app.skin.picker")
                .accessibilityValue(currentTitle)
                .premiumPaywallSheet(feature: $paywallFeature) { _ in
                    guard let themeID = blockedThemeID else { return }
                    blockedThemeID = nil
                    switchTheme(to: themeID)
                }
                .alert("主题无法使用", isPresented: Binding(
                    get: { applyError != nil },
                    set: { if !$0 { applyError = nil } }
                )) {
                    Button("好", role: .cancel) { applyError = nil }
                } message: {
                    Text(applyError ?? "")
                }
            }

            if search.contains(.mode) {
                Picker(selection: $appAppearanceRaw) {
                    ForEach(AppAppearanceMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                } label: {
                    SettingsRowLabel(title: String(localized: "外观模式"), systemImage: "circle.lefthalf.filled")
                }
                .pickerStyle(.menu)
                .disabled(store.theme.fixedColorSchemeForSystemChrome != nil)
                .accessibilityIdentifier("app.appearance.mode")
                .accessibilityValue(AppAppearanceMode.stored(appAppearanceRaw).title)
            }

            if search.contains(.plaza) {
                MeRouteRow(usesRootRoute: usesRootRoute, identifier: "app.theme.installed", action: { openExtraRoute?(.themeManager) },
                           label: { themePlazaRowLabel }, destination: { ThemeManagerView(store: store) })
            }
            if search.contains(.icon) {
                MeRouteRow(
                    usesRootRoute: usesRootRoute,
                    identifier: "settings.appIcons",
                    action: { openExtraRoute?(.appIconSettings) },
                    label: {
                        SettingsRowLabel(
                            title: String(localized: "应用图标"),
                            systemImage: "square.grid.2x2",
                            proFeature: .alternateAppIcons,
                            premiumGate: premiumGate
                        )
                    },
                    destination: { AppIconSettingsView(gate: premiumGate) }
                )
            }

            if search.contains(.dock) || (!showsDockManageRow && search.contains(.dockItems)) {
                Picker(selection: $homeDockModeRaw) {
                    ForEach(HomeDockMode.allCases, id: \.rawValue) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                } label: {
                    SettingsRowLabel(title: String(localized: "悬浮导航栏"), systemImage: "dock.rectangle")
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("settings.homeDock.mode")
            }

            if showsDockManageRow && search.contains(.dockItems) {
                MeRouteRow(
                    usesRootRoute: usesRootRoute,
                    identifier: "settings.homeDock.manage",
                    action: { openExtraRoute?(.homeDockSettings) },
                    label: { homeDockRowLabel },
                    destination: { HomeDockSettingsView() }
                )
            }
            if search.contains(.drawer) {
                Button(action: editDrawer) {
                    HStack(spacing: AppSpacing.compact) {
                        SettingsRowLabel(title: "编辑侧滑菜单", systemImage: "sidebar.left")
                        Spacer(minLength: 8)
                        MeDisclosureChevron()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(AppRowHighlightButtonStyle())
                .accessibilityIdentifier("settings.drawerMenuEditor")
            }
        } header: {
            Text("外观与导航")
        } footer: {
            if store.theme.fixedColorSchemeForSystemChrome != nil || store.fallbackReason != nil || !brokenThemes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    if store.theme.fixedColorSchemeForSystemChrome != nil {
                        Text("当前导入主题使用固定配色，暂不支持切换日间/夜间模式。")
                            .foregroundStyle(.secondary)
                    }
                    if let reason = store.fallbackReason {
                        (Text(Image(systemName: "exclamationmark.triangle.fill")) + Text(" " + reason))
                            .foregroundStyle(.orange)
                    }
                    if !brokenThemes.isEmpty {
                        Text("有 \(brokenThemes.count) 个主题无法使用，可在「主题广场」里查看原因或删除。")
                    }
                }
            }
        }
        .inkListRowSurface()
        .task { await store.reloadInstalledInBackground() }
    }
}

private struct SettingsKeyboardDismissal: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.scrollDismissesKeyboard(.interactively)
        } else {
            content
        }
    }
}

/// 搜索只筛选现有入口，导航、权限及开关仍由各设置项处理。
struct SettingsSearch {
    enum Entry: CaseIterable, Hashable {
        case premium, readerShortcuts
        case skin, mode, plaza, icon, dock, dockItems, drawer
        case sort, shelfSettings, custom, groups, plus
        case text, gestures, comic, tts, dictionary, history, stats
        case sources, searchSettings, rss, debugger
        case wifi, lan, downloads, backup, export, storage
        case resume, haptics, about
    }

    private static let terms: [Entry: String] = [
        .readerShortcuts: "阅读器亮度 跟随系统亮度 翻页方式 仿真翻页 微光 水波纹 纸页 纸张",
        .premium: "会员 红笺墨语 Pro 购买 恢复购买 订阅 激活 高级功能 权益",
        .skin: "外观与导航 界面风格 主题 皮肤 香色 经典 纸墨 灯下 夜阑 红笺雅致",
        .mode: "外观与导航 外观模式 日间 夜间 深色模式 浅色 暗黑 跟随系统",
        .plaza: "外观与导航 主题广场 导入主题 主题管理 我的主题 主题包 主题导入 主题导出 自定义皮肤 配色",
        .icon: "外观与导航 应用图标 App 图标 桌面图标",
        .dock: "外观与导航 悬浮导航栏 开启 关闭 底部导航栏 Dock 悬浮栏按键",
        .dockItems: "外观与导航 悬浮栏按键 底栏设置 底部菜单 导航栏按键 独立搜索按钮 图标文字 添加书籍 统计 推荐 排序",
        .drawer: "外观与导航 编辑侧滑菜单 侧边栏 侧栏 侧滑栏 抽屉 自定义侧滑菜单 菜单排序",
        .sort: "书架 书架排序 综合排序 按阅读时间 按添加时间 按更新时间",
        .shelfSettings: "书架 书架设置 书架顶部续读卡 发现页展示模式 始终列表 始终精选 书架更新策略 自动更新 更新频率 更新与提醒 显示书架更新标记 角标 新章节通知 显示书源检测进度条 开始阅读自动加入书架 点击书封进入详情页 打开书籍时播放翻书动画",
        .custom: "书架 书架样式 书架自定义 列表模式 书封模式 封面 字段 每行书籍量 列数 间距 标题 作者 字号 字体 书架布局 样式库 导入导出",
        .groups: "书架 管理分组 书架分组 分组管理 自定义分组 新建分组 默认书架",
        .plus: "书架 书架加号菜单 导入书籍或书源 扫码导入书源 二维码 从剪贴板导入书源 传书开关",
        .text: "阅读与听书 文本阅读 小说阅读 阅读设置 正文处理 屏幕显示 阅读行为 明暗模式 跟随系统 日间 夜间 日间背景 夜间背景 日间主题 夜间主题 日间壁纸 夜间壁纸 默认壁纸 日夜壁纸 背景图片 纸张 纯色 相册 我的图片 阅读背景 配色 字体管理 自定义背景与 XMS 主题 导入字体 排版设置 排版方案 正文字号 字重 字距 行距 行间距 段距 段间距 首行缩进 边距 对齐 标题 页眉 页脚 页码 进度 精排 经典 对话高亮 高亮引号 包含引号 交替颜色 单色 对话颜色 繁简转换 简繁 小说自动预缓存 预加载 阅读时屏幕常亮 限时常亮 休眠 系统状态栏 时间 信号 电量 电池 状态栏颜色 状态栏文字 页码 自动深色模式 深色模式 阅读时自动隐藏小横条 轻点翻页动画 跟随系统减弱动态效果 宽屏时双栏阅读 iPad",
        .gestures: "阅读与听书 阅读交互 文本阅读 漫画阅读 小说手势 漫画手势 阅读手势 四向手势 四向滑动手势 上滑 下滑 左滑 右滑 滑动提示 点击区域 点按翻页 九宫格 点击翻页区域 长按正文选字 选字工具栏 复制 划线 笔记 分享 词典 净化 搜索 角色 书签 换源 菜单 手势说明 使用教程",
        .comic: "阅读与听书 漫画阅读 边读边自动缓存 预加载 漫画背景 章节标题 字号 字重 进度信息 显示章节页进度 显示全书百分比 快速滚动 显示分割线 显示滚动条",
        .tts: "阅读与听书 听书设置 听书服务商 朗读 语音包 导入语音包 语音包管理 TTS 系统语音 语速 音色 播放 语音服务商 预取 合成 同角色合并合成 演播导演 角色 分段 隐私 HTTP 语音模型 自定义 AI 小米 MiMo BYOK API Key MiniMax 豆包 OpenAI",
        .dictionary: "阅读与听书 词典规则 字典 查词 导入词典 添加规则",
        .history: "阅读与听书 阅读足迹 阅读历史 阅读记录 最近阅读 浏览记录",
        .stats: "阅读与听书 阅读统计 阅读时长 今日阅读 阅读记录 阅读时间",
        .sources: "书源与探索 书源管理 站点管理 书源检测 导入书源 书源分组",
        .searchSettings: "书源与探索 搜索设置 显示搜索历史 输入时显示联想词 书源类型筛选 小说 漫画 音频 视频 搜索结果过滤方式 匹配关键字 包含关键字 按作者 优先常用书源 搜索顺序 简繁自动补搜 简繁匹配 搜索与订阅",
        .rss: "书源与探索 RSS 订阅 订阅源 订阅管理 导入订阅 搜索与订阅",
        .debugger: "书源与探索 书源调试器 规则 调试 日志 测试书源",
        .wifi: "传输与数据 WiFi传书与字体 WiFi传输与字体 WiFi传字体 书籍传输 无线传输 无线传书 传书 传字体 导入字体 数据管理",
        .lan: "传输与数据 局域网阅读 LAN 局域网传输 局域网共享 局域网漫画 数据管理",
        .downloads: "传输与数据 下载管理 离线下载 小说下载 漫画下载 缓存管理",
        .backup: "传输与数据 备份与同步 云端备份 本地备份 导入 导出 从文件恢复 恢复备份 iCloud WebDAV 自动备份 备份间隔 服务器 配置 账号 密码 备份记录 恢复历史 备份范围 多设备同步 重置设置与数据 恢复默认设置 清空全部本机数据 清除数据 数据管理",
        .export: "传输与数据 书架批量导出 整书导出 TXT EPUB 导出书籍 数据管理",
        .storage: "传输与数据 存储与缓存管理 存储空间 临时缓存 封面缓存 朗读音频缓存 正文缓存 章节正文 正文图片 漫画图片 离线下载 清理搜索历史 全部清理 一键清理 清空缓存 数据管理",
        .resume: "通用 启动后继续上次阅读 自动续读 启动阅读",
        .haptics: "通用 振动反馈 震动 触感反馈",
        .about: "通用 关于我们 版本 更新 贡献者 开源 许可证 Github 隐私 声明 反馈 诊断 日志",
    ]

    private let matches: Set<Entry>
    private let words: [String]
    let isSearching: Bool

    init(_ query: String) {
        let normalized = query.replacingOccurrences(of: "wi[-‐‑– ]fi", with: "wifi",
                                                  options: [.regularExpression, .caseInsensitive])
        let words = normalized.split(whereSeparator: { $0.isWhitespace }).map { String($0) }
        self.words = words
        isSearching = !words.isEmpty
        matches = Set(Entry.allCases.filter { entry in
            let text = Self.terms[entry] ?? ""
            return words.allSatisfy { text.localizedStandardContains($0) }
        })
    }

    func hint(_ entry: Entry) -> String? {
        guard isSearching, let terms = Self.terms[entry] else { return nil }
        let termsByName = terms.split(separator: " ").map { String($0) }
        let labels = termsByName.dropFirst(2).filter { term in
            words.contains { term.localizedStandardContains($0) }
        }
        return labels.first
    }

    var hasOtherResults: Bool { matches.contains { $0 != .premium } }

    func contains(_ entry: Entry) -> Bool { matches.contains(entry) }
}
