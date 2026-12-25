//
//  AppComponentAppearanceKinds.swift
//  mtsk
//
//  PR-T6：书封、搜索 / 发现结果行、左侧抽屉、发现页四个组件族的外观选择（见 docs/THEME_STRUCTURE_PLAN.md）。
//
//  规则与按钮（AppButtonAppearances.swift）相同：
//  - 布局变体 → 外观，只在各 Kind 的 init 里用穷举 switch 决定一次。以后加新的 AppSkinVariant，
//    编译器会要求在每个组件族这里做出选择，不会悄悄落到某个 if 链的默认分支。
//  - 差异只是几个取值或开关时，写成 Kind 的属性，集中在本文件；页面读属性，不判断是哪个主题。
//  - 差异是整块界面时，按主题分文件（如 DrawerSidebar+Dengxia.swift），组件入口按 Kind 选实现。
//
//  本文件只做搬移：每个属性的取值与改动前页面里的判断逐项相同（AppComponentStyleTests 逐项核对）。
//

import SwiftUI

// MARK: - 书封 bookCover

enum AppBookCoverAppearanceKind: Equatable {
    case classic, ink, dengxia, yelan

    init(_ variant: AppSkinVariant) {
        switch variant {
        case .classic: self = .classic
        case .ink: self = .ink
        case .dengxia: self = .dengxia
        case .yelan: self = .yelan
        }
    }

    static var active: AppBookCoverAppearanceKind { AppBookCoverAppearanceKind(AppSkinLayout.active.bookCover) }

    /// 纸墨书封：圆角加 2pt、两层投影、真封面带书脊并淡入。经典用香色占位与发丝描边。
    var usesInkCover: Bool { self != .classic }

    /// 纸墨占位（InkPlaceholderCover）改画竖排书名的布面书（灯下）。
    var inkPlaceholderDrawsCloth: Bool { self == .dengxia }

    /// 没有封面时用内置的水墨封面（夜阑）。
    var usesBundledInkCoverFallback: Bool { self == .yelan }

    /// 纸墨书封的主投影：灯下更淡、更散。
    var shadowOpacity: Double { self == .dengxia ? 0.10 : 0.14 }
    var shadowRadius: CGFloat { self == .dengxia ? 6 : 4 }
}

// MARK: - 搜索 / 发现结果行 bookFeedRow

enum AppBookFeedRowAppearanceKind: Equatable {
    case classic, ink, dengxia

    init(_ variant: AppSkinVariant) {
        switch variant {
        case .classic: self = .classic
        case .ink, .yelan: self = .ink
        case .dengxia: self = .dengxia
        }
    }

    static var active: AppBookFeedRowAppearanceKind { AppBookFeedRowAppearanceKind(AppSkinLayout.active.bookFeedRow) }

    /// 来源、多源标签用细描边（纸墨、灯下）；经典用灰底胶囊。
    var usesOutlinedBadges: Bool { self != .classic }

    /// 书名使用灯下的系统字体样式。
    var usesDengxiaTitleStyle: Bool { self == .dengxia }

    /// 简介、最新章节的文字颜色：灯下取纸墨次级 / 三级文字，其余用系统层级色。
    var descriptionColor: Color { self == .dengxia ? InkPaper.inkSecondary : Color(.secondaryLabel) }
    var chapterColor: Color { self == .dengxia ? InkPaper.inkTertiary : Color(.tertiaryLabel) }
}

// MARK: - 左侧抽屉 drawerSidebar

enum DrawerSidebarAppearanceKind: Equatable {
    case classic, ink, dengxia, yelan

    init(_ variant: AppSkinVariant) {
        switch variant {
        case .classic: self = .classic
        case .ink: self = .ink
        case .dengxia: self = .dengxia
        case .yelan: self = .yelan
        }
    }

    static var active: DrawerSidebarAppearanceKind { DrawerSidebarAppearanceKind(AppSkinLayout.active.drawerSidebar) }
}

// MARK: - 发现页 discoverTabs

enum DiscoverAppearanceKind: Equatable {
    case classic, ink, dengxia, yelan

    init(_ variant: AppSkinVariant) {
        switch variant {
        case .classic: self = .classic
        case .ink: self = .ink
        case .yelan: self = .yelan
        case .dengxia: self = .dengxia
        }
    }

    static var active: DiscoverAppearanceKind { DiscoverAppearanceKind(AppSkinLayout.active.discoverTabs) }

