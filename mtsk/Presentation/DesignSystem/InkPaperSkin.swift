import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 新版皮肤「纸墨」：暖白纸色画布、墨色文字、朱砂单一强调色，层次靠表面深浅与柔和投影。
///
/// 这里的颜色读当前皮肤的 `AppSkinPalette`（`ink*` 角色），只在各组件族的 `.ink` 布局变体里使用；
/// 走哪个变体由 `AppSkinLayout` 决定，页面里不再按皮肤名分支。
/// 切换皮肤时 RootView 会重建内容树，所以直接读 `AppSkin.current` 就能拿到新值。
enum InkPaper {

    // MARK: - 色彩（读当前皮肤色板；原始值在 `InkPaperRaw`）

    private static var palette: AppSkinPalette { AppSkinPalette.active }

    /// 页面画布：暖白纸 / 墨黑。
    static var canvas: Color { palette[.inkCanvas] }
    /// 浮起表面：卡片、分段控件滑块。
    static var surface: Color { palette[.inkSurface] }
    /// 填充：搜索框、筛选标签、分段控件轨道。
    static var fill: Color { palette[.inkFill] }
    /// 主文字（墨）。
    static var ink: Color { palette[.inkText] }
    /// 次文字（暖灰）。
    static var inkSecondary: Color { palette[.inkTextSecondary] }
    /// 三级文字。
    static var inkTertiary: Color { palette[.inkTextTertiary] }
    /// 分隔：只在必要处出现，比系统分隔线轻得多。
    static var hairline: Color { palette[.inkHairline] }
    /// 描边：标签外框等需要看得见的细线。
    static var outline: Color { palette[.inkOutline] }
    /// 朱砂：唯一强调色（品牌色 #DB593C）。
    static var accent: Color { palette[.inkAccent] }
    /// 朱砂浅底：强调标签、按钮的底色。
    static var accentSoft: Color { palette[.inkAccentSoft] }
    /// 破坏性操作：比朱砂更深的砖红，和强调色拉开，又不是系统那支亮红。
    static var danger: Color { palette[.inkDanger] }

    /// 抽屉：墨色渐变，上浅下深。抽屉在两种外观下都是深色。
    static var drawerTop: Color { palette[.inkDrawerTop] }
    static var drawerBottom: Color { palette[.inkDrawerBottom] }
    /// 抽屉分组卡片。
    static var drawerCard: Color { palette[.inkDrawerCard] }
    static var drawerHairline: Color { palette[.inkDrawerHairline] }
    static var drawerText: Color { palette[.inkDrawerText] }

    /// 占位封面的六种墨色（雾青、黛蓝、藕荷、杏黄、苔绿、赭石），按书名稳定取色。
    static let coverHues: [(top: Color, bottom: Color)] = [
        (Color(red: 0.45, green: 0.59, blue: 0.60), Color(red: 0.29, green: 0.41, blue: 0.44)),
        (Color(red: 0.36, green: 0.44, blue: 0.59), Color(red: 0.21, green: 0.27, blue: 0.41)),
        (Color(red: 0.64, green: 0.50, blue: 0.57), Color(red: 0.46, green: 0.33, blue: 0.41)),
        (Color(red: 0.78, green: 0.62, blue: 0.40), Color(red: 0.59, green: 0.44, blue: 0.25)),
        (Color(red: 0.48, green: 0.58, blue: 0.43), Color(red: 0.31, green: 0.40, blue: 0.28)),
        (Color(red: 0.69, green: 0.46, blue: 0.35), Color(red: 0.49, green: 0.29, blue: 0.21))
    ]

    static func coverHue(for title: String?) -> (top: Color, bottom: Color) {
        // 不用 hashValue：它每次启动随机化，同一本书的颜色会变。
        let seed = (title ?? "").unicodeScalars.reduce(UInt32(2_166_136_261)) { ($0 ^ $1.value) &* 16_777_619 }
        return coverHues[Int(seed % UInt32(coverHues.count))]
    }

    // MARK: - 动效

    /// 列表首次出现的逐行浮入间隔。
    static let staggerStep: Double = 0.035
    static let staggerSpring = Animation.spring(response: 0.48, dampingFraction: 0.86)
    static let selectionSpring = Animation.spring(response: 0.34, dampingFraction: 0.8)

    // MARK: - Helpers

    #if canImport(UIKit)
    static func dynamicUI(light: UInt32, lightAlpha: CGFloat = 1, dark: UInt32, darkAlpha: CGFloat = 1) -> UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(inkRGB: dark, alpha: darkAlpha)
                : UIColor(inkRGB: light, alpha: lightAlpha)
        }
    }
    #endif
}

