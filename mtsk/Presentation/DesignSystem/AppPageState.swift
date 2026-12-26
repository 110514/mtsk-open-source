import SwiftUI

/// One component for the three page-level states (loading / empty / first
/// failure with retry), so every surface reports the same way instead of
/// inventing red text, bare spinners, or dead ends per screen.
struct AppPageStateView: View {
    enum Kind {
        case loading
        case empty
        case error
    }

    enum SurfaceStyle {
        case plain
        case card
    }

    let kind: Kind
    var systemImage: String? = nil
    let title: String?
    let message: String?
    let actionTitle: String?
    let action: (() -> Void)?
    var secondaryActionTitle: String? = nil
    var secondaryAction: (() -> Void)? = nil
    var surfaceStyle: SurfaceStyle = .plain
    var actionAccessibilityIdentifier: String = "page.state.action"
    var secondaryActionAccessibilityIdentifier: String = "page.state.secondaryAction"

    init(
        kind: Kind,
        title: String? = nil,
        message: String? = nil,
        systemImage: String? = nil,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil,
        secondaryActionTitle: String? = nil,
        secondaryAction: (() -> Void)? = nil,
        surfaceStyle: SurfaceStyle = .plain,
        actionAccessibilityIdentifier: String = "page.state.action",
        secondaryActionAccessibilityIdentifier: String = "page.state.secondaryAction"
    ) {
        self.kind = kind
        self.systemImage = systemImage
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
        self.secondaryActionTitle = secondaryActionTitle
        self.secondaryAction = secondaryAction
        self.surfaceStyle = surfaceStyle
        self.actionAccessibilityIdentifier = actionAccessibilityIdentifier
        self.secondaryActionAccessibilityIdentifier = secondaryActionAccessibilityIdentifier
    }

    private var resolvedSymbolName: String {
        if let systemImage, !systemImage.isEmpty {
            return systemImage
        }
        switch kind {
        case .loading:
            return ""
        case .empty:
            return "tray"
        case .error:
            return "exclamationmark.triangle"
        }
    }

    @ViewBuilder
    private var indicator: some View {
        if kind == .loading {
            ProgressView()
        } else if AppSkinLayout.active.pageState.isInk {
            inkStateIcon(tint: kind == .error ? InkPaper.accent : InkPaper.inkSecondary)
        } else {
            Image(systemName: resolvedSymbolName)
                .font(.system(size: 30))
                .foregroundStyle(kind == .error ? AppPalette.warning : Color.secondary)
                .accessibilityHidden(true)
        }
    }

    var body: some View {
        VStack(spacing: AppSpacing.small) {
            indicator
            if let title {
                Text(title)
                    .appFont(size: kind == .loading ? 14 : 16, weight: kind == .loading ? .medium : .semibold)
                    .foregroundStyle(kind == .loading ? InkPaper.secondaryStyle : InkPaper.primaryStyle)
                    .accessibilityAddTraits(.isHeader)
            }
            if let message {
                Text(message)
                    .appFont(size: kind == .loading ? 13 : 14)
                    .foregroundStyle(InkPaper.secondaryStyle)
                    .frame(maxWidth: 480)
            }
            if (actionTitle != nil && action != nil) || (secondaryActionTitle != nil && secondaryAction != nil) {
                AppAdaptivePair(.actions) {
                    if let actionTitle, let action {
                        Button(actionTitle, action: action)
                            .buttonStyle(AppPrimaryButtonStyle())
                            .accessibilityIdentifier(actionAccessibilityIdentifier)
                    }
                } second: {
                    if let secondaryActionTitle, let secondaryAction {
                        Button(secondaryActionTitle, action: secondaryAction)
                            .buttonStyle(AppSecondaryButtonStyle())
                            .accessibilityIdentifier(secondaryActionAccessibilityIdentifier)
                    }
                }
                .padding(.top, AppSpacing.small)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, AppSpacing.standard)
        .padding(.vertical, surfaceStyle == .card ? AppSpacing.large : AppSpacing.extraLarge)
        .background {
            if surfaceStyle == .card {
                if AppSkinLayout.active.pageState.isInk {
                    RoundedRectangle(cornerRadius: AppRadius.large, style: .continuous)
                        .fill(InkPaper.surface)
                        .overlay(RoundedRectangle(cornerRadius: AppRadius.large, style: .continuous)
                            .strokeBorder(InkPaper.hairline, lineWidth: 0.6))
                } else {
                    RoundedRectangle(cornerRadius: AppRadius.large, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                }
            }
        }
        .modifier(InkRiseIn())
        .accessibilityElement(children: .contain)
    }

    /// 新版：图标放进一枚同色浅底圆片里，空状态用墨灰、出错用朱砂（不再是系统橙）。
    private func inkStateIcon(tint: Color) -> some View {
        Image(systemName: resolvedSymbolName)
            .font(.system(size: 23, weight: .regular))
            .foregroundStyle(tint)
            .frame(width: 54, height: 54)
            .background(Circle().fill(tint.opacity(0.11)))
            .padding(.bottom, 2)
            .accessibilityHidden(true)
    }
}

/// 新版：首次出现时轻轻上浮淡入；经典和「减弱动态效果」下原样显示。
private struct InkRiseIn: ViewModifier {
    @State private var isShown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if AppSkinBehavior.active.pageStateRiseIn, !reduceMotion {
            content
                .opacity(isShown ? 1 : 0)
                .offset(y: isShown ? 0 : 10)
                .onAppear {
                    guard !isShown else { return }
                    withAnimation(InkPaper.staggerSpring.delay(0.05)) { isShown = true }
                }
        } else {
            content
        }
    }
}
