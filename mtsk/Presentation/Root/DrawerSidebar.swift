//
//  DrawerSidebar.swift
//  mtsk
//
//  Extracted from RootView for better maintainability
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

enum DrawerMenuItem: Identifiable, Hashable {
    case readingHistory
    case cloudBackup
    case siteManager
    case rssSubscriptions
    case defaultShelf
    case customShelf(BookshelfCustomGroup)
    case manageGroups
    case shelfCustomization
    case about
    case settings
    case readingStats
    case cacheManagement
    case themeManager
    case lanReading
    case wifiTransfer

    var id: String {
        switch self {
        case .readingHistory: return DrawerMenuEntryID.readingHistory
        case .cloudBackup: return DrawerMenuEntryID.cloudBackup
        case .siteManager: return DrawerMenuEntryID.siteManager
        case .rssSubscriptions: return DrawerMenuEntryID.rssSubscriptions
        case .defaultShelf: return DrawerMenuEntryID.defaultShelf
        case .customShelf(let group): return DrawerMenuEntryID.customGroup(group.id)
        case .manageGroups: return DrawerMenuEntryID.manageGroups
        case .shelfCustomization: return DrawerMenuEntryID.shelfCustomization
        case .about: return DrawerMenuEntryID.about
        case .settings: return DrawerMenuEntryID.settings
        case .readingStats: return DrawerMenuEntryID.readingStats
        case .cacheManagement: return DrawerMenuEntryID.cacheManagement
        case .themeManager: return DrawerMenuEntryID.themeManager
        case .lanReading: return DrawerMenuEntryID.lanReading
        case .wifiTransfer: return DrawerMenuEntryID.wifiTransfer
        }
    }

    /// 不带数量的基础标题；侧滑菜单编辑页与抽屉行共用这一份映射。
    var title: String {
        switch self {
        case .readingHistory: return String(localized: "阅读足迹")
        case .cloudBackup: return String(localized: "备份与同步")
        case .siteManager: return String(localized: "书源管理")
        case .rssSubscriptions: return String(localized: "RSS 订阅")
        case .defaultShelf: return String(localized: "默认书架")
        case .customShelf(let group): return group.name
        case .manageGroups: return String(localized: "管理分组")
        case .shelfCustomization: return String(localized: "书架自定义")
        case .about: return String(localized: "关于我们")
        case .settings: return String(localized: "设置")
        case .readingStats: return String(localized: "阅读统计")
        case .cacheManagement: return String(localized: "存储与缓存")
        case .themeManager: return String(localized: "主题广场")
        case .lanReading: return String(localized: "局域网阅读")
        case .wifiTransfer: return String(localized: "WiFi 传书与字体")
        }
    }

    var symbolName: String {
        switch self {
        case .readingHistory: return "clock.arrow.circlepath"
        case .cloudBackup: return "icloud"
        case .siteManager: return "globe"
        case .rssSubscriptions: return "dot.radiowaves.left.and.right"
        case .defaultShelf: return "books.vertical"
        case .customShelf: return "folder"
        case .manageGroups: return "folder.badge.plus"
        case .shelfCustomization: return "textformat.size"
        case .about: return "info.circle"
        case .settings: return "slider.horizontal.3"
        case .readingStats: return "chart.bar"
        case .cacheManagement: return "externaldrive.badge.timemachine"
        case .themeManager: return "paintpalette"
        case .lanReading: return "antenna.radiowaves.left.and.right"
        case .wifiTransfer: return "wifi"
        }
    }

    init?(menuEntryID: String, customGroups: [BookshelfCustomGroup]) {
        switch menuEntryID {
        case DrawerMenuEntryID.readingHistory: self = .readingHistory
        case DrawerMenuEntryID.cloudBackup: self = .cloudBackup
        case DrawerMenuEntryID.siteManager: self = .siteManager
        case DrawerMenuEntryID.rssSubscriptions: self = .rssSubscriptions
        case DrawerMenuEntryID.defaultShelf: self = .defaultShelf
        case DrawerMenuEntryID.manageGroups: self = .manageGroups
        case DrawerMenuEntryID.shelfCustomization: self = .shelfCustomization
        case DrawerMenuEntryID.about: self = .about
        case DrawerMenuEntryID.settings: self = .settings
        case DrawerMenuEntryID.readingStats: self = .readingStats
        case DrawerMenuEntryID.cacheManagement: self = .cacheManagement
        case DrawerMenuEntryID.themeManager: self = .themeManager
        case DrawerMenuEntryID.lanReading: self = .lanReading
        case DrawerMenuEntryID.wifiTransfer: self = .wifiTransfer
        default:
            guard let groupID = DrawerMenuEntryID.customGroupID(from: menuEntryID),
                  let group = customGroups.first(where: { $0.id == groupID }) else { return nil }
            self = .customShelf(group)
        }
    }
}