/// 纸墨的原始色值：只用来构造 `AppSkinPalette` 的两张基础表，页面不直接读。
enum InkPaperRaw {
    private static let canvasHex: (light: UInt32, dark: UInt32) = (0xF7F5F1, 0x121110)
    private static let surfaceHex: (light: UInt32, dark: UInt32) = (0xFFFFFF, 0x2A2724)
    private static let fillHex: (light: UInt32, dark: UInt32) = (0xECE8E1, 0x22201D)
    private static let inkHex: (light: UInt32, dark: UInt32) = (0x1D1B18, 0xF2EFEA)
    private static let inkSecondaryHex: (light: UInt32, dark: UInt32) = (0x857F76, 0x9C968D)
    private static let inkTertiaryHex: (light: UInt32, dark: UInt32) = (0xADA79E, 0x6E6962)
    private static let accentHex: UInt32 = 0xDB593C
    private static let dangerHex: (light: UInt32, dark: UInt32) = (0xB3382A, 0xE2705D)

    static let canvas = InkPaper.dynamicUI(light: canvasHex.light, dark: canvasHex.dark)
    static let surface = InkPaper.dynamicUI(light: surfaceHex.light, dark: surfaceHex.dark)
    static let fill = InkPaper.dynamicUI(light: fillHex.light, dark: fillHex.dark)
    static let ink = InkPaper.dynamicUI(light: inkHex.light, dark: inkHex.dark)
    static let inkSecondary = InkPaper.dynamicUI(light: inkSecondaryHex.light, dark: inkSecondaryHex.dark)
    static let inkTertiary = InkPaper.dynamicUI(light: inkTertiaryHex.light, dark: inkTertiaryHex.dark)
    static let hairline = InkPaper.dynamicUI(light: inkHex.light, lightAlpha: 0.07, dark: inkHex.dark, darkAlpha: 0.08)
    static let outline = InkPaper.dynamicUI(light: inkHex.light, lightAlpha: 0.16, dark: inkHex.dark, darkAlpha: 0.18)
    static let accent = Color(red: 219.0 / 255.0, green: 89.0 / 255.0, blue: 60.0 / 255.0)
    static let uiAccent = UIColor(inkRGB: accentHex, alpha: 1)
    static let accentSoft = InkPaper.dynamicUI(light: accentHex, lightAlpha: 0.11, dark: accentHex, darkAlpha: 0.2)
    static let danger = InkPaper.dynamicUI(light: dangerHex.light, dark: dangerHex.dark)

    static let drawerTop = Color(red: 0.150, green: 0.137, blue: 0.125)
    static let drawerBottom = Color(red: 0.078, green: 0.071, blue: 0.067)
    static let drawerCard = Color.white.opacity(0.06)
    static let drawerHairline = Color.white.opacity(0.07)
    static let drawerText = Color(red: 0.95, green: 0.93, blue: 0.90)
}

#if canImport(UIKit)
/// UIKit 侧的同一套纸墨色（站点列表还是 UITableView，拿不到 SwiftUI 的 Color）。
extension InkPaper {
    static var uiCanvas: UIColor { palette.ui(.inkCanvas) }
    static var uiInk: UIColor { palette.ui(.inkText) }
    static var uiInkSecondary: UIColor { palette.ui(.inkTextSecondary) }
    static var uiInkTertiary: UIColor { palette.ui(.inkTextTertiary) }
    static var uiHairline: UIColor { palette.ui(.inkHairline) }
    static var uiAccent: UIColor { palette.ui(.inkAccent) }
}
#endif

// MARK: - 跨皮肤取色

/// 新版取纸墨色、经典取原来的系统色。这样页面只写一次颜色，经典分支保持像素一致。
extension InkPaper {
    /// 整页底色（原 `systemGroupedBackground` 的位置）。
    static var groupedCanvas: Color { palette[.groupedCanvas] }
    /// 整页底色（原 `systemBackground` 的位置）。
    static var pageCanvas: Color { palette[.pageCanvas] }
    /// 卡片 / 行底色。
    static var cardSurface: Color { palette[.cardSurface] }
    /// 输入框、标签等填充底色。
    static var fieldFill: Color { palette[.fieldFill] }
    static var primaryText: Color { palette[.primaryText] }
    static var secondaryText: Color { palette[.secondaryText] }
    static var tertiaryText: Color { palette[.tertiaryText] }
    /// 卡片描边 / 分隔线。
    static var separator: Color { palette[.separator] }

