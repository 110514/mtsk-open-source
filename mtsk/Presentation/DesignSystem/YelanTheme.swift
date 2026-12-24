import SwiftUI
import UIKit

// 「夜阑」：封面是页面的光源。
//
// 详情页的封面不再是立着的一本书，而是按宽度铺满上半屏、向下溶解进页面；
// 整页再叠一层由封面晕染出来的色雾，所以每本书的详情页颜色都不一样。
// 没有封面的书用内置的水墨封面（`YelanCover1…4`），按书名稳定挑一张。
// 夜间是深色画布、日间是暖纸画布，可跟随系统，也可在外观设置里固定。
// 阅读页正文背景是一整张水墨山水（`ReaderPaperYelan*`）。Pro 专属（`PremiumFeature.premiumThemes`）。
//
// 组件族：单独设计过的只有书籍详情（`bookDetail`）、书封（`bookCover`）、书架封面模式（`shelfCover`）
// 和阅读器外框（`readerChrome`）；其余沿用纸墨结构，只取夜阑的色板。

extension AppTheme {
    static let yelanID = "builtin.yelan"

    static let yelan = AppTheme(
        id: yelanID, title: String(localized: "夜阑"), base: .refined,
        palette: .yelan, layout: .yelan, behavior: .yelan, tokens: .yelan,
        presentationDefaults: .yelan,
        requiredFeature: .premiumThemes
    )
}

enum YelanStyle {
    /// 朱砂：日夜同色，只用在标签、当前章、进度线、更新红点。
    static let accent = adaptive(0xDB593C, 0xDB593C)
    /// 主按钮：夜间白底墨字，日间墨底纸字。
    static let buttonFill = adaptive(0x1E1B18, 0xFFFFFF)
    static let buttonText = adaptive(0xF7F3EC, 0x141210)
    /// 压在封面上的文字（书名、作者）：始终白字，封面偏亮时靠书名区那一层压暗托住。
    static let heroText = Color.white
    static let heroSecondaryText = Color.white.opacity(0.86)

    static func adaptive(_ day: UInt32, _ night: UInt32) -> Color {
        Color(uiColor: InkPaper.dynamicUI(light: day, dark: night))
    }
}

extension AppSkinPalette {
    static let yelan: AppSkinPalette = {
        func c(_ day: UInt32, _ night: UInt32, _ alpha: CGFloat = 1) -> AppSkinColorRef {
            .ui(InkPaper.dynamicUI(light: day, lightAlpha: alpha, dark: night, darkAlpha: alpha))
        }
        /// 日夜透明度不同的角色（玻璃表面、发丝线）。
        func a(_ day: UInt32, _ dayAlpha: CGFloat, _ night: UInt32, _ nightAlpha: CGFloat) -> AppSkinColorRef {
            .ui(InkPaper.dynamicUI(light: day, lightAlpha: dayAlpha, dark: night, darkAlpha: nightAlpha))
        }
        let ink = UInt32(0x1E1B18), paper = UInt32(0xF4F1EC)
        let raw: [AppSkinColorRole: AppSkinColorRef] = [
            .inkCanvas: c(0xF4F0E8, 0x0D0C0B),
            .inkSurface: a(0xFFFFFF, 0.66, 0xFFFFFF, 0.055),
            .inkFill: a(0xFFFFFF, 0.92, 0xFFFFFF, 0.10),
            .inkText: c(ink, paper),
            .inkTextSecondary: a(ink, 0.62, paper, 0.62),
            .inkTextTertiary: a(ink, 0.40, paper, 0.38),
            .inkHairline: a(ink, 0.09, 0xFFFFFF, 0.08),
            .inkOutline: a(ink, 0.16, 0xFFFFFF, 0.14),
            .inkAccent: c(0xDB593C, 0xDB593C),
            .inkAccentSoft: a(0xDB593C, 0.12, 0xDB593C, 0.16),
            .inkDanger: c(0xA44032, 0xEF9B8C),
            .inkDrawerTop: c(0xFBF8F2, 0x1B1917),
            .inkDrawerBottom: c(0xECE7DD, 0x0F0E0D),
            .inkDrawerCard: a(0xFFFFFF, 0.72, 0xFFFFFF, 0.06),
            .inkDrawerHairline: a(ink, 0.09, 0xFFFFFF, 0.07),
            .inkDrawerText: c(ink, paper),
            .inkChromeForeground: c(ink, paper),
            .inkChromePaperBar: c(0xF4F0E8, 0x0D0C0B),
            .inkChromeGlassTint: a(0xFFFFFF, 0.92, 0x1C1A18, 0.96),
            .inkChromeWell: a(ink, 0.10, 0xFFFFFF, 0.12),
            .inkChromeRim: a(ink, 0.10, 0xFFFFFF, 0.16)
        ]
        return AppSkinPalette(base: .refined, overrides: expandingInkLinks(raw, base: .refined))
    }()
}

