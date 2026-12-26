import SwiftUI

/// Standard centered title label used by `AppTopBar` when a string title is supplied.
struct AppTopBarTitleView: View {
    let title: String

    var body: some View {
        Text(title)
            .accessibilityAddTraits(.isHeader)
            .font(AppTypography.topBarTitle)
            .foregroundStyle(InkPaper.primaryText)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .minimumScaleFactor(0.9)
            .allowsTightening(true)
    }
}

/// Resolves leading/trailing insets for `AppTopBar`'s center slot.
/// Keeps true horizontal bar-centering whenever the symmetric span fits comfortably,
/// and falls back to exact per-side safe insets when asymmetric actions would otherwise
/// squeeze the center slot (e.g. a 3-segment Picker on a compact iPhone width).
struct AppTopBarCenterInsets: Equatable, Sendable {
    let leading: CGFloat
    let trailing: CGFloat

    static func resolve(
        barWidth: CGFloat,
        leadingWidth: CGFloat,
        trailingWidth: CGFloat,
        gap: CGFloat = AppSpacing.topBarActionGap,
        minimumSymmetricCenterWidth: CGFloat = 180
    ) -> AppTopBarCenterInsets {
        let leftInset = leadingWidth > 0 ? leadingWidth + gap : 0
        let rightInset = trailingWidth > 0 ? trailingWidth + gap : 0
        let symmetricInset = max(leftInset, rightInset)
        guard barWidth > 0 else {
            return AppTopBarCenterInsets(leading: symmetricInset, trailing: symmetricInset)
        }
        let symmetricWidth = max(0, barWidth - symmetricInset * 2)
        let asymmetricWidth = max(0, barWidth - leftInset - rightInset)
        if symmetricWidth < minimumSymmetricCenterWidth && asymmetricWidth > symmetricWidth + 1 {
            return AppTopBarCenterInsets(leading: leftInset, trailing: rightInset)
        }
        return AppTopBarCenterInsets(leading: symmetricInset, trailing: symmetricInset)
    }
}

/// 只负责布局，不决定按钮外观与操作。页面和阅读器面板共用同一套边缘测量与居中逻辑。
struct AppBarSlots<Leading: View, Center: View, Trailing: View>: View {
    let leading: Leading
    let center: Center
    let trailing: Trailing
    var gap: CGFloat = AppSpacing.topBarActionGap
    var minimumSymmetricCenterWidth: CGFloat = 180

    @State private var barWidth: CGFloat = 0
    @State private var leadingWidth: CGFloat = 0
    @State private var trailingWidth: CGFloat = 0

    var body: some View {
        let centerInsets = AppTopBarCenterInsets.resolve(
            barWidth: barWidth,
            leadingWidth: leadingWidth,
            trailingWidth: trailingWidth,
            gap: gap,
            minimumSymmetricCenterWidth: minimumSymmetricCenterWidth
        )
        // 中间的分段选择器或多行标题也参与高度计算，避免顶栏侵入下方内容。
        ZStack {
            HStack(spacing: gap) {
                leading
                    .background(SideWidthReader<LeadingWidthKey>())
                Spacer(minLength: 0)
                trailing
                    .background(SideWidthReader<TrailingWidthKey>())
            }
            .background(SideWidthReader<BarWidthKey>())

            center
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.leading, centerInsets.leading)
                .padding(.trailing, centerInsets.trailing)
        }
        .onPreferenceChange(BarWidthKey.self) { barWidth = $0 }
        .onPreferenceChange(LeadingWidthKey.self) { leadingWidth = $0 }
        .onPreferenceChange(TrailingWidthKey.self) { trailingWidth = $0 }
    }
}

/// Shared top bar for feature surfaces that need custom leading, center, and trailing
/// actions while retaining the app's unified navigation presentation.
///
/// The center content stays horizontally centered in the bar while reserving
/// the exact measured width of the leading and trailing areas, so long titles,
/// segmented pickers, and extra action buttons never overlap.
struct AppTopBar<Leading: View, Center: View, Trailing: View>: View {
    private let leading: Leading
    private let center: Center
    private let trailing: Trailing
    private let showsDivider: Bool
    private let background: Color