    /// 给原来写 `.foregroundStyle(.primary/.secondary/.tertiary)` 的地方用：
    /// 经典仍解析成同一个层级样式，像素不变；新版换成墨色。
    static var primaryStyle: AnyShapeStyle { palette.style(.primaryStyle) }
    static var secondaryStyle: AnyShapeStyle { palette.style(.secondaryStyle) }
    static var tertiaryStyle: AnyShapeStyle { palette.style(.tertiaryStyle) }
}

#if canImport(UIKit)
/// UIKit 侧的系统栏取色。SwiftUI 管不到系统导航栏、sheet 顶栏和根部 tab bar，
/// 不设的话纸色页面的上下会露出系统灰（站点页底部那条 #EBEBF0 就是 tab bar）。
///
/// 切皮肤不重启 App，所以这里先存下经典的原始外观，切回经典时原样还回去，
/// 并把当前已经在屏幕上的那几根栏也刷新一遍（外观代理只影响之后创建的视图）。
@MainActor
enum InkPaperAppearance {
    private struct Pristine {
        let navigationStandard: UINavigationBarAppearance
        let navigationScrollEdge: UINavigationBarAppearance?
        let navigationCompact: UINavigationBarAppearance?
        let navigationTint: UIColor?
        let tabStandard: UITabBarAppearance
        let tabScrollEdge: UITabBarAppearance?
    }

    private static var pristine: Pristine?

    static func apply() {
        let navigationBar = UINavigationBar.appearance()
        let tabBar = UITabBar.appearance()
        if pristine == nil {
            pristine = Pristine(
                navigationStandard: navigationBar.standardAppearance,
                navigationScrollEdge: navigationBar.scrollEdgeAppearance,
                navigationCompact: navigationBar.compactAppearance,
                navigationTint: navigationBar.tintColor,
                tabStandard: tabBar.standardAppearance,
                tabScrollEdge: tabBar.scrollEdgeAppearance
            )
        }

        if AppSkinBehavior.active.overridesSystemBars {
            if #available(iOS 26.0, *) {
                // iOS 26 的返回转场会把正在滑出的页面按系统圆角裁切，导航栏背景由系统 Liquid Glass 绘制。
                // 旧式整块不透明背景不参与这次裁切：侧滑返回时页面左下角是圆角，左上角却被不透明导航栏
                // 盖成直角。按 TN3106 不再自定义导航栏背景，只保留墨色 tint，背景与标题交给系统。
                // tab bar 同理交给系统，不自定义背景。
                navigationBar.tintColor = InkPaper.uiInk
            } else {
                let navigation = UINavigationBarAppearance()
                navigation.configureWithOpaqueBackground()
                navigation.backgroundColor = InkPaper.uiCanvas
                navigation.shadowColor = InkPaper.uiHairline
                navigation.titleTextAttributes = [.foregroundColor: InkPaper.uiInk]
                navigation.largeTitleTextAttributes = [.foregroundColor: InkPaper.uiInk]
                navigationBar.standardAppearance = navigation
                navigationBar.scrollEdgeAppearance = navigation
                navigationBar.compactAppearance = navigation
                navigationBar.tintColor = InkPaper.uiInk

                let tab = UITabBarAppearance()
                tab.configureWithOpaqueBackground()
                tab.backgroundColor = InkPaper.uiCanvas
                tab.shadowColor = .clear
                tabBar.standardAppearance = tab
                tabBar.scrollEdgeAppearance = tab
            }
        } else if let pristine {
            navigationBar.standardAppearance = pristine.navigationStandard
            navigationBar.scrollEdgeAppearance = pristine.navigationScrollEdge
            navigationBar.compactAppearance = pristine.navigationCompact
            navigationBar.tintColor = pristine.navigationTint
            tabBar.standardAppearance = pristine.tabStandard
            tabBar.scrollEdgeAppearance = pristine.tabScrollEdge
        }

        refreshLiveBars()
    }

    /// 外观代理只对之后创建的视图生效，所以切皮肤时把已经挂在窗口上的栏也更新一遍。
    private static func refreshLiveBars() {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        for window in windows {
            guard let root = window.rootViewController else { continue }
            refresh(from: root)
        }
    }

    private static func refresh(from controller: UIViewController) {
        if let navigation = controller as? UINavigationController {
            let proxy = UINavigationBar.appearance()
            // iOS 26 起导航栏背景由系统 Liquid Glass 管理，只同步 tint，不覆盖 appearance 背景。
            if #available(iOS 26.0, *) {
                navigation.navigationBar.tintColor = proxy.tintColor
            } else {
                navigation.navigationBar.standardAppearance = proxy.standardAppearance
                navigation.navigationBar.scrollEdgeAppearance = proxy.scrollEdgeAppearance
                navigation.navigationBar.compactAppearance = proxy.compactAppearance
                navigation.navigationBar.tintColor = proxy.tintColor
            }
        }
        if let tabs = controller as? UITabBarController {
            // iOS 26 起 tab bar 背景由系统 Liquid Glass 管理，只在低版本覆盖外观。
            if #unavailable(iOS 26.0) {
                let proxy = UITabBar.appearance()
                tabs.tabBar.standardAppearance = proxy.standardAppearance
                tabs.tabBar.scrollEdgeAppearance = proxy.scrollEdgeAppearance
            }
        }
        for child in controller.children {
            refresh(from: child)
        }
        if let presented = controller.presentedViewController {
            refresh(from: presented)
        }
    }
}
#endif

