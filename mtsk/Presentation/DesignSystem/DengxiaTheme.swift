import SwiftUI
import UIKit

// 「灯下」：封面即画面，山水作底。
//
// 首页、发现、详情整页铺一层淡水墨山水；继续阅读、推荐和详情顶部直接用书的封面铺满，
// 底部压暗放白色系统字体（中文为苹方）书名和陶土色按钮；其余书一律是完整的彩色封面，没有封面的生成布面书。
// 书名与标题用系统字体，通过字号、字重和字距区分层级；唯一强调色是陶土色。正文有七种可换的纸张。
//
// 组件族全部是 `.dengxia` 变体：`isInk` 对它也为真，所以还没单独设计的组件沿用纸墨结构，
// 只取灯下的色板；单独设计过的组件用 `isDengxia` 分支。Pro 专属（`PremiumFeature.premiumThemes`）。

extension AppTheme {
    static let dengxiaID = "builtin.dengxia"
    /// 已移除的「清白」：启动时迁移到灯下。
    static let retiredClearID = "builtin.clear"

    static let dengxia = AppTheme(
        id: dengxiaID, title: String(localized: "灯下"), base: .refined,
        palette: .dengxia, layout: .dengxia, behavior: .dengxia, tokens: .dengxia,
        presentationDefaults: .dengxia,
        requiredFeature: .premiumThemes
    )
}

/// 灯下的原始色值（浅色, 深色「灯下（夜）」）。
enum DengxiaRaw {
    static let canvas: (UInt32, UInt32) = (0xF6F5EF, 0x1B1A18)
    static let surface: (UInt32, UInt32) = (0xFFFFFF, 0x262522)
    static let fill: (UInt32, UInt32) = (0xEDEAE2, 0x2E2C29)
    static let ink: (UInt32, UInt32) = (0x141413, 0xECE9E1)
    static let inkSecondary: (UInt32, UInt32) = (0x6E6D67, 0xA6A39A)
    static let inkTertiary: (UInt32, UInt32) = (0x87867F, 0x75736C)
    static let accent: (UInt32, UInt32) = (0xD97757, 0xE0875F)
    static let danger: (UInt32, UInt32) = (0xB3382A, 0xE2705D)

    static func ui(_ pair: (UInt32, UInt32), alpha: CGFloat = 1) -> UIColor {
        InkPaper.dynamicUI(light: pair.0, lightAlpha: alpha, dark: pair.1, darkAlpha: alpha)
    }
}

extension AppSkinPalette {
    static let dengxia: AppSkinPalette = {
        let r = DengxiaRaw.self
        let raw: [AppSkinColorRole: AppSkinColorRef] = [
            .inkCanvas: .ui(r.ui(r.canvas)), .inkSurface: .ui(r.ui(r.surface)), .inkFill: .ui(r.ui(r.fill)),
            .inkText: .ui(r.ui(r.ink)), .inkTextSecondary: .ui(r.ui(r.inkSecondary)),
            .inkTextTertiary: .ui(r.ui(r.inkTertiary)),
            .inkHairline: .ui(r.ui(r.ink, alpha: 0.09)), .inkOutline: .ui(r.ui(r.ink, alpha: 0.18)),
            .inkAccent: .ui(r.ui(r.accent)), .inkAccentSoft: .ui(InkPaper.dynamicUI(
                light: r.accent.0, lightAlpha: 0.10, dark: r.accent.1, darkAlpha: 0.18)),
            .inkDanger: .ui(r.ui(r.danger)),
            // 侧滑菜单（抽屉色板）与新版默认（纸墨）一致：墨色渐变底、6% 暖白卡片、5% 白描边、7% 白分隔线、暖白文字。
            .inkDrawerTop: .color(InkPaperRaw.drawerTop), .inkDrawerBottom: .color(InkPaperRaw.drawerBottom),
            .inkDrawerCard: .color(InkPaperRaw.drawerCard), .inkDrawerStroke: .color(InkPaperRaw.drawerStroke),
            .inkDrawerHairline: .color(InkPaperRaw.drawerHairline), .inkDrawerText: .color(InkPaperRaw.drawerText),
            .inkChromeForeground: .ui(r.ui(r.ink)), .inkChromePaperBar: .ui(r.ui(r.canvas)),
            .inkChromeGlassTint: .ui(r.ui(r.surface, alpha: 0.94)), .inkChromeWell: .ui(r.ui(r.fill)),
            .inkChromeRim: .ui(r.ui(r.ink, alpha: 0.09)),
        ]
        return AppSkinPalette(base: .refined, overrides: expandingInkLinks(raw, base: .refined))
    }()
}