extension AppSkinLayout {
    static let yelan = AppSkinLayout(
        button: .ink, rowHighlight: .ink, topBarDivider: .ink, searchBar: .ink,
        pageState: .ink, bookCover: .yelan, bookFeedRow: .ink,
        listSurface: .ink, hairlineSeparator: .ink, drawerPush: .ink,
        rootDrawer: .ink, homeHeader: .ink, drawerSidebar: .yelan, shelfList: .ink,
        shelfCover: .yelan, shelfPlaceholder: .ink, localShelf: .ink, discoverTabs: .yelan,
        searchScope: .ink, searchFooter: .ink, bookDetail: .yelan,
        catalog: .ink, sourceSwitchPage: .ink, siteManager: .ink,
        readerBars: .ink, readerTutorial: .ink, readerFontDrawer: .ink, readerSettings: .ink,
        readerChrome: .yelan
    )
}

extension AppSkinBehavior {
    static let yelan: AppSkinBehavior = {
        var behavior = refined
        // 书架首次出现时与纸墨、灯下一样逐行浮入；从书里回来时 hasRevealedRows 已置位，不再重播。
        behavior.staggeredShelfAppear = true
        return behavior
    }()
}

extension AppSkinTokens {
    static let yelan: AppSkinTokens = {
        var tokens = refined
        let cinnabar = AppSkinColor.rgb(219 / 255, 89 / 255, 60 / 255)
        tokens.accent = cinnabar
        tokens.readerAccent = cinnabar
        tokens.buttonOrange = cinnabar
        tokens.drawerBackground = .rgb(27 / 255, 25 / 255, 23 / 255)
        tokens.drawerRow = .rgb(28 / 255, 27 / 255, 26 / 255)
        tokens.scrim = .black(opacity: 0.45)
        tokens.rowHighlight = YelanStyle.accent.opacity(0.09)
        tokens.pressedScale = 0.98
        tokens.floatingShadowOpacity = 0.25
        return tokens
    }()
}

// MARK: - 没有封面时的内置水墨封面

/// 夜阑内置的四张水墨封面。同一本书永远挑到同一张（按书名 + 书源算稳定序号），
/// 书架、发现、详情铺开的都是它。
enum YelanDefaultCover {
    static let assetNames = ["YelanCover1", "YelanCover2", "YelanCover3", "YelanCover4"]

    /// 稳定地挑一张：不用 `hashValue`（每次启动会变），用字符的固定和。
    static func assetName(seed: String) -> String {
        let sum = seed.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return assetNames[abs(sum) % assetNames.count]
    }
}

/// 没有封面时显示的内置水墨封面，铺满给定尺寸（不裁圆角，由调用方决定）。
struct YelanDefaultCoverView: View {
    let seed: String
    let width: CGFloat
    let height: CGFloat
    var cornerRadius: CGFloat = 0

    var body: some View {
        Image(YelanDefaultCover.assetName(seed: seed))
            .resizable()
            .scaledToFill()
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .accessibilityHidden(true)
    }
}

// MARK: - 发现页精选大卡

/// 夜阑的精选大卡：封面按卡片宽度铺开（不是立着的一本书），底部压一层墨色渐变，
/// 书名、简介和「查看书籍」压在渐变上。没有封面的书用内置水墨封面。
struct YelanDiscoverHeroCard: View {
    static let height: CGFloat = 230
    let sourceID: String
    let coverURL: String?
    let title: String
    let kicker: String
    let buttonTitle: String
    var subtitle: String? = nil
    var blurb: String? = nil
    let cardWidth: CGFloat

    var body: some View {
        let cardHeight = Self.height
        ZStack(alignment: .bottomLeading) {
            DecodedCoverImageView(
                sourceID: sourceID,
                coverURL: coverURL,
                localPath: nil,
                width: cardWidth,
                height: cardHeight,
                cornerRadius: 0,
                showsSpine: false
            ) {
                YelanDefaultCoverView(seed: sourceID + title, width: cardWidth, height: cardHeight)
            }
            .frame(width: cardWidth, height: cardHeight)

            // 底部墨色渐变：文字压在上面，卡片上半部的封面保持干净。
            LinearGradient(
                colors: [.clear, .black.opacity(0.5), .black.opacity(0.86)],
                startPoint: .top, endPoint: .bottom
            )
            .frame(width: cardWidth, height: cardHeight * 0.78)
            .frame(width: cardWidth, height: cardHeight, alignment: .bottom)

            VStack(alignment: .leading, spacing: 0) {
                Text(kicker)
                    .appFont(size: 12, weight: .medium)
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                Text(title)
                    .appFont(size: 24, weight: .heavy)
                    .foregroundStyle(.white)
                    .modifier(AppTitleSafeRange(
                        text: title,
                        designSize: 24,
                        weight: .heavy,
                        preferredLines: 2,
                        scaleFloor: 0.75,
                        maxLines: 3
                    ))
                    .padding(.top, 6)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .appFont(size: 13)
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1)
                        .padding(.top, 4)
                }
                if let blurb, !blurb.isEmpty {
                    Text(blurb)
                        .appFont(size: 13)
                        .foregroundStyle(.white.opacity(0.82))
                        .lineSpacing(3)
                        .lineLimit(2)
                        .padding(.top, 6)
                }
                Text(buttonTitle)
                    .appFont(size: 14, weight: .semibold)
                    .foregroundStyle(YelanStyle.buttonText)
                    .padding(.horizontal, 18)
                    .frame(height: 36)
                    .background(Capsule().fill(YelanStyle.buttonFill))
                    .padding(.top, 12)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
        }
        .frame(width: cardWidth, height: cardHeight)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