    enum TabBarStyle: Equatable {
        /// 经典：文字 + 选中下划线指示条。
        case classicUnderline
        /// 纸墨：横向胶囊，选中项墨色实底。
        case capsule
        /// 灯下：纯文字，选中项墨色、其余淡灰。
        case plainText
    }

    /// 顶部频道栏的样式。
    var tabBarStyle: TabBarStyle {
        switch self {
        case .classic: return .classicUnderline
        case .ink, .yelan: return .capsule
        case .dengxia: return .plainText
        }
    }

    /// 选中频道、筛选项的强调色。
    var accent: Color {
        switch self {
        case .yelan: return YelanStyle.accent
        default: return XiangseStyle.accent
        }
    }

    /// 「切换书源」页的强调色。
    var sourcePickerAccent: Color {
        switch self {
        case .yelan: return YelanStyle.accent
        default: return XiangseStyle.readerAccent
        }
    }

    /// 页面底透明，透出首页铺的宣纸（灯下）。
    var hasTransparentPageBackground: Bool { self == .dengxia }

    /// 书源控件弹窗里的下拉成对排列（灯下）。
    var pairsExploreControls: Bool { self == .dengxia }

    /// 设置、筛选入口留在书源行里（灯下）；其余主题把入口并进频道栏或精选标签行。
    var keepsActionsInSourceRow: Bool { self == .dengxia }

    /// 分类筛选按维度分行（经典、纸墨）；灯下、夜阑把各维度折成一块文字流。
    var usesGroupedCategoryFlow: Bool { self == .classic || self == .ink }

    /// 选中的分类加粗并垫朱砂浅胶囊底（纸墨）；其余主题只换文字强调色。
    var highlightsSelectedCategory: Bool { self == .ink }

    /// 精选大卡按卡片宽度铺开封面（夜阑）；其余主题是立着封面的书卡。
    var usesSpreadHeroCard: Bool { self == .yelan }

    /// 进入入口后的合集列表页使用悬浮顶栏：灯下、夜阑用半透明圆片按钮，经典、纸墨用「‹ 返回」与强调色图标。
    var usesCircularCollectionTopBarButtons: Bool { self == .dengxia || self == .yelan }

}

// MARK: - 书籍详情 bookDetail（PR-T7）

enum BookDetailAppearanceKind: Equatable {
    case classic, ink, dengxia, yelan

    init(_ variant: AppSkinVariant) {
        switch variant {
        case .classic: self = .classic
        case .ink: self = .ink
        case .dengxia: self = .dengxia
        case .yelan: self = .yelan
        }
    }

    static var active: BookDetailAppearanceKind { BookDetailAppearanceKind(AppSkinLayout.active.bookDetail) }

    /// 纸墨结构的详情页（封面、主按钮、卡片）；经典是香色的分节列表。
    var usesInkLayout: Bool { self != .classic }

    /// 平纸、发丝线、系统字体，不铺卡片、不画色雾和彩色投影（灯下）。
    var usesFlatPaper: Bool { self == .dengxia }

    /// 整本封面立在页面正中，代替「左封面右书名」的头部和操作行（灯下）。
    var usesCenteredCoverHero: Bool { self == .dengxia }

    /// 封面按宽度铺满上半屏、向下溶解进页面，书名和操作行压在溶解带上（夜阑）。
    var usesSpreadCoverHero: Bool { self == .yelan }

    /// 顶部铺一层模糊封面色雾（纸墨、经典）。夜阑的色雾画在铺开的封面后面，由 `yelanHero` 自己带。
    var showsCoverBackdrop: Bool { self == .classic || self == .ink }

    /// 整页铺宣纸（灯下）。
    var usesPaperBackdrop: Bool { self == .dengxia }

    /// 顶栏返回、更多是半透明圆片，返回不带文字（灯下、夜阑）；纸墨是「‹ 返回」。
    var usesCircularTopBarButtons: Bool { self == .dengxia || self == .yelan }

    // MARK: 头部（左封面、右侧标签 / 书名 / 作者）

    /// 夜阑的封面是铺开的，不用这里的预设（`yelanHero` 自己按屏宽算）。
    var heroCoverPreset: AppBookCoverPreset {
        switch self {
        case .dengxia: return .custom(width: 112, height: 158, cornerRadius: 3)
        case .classic, .ink, .yelan: return .custom(width: 124, height: 172, cornerRadius: 10)
        }
    }