// MARK: - 纸墨小部件

/// 卡片外壳：纸色实底 + 发丝描边，新版专用（经典调用方自己画原来的背景）。
struct InkCardBackground: ViewModifier {
    var cornerRadius: CGFloat = 18
    var fill: Color = InkPaper.surface
    var shadow: Bool = false

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(InkPaper.hairline, lineWidth: 0.6))
            .shadow(color: .black.opacity(shadow ? 0.06 : 0), radius: shadow ? 14 : 0, x: 0, y: shadow ? 6 : 0)
    }
}

extension View {
    /// 新版下把 List / Form 的系统分组底色换成纸色（iOS 16 才有这个开关；iOS 15 与经典保持原样）。
    @ViewBuilder
    func inkScrollBackground() -> some View {
        if AppSkinLayout.active.listSurface.isInk {
            appListCanvasBackgroundCompat(InkPaper.canvas, legacyOnIOS15: false)
        } else {
            self
        }
    }

    /// 新版下把 List 行底色换成纸色表面；经典保持系统默认行背景（含默认高亮行为）。
    @ViewBuilder
    func inkListRowSurface() -> some View {
        if AppSkinLayout.active.listSurface.isInk {
            self.listRowBackground(InkPaper.surface)
        } else {
            self
        }
    }

    /// 新版卡片外壳。
    func inkCard(cornerRadius: CGFloat = 18, fill: Color = InkPaper.surface, shadow: Bool = false) -> some View {
        modifier(InkCardBackground(cornerRadius: cornerRadius, fill: fill, shadow: shadow))
    }
}

/// 元信息小标签（类型、匹配度、权重…）。强调态用朱砂浅底。
struct InkChip: View {
    let text: String
    var emphasized: Bool = false
    var tint: Color? = nil

    var body: some View {
        let color = tint ?? (emphasized ? InkPaper.accent : InkPaper.inkSecondary)
        Text(text)
            .appFont(size: 11.5, weight: .medium)
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule(style: .continuous)
                .fill(emphasized || tint != nil ? color.opacity(0.12) : InkPaper.fill))
    }
}

/// 分组标题：小字墨色标签 + 右侧计数，用在纸色页面的列表分组上。
struct InkSectionHeader: View {
    let title: String
    var trailing: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .appFont(size: 13, weight: .semibold)
                .foregroundStyle(InkPaper.inkSecondary)
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .appFont(size: 12)
                    .monospacedDigit()
                    .foregroundStyle(InkPaper.inkTertiary)
            }
        }
    }
}

#if canImport(UIKit)
private extension UIColor {
    convenience init(inkRGB rgb: UInt32, alpha: CGFloat) {
        self.init(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                  blue: CGFloat(rgb & 0xFF) / 255, alpha: alpha)
    }
}
#endif

// MARK: - 统一轻量分段控件

/// 分段控件视觉表面风格。
enum AppSegmentedStyle: Equatable, Sendable {
    /// 通用页面表面（导航栏、表单、弹窗、目录、筛选栏等），跟随当前皮肤与浅色/深色外观。
    case surface
    /// 阅读器工具面板与排版编辑器内部表面，跟随阅读器 Chrome 明暗色板。
    case readerChrome
}

