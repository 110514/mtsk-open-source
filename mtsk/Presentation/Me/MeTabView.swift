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
    @AppStorage(AppHaptics.userDefaultsKey) private var hapticsEnabled = true
    @State private var showsDictionaryRules = false
    @AppStorage(ReadingStatsHomePreference.key) private var showHomeReadingStats = ReadingStatsHomePreference.defaultValue
    @AppStorage("bs_notifyOnUpdate") private var notifyOnUpdate = false
    @ObservedObject private var ttsProfiles = TTSProfileStore.shared
    @AppStorage("bs_autoAddOnRead") private var autoAddOnRead = false
    @AppStorage("bs_sortType") private var sortTypeRaw = BookshelfSortMode.mixed.rawValue
    @AppStorage(DiscoverDisplayModePreference.discoverModeStorageKey)
    private var discoverDisplayModeRaw = DiscoverDisplayModePreference.followTheme.rawValue
    @AppStorage(BookshelfResumeCardPreference.resumeCardStorageKey)
    private var resumeCardModeRaw = BookshelfResumeCardPreference.followTheme.rawValue
    @AppStorage("bs_updateType") private var updateTypeRaw = BookshelfUpdatePolicy.everyHalfHour.rawValue

    @AppStorage("autoRead") private var autoRead = false
    @AppStorage("bs_tapCoverOpensDetail") private var tapCoverOpensDetail = false
    @AppStorage("bs_showUpdateBadge") private var showsUpdateBadge = true
    @AppStorage("sourceCheck.showBanner") private var showSourceCheckBanner = false
    @AppStorage(BookOpenAnimationPreference.key) private var bookOpenAnimation = true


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
        List {
            if PremiumAvailability.isEntryVisible() {
                PremiumEntrySection(store: container.entitlementStore)
            }

            AppearanceSettingsSection(
                store: container.skinStore,
                premiumGate: container.premiumGate,
                openExtraRoute: usesRootRouteNavigation ? { route in openRoute(.meExtra(route)) } : nil
            )

            Section {
                Group {
                    BookshelfSortModeMenuRow(selectionRaw: $sortTypeRaw)
                    Picker("发现页展示模式", selection: $discoverDisplayModeRaw) {
                        ForEach(DiscoverDisplayModePreference.allCases) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("settings.discover.displayMode")
                    Picker("书架顶部续读卡", selection: $resumeCardModeRaw) {
                        ForEach(BookshelfResumeCardPreference.allCases) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("settings.bookshelf.resumeCardMode")
                    Picker("书架更新策略", selection: $updateTypeRaw) {
                        ForEach(BookshelfUpdatePolicy.allCases) { policy in
                            Text(policy.title).tag(policy.rawValue)
                        }
                    }
                    .pickerStyle(.menu)
                    .onChangeCompat(of: updateTypeRaw) { _ in
                        BookshelfBackgroundRefreshScheduler.shared.scheduleFromCurrentSettings()
                    }
                    settingsRow(title: String(localized: "书架自定义"), destination: .shelfCustomization)
                        .accessibilityIdentifier("settings.bookshelf.customization")
                    Toggle("新章节通知", isOn: $notifyOnUpdate)
                        .accessibilityIdentifier("settings.bookshelf.notifyOnUpdate")
                        .onChangeCompat(of: notifyOnUpdate) { enabled in
                            if enabled { BookshelfUpdateNotificationService.shared.requestAuthorizationIfNeeded() }
                        }
                    Toggle(String(localized: "首页显示统计"), isOn: $showHomeReadingStats)
                        .accessibilityIdentifier("settings.home.readingStatsTab")
                    Toggle("显示书架更新标记", isOn: $showsUpdateBadge)
                        .accessibilityIdentifier("settings.bookshelf.updateBadge")
                    Toggle("启动后继续上次阅读", isOn: $autoRead)
                }
                Group {
                    Toggle("开始阅读自动加入书架", isOn: $autoAddOnRead)
                    Toggle("点击书封进入详情页", isOn: $tapCoverOpensDetail)
                        .accessibilityIdentifier("settings.bookshelf.tapDetail")
                    Toggle("打开书籍时播放翻书动画", isOn: $bookOpenAnimation)
                        .accessibilityIdentifier("settings.bookshelf.openAnimation")
                    Toggle("显示书源检测进度条", isOn: $showSourceCheckBanner)
                }
            } header: {
                Text("书架与首页")
            } footer: {
                Text("关闭「显示书源检测进度条」时，书架顶部不显示“快速检测中”，检测完成后仅提示结果。")
            }

            Section {
                settingsRow(title: String(localized: "文本阅读"), destination: .readerSettings)
                settingsRow(title: String(localized: "漫画阅读"), destination: .comicReaderSettings)
                MeRouteRow(usesRootRoute: usesRootRouteNavigation, identifier: "settings.tts",
                           action: { openExtraRoute(.ttsConfig) }, label: { ttsSettingsRowLabel }, destination: { TTSConfigSettingsView() })
                settingsRow(title: String(localized: "阅读统计"), destination: .readingStats)
                settingsRow(title: String(localized: "RSS 订阅"), destination: .rssSubscriptions)
                settingsRow(title: String(localized: "书源调试器"), destination: .sourceDebugger)
                Button("词典规则") { showsDictionaryRules = true }
            } header: {
                Text("阅读与听书")
            } footer: {
                Text("文本、漫画与听书设置各自独立；前往「听书设置」可直接管理语音服务与语音包。")
            }

            Section {
                settingsRow(title: String(localized: "搜索设置"), destination: .searchSettings)
                settingsRow(title: String(localized: "备份与同步"), destination: .cloudBackup)
                    .accessibilityIdentifier("settings.cloudBackup")
                MeRouteRow(
                    usesRootRoute: usesRootRouteNavigation,
                    identifier: "settings.bookshelfBatchExport",
                    action: { openExtraRoute(.bookshelfBatchExport) },
                    label: {
                        HStack {
                            Text("书架批量导出")
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                    },
                    destination: { BookshelfBatchExportPage(viewModel: viewModel) }
                )
                settingsRow(title: String(localized: "存储与缓存管理"), destination: .cacheManagement)
            } header: {
                Text("搜索与存储")
            } footer: {
                Text("管理搜索偏好、本地与云端备份、重置设置与数据、书架整书导出及缓存空间。")
            }

            Section {
                Toggle("振动反馈", isOn: $hapticsEnabled)
                    .accessibilityIdentifier("settings.haptics.enabled")
            } header: {
                Text("交互与反馈")
            } footer: {
                Text("关闭后，App 内的按键、目录和列表操作均不触发振动。")
            }
        }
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

    private var ttsSettingsRowLabel: some View {
        HStack {
            Text("听书设置").foregroundStyle(.primary).lineLimit(1)
            Spacer()
            Text(ttsProfiles.activeProfile.name).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private func settingsRow(title: String, value: String? = nil, destination: MeDestination) -> some View {
        Button {
            openDestination(destination)
        } label: {
            HStack {
                Text(title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                if let value, !value.isEmpty {
                    Text(value)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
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

    /// 宽屏（iPad）限制可读宽度并居中；手机等紧凑宽度直接填满，不再叠加 `maxWidth: 760` 的内层 frame。
    @ViewBuilder
    private func widthCapped<V: View>(_ view: V) -> some View {
        if horizontalSizeClass == .regular {
            view
                .frame(maxWidth: AppWideLayout.listWidth)
                .frame(maxWidth: .infinity)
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

/// 设置页路由行：走根路由推入时用按钮 + 披露箭头，其余沿用页面内 NavigationLink。
private struct MeRouteRow<Label: View, Destination: View>: View {
    let usesRootRoute: Bool; var identifier: String? = nil; let action: () -> Void
    @ViewBuilder let label: () -> Label; @ViewBuilder let destination: () -> Destination

    var body: some View {
        if usesRootRoute {
            Button(action: action) {
                HStack(spacing: 6) {
                    label()
                        .foregroundStyle(.primary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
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
            case .meDestination(.readerSettings): ReaderSettingsPage(onOpenInteraction: { onNavigate?(.meExtra(.readerInteraction)) })
            case .meDestination(.searchSettings): SearchSettingsPage()
            case .meDestination(.bookshelfSettings): BookshelfSettingsPage()
            case .meDestination(.shelfCustomization): BookshelfCustomizationView()
            case .meDestination(.comicReaderSettings): ComicReaderSettingsPage()
            case .meDestination(.rssSubscriptions): RSSSubscriptionsPage(container: container)
            case .meDestination(.sourceDebugger): SourceDebuggerSettingsPage(container: container, library: sourceLibrary)
            case .meDestination(.cacheManagement): CacheManagementPage(viewModel: viewModel)
            case .meDestination(.cloudBackup): CloudBackupPage(viewModel: viewModel, localLibrary: localLibrary)
            case .meDestination(.about): AboutPage(viewModel: viewModel)
            case .meDestination(.readingStats): ReadingStatsPage(viewModel: ReadingStatsViewModel(repository: container.readingStatsRepository))
            case .meExtra(.themeManager): ThemeManagerView(store: container.skinStore)
            case .meExtra(.appIconSettings): AppIconSettingsView(gate: container.premiumGate)
            case .meExtra(.homeDockSettings): HomeDockSettingsView()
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

    /// iOS 16.x path 根栈上「阅读交互」经根路由推入；其余系统沿用页面内 NavigationLink。
    var onOpenInteraction: (() -> Void)? = nil
    private var usesRootRouteNavigation: Bool {
        RootNavigationMechanism.usesPathDrivenStack && onOpenInteraction != nil
    }

    init(onOpenInteraction: (() -> Void)? = nil) { self.onOpenInteraction = onOpenInteraction }

    @ObservedObject private var appearance = ReaderAppearanceLibrary.shared
    @ObservedObject private var presetStore = ReaderLayoutPresetStore.shared
    @StateObject private var appearancePreferences = ReaderPreferencesStore()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.readerSystemColorScheme) private var readerSystemColorScheme
    @Environment(\.windowMetrics) private var windowMetrics
    @State private var appearanceManagerMode: ReaderAppearanceManagerMode?
    @State private var globalAppearanceDraft: ReaderBookAppearanceDraft?
    @State private var typographyEditorPresentation: TypographyEditorPresentation?
    @State private var paywallFeature: PremiumFeature?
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

    private var readerInteractionRowLabel: some View {
        HStack {
            Text("阅读交互")
            Spacer()
            Text("滑动、点击与选字").font(.subheadline).foregroundStyle(.secondary)
        }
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
                            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.14) : Color(.secondarySystemFill))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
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

    /// 设置页「默认日间 / 夜间主题」：只改默认作用域的对应模式主题槽，不改明暗模式、不清空默认壁纸。
    private func selectDefaultColorTheme(_ index: Int, isDark: Bool) {
        guard let theme = appearance.colorThemes(for: isDark).first(where: { $0.storageIndex == index }) else { return }
        themeSelectionTask?.cancel()
        themeSelectionTask = Task {
            do {
                if theme.requiresPro { try await appearance.requireWallpaperAccess() }
                _ = appearancePreferences.applyColorThemeSelection(
                    index: theme.storageIndex,
                    isDark: isDark,
                    customID: theme.isCustom ? theme.customThemeID : nil,
                    clearsWallpaper: false
                )
                appearancePreferences.recordQuickThemeUse(theme.storageIndex)
            } catch is CancellationError {
            } catch let required as PremiumRequiredError {
                paywallFeature = required.feature
            } catch {}
        }
    }

    private static let noWallpaperTag = -9_999

    private func selectDefaultWallpaper(_ index: Int) {
        themeSelectionTask?.cancel()
        themeSelectionTask = Task {
            do {
                if index == Self.noWallpaperTag {
                    _ = appearancePreferences.applyWallpaperSelection(index: nil, customID: nil)
                } else if let wallpaper = appearance.wallpapers.first(where: { $0.storageIndex == index }) {
                    _ = try await appearance.selectWallpaper(wallpaper, for: appearancePreferences)
                }
            } catch is CancellationError {
            } catch let required as PremiumRequiredError {
                paywallFeature = required.feature
            } catch {}
        }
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
                Button {
                    themeSelectionTask?.cancel()
                    appearancePreferences.syncStandardPreferencesFromDefaults()
                    themeSelectionTask = Task {
                        do {
                            globalAppearanceDraft = try await appearancePreferences.editGlobalAppearance(
                                using: appearance,
                                systemIsDark: readingSystemColorScheme == .dark
                            )
                        } catch is CancellationError {
                        } catch let required as PremiumRequiredError {
                            paywallFeature = required.feature
                        } catch {}
                    }
                } label: {
                    HStack {
                        Text("全局昼夜阅读方案")
                        Spacer()
                        Text(appearancePreferences.hasEnabledGlobalAppearance ? "已启用" : "未启用")
                            .foregroundStyle(appearancePreferences.hasEnabledGlobalAppearance ? XiangseStyle.accent : .secondary)
                    }
                }
                .accessibilityIdentifier("reader.settings.globalAppearance")
                Picker("日间主题", selection: Binding(
                    get: { appearancePreferences.standardDayThemeIndex },
                    set: { nextIndex in
                        guard nextIndex != appearancePreferences.standardDayThemeIndex else { return }
                        selectDefaultColorTheme(nextIndex, isDark: false)
                    }
                )) {
                    ForEach(appearance.colorThemes(for: false)) { theme in
                        Text(theme.title).tag(theme.storageIndex)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("reader.settings.defaultBackground")
                Picker("夜间主题", selection: Binding(
                    get: { appearancePreferences.standardNightThemeIndex },
                    set: { nextIndex in
                        guard nextIndex != appearancePreferences.standardNightThemeIndex else { return }
                        selectDefaultColorTheme(nextIndex, isDark: true)
                    }
                )) {
                    ForEach(appearance.colorThemes(for: true)) { theme in
                        Text(theme.title).tag(theme.storageIndex)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("reader.settings.defaultNightTheme")
                Picker("默认壁纸（日夜共用）", selection: Binding(
                    get: { appearancePreferences.standardWallpaperIndex ?? Self.noWallpaperTag },
                    set: { nextIndex in
                        guard nextIndex != (appearancePreferences.standardWallpaperIndex ?? Self.noWallpaperTag) else { return }
                        selectDefaultWallpaper(nextIndex)
                    }
                )) {
                    Text("无壁纸").tag(Self.noWallpaperTag)
                    ForEach(appearance.wallpapers) { wallpaper in
                        Text(wallpaper.title).tag(wallpaper.storageIndex)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("reader.settings.defaultWallpaper")
                Picker("字体", selection: fontNameBinding) {
                    ForEach(appearance.fontOptions.filter { $0.fontName.isEmpty || UIFont(name: $0.fontName, size: 20) != nil }) { option in
                        Text(option.title).tag(option.fontName)
                    }
                }
                .pickerStyle(.menu)
                Button("字体管理") { appearanceManagerMode = .fonts }
                    .accessibilityIdentifier("reader.settings.manageFonts")
                Button {
                    openTypographyEditor()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("排版设置")
                                .foregroundStyle(.primary)
                            Text(typographyDetailSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Text(activePresetSummary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .accessibilityIdentifier("reader.settings.typographyEditor")
            } header: {
                Text("字体与排版（默认值）")
            } footer: {
                Text("在「排版设置」中可实时预览并调整正文、标题、页眉、页脚与自定义排版方案。优先级：单书独立方案 > 全局昼夜方案 > 默认阅读设置。")
            }

            Section {
                Picker("繁简转换", selection: $fanjianMode) {
                    ForEach(ReaderChineseConversionMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.menu)
            } header: {
                Text("文字转换")
            } footer: {
                Text("听书服务商、语速与语音包已独立至「设置 → 听书设置」。")
            }

            Section("设备行为") {
                Toggle("阅读时屏幕常亮", isOn: $keepScreenOn)
                keepScreenOnDurationRow
                Toggle("阅读时自动深色模式", isOn: Binding(
                    get: { appearancePreferences.globalOrStandardAutoDarkMode },
                    set: { appearancePreferences.setGlobalOrStandardAutoDarkMode($0, systemIsDark: readingSystemColorScheme == .dark) }
                ))
                if appearancePreferences.hasEnabledGlobalAppearance {
                    Text("当前已启用全局昼夜方案，此开关同步控制全局方案是否跟随系统切换。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("阅读时自动隐藏小横条", isOn: $autoHideHomeIndicator)
                ReaderStatusBarSettings()
                Text("控制系统状态栏的时间、信号和电量。章节标题、阅读进度、时间与电池请在上方「排版设置」中调整。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("轻点翻页动画", isOn: $pageTurnAnimationEnabled)
                Text("关闭后，轻点直接翻页，手指滑动仍跟手翻页。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("跟随系统减弱动态效果", isOn: $followsSystemReduceMotion)
                    .accessibilityIdentifier("reader.settings.followSystemReduceMotion")
                Text("开启时在系统减弱动态效果下改用无动画滑动和点击翻页；关闭后仍按所选方式播放阅读器翻页动画。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("小说自动预缓存", selection: $prefetchForwardCount) {
                    ForEach(ReaderPrefetchPolicy.forwardCountChoices, id: \.self) { count in
                        Text("后续 \(count) 章").tag(count)
                    }
                }
                .pickerStyle(.menu)
                Toggle("宽屏时双栏阅读", isOn: $iPadDoubleCol)
            }

            Section("交互") {
                MeRouteRow(usesRootRoute: usesRootRouteNavigation, identifier: "reader.settings.interaction",
                           action: { onOpenInteraction?() }, label: { readerInteractionRowLabel }, destination: { ReaderInteractionSettingsPage() })
            }
        }
        .appReadableListWidth()
        .sheet(item: $appearanceManagerMode) { mode in
            ReaderAppearanceManager(
                fontName: fontNameBinding,
                preferences: appearancePreferences,
                isDark: appearance.readingTheme(for: appearancePreferences, systemScheme: readingSystemColorScheme).isDark,
                mode: mode
            )
        }
        .sheet(item: $globalAppearanceDraft) { draft in
            ReaderBookAppearanceEditor(draft: draft, preferences: appearancePreferences, appearance: appearance)
        }
        .premiumPaywallSheet(feature: $paywallFeature)
        .background(
            Color.clear
                .sheet(item: $typographyEditorPresentation) { presentation in
                    ReaderUnifiedTypographyEditorView(
                        preferences: appearancePreferences,
                        presetStore: presetStore,
                        appearance: appearance,
                        previewContext: presentation.context,
                        forceStandardScope: true,
                        bookID: nil,
                        allowsDialogueHighlight: false,
                        showDialogueHighlight: false,
                        onDidCommit: { _ in
                            ReaderPreferencesStore.notifyStandardLayoutReloaded(in: .standard)
                        },
                        onDidCancel: {}
                    )
                }
        )
        .onAppear { appearancePreferences.syncStandardPreferencesFromDefaults() }
        .onDisappear { themeSelectionTask?.cancel() }
        .inkScrollBackground()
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

            Section {
                Toggle("优先常用书源", isOn: $prioritizeUsedSources)
            } header: {
                Text("搜索顺序")
            } footer: {
                Text("先按书源权重，同权重时优先本机阅读过书籍较多的书源；不缩减搜索范围。此排序不使用其他用户的数据。")
            }

            Section {
                Toggle("简繁自动补搜", isOn: $autoVariantFallback)
            } header: {
                Text("简繁匹配")
            } footer: {
                Text("书源没有搜到结果时，自动用繁体或简体异体字再搜一次（如「绝望教室」→「絕望教室」）。关闭后只按输入的原词搜索。")
            }
        }
        .appReadableListWidth()
        .inkScrollBackground()
        .navigationTitle("搜索设置")
        .pageLifecycleLog("SearchSettingsPage") {
            "history=\(showSearchHistory) related=\(showSearchRel)"
        }
    }
}

private struct BookshelfSettingsPage: View {
    @AppStorage("bs_autoAddOnRead") private var autoAddOnRead = false
    @AppStorage("autoRead") private var autoRead = false
    @AppStorage("bs_sortType") private var sortTypeRaw = BookshelfSortMode.mixed.rawValue
    @AppStorage(BookshelfResumeCardPreference.resumeCardStorageKey)
    private var resumeCardModeRaw = BookshelfResumeCardPreference.followTheme.rawValue
    @AppStorage("bs_updateType") private var updateTypeRaw = BookshelfUpdatePolicy.everyHalfHour.rawValue
    @AppStorage("bs_notifyOnUpdate") private var notifyOnUpdate = false

    var body: some View {
        Form {
            Section {
                Toggle("开始阅读自动加入书架", isOn: $autoAddOnRead)
                BookshelfSortModeMenuRow(selectionRaw: $sortTypeRaw)
                Picker("书架顶部续读卡", selection: $resumeCardModeRaw) {
                    ForEach(BookshelfResumeCardPreference.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("settings.bookshelf.resumeCardMode")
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
                Toggle("启动后继续上次阅读", isOn: $autoRead)
            } header: {
                Text("书架界面")
            } footer: {
                Text("列表模式书架可左滑置顶以达到手动排序功能\n‘按更新时间’需站点规则中的‘最后一章节更新时间’配合\n新章节通知：按上面的更新策略检查到新章节时发系统通知，点击直达该书")
            }
        }
        .appReadableListWidth()
        .inkScrollBackground()
        .navigationTitle("书架设置")
        .pageLifecycleLog("BookshelfSettingsPage") {
            "autoRead=\(autoRead) sort=\(sortTypeRaw) update=\(updateTypeRaw) notify=\(notifyOnUpdate)"
        }
    }
}

private struct ComicReaderSettingsPage: View {
    @AppStorage(ReaderPopGestureMode.comicPopGestureKey) private var popGestureType = ReaderPopGestureMode.guarded.rawValue
    @AppStorage(ComicReaderSettings.Key.chapterFontSize) private var chapterFontSize = 15.0
    @AppStorage(ComicReaderSettings.Key.chapterFontWeight) private var chapterFontWeight = 2.0
    @AppStorage(ComicReaderSettings.Key.showChapterTitle) private var showChapterTitle = true
    @AppStorage(ComicReaderSettings.Key.showPageProgress) private var showChapterProgress = true
    @AppStorage(ComicReaderSettings.Key.showFullProgress) private var showBookProgress = false
    @AppStorage(ComicReaderSettings.Key.fastScroll) private var fastScroll = false
    @AppStorage(ComicReaderSettings.Key.showDividers) private var showDivider = false
    @AppStorage(ComicReaderSettings.Key.showScrollIndicator) private var showScrollIndicator = false
    @AppStorage(ComicReaderSettings.Key.comicBackground) private var comicBackground = ComicBackgroundColor.system

    var body: some View {
        Form {
            Section {
                Picker("阅读时侧滑返回方式", selection: $popGestureType) {
                    ForEach(ReaderPopGestureMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.menu)
            }

            Section("进度信息") {
                Toggle(ComicReaderSettings.title(for: ComicReaderSettings.Key.showChapterTitle), isOn: $showChapterTitle)
                ReaderHeaderTypographyControls(fontSize: $chapterFontSize, fontWeight: $chapterFontWeight, title: String(localized: "章节标题"))
                Toggle(ComicReaderSettings.title(for: ComicReaderSettings.Key.showPageProgress), isOn: $showChapterProgress)
                Toggle(ComicReaderSettings.title(for: ComicReaderSettings.Key.showFullProgress), isOn: $showBookProgress)
            }

            Section(ComicReaderSettings.title(for: ComicReaderSettings.Key.comicBackground)) {
                ComicBackgroundOptionsPicker(selection: $comicBackground)
                Text(ComicReaderSettings.comicBackgroundDescription)
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Section("滚动") {
                Toggle(ComicReaderSettings.title(for: ComicReaderSettings.Key.fastScroll), isOn: $fastScroll)
                Text("开启后，松手滑行距离更长，适合快速浏览长条漫画。")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle(ComicReaderSettings.title(for: ComicReaderSettings.Key.showDividers), isOn: $showDivider)
                Toggle(ComicReaderSettings.title(for: ComicReaderSettings.Key.showScrollIndicator), isOn: $showScrollIndicator)
            }
        }
        .appReadableListWidth()
        .inkScrollBackground()
        .navigationTitle("漫画阅读")
        .pageLifecycleLog("ComicReaderSettingsPage") {
            "fastScroll=\(fastScroll) showDivider=\(showDivider)"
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
        }
        .appReadableListWidth()
        .inkScrollBackground()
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
        HStack {
            Text(title)
            Spacer()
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

private let redJianDisclaimerText = """
红笺墨语提醒您：在使用红笺墨语前，请您务必仔细阅读并充分理解本声明内容。您可以选择不使用红笺墨语，但如果您使用红笺墨语，您的使用行为表示您知悉、理解并同意接受本声明的全部内容。

红笺墨语是一款可编程的网络浏览器（Web Browser），可通过编程浏览网络内容，包括但不限于文字、图片、音频和视频等。红笺墨语本身不提供任何数字内容，也不会对网络内容自动转码阅读，亦不会在服务器端保存任何数据。

您可以通过本地导入或通过访问网络的方式来使用红笺墨语。红笺墨语对其概不负责，亦不承担任何法律责任。任何通过使用红笺墨语而链接到第三方网页将视为附件或提供，您可能从这些网页中获取相关信息或服务，红笺墨语对其合法性概不负责，亦不承担任何责任。
"""

struct AboutPage: View {
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var container: DependencyContainer
    @ObservedObject var viewModel: MeViewModel
    @State private var isDisclaimerPresented = false
    @State private var diagnosticPreview: AppLogger.DiagnosticExportPreview?
    @State private var pendingDiagnosticShareURL: URL?
    @State private var pendingDiagnosticError: String?
    @State private var shareErrorMessage: String?
    @StateObject private var sharePresenter = SystemSharePresenter()
    @State private var diagnosticExcludedCategories: Set<LogCategory> = []
    @State private var diagnosticExcludingSensitive = false
    @State private var isBuildingPreview = false
    @State private var isResetRuntimeLogsConfirmPresented = false
    @State private var isResettingRuntimeLogs = false
    @State private var isXProfileActionPresented = false
    @State private var didCopyXProfileLink = false

    private var isLogOperationBusy: Bool {
        isBuildingPreview || isResettingRuntimeLogs || sharePresenter.isBusy
            || diagnosticPreview != nil || pendingDiagnosticShareURL != nil
    }

    private let contactGroupURL = URL(string: "https://qm.qq.com/q/hnQ9sXO6Uo")!
    private let developerGroupURL = URL(string: "https://qm.qq.com/q/izSWsOvSv0")!
    private let appStoreURL = URL(string: "https://apps.apple.com/us/app/%E7%BA%A2%E7%AC%BA%E5%A2%A8%E8%AF%AD/id6768168121")!
    private let sourceRepositoryURL = URL(string: "https://github.com/cloudmantou/mtsk-open-source")!
    private let bilibiliProfileURL = URL(string: "https://bili2233.cn/EQjJDx3")!

    private var feedbackPageURL: URL {
        let base = URL(string: "https://cloudmantoua.top/post/hongjian-mtsk#feedback")!
        guard var components = URLComponents(string: "https://cloudmantoua.top/post/hongjian-mtsk") else { return base }
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let versionParam = buildNumber.isEmpty ? shortVersion : "\(shortVersion)（\(buildNumber)）"
        let device = UIDevice.current
        let envParam = "\(device.model) / \(device.systemName) \(device.systemVersion)"
        components.queryItems = [
            URLQueryItem(name: "appVersion", value: versionParam),
            URLQueryItem(name: "environment", value: envParam),
        ]
        components.fragment = "feedback"
        return components.url ?? base
    }
    @State private var showsAnnouncement = false
    private let xProfileURL = URL(string: "https://x.com/cloud8813942671")!

    private var appShortVersionText: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        return "v\(short)"
    }

    /// 版本号后面带括号标出 build，方便区分同版本的不同构建。
    private var appVersionText: String {
        guard let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, !build.isEmpty else {
            return appShortVersionText
        }
        return "\(appShortVersionText) (\(build))"
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: AppSpacing.compact) {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(XiangseStyle.accent)
                        .frame(width: 60, height: 60)
                        .overlay {
                            Image(systemName: "books.vertical.fill")
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    Text(appVersionText)
                        .appFont(size: 18)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, AppSpacing.large)
            }

            actionRow("意见反馈", subtitle: String(localized: "直达红笺墨语反馈页，查看回复与处理进度"))
            actionRow("版本更新", subtitle: String(localized: "前往官方网站查看更新"))
            Button {
                showsAnnouncement = true
            } label: {
                HStack {
                    Text("公告")
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .accessibilityIdentifier("about.announcement")
            actionRow("官方网站", subtitle: AppAnnouncements.officialWebsiteURL.absoluteString)
            actionRow("GitHub 源码仓库", subtitle: "cloudmantou/mtsk-open-source")
                .accessibilityIdentifier("about.sourceRepository")
            actionRow("App Store（美区）")
                .accessibilityIdentifier("about.usAppStore")
            actionRow(
                "在 X 上关注开发者",
                subtitle: didCopyXProfileLink
                    ? String(localized: "链接已复制 · @cloud8813942671")
                    : String(localized: "获取更新动态与开发进展 · @cloud8813942671"),
                subtitleLineLimit: 2
            )
            .accessibilityIdentifier("about.xProfile")
            actionRow("在哔哩哔哩关注开发者")
                .accessibilityIdentifier("about.bilibiliProfile")
            actionRow("红笺墨语开发交流群", subtitle: String(localized: "点击加入 QQ 群聊"))
                .accessibilityIdentifier("about.developerGroup")
            actionRow("联系我们", subtitle: String(localized: "点击链接加入群聊【红笺墨语】"))
            actionRow("发送日志", subtitle: String(localized: "预览确认后导出最近日志与书源回放记录"))
                .disabled(isLogOperationBusy)
            actionRow("重置运行日志", subtitle: String(localized: "清空本机运行记录，从现在开始重新记录"))
                .accessibilityIdentifier("about.resetRuntimeLogs")
                .disabled(isLogOperationBusy)
                .alert("重置运行日志？", isPresented: $isResetRuntimeLogsConfirmPresented) {
                    Button("取消", role: .cancel) {}
                    Button("确认重置", role: .destructive) {
                        confirmResetRuntimeLogs()
                    }
                    .disabled(isLogOperationBusy)
                } message: {
                    Text("将清空本机运行日志并立即重新记录。书架、书源、阅读进度、下载内容和登录状态不受影响。已有导出文件、书源回放和系统崩溃记录会保留。")
                }
            actionRow("分享 App")
            actionRow("隐私政策")
            actionRow("用户协议")
            actionRow("免责声明")
        }
        .appReadableListWidth()
        .listStyle(.insetGrouped)
        .inkScrollBackground()
        .navigationTitle("关于我们")
        .sheet(isPresented: $showsAnnouncement) {
            NavigationView {
                AnnouncementPage()
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("完成") { showsAnnouncement = false }
                        }
                    }
            }
            .navigationViewStyle(.stack)
        }
        .background(SystemShareAnchor(presenter: sharePresenter).frame(width: 0, height: 0))
        .confirmationDialog("在 X 上关注开发者", isPresented: $isXProfileActionPresented, titleVisibility: .visible) {
            Button("打开 X 主页") {
                openURL(xProfileURL) { accepted in
                    if !accepted {
                        shareErrorMessage = String(localized: "无法打开 X 主页，请复制链接后在浏览器中访问。")
                    }
                }
            }
            Button("复制链接") {
                UIPasteboard.general.string = xProfileURL.absoluteString
                didCopyXProfileLink = true
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text(xProfileURL.absoluteString)
        }
        .sheet(isPresented: $isDisclaimerPresented) {
            DisclaimerSheet()
        }
        .sheet(
            isPresented: Binding(
                get: { diagnosticPreview != nil },
                set: { isPresented in
                    if !isPresented {
                        diagnosticPreview = nil
                    }
                }
            ),
            onDismiss: {
                if let url = pendingDiagnosticShareURL {
                    pendingDiagnosticShareURL = nil
                    presentShare(items: [url], diagnostic: true)
                } else if let error = pendingDiagnosticError {
                    pendingDiagnosticError = nil
                    shareErrorMessage = error
                }
            }
        ) {
            if let preview = diagnosticPreview {
                DiagnosticPreviewSheet(
                    preview: preview,
                    excludedCategories: $diagnosticExcludedCategories,
                    excludingSensitive: $diagnosticExcludingSensitive,
                    onConfirm: confirmDiagnosticShare,
                    onCancel: { diagnosticPreview = nil }
                )
            }
        }
        .alert("提示", isPresented: Binding(
            get: { shareErrorMessage != nil },
            set: { if !$0 { shareErrorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { shareErrorMessage = nil }
        } message: {
            Text(shareErrorMessage ?? "")
        }
        .pageLifecycleLog("AboutPage") {
            "disclaimerPresented=\(isDisclaimerPresented), diagnosticPreviewPresented=\(diagnosticPreview != nil)"
        }
    }

    private func actionRow(_ title: String, subtitle: String? = nil, subtitleLineLimit: Int = 1) -> some View {
        Button {
            guard !isLogOperationBusy else { return }
            handleAction(title)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    // `title` doubles as the action key in handleAction; only the label is localized.
                    Text(LocalizedStringKey(title))
                        .foregroundStyle(.primary)
                    if let subtitle {
                        Text(subtitle)
                            .appFont(size: 13)
                            .foregroundStyle(.secondary)
                            .lineLimit(subtitleLineLimit)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(AppRowHighlightButtonStyle())
    }

    private func handleAction(_ title: String) {
        switch title {
        case "在 X 上关注开发者":
            isXProfileActionPresented = true
        case "官方网站":
            openURL(AppAnnouncements.officialWebsiteURL)
        case "GitHub 源码仓库":
            openURL(sourceRepositoryURL)
        case "App Store（美区）":
            openURL(appStoreURL)
        case "在哔哩哔哩关注开发者":
            openURL(bilibiliProfileURL)
        case "红笺墨语开发交流群":
            openURL(developerGroupURL)
        case "联系我们":
            openURL(contactGroupURL)
        case "意见反馈":
            openURL(feedbackPageURL)
        case "隐私政策":
            openURL(AppAnnouncements.privacyPolicyURL)
        case "用户协议":
            openURL(AppAnnouncements.termsOfServiceURL)
        case "免责声明":
            isDisclaimerPresented = true
        case "发送日志":
            buildDiagnosticPreview()
        case "重置运行日志":
            isResetRuntimeLogsConfirmPresented = true
        case "版本更新":
            openURL(AppAnnouncements.officialWebsiteURL)
        case "分享 App":
            presentShare(items: [
                "红笺墨语 \(appShortVersionText)",
                AppAnnouncements.officialWebsiteURL
            ])
        default:
            break
        }
    }

    /// 先搭预览快照再弹确认页；快照构建在后台线程，不卡 UI。
    private func buildDiagnosticPreview() {
        guard !isLogOperationBusy else { return }
        isBuildingPreview = true
        diagnosticExcludedCategories = []
        diagnosticExcludingSensitive = false
        let logger = container.logger
        Task {
            let preview = await Task.detached(priority: .userInitiated) {
                logger.buildExportPreview()
            }.value
            await MainActor.run {
                isBuildingPreview = false
                if !preview.hasExportableContent {
                    shareErrorMessage = String(localized: "暂无可导出的日志。")
                } else {
                    diagnosticPreview = preview
                }
            }
        }
    }

    private func confirmResetRuntimeLogs() {
        guard !isLogOperationBusy else { return }
        isResettingRuntimeLogs = true
        let logger = container.logger
        Task { @MainActor in
            defer { isResettingRuntimeLogs = false }
            do {
                try await logger.resetRuntimeLogs()
                diagnosticPreview = nil
                diagnosticExcludedCategories = []
                diagnosticExcludingSensitive = false
                shareErrorMessage = String(localized: "运行日志已重置，正在记录新日志")
            } catch {
                shareErrorMessage = String(localized: "运行日志未完全清空，请重试")
            }
        }
    }

    /// 预览页确认后才真正导出并调起系统分享。
    private func confirmDiagnosticShare() {
        guard diagnosticPreview != nil else { return }
        container.logger.log("diagnostic share preview confirmed", category: .diagnostic)
        do {
            let url = try container.logger.exportDiagnosticLog(
                excludingCategories: diagnosticExcludedCategories,
                excludingSensitive: diagnosticExcludingSensitive
            )
            pendingDiagnosticShareURL = url
            diagnosticPreview = nil
        } catch {
            pendingDiagnosticError = String(localized: "日志导出失败：\(error.localizedDescription)")
            diagnosticPreview = nil
        }
    }

    private func presentShare(items: [Any], diagnostic: Bool = false) {
        sharePresenter.present(items: items) { result in
            switch result {
            case .dismissed:
                if diagnostic {
                    container.logger.log("diagnostic share dismissed", category: .diagnostic)
                }
            case .unavailable:
                container.logger.log("system share unavailable: \(sharePresenter.failureReason ?? "unknown")", category: .diagnostic)
                shareErrorMessage = String(localized: "暂时无法打开分享，请关闭其他弹窗后重试。")
            }
        }
    }
}

/// 原生 sheet 展示的免责声明页面
private struct DisclaimerSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatibleNavigationRoot {
            ScrollView {
                Text(redJianDisclaimerText)
                    .appFont(size: 15)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .lineSpacing(6)
                    .frame(maxWidth: 560, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, AppSpacing.large)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .inkScrollBackground()
            .navigationTitle("免责声明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("知晓并同意") { dismiss() }
                        .buttonStyle(AppPressableButtonStyle())
                        .appFont(size: 16, weight: .medium)
                        .foregroundStyle(XiangseStyle.readerAccent)
                }
            }
        }
    }
}

/// 「主题与外观」分区：内置主题（灯下/夜阑需要 Pro）、全主题外观模式、已安装的导入主题、应用图标与悬浮导航栏。
private struct AppearanceSettingsSection: View {
    @ObservedObject var store: AppSkinStore
    let premiumGate: PremiumGate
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

    private struct Option: Identifiable {
        let id: String
        let title: String
    }

    private var options: [Option] {
        AppTheme.builtins.map { Option(id: $0.id, title: $0.requiredFeature == nil ? $0.title : "\($0.title)（Pro）") }
            + store.installed.filter(\.isUsable).map { Option(id: $0.id, title: $0.title) }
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
        HStack(spacing: 12) {
            Text("主题广场").lineLimit(1)
            Spacer(minLength: 8)
            if store.isReadingImport { ProgressView() }
            else if !store.installed.isEmpty { Text("已导入 \(store.installed.count) 个").foregroundStyle(.secondary).lineLimit(1) }
        }
    }

    private var appIconRowLabel: some View {
        HStack {
            Text("应用图标").lineLimit(1)
            PremiumFeatureBadge()
            Spacer(minLength: 0)
        }
    }

    private var homeDockRowLabel: some View {
        HStack {
            Text("悬浮导航栏设置").lineLimit(1)
            Spacer(minLength: 8)
            Text("\(HomeDockConfiguration.decoded(from: dockConfigRaw).visibleCount) 个")
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    var body: some View {
        let usesRootRoute = openExtraRoute != nil
        Section {
            Picker("界面风格", selection: Binding(
                get: { store.theme.id },
                set: { selection in
                    guard selection != store.theme.id else { return }
                    switchTheme(to: selection)
                }
            )) {
                ForEach(options) { option in
                    Text(option.title).tag(option.id)
                }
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

            Picker("外观模式", selection: $appAppearanceRaw) {
                ForEach(AppAppearanceMode.allCases) { mode in
                    Text(mode.title).tag(mode.rawValue)
                }
            }
            .pickerStyle(.menu)
            .disabled(store.theme.fixedColorSchemeForSystemChrome != nil)
            .accessibilityIdentifier("app.appearance.mode")
            .accessibilityValue(AppAppearanceMode.stored(appAppearanceRaw).title)

            MeRouteRow(usesRootRoute: usesRootRoute, identifier: "app.theme.installed", action: { openExtraRoute?(.themeManager) },
                       label: { themePlazaRowLabel }, destination: { ThemeManagerView(store: store) })
            MeRouteRow(usesRootRoute: usesRootRoute, identifier: "settings.appIcons", action: { openExtraRoute?(.appIconSettings) },
                       label: { appIconRowLabel }, destination: { AppIconSettingsView(gate: premiumGate) })

            Picker("悬浮导航栏", selection: $homeDockModeRaw) {
                ForEach(HomeDockMode.allCases, id: \.rawValue) { mode in
                    Text(mode.title).tag(mode.rawValue)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("settings.homeDock.mode")

            MeRouteRow(
                usesRootRoute: usesRootRoute,
                identifier: "settings.homeDock.manage",
                action: { openExtraRoute?(.homeDockSettings) },
                label: { homeDockRowLabel },
                destination: { HomeDockSettingsView() }
            )
        } header: {
            Text("主题与外观")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("切换界面风格后会重新加载；外观模式适用于所有支持日间/夜间的主题。“悬浮导航栏”是顶部沉浸标题 + 底部可收缩悬浮栏的新布局，默认跟随系统（iOS 26+ 开启），玻璃质感按系统版本自动适配、对所有主题生效；开启后若出现显示异常，把这里改回“关闭”即可恢复原样。")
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
        .task { await store.reloadInstalledInBackground() }
    }
}