    var heroCoverShadowOpacity: Double {
        switch self {
        case .yelan: return 0
        case .dengxia: return 0.12
        case .classic, .ink: return 0.22
        }
    }
    var heroCoverShadowRadius: CGFloat { self == .dengxia ? 10 : 16 }
    var heroCoverShadowY: CGFloat { self == .dengxia ? 6 : 10 }

    var usesDengxiaTitleStyle: Bool { self == .dengxia }

    // MARK: 书名安全范围（书名太长时先缩字、再增行，完整显示不截断）

    /// 书名首选行数：在这个行数内换行并允许缩到下限字号，保持各主题头部的常规布局。
    var titlePreferredLines: Int {
        switch self {
        case .classic, .dengxia, .yelan: return 2
        case .ink: return 3
        }
    }

    /// 书名字号下限（相对设计字号的比例）：首选行数内最多缩到这里，仍放不下就增加行数完整显示。
    var titleScaleFloor: CGFloat {
        switch self {
        case .classic, .ink: return 0.75
        case .dengxia, .yelan: return 0.7
        }
    }

    // MARK: 详情强调色（操作按钮形状与布局见 BookDetailActionLayouts.swift）

    var primaryActionColor: Color {
        switch self {
        case .classic: return XiangseStyle.readerAccent
        case .ink: return Color(red: 0.19, green: 0.37, blue: 0.31)
        case .dengxia: return InkPaper.accent
        case .yelan: return YelanStyle.buttonFill
        }
    }
}

// MARK: - 目录 catalog（PR-T7）

/// 统一双行目录的视觉外观选择：控制配色、字重以及经典 / 纸墨 / 灯下章节行样式。
enum CatalogAppearanceKind: Equatable {
    case classic, ink, dengxia

    init(_ variant: AppSkinVariant) {
        switch variant {
        case .classic: self = .classic
        case .ink, .yelan: self = .ink
        case .dengxia: self = .dengxia
        }
    }

    static var active: CatalogAppearanceKind { CatalogAppearanceKind(AppSkinLayout.active.catalog) }

    /// 纸墨结构：自适应行高的章节行与纸墨色系。
    var usesInkLayout: Bool { self != .classic }

    /// 系统字体平纸行、目录卡片不铺底（灯下）。
    var usesFlatPaper: Bool { self == .dengxia }
}

// MARK: - 书架书封模式 shelfCover（PR-T8）

enum ShelfCoverAppearanceKind: Equatable {
    case classic, ink, dengxia, yelan

    init(_ variant: AppSkinVariant) {
        switch variant {
        case .classic: self = .classic
        case .ink: self = .ink
        case .dengxia: self = .dengxia
        case .yelan: self = .yelan
        }
    }

    static var active: ShelfCoverAppearanceKind { ShelfCoverAppearanceKind(AppSkinLayout.active.shelfCover) }

    enum HeaderStyle: Equatable {
        /// 普通书架顶部（自定义分组横幅等）。
        case standard
        /// 刊头（灯下）。
        case masthead
    }

    var headerStyle: HeaderStyle {
        switch self {
        case .classic, .ink, .yelan: return .standard
        case .dengxia: return .masthead
        }
    }

    var usesFullColorCoverGrid: Bool { self == .dengxia || self == .yelan }

    var usesDengxiaCover: Bool { self == .dengxia }

    /// 彩色封面网格的左右边距、行距。
    var fullColorGridPadding: CGFloat { (self == .yelan) ? 20 : 24 }
    var fullColorGridRowSpacing: CGFloat { (self == .yelan) ? 18 : 22 }

    var reducesColumnsAtAccessibilitySizes: Bool { self == .yelan }

    var showsPlainProgressText: Bool { self == .yelan }

    /// 「有更新」角标的文字色。
    var updateBadgeTextColor: Color { .white }

    /// 经典 / 纸墨自适应网格的行距、列距（灯下的值只在彩色网格关闭时才会用到，原样保留）。
    var standardGridRowSpacing: CGFloat { self == .dengxia ? 26 : 16 }
    var standardGridColumnSpacing: CGFloat { self == .dengxia ? 20 : 16 }

    /// 「有更新」用纸墨的朱砂柔光点；经典用香色红点。
    var usesInkUpdateDot: Bool { self != .classic }

    /// 书名使用灯下的系统字体样式；其余按纸墨 / 经典取字重。
    var usesDengxiaTitleStyle: Bool { self == .dengxia }
    var titleWeight: Font.Weight { self == .classic ? .medium : .semibold }
}