extension AppSkinTokens {
    static let dengxia: AppSkinTokens = {
        var t = refined
        let clay = AppSkinColor.rgb(217 / 255, 119 / 255, 87 / 255)
        t.accent = clay
        t.readerAccent = clay
        t.buttonOrange = clay
        t.drawerBackground = .rgb(241 / 255, 239 / 255, 232 / 255)
        t.drawerRow = .rgb(233 / 255, 230 / 255, 221 / 255)
        t.hudBackground = .black(opacity: 0.55)
        t.scrim = .black(opacity: 0.18)
        t.buttonRadius = 12
        t.hudRadius = 12
        t.smallRadius = 6
        t.mediumRadius = 12
        t.largeRadius = 16
        t.floatingShadowOpacity = 0.06
        t.floatingShadowRadius = 18
        t.floatingShadowY = 8
        t.topBarTitle = AppSkinFont(size: 18, weight: .medium, design: .default)
        // 按下变淡，不缩放、不回弹。
        t.pressedOpacity = 0.55
        t.pressedScale = 1
        t.animatesPress = true
        t.pressRelease = .easeOut(duration: 0.2)
        t.rowHighlight = Color(uiColor: DengxiaRaw.ui(DengxiaRaw.ink, alpha: 0.05))
        t.rowRelease = .easeOut(duration: 0.22)
        t.standard = .easeOut(duration: 0.26)
        t.spring = .spring(response: 0.34, damping: 0.96)
        t.navigation = .timingCurve(0.32, 0.72, 0, 1, duration: 0.36)
        t.interactiveNavigation = .interactiveSpring(response: 0.36, damping: 0.95, blend: 0.04)
        t.panel = .timingCurve(0.2, 0.8, 0.2, 1, duration: 0.3)
        // 与 t.spring 同源临界阻尼，消除定时曲线收尾切断带来的列表末帧轻抖。
        t.drawer = t.spring
        return t
    }()
}

extension AppSkinBehavior {
    static let dengxia: AppSkinBehavior = {
        var b = refined
        // 书架首次出现时与纸墨一样逐行浮入；从书里回来时 hasRevealedRows 已置位，不再重播。
        b.staggeredShelfAppear = true
        return b
    }()
}

extension AppSkinLayout {
    static let dengxia = AppSkinLayout(
        button: .dengxia, rowHighlight: .dengxia, topBarDivider: .dengxia, searchBar: .dengxia,
        pageState: .dengxia, bookCover: .dengxia, bookFeedRow: .dengxia,
        listSurface: .dengxia, hairlineSeparator: .dengxia, drawerPush: .dengxia,
        rootDrawer: .dengxia, homeHeader: .dengxia, drawerSidebar: .dengxia, shelfList: .dengxia,
        shelfCover: .dengxia, shelfPlaceholder: .dengxia, localShelf: .dengxia, discoverTabs: .dengxia,
        searchScope: .dengxia, searchFooter: .dengxia, bookDetail: .dengxia,
        catalog: .dengxia, sourceSwitchPage: .dengxia, siteManager: .dengxia,
        readerBars: .dengxia, readerTutorial: .dengxia, readerFontDrawer: .dengxia, readerSettings: .dengxia,
        readerChrome: .dengxia
    )
}

// MARK: - 标题字体

/// 灯下的书名 / 标题使用系统字体（中文由系统落到苹方），不下载或登记额外字体。
private struct DengxiaTitleFontModifier: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let size: CGFloat
    let bold: Bool
    let cap: DynamicTypeSize

    func body(content: Content) -> some View {
        let scaled = AppScaledFont.scaledSize(size, dynamicTypeSize: dynamicTypeSize, cap: cap)
        content.font(.system(size: scaled, weight: bold ? .semibold : .regular))
    }
}

extension View {
    /// 灯下的标题文字（书名、标题、简介），中文使用系统苹方。随系统字号放大。
    func dengxiaTitle(size: CGFloat, bold: Bool = false) -> some View {
        modifier(DengxiaTitleFontModifier(size: size, bold: bold, cap: AppScaledFont.contentCap))
    }

    /// 阅读器外框等固定高度区域的灯下标题。
    func dengxiaChromeTitle(size: CGFloat, bold: Bool = false) -> some View {
        modifier(DengxiaTitleFontModifier(size: size, bold: bold, cap: AppScaledFont.chromeCap))
    }
}

// MARK: - 共用小部件

enum Dengxia {
    /// 当前主题是灯下（任一组件族是 `.dengxia` 即算）。
    static var isActive: Bool { AppSkinLayout.active.homeHeader.isDengxia }

    /// 页面左右留白。
    static let gutter: CGFloat = 22
    /// 进度条：陶土色细线。
    static let progressHeight: CGFloat = 2
}

/// 陶土色细进度线。
struct DengxiaProgressLine: View {
    let progress: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(InkPaper.hairline)
                Capsule().fill(InkPaper.accent)
                    .frame(width: proxy.size.width * min(max(progress, 0), 1))
            }
        }
        .frame(height: Dengxia.progressHeight)
        .accessibilityHidden(true)
    }
}