/// 全 App 统一分段控件入口。
/// 全版本（iOS 15–26+）统一使用系统原生 `Picker(...).pickerStyle(.segmented)`：
/// iOS 26+ 自动获得原生 Liquid Glass 液态透镜与连续拖动交互，iOS 15–25 沿用系统 `UISegmentedControl`。
/// 保留 `style`、`height`、`segmentAccessibilityIdentifier`、`providesSelectionFeedback` 参数以兼容既有调用方。
struct AppSegmentedControl<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var style: AppSegmentedStyle = .surface
    var height: CGFloat = 34
    var accessibilityIdentifier: String? = nil
    var segmentAccessibilityIdentifier: ((Value) -> String)? = nil
    var providesSelectionFeedback = true

    var body: some View {
        Picker("", selection: $selection) {
            ForEach(options, id: \.value) { option in
                Text(option.title)
                    .tag(option.value)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .optionalAccessibilityIdentifier(accessibilityIdentifier)
    }
}

/// 兼容旧调用的纸墨分段控件别名，内部统一复用 `AppSegmentedControl`。
struct InkSegmentedControl<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var accessibilityIdentifier: String? = nil
    var providesSelectionFeedback = true

    var body: some View {
        AppSegmentedControl(
            options: options,
            selection: $selection,
            style: .surface,
            height: 34,
            accessibilityIdentifier: accessibilityIdentifier,
            providesSelectionFeedback: providesSelectionFeedback
        )
    }
}

// MARK: - 逐行浮入

/// 列表首次出现时逐行上浮淡入；减弱动态效果时直接显示。
struct InkStaggeredAppear: ViewModifier {
    let index: Int
    let isEnabled: Bool

    @State private var isShown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var animates: Bool { isEnabled && !reduceMotion && index < 14 }

    func body(content: Content) -> some View {
        content
            .opacity(animates && !isShown ? 0 : 1)
            .offset(y: animates && !isShown ? 14 : 0)
            .onAppear { revealIfNeeded() }
            // iOS 15/16 切主题不重建书架视图：从关闭浮入的主题切到纸墨 / 灯下时补播一次，
            // 否则已经显示过的行会停在尚未浮现的初始态。
            .onChangeCompat(of: isEnabled) { _ in revealIfNeeded() }
    }

    private func revealIfNeeded() {
        guard animates, !isShown else { return }
        withAnimation(InkPaper.staggerSpring.delay(Double(index) * InkPaper.staggerStep)) {
            isShown = true
        }
    }
}

extension View {
    /// 新版列表行的首次浮入。
    func inkStaggeredAppear(index: Int, enabled: Bool) -> some View {
        modifier(InkStaggeredAppear(index: index, isEnabled: enabled))
    }

    /// 保留原分隔视图的尺寸，新版下只把它画成淡分隔（布局不变）；经典原样返回。
    @ViewBuilder
    func inkHairlineIfRefined() -> some View {
        if AppSkinLayout.active.hairlineSeparator.isInk {
            self.opacity(0).overlay(Rectangle().fill(InkPaper.hairline))
        } else {
            self
        }
    }
}

// MARK: - 抽屉推开效果

/// 新版：抽屉拉出时，书架页随手指进度后退缩小、圆角浮起并轻微压暗，像一张纸被推到一旁。
/// 进度为 0 时是恒等变换；经典皮肤原样返回。
struct InkDrawerPushEffect: ViewModifier {
    let progress: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        // 只按皮肤分支（整个运行期不变）；不要按 progress 分支，否则抽屉一拉开书架页就会被
        // 重建，丢掉滚动位置。新版下始终挂同一组修饰器，progress 为 0 时都是恒等变换。
        if AppSkinLayout.active.drawerPush.isInk {
            let scale = reduceMotion ? 1 : 1 - 0.07 * progress
            content
                .overlay(Color.black.opacity(0.12 * progress).allowsHitTesting(false))
                .clipShape(RoundedRectangle(cornerRadius: 30 * progress, style: .continuous))
                .shadow(color: .black.opacity(0.28 * progress), radius: 28, x: -6, y: 0)
                // 以左上角为锚点：左缘贴住抽屉边，顶缘原地不动，只有右缘和下缘向内收。
                // 不能用 `.leading`（左中）：纵向以页面中线缩放，抽屉拉开途中整页会向下沉一段
                // （灯下主题页面透明、山水底固定，下沉最明显）。
                .scaleEffect(scale, anchor: .topLeading)
        } else {
            content
        }
    }
}

// MARK: - 书脊

/// 新版真封面左侧的书脊：一段由深到浅的阴影带加一道细高光，顶部一层极淡的纸面反光。
/// 只画光影、不改尺寸，盖在已裁好的封面图上。
struct InkBookSpine: View {
    let coverWidth: CGFloat

    var body: some View {
        let spine = max(3, coverWidth * 0.075)
        ZStack(alignment: .leading) {
            LinearGradient(colors: [Color.white.opacity(0.10), .clear],
                           startPoint: .top, endPoint: .center)
            HStack(spacing: 0) {
                LinearGradient(colors: [Color.black.opacity(0.24), Color.black.opacity(0.06), .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: spine)
                Rectangle()
                    .fill(Color.white.opacity(0.16))
                    .frame(width: 0.6)
                Spacer(minLength: 0)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