// MARK: - 书架列表模式 shelfList（PR-T8）

enum ShelfListAppearanceKind: Equatable {
    case classic, ink, dengxia

    init(_ variant: AppSkinVariant) {
        switch variant {
        case .classic: self = .classic
        case .ink, .yelan: self = .ink
        case .dengxia: self = .dengxia
        }
    }

    static var active: ShelfListAppearanceKind { ShelfListAppearanceKind(AppSkinLayout.active.shelfList) }

    /// 纸墨行（封面 + 书名 + 进度 + 最新章节 + 标签）；经典是香色行。
    var usesInkLayout: Bool { self != .classic }

    /// 列表底透明，透出首页的宣纸（灯下）。
    var hasTransparentBackground: Bool { self == .dengxia }

    /// 书名使用灯下的系统字体样式。
    var usesDengxiaTitleStyle: Bool { self == .dengxia }
}

// MARK: - 首页顶部 homeHeader（PR-T9）

enum HomeHeaderAppearanceKind: Equatable {
    case classic, ink, dengxia

    init(_ variant: AppSkinVariant) {
        switch variant {
        case .classic: self = .classic
        // 夜阑的首页顶栏先沿用纸墨控件。
        case .ink, .yelan: self = .ink
        case .dengxia: self = .dengxia
        }
    }

    static var active: HomeHeaderAppearanceKind { HomeHeaderAppearanceKind(AppSkinLayout.active.homeHeader) }

    enum HeaderStyle: Equatable { case standard, dengxia }

    var headerStyle: HeaderStyle {
        switch self {
        case .classic, .ink: return .standard
        case .dengxia: return .dengxia
        }
    }

    /// 发现页头用纸墨控件；经典用系统文字按钮样式。
    var usesInkControls: Bool { self != .classic }

    /// 山水底铺满整屏，书架和发现页本身透明（灯下）。
    var usesPaperBackdrop: Bool { self == .dengxia }
    var hasTransparentPageBackground: Bool { self == .dengxia }

    /// 顶栏按钮底色：灯下不铺底，只留图标和字。
    var headerButtonFill: Color { self == .dengxia ? .clear : InkPaper.fill }

    /// 发现页顶栏书源名使用灯下的系统字体样式。
    var usesDengxiaDiscoverTitleStyle: Bool { self == .dengxia }

    /// 沉浸式大标题用宋体（灯下）；其余主题用圆体粗字。
    var usesSerifHomeTitle: Bool { self == .dengxia }
}

// MARK: - 阅读器外框 readerChrome（PR-T10）

enum ReaderChromeAppearanceKind: Equatable {
    case classic, ink, dengxia, yelan

    init(_ variant: AppSkinVariant) {
        switch variant {
        case .classic: self = .classic
        case .ink: self = .ink
        case .dengxia: self = .dengxia
        case .yelan: self = .yelan
        }
    }

    static var active: ReaderChromeAppearanceKind { ReaderChromeAppearanceKind(AppSkinLayout.active.readerChrome) }

    /// 纸墨结构的面板底（纸色实底、上圆角、向上投影）；经典是香色深色面板。
    var usesInkLayout: Bool { self != .classic }

    // MARK: 玻璃底（inkGlass）

    /// 玻璃底不铺系统玻璃，是一张几乎不透明的纸（灯下）。
    var usesOpaquePaperGlass: Bool { self == .dengxia }

    // MARK: 按压与面板

    /// 按下时缩放（灯下只变淡，不缩放）。
    var scalesWhenPressed: Bool { self != .dengxia }
    var pressedOpacity: Double { self == .dengxia ? 0.5 : 0.7 }

    /// 底部面板的上圆角与投影。
    var panelCornerRadius: CGFloat { self == .dengxia ? 16 : 20 }
    var panelShadowOpacity: Double { self == .dengxia ? 0.05 : 0.08 }

    /// 底栏图标字号、字重（灯下更细）。
    var barIconSize: CGFloat { self == .dengxia ? 20 : 21 }
    var barIconWeight: Font.Weight { self == .dengxia ? .light : .regular }

    /// 正文右侧悬浮圆钮是纸色圆片、墨色字、发丝描边（灯下）；否则深灰实心圆、白字。
    var usesPaperFloatingButtons: Bool { self == .dengxia }

    // MARK: 正文背景

    var themePanelHeight: CGFloat { 420 }
}
