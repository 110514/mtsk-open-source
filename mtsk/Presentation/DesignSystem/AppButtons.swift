import SwiftUI

/// Unified back navigation: one chevron, one size, one 44pt target.
/// Pages must not redefine their own back chevron metrics.
struct AppBackButton: View {
    let title: String?
    var tint: Color = AppPalette.navigationTint
    let action: () -> Void

    init(
        title: String? = nil,
        tint: Color = AppPalette.navigationTint,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.tint = tint
        self.action = action
    }

    private var resolvedAccessibilityLabel: String {
        guard let title, !title.isEmpty, title != "返回", title != String(localized: "返回") else {
            return String(localized: "返回")
        }
        return String(localized: "返回\(title)")
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: AppSpacing.xSmall) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 19, weight: .semibold))
                if let title, !title.isEmpty {
                    Text(title)
                        .appFont(size: 16, weight: .medium)
                        .lineLimit(1)
                }
            }
            .foregroundStyle(tint)
            .appControlTarget()
        }
        .buttonStyle(AppPressableButtonStyle())
        .accessibilityLabel(resolvedAccessibilityLabel)
        .accessibilityAddTraits(.isButton)
    }
}

/// Unified selection indicator used across lists, shelves, and source pickers.
struct AppSelectionCheckmark: View {
    enum Style {
        /// Shows an outlined circle when unselected and a filled circle with checkmark when selected.
        case circle
        /// Shows a checkmark only when selected (for single-choice list rows).
        case checkmarkOnly
    }

    let isSelected: Bool
    var style: Style = .circle
    var selectedColor: Color = AppPalette.selectionAccent
    var size: CGFloat = 20

    var body: some View {
        switch style {
        case .circle:
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(isSelected ? selectedColor : Color.secondary.opacity(0.45))
                .accessibilityHidden(true)
        case .checkmarkOnly:
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: max(14, size - 4), weight: .semibold))
                    .foregroundStyle(selectedColor)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// Primary filled action (e.g. retry, confirm).
/// 外观按当前主题的 `button` 组件族选择，实现在 AppButtonAppearances.swift / DengxiaButtonAppearance.swift。
struct AppPrimaryButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        switch AppButtonAppearanceKind.active {
        case .classic: ClassicButtonAppearance().primary(configuration, reduceMotion: reduceMotion)
        case .ink: InkButtonAppearance().primary(configuration, reduceMotion: reduceMotion)
        case .dengxia: DengxiaButtonAppearance().primary(configuration, reduceMotion: reduceMotion)
        }
    }
}

/// Secondary action on a neutral rounded rectangle.
struct AppSecondaryButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        switch AppButtonAppearanceKind.active {
        case .classic: ClassicButtonAppearance().secondary(configuration, reduceMotion: reduceMotion)
        case .ink: InkButtonAppearance().secondary(configuration, reduceMotion: reduceMotion)
        case .dengxia: DengxiaButtonAppearance().secondary(configuration, reduceMotion: reduceMotion)
        }
    }
}