struct DrawerSidebar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var allowsLANReading = PremiumGate.current?.allows(.lanReading) ?? true

    let selectedShelf: BookshelfShelfSelection
    let defaultShelfCount: Int
    let customGroups: [BookshelfCustomGroup]
    let customShelfCounts: [String: Int]
    /// 抽屉拉出进度（0 收起 … 1 全开），新版用来做分组视差；经典不读。
    var revealProgress: CGFloat = 1
    let menuConfiguration: DrawerMenuConfiguration
    let onTapItem: (DrawerMenuItem) -> Void
    let onEditMenu: () -> Void

    struct MenuGroup: Identifiable {
        let section: DrawerMenuSection
        let items: [DrawerMenuItem]
        var id: DrawerMenuSection { section }
    }

    /// 菜单分组、顺序和开关来自共享配置；四套主题只负责自己的外观。
    /// 关闭的菜单项不渲染，没有可见项的分组整组省略。
    var visibleMenuGroups: [MenuGroup] {
        menuConfiguration.resolved(customGroups: customGroups).sections.compactMap { section in
            let items = section.entries.compactMap { entry -> DrawerMenuItem? in
                guard entry.isEnabled else { return nil }
                return DrawerMenuItem(menuEntryID: entry.id, customGroups: customGroups)
            }
            guard !items.isEmpty else { return nil }
            return MenuGroup(section: section.section, items: items)
        }
    }

    var body: some View {
        drawerSurfaceBackground(drawerBody)
            .onReceive(PremiumGate.observedAccess(for: .lanReading)) { allowsLANReading = $0 }
    }

    /// 各主题只负责菜单内容与排版；抽屉表面材质由 `drawerSurfaceBackground()` 统一声明。
    @ViewBuilder
    private var drawerBody: some View {
        switch DrawerSidebarAppearanceKind.active {
        case .classic: classicBody
        case .ink: inkBody
        case .dengxia: dengxiaBody
        case .yelan: yelanBody
        }
    }

    func showsProBadge(for item: DrawerMenuItem) -> Bool {
        item == .lanReading && !allowsLANReading
    }

    func selectItem(_ item: DrawerMenuItem) {
        AppHaptics.light()
        onTapItem(item)
    }

    func menuCount(for item: DrawerMenuItem) -> Int? {
        switch item {
        case .defaultShelf: return defaultShelfCount
        case .customShelf(let group): return customShelfCounts[group.id, default: 0]
        default: return nil
        }
    }

    func menuTitle(for item: DrawerMenuItem) -> String { item.title }

    func menuSymbol(for item: DrawerMenuItem) -> String { item.symbolName }

    private var classicBody: some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 0) {
                // 首行上沿与首页导航栏下沿对齐。
                Color.clear
                    .frame(height: topSpacerHeight)

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(visibleMenuGroups.enumerated()), id: \.element.id) { groupIndex, group in
                            if groupIndex > 0 {
                                Color.clear
                                    .frame(height: XiangseStyle.drawerGroupGap)
                            }
                            VStack(spacing: 0) {
                                ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                                    row(for: item)
                                    if index < group.items.count - 1 {
                                        Rectangle()
                                            .fill(Color.black.opacity(0.28))
                                            .frame(height: 0.5)
                                    }
                                }
                            }
                        }
                    }
                    // Leave room below the last button for the home indicator.
                    .padding(.bottom, AppControlMetrics.homeBarHeight)
                }
                .accessibilityIdentifier("drawer.menu.scroll")
            }

            DrawerMenuEditButton(
                foreground: Color.white.opacity(0.92),
                fill: Color.white.opacity(0.10),
                action: onEditMenu
            )
            .padding(.trailing, 10)
            .padding(.top, max(0, topSpacerHeight - 44))
        }
    }

    private func row(for item: DrawerMenuItem) -> some View {
        Button { selectItem(item) } label: {
            HStack(spacing: AppSpacing.small) {
                Text(title(for: item))
                    .appFont(size: 18)
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.middle)
                // 参考截图：「默认书架 (4本) ✓」，勾紧跟文字、白色。
                if isChecked(item) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.92))
                }
                Spacer(minLength: 0)
                if showsProBadge(for: item) {
                    PremiumFeatureBadge()
                }
            }
            .padding(.horizontal, AppSpacing.large)
            .frame(maxWidth: .infinity, minHeight: XiangseStyle.drawerRowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(DrawerRowButtonStyle())
        .accessibilityIdentifier("drawer.\(item.id)")
        .accessibilityAddTraits(isChecked(item) ? .isSelected : [])
    }


    // MARK: - 新版「纸墨」抽屉

    /// 行高、组间距、文字起点都与经典相同；每组变成内缩 10pt 的圆角卡片，行内再缩 10pt，
    /// 所以文字仍在距左缘 20pt 处。
    private var inkBody: some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear
                    .frame(height: topSpacerHeight)

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(visibleMenuGroups.enumerated()), id: \.element.id) { groupIndex, group in
                            if groupIndex > 0 {
                                Color.clear
                                    .frame(height: XiangseStyle.drawerGroupGap)
                            }
                            VStack(spacing: 0) {
                                ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                                    inkRow(for: item)
                                    if index < group.items.count - 1 {
                                        // 行分隔线取主题色板 `inkDrawerHairline`（纸墨原效果为 7% 白）。
                                        Rectangle()
                                            .fill(InkPaper.drawerHairline)
                                            .frame(height: 0.5)
                                            .padding(.leading, AppSpacing.small + 2)
                                    }
                                }
                            }
                            // 沿用纸墨原来的「卡片」：6% 暖白半透明底 + 5% 白描边，与深色渐变底一致。
                            .background(InkPaper.drawerCard)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(InkPaper.drawerStroke, lineWidth: 0.5)
                            )
                            .padding(.horizontal, AppSpacing.small + 2)
                            // 视差：越靠下的组跟手越慢，拉出时有层次地滑入。
                            .offset(x: reduceMotion ? 0 : -26 * (1 - revealProgress) * (1 + 0.4 * CGFloat(groupIndex)))
                            .opacity(0.35 + 0.65 * revealProgress)
                        }
                    }
                    .padding(.bottom, AppControlMetrics.homeBarHeight)
                }
                .accessibilityIdentifier("drawer.menu.scroll")
            }

            // 编辑入口：只画暖白图标（落在深色抽屉底上），不垫圆形底或描边，点击热区保持 44pt。
            DrawerMenuEditButton(
                foreground: InkPaper.drawerText,
                fill: .clear,
                action: onEditMenu
            )
            .padding(.trailing, AppSpacing.small + 12)
            .padding(.top, max(0, topSpacerHeight - 44))
        }
    }

    private func inkRow(for item: DrawerMenuItem) -> some View {
        let checked = isChecked(item)
        return Button { selectItem(item) } label: {
            HStack(spacing: AppSpacing.small) {
                Text(title(for: item))
                    .appFont(size: 18, weight: checked ? .semibold : .regular)
                    // 抽屉文字取主题色板 `inkDrawerText`（纸墨原效果为暖白 #F2EDE6）。
                    .foregroundStyle(InkPaper.drawerText.opacity(checked ? 1 : 0.88))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if showsProBadge(for: item) {
                    PremiumFeatureBadge()
                }
            }
            .padding(.horizontal, AppSpacing.small + 2)
            .frame(maxWidth: .infinity, minHeight: XiangseStyle.drawerRowHeight, alignment: .leading)
            // 当前书架：仅在左缘保留一枚朱砂短条，不再铺整栏灰底。
            .overlay(alignment: .leading) {
                if checked {
                    Capsule(style: .continuous)
                        .fill(InkPaper.accent)
                        .frame(width: 3, height: 20)
                        .padding(.leading, 3)
                        .shadow(color: InkPaper.accent.opacity(0.5), radius: 4, x: 0, y: 0)
                        .transition(.scale(scale: 0.4, anchor: .center).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : InkPaper.selectionSpring, value: checked)
            .contentShape(Rectangle())
        }
        .buttonStyle(InkDrawerRowButtonStyle())
        .accessibilityIdentifier("drawer.\(item.id)")
        .accessibilityAddTraits(checked ? .isSelected : [])
    }

    var topSpacerHeight: CGFloat {
        #if canImport(UIKit)
        let safeAreaTop = WindowMetrics.currentSafeAreaInsetsIfAvailable?.top ?? 20
        return safeAreaTop + AppControlMetrics.homeBarHeight
        #else
        return 20 + AppControlMetrics.homeBarHeight
        #endif
    }

    func isChecked(_ item: DrawerMenuItem) -> Bool {
        switch item {
        case .defaultShelf: return selectedShelf == .primary
        case .customShelf(let group): return selectedShelf == .custom(group.id)
        default: return false
        }
    }

    private func title(for item: DrawerMenuItem) -> String {
        switch item {
        case .defaultShelf: return String(localized: "默认书架 (\(defaultShelfCount)本)")
        case .customShelf(let group): return "\(group.name) (\(customShelfCounts[group.id, default: 0])本)"
        default: return item.title
        }
    }
}

// MARK: - 抽屉表面材质

extension DrawerSidebar {
    /// 抽屉表面材质（唯一声明处）；四份主题 body 只负责菜单内容与排版，不再各自写背景。
    ///
    /// - 经典香色：不透明深色实底；
    /// - 纸墨：不透明墨色渐变（上暖下深）叠左上朱砂柔光；
    /// - 灯下 / 夜阑：液态玻璃，采样背后固定的纸面 / 山水底图。
    ///
    /// 玻璃材质依赖背后是干净底图：推挤页面的投影已由 `InkDrawerPushEffect` 裁掉朝向抽屉的一侧，
    /// 这里不要再在抽屉内部加不透明遮罩，否则会重新挡出接缝。
    @ViewBuilder
    func drawerSurfaceBackground<Content: View>(_ content: Content) -> some View {
        switch DrawerSidebarAppearanceKind.active {
        case .classic:
            content.background(XiangseStyle.drawerBackground)
                .ignoresSafeArea()
        case .ink:
            content.background {
                ZStack {
                    LinearGradient(colors: [InkPaper.drawerTop, InkPaper.drawerBottom],
                                   startPoint: .top, endPoint: .bottom)
                    RadialGradient(colors: [InkPaper.accent.opacity(0.16), .clear],
                                   center: .topLeading, startRadius: 0, endRadius: 360)
                }
                .ignoresSafeArea()
            }
            .ignoresSafeArea()
        case .dengxia, .yelan:
            content.drawerGlassBackground()
                .ignoresSafeArea()
        }
    }
}

/// 右上角编辑入口：系统图标按钮，各主题只传入前景色与圆形底色；底色传 `.clear` 时只显示图标。
struct DrawerMenuEditButton: View {
    let foreground: Color
    let fill: Color
    let action: () -> Void

    var body: some View {
        Button {
            AppHaptics.light()
            action()
        } label: {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(foreground)
                .frame(width: 34, height: 34)
                .background(Circle().fill(fill))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(AppPressableButtonStyle())
        .accessibilityLabel(Text("编辑侧滑菜单"))
        .accessibilityIdentifier("drawer.editMenu.button")
    }
}

/// 抽屉行按下：行底提亮一档（UIKit 深色列表选中态）。
private struct DrawerRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Color.white.opacity(0.08) : Color.clear)
            .background(XiangseStyle.drawerRow)
    }
}

/// 新版抽屉行按下：卡片内提亮，松手弹簧淡出。
private struct InkDrawerRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Color.white.opacity(configuration.isPressed ? 0.09 : 0))
            .animation(configuration.isPressed ? nil : .spring(response: 0.3, dampingFraction: 0.85),
                       value: configuration.isPressed)
    }
}