    init(
        showsDivider: Bool = true,
        background: Color = InkPaper.pageCanvas,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder center: () -> Center,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.showsDivider = showsDivider
        self.background = background
        self.leading = leading()
        self.center = center()
        self.trailing = trailing()
    }

    init(
        title: String,
        showsDivider: Bool = true,
        background: Color = InkPaper.pageCanvas,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) where Center == AppTopBarTitleView {
        self.init(
            showsDivider: showsDivider,
            background: background,
            leading: leading,
            center: { AppTopBarTitleView(title: title) },
            trailing: trailing
        )
    }

    init(
        title: String,
        showsDivider: Bool = true,
        background: Color = InkPaper.pageCanvas,
        @ViewBuilder leading: () -> Leading
    ) where Center == AppTopBarTitleView, Trailing == EmptyView {
        self.init(
            title: title,
            showsDivider: showsDivider,
            background: background,
            leading: leading,
            trailing: { EmptyView() }
        )
    }

    init(
        showsBottomDivider: Bool,
        background: Color = InkPaper.pageCanvas,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder center: () -> Center,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(
            showsDivider: showsBottomDivider,
            background: background,
            leading: leading,
            center: center,
            trailing: trailing
        )
    }

    init(
        title: String,
        showsBottomDivider: Bool,
        background: Color = InkPaper.pageCanvas,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailing: () -> Trailing
    ) where Center == AppTopBarTitleView {
        self.init(
            title: title,
            showsDivider: showsBottomDivider,
            background: background,
            leading: leading,
            trailing: trailing
        )
    }

    var body: some View {
        AppBarSlots(leading: leading, center: center, trailing: trailing)
        .frame(minHeight: AppControlMetrics.topBarMinimumHeight)
        .padding(.horizontal, AppSpacing.topBarHorizontal)
        .padding(.top, AppSpacing.topBarTop)
        .padding(.bottom, AppSpacing.topBarBottom)
        .background(
            background
                .overlay(alignment: .bottom) {
                    if showsDivider {
                        // 新版用更轻的发丝线；经典仍是系统分隔线。
                        if AppSkinLayout.active.topBarDivider.isInk {
                            Rectangle().fill(InkPaper.hairline).frame(height: 0.5)
                        } else {
                            Divider()
                        }
                    }
                }
        )
    }
}

/// Unified 44x44pt icon button for navigation bars and toolbars.
struct AppTopBarIconButton: View {
    let systemImage: String
    let accessibilityLabel: String
    var accessibilityIdentifier: String? = nil
    var tint: Color = AppPalette.navigationTint
    var font: Font = .system(size: 18, weight: .medium)
    let action: () -> Void

    init(
        systemImage: String,
        accessibilityLabel: String,
        accessibilityIdentifier: String? = nil,
        tint: Color = AppPalette.navigationTint,
        font: Font = .system(size: 18, weight: .medium),
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityIdentifier = accessibilityIdentifier
        self.tint = tint
        self.font = font
        self.action = action
    }

    init(
        systemImage: String,
        accessibilityLabel: String,
        accessibilityIdentifier: String? = nil,
        tint: Color = AppPalette.navigationTint,
        iconSize: CGFloat,
        weight: Font.Weight = .regular,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityIdentifier = accessibilityIdentifier
        self.tint = tint
        self.font = .system(size: iconSize, weight: weight)
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(font)
                .foregroundStyle(tint)
                .appControlTarget()
        }
        .buttonStyle(AppPressableButtonStyle())
        .accessibilityLabel(accessibilityLabel)
        .optionalAccessibilityIdentifier(accessibilityIdentifier)
    }
}

private struct BarWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct LeadingWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct TrailingWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct SideWidthReader<Key: PreferenceKey>: View where Key.Value == CGFloat {
    var body: some View {
        GeometryReader { proxy in
            Color.clear.preference(key: Key.self, value: proxy.size.width)
        }
    }
}
