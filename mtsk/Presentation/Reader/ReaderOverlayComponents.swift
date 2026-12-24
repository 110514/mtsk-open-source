//
//  ReaderOverlayComponents.swift
//  mtsk
//
//  Created by Codex on 2026/4/17.
//

import SwiftUI

enum ReaderActionProminence {
    case primary
    case secondary
    case plain
}
struct ReaderActionDescriptor: Identifiable {
    let id = UUID()
    let title: String
    let systemImage: String?
    let role: ButtonRole?
    let prominence: ReaderActionProminence
    let accessibilityIdentifier: String?
    let action: () -> Void

    init(
        title: String,
        systemImage: String? = nil,
        role: ButtonRole? = nil,
        prominence: ReaderActionProminence = .secondary,
        accessibilityIdentifier: String? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.role = role
        self.prominence = prominence
        self.accessibilityIdentifier = accessibilityIdentifier
        self.action = action
    }
}

struct ReaderDimmedBackdrop: View {
    let isVisible: Bool
    let opacity: Double
    let onTap: () -> Void

    var body: some View {
        if isVisible {
            Color.black
                .opacity(opacity)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: onTap)
                .transition(.opacity)
        }
    }
}

/// 在线与本地目录跳转等待/失败页共用的纸张实底容器。
struct ReaderCatalogJumpSurface<Content: View>: View {
    let theme: ReaderThemeOption
    let backgroundColor: Color
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            backgroundColor.ignoresSafeArea()
            ReaderThemeTextureView(theme: theme).ignoresSafeArea()
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 在线与本地目录跳转等待态共用的进度提示与操作区容器。
struct ReaderCatalogJumpWaitingView<Actions: View>: View {
    let message: String
    let textColor: Color
    let accessibilityIdentifier: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(spacing: AppSpacing.standard) {
            ProgressView().tint(textColor)
            Text(message)
                .appChromeFont(size: 14, weight: .medium)
                .foregroundStyle(textColor)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            HStack(spacing: 12) { actions() }
        }
        .padding(.horizontal, AppSpacing.large)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

/// 在线与本地目录跳转页共用的胶囊描边操作按钮。
struct ReaderCatalogJumpActionButton: View {
    let title: String
    let textColor: Color
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .appChromeFont(size: 13, weight: .medium)
                .foregroundStyle(textColor)
                .lineLimit(1)
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .overlay(Capsule(style: .continuous).stroke(textColor.opacity(0.3), lineWidth: 1))
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(AppPressableButtonStyle())
        .accessibilityIdentifier(identifier)
    }
}

struct ReaderToolbarPanelHeader: View {
    let title: String
    var backTitle: String?
    var onBack: (() -> Void)?
    var trailingAccessory: AnyView? = nil
    let onClose: () -> Void

    @ViewBuilder
    var body: some View {
        if AppSkinLayout.active.readerChrome.isInk {
            inkBody
        } else {
            classicBody
        }
    }

    /// 新版：顶部一枚把手，标题居中加粗；返回是朱砂文字，关闭是圆形浅底按钮。
    private var inkBody: some View {
        ZStack {
                Text(title)
                    .appChromeFont(size: 16, weight: .semibold)
                    .foregroundStyle(InkReader.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 90)

                HStack(spacing: 0) {
                    if let onBack {
                        Button(action: {
                            AppHaptics.light()
                            onBack()
                        }) {
                            HStack(spacing: 3) {
                                Image(systemName: "chevron.left")
                                    .appChromeFont(size: 13, weight: .bold)
                                Text(backTitle ?? "返回").lineLimit(1)
                            }
                            .appChromeFont(size: 14, weight: .medium)
                            .foregroundStyle(InkReader.accent)
                            .frame(minHeight: 40)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(InkReaderPressStyle())
                        .accessibilityIdentifier("reader.panel.back")
                    }

                    Spacer()

                    if let trailingAccessory {
                        trailingAccessory
                    }

                    Button(action: {
                        AppHaptics.light()
                        onClose()
                    }) {
                        Image(systemName: "xmark")
                            .appChromeFont(size: 12, weight: .bold)
                            .foregroundStyle(InkReader.secondary)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(InkReader.fillStrong))
                            .frame(width: 44, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(InkReaderPressStyle())
                    .accessibilityLabel("关闭")
                    .accessibilityIdentifier("reader.panel.close")
                }
            }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        // 总高与经典一致（面板高度分配按 44pt 预留头部），把手叠在顶部不占高度。
        .frame(height: 44)
        .overlay(alignment: .top) {
            Capsule()
                .fill(ReadingChromeStyle.onChrome(0.22))
                .frame(width: 36, height: 4.5)
                .padding(.top, 5)
        }
    }

    private var classicBody: some View {
        ZStack {
            Text(title)
                .appChromeFont(size: 16, weight: .medium)
                .foregroundStyle(ReadingChromeStyle.onChrome(0.88))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 80)

            HStack(spacing: 0) {
                if let onBack {
                    Button(action: {
                        AppHaptics.light()
                        onBack()
                    }) {
                        HStack(spacing: AppSpacing.xSmall) {
                            Image(systemName: "chevron.left")
                                .appChromeFont(size: 14, weight: .semibold)
                            Text(backTitle ?? "返回").lineLimit(1)
                        }
                        .appChromeFont(size: 14)
                        .foregroundStyle(ReadingChromeStyle.accent)
                        .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("reader.panel.back")
                }

                Spacer()

                if let trailingAccessory {
                    trailingAccessory
                }

                Button(action: {
                    AppHaptics.light()
                    onClose()
                }) {
                    Image(systemName: "xmark")
                        .appChromeFont(size: 15, weight: .medium)
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.68))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("关闭")
                .accessibilityIdentifier("reader.panel.close")
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, AppSpacing.standard)
        .frame(height: 44)
        .background(ReaderSettingsStyle.panelBackground)
        .overlay(alignment: .top) {
            Capsule()
                .fill(ReadingChromeStyle.onChrome(0.22))
                .frame(width: 36, height: 4.5)
                .padding(.top, 5)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(ReadingChromeStyle.hairline).frame(height: 1)
        }
    }
}

struct ReaderBottomPanel<Content: View>: View {
    let title: String
    let subtitle: String?
    let onClose: () -> Void
    @ViewBuilder let content: Content

    init(
        title: String,
        subtitle: String? = nil,
        onClose: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.onClose = onClose
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(Color.white.opacity(0.26))
                .frame(width: 52, height: 5.5)
                .padding(.top, AppSpacing.compact)
                .padding(.bottom, 14)

            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                    Text(title)
                        .appChromeFont(size: 17, weight: .semibold)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .appChromeFont(size: 12.5)
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                    }
                }
                Spacer()
                Button(action: onClose) {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.9))
                            .frame(width: 36, height: 36)
                        Image(systemName: "xmark")
                            .appChromeFont(size: 13, weight: .bold)
                            .foregroundStyle(Color.black.opacity(0.8))
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("关闭")
            }
            .padding(.horizontal, 18)
            .padding(.bottom, AppSpacing.compact)

            content
                .padding(.horizontal, 18)
                .padding(.bottom, AppSpacing.large)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .fill(Color.black.opacity(0.965))
                .overlay(
                    RoundedRectangle(cornerRadius: 34, style: .continuous)
                        .stroke(ReadingChromeStyle.hairline, lineWidth: 0.6)
                )
        )
    }
}

struct ReaderMessageCard: View {
    let iconName: String
    let title: String
    let message: String
    let suggestion: String?
    let actions: [ReaderActionDescriptor]
    var compact: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 12 : 14) {
            Label(title, systemImage: iconName)
                .appChromeFont(size: compact ? 16 : 18, weight: .semibold)
                .foregroundStyle(.white)

            Text(message)
                .appChromeFont(size: compact ? 14 : 15)
                .foregroundStyle(.white.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)

            if let suggestion, !suggestion.isEmpty {
                Text(suggestion)
                    .appChromeFont(size: 13)
                    .foregroundStyle(.white.opacity(0.74))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !actions.isEmpty {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    ForEach(actions) { action in
                        Button(role: action.role, action: action.action) {
                            if let systemImage = action.systemImage {
                                Label(action.title, systemImage: systemImage)
                                    .frame(maxWidth: .infinity)
                            } else {
                                Text(action.title)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(readerButtonStyle(for: action.prominence))
                        .optionalAccessibilityIdentifier(action.accessibilityIdentifier)
                    }
                }
            }
        }
        .padding(compact ? 16 : 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.black.opacity(compact ? 0.88 : 0.92))
        )
    }

    private func readerButtonStyle(for prominence: ReaderActionProminence) -> some PrimitiveButtonStyle {
        switch prominence {
        case .primary:
            return AnyPrimitiveButtonStyle(ButtonProminenceStyle(background: XiangseStyle.readerAccent, foreground: .white))
        case .secondary:
            return AnyPrimitiveButtonStyle(ButtonProminenceStyle(background: Color.white.opacity(0.12), foreground: .white))
        case .plain:
            return AnyPrimitiveButtonStyle(ButtonProminenceStyle(background: Color.clear, foreground: .white.opacity(0.82), borderOpacity: 0.2))
        }
    }
}

struct ReaderTutorialCard: View {
    let step: Int
    let totalSteps: Int
    let title: String
    let message: String
    let onPrevious: (() -> Void)?
    let onNext: (() -> Void)?
    let onDismiss: () -> Void
    let onNeverShowAgain: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var cardBackground: Color {
        if AppSkinLayout.active.readerTutorial.isInk {
            return InkPaper.surface
        }
        return Color(uiColor: .secondarySystemBackground)
    }

    private var primaryTextColor: Color {
        if AppSkinLayout.active.readerTutorial.isInk {
            return InkPaper.ink
        }
        return .primary
    }

    private var secondaryTextColor: Color {
        if AppSkinLayout.active.readerTutorial.isInk {
            return InkPaper.inkSecondary
        }
        return .secondary
    }

    private var accentColor: Color {
        if AppSkinLayout.active.readerTutorial.isInk {
            return InkPaper.accent
        }
        return XiangseStyle.readerAccent
    }

    @ViewBuilder
    var body: some View {
        if AppSkinLayout.active.readerTutorial.isInk {
            inkBody
        } else {
            classicBody
        }
    }

    private var classicBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                    Text("阅读提示 \(step + 1)/\(totalSteps)")
                        .appChromeFont(size: 12, weight: .semibold)
                        .foregroundStyle(Color.orange)
                    Text(title)
                        .appChromeFont(size: 18, weight: .semibold)
                        .foregroundStyle(.white)
                }
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .appChromeFont(size: 22)
                        .foregroundStyle(.white.opacity(0.72))
                }
            }

            Text(message)
                .appChromeFont(size: 14)
                .foregroundStyle(.white.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)

            ReaderTapZonePreview()

            HStack(spacing: 10) {
                if let onPrevious {
                    Button("上一步", action: onPrevious)
                        .buttonStyle(.bordered)
                        .tint(.white.opacity(0.5))
                }

                Button(onNext == nil ? "完成" : "下一步") {
                    if let onNext {
                        onNext()
                    } else {
                        onDismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)

                Spacer()

                Button("不再提示", action: onNeverShowAgain)
                    .appChromeFont(size: 13, weight: .medium)
                    .foregroundStyle(.white.opacity(0.68))
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color.black.opacity(0.94))
        )
    }

    private var inkBody: some View {
        VStack(spacing: 16) {
            // 顶部进度指示与关闭按钮
            HStack(alignment: .center) {
                // 三段式胶囊进度条
                HStack(spacing: 5) {
                    ForEach(0..<totalSteps, id: \.self) { idx in
                        Capsule(style: .continuous)
                            .fill(progressColor(for: idx))
                            .frame(height: 3.5)
                    }
                }
                .frame(maxWidth: 96)

                Spacer()

                Text("\(step + 1) / \(totalSteps)")
                    .appChromeFont(size: 11, weight: .semibold, design: .monospaced)
                    .foregroundStyle(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.inkTertiary : .secondary)

                Button(action: {
                    AppHaptics.selection()
                    onDismiss()
                }) {
                    Image(systemName: "xmark")
                        .appChromeFont(size: 11, weight: .bold)
                        .foregroundStyle(secondaryTextColor)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.fill : Color.primary.opacity(0.06)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭说明")
            }

            // 标题与正文描述
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .appChromeFont(size: 17, weight: .bold)
                    .foregroundStyle(primaryTextColor)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(message)
                    .appChromeFont(size: 13)
                    .foregroundStyle(secondaryTextColor)
                    .lineSpacing(3.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 当前步骤专属图解说明
            ReaderTutorialIllustration(step: step)

            // 主动作按钮（全宽胶囊）
            Button {
                AppHaptics.selection()
                if let onNext {
                    onNext()
                } else {
                    onDismiss()
                }
            } label: {
                HStack(spacing: 6) {
                    Text(onNext == nil ? "我知道了，开启阅读" : "下一步")
                        .appChromeFont(size: 14, weight: .semibold)
                    Image(systemName: onNext == nil ? "checkmark" : "arrow.right")
                        .appChromeFont(size: 12, weight: .bold)
                }
                .foregroundStyle(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.surface : .white)
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background(
                    Capsule(style: .continuous)
                        .fill(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.ink : accentColor)
                )
            }
            .buttonStyle(.plain)

            // 次级操作栏（上一步 / 不再提示）
            HStack {
                if let onPrevious {
                    Button {
                        AppHaptics.selection()
                        onPrevious()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.left")
                                .appChromeFont(size: 10, weight: .semibold)
                            Text("上一步")
                                .appChromeFont(size: 12.5, weight: .medium)
                        }
                        .foregroundStyle(secondaryTextColor)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Button {
                    AppHaptics.selection()
                    onNeverShowAgain()
                } label: {
                    Text("不再提示")
                        .appChromeFont(size: 12.5, weight: .regular)
                        .foregroundStyle(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.inkTertiary : Color.secondary.opacity(0.8))
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(20)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(cardBackground)
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 24, x: 0, y: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.hairline : Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    private func progressColor(for idx: Int) -> Color {
        if idx == step {
            return accentColor
        } else if idx < step {
            return accentColor.opacity(0.45)
        } else {
            return AppSkinLayout.active.readerTutorial.isInk ? InkPaper.fill : Color.primary.opacity(0.12)
        }
    }
}

/// 步骤专属的图解卡片
private struct ReaderTutorialIllustration: View {
    let step: Int

    var body: some View {
        Group {
            switch step {
            case 0:
                step0TapZonesIllustration
            case 1:
                step1ToolbarIllustration
            case 2:
                step2ResilienceIllustration
            default:
                step0TapZonesIllustration
            }
        }
        .frame(height: 74)
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.fill : Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.hairline : Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    // 步骤 0：翻页与工具栏手势区域
    private var step0TapZonesIllustration: some View {
        HStack(spacing: 6) {
            // 左侧 1/3：上一页
            VStack(spacing: 3) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold))
                Text("上一页")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.inkSecondary : .secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.surface.opacity(0.65) : Color.primary.opacity(0.03))
            )

            // 中间 1/3：轻触呼出工具栏
            VStack(spacing: 3) {
                HStack(spacing: 3) {
                    Image(systemName: "hand.tap.fill")
                        .font(.system(size: 12, weight: .semibold))
                    Text("轻触中间")
                        .font(.system(size: 11.5, weight: .bold))
                }
                Text("呼出工具栏")
                    .font(.system(size: 9.5, weight: .medium))
            }
            .foregroundStyle(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.accent : XiangseStyle.readerAccent)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.accentSoft : XiangseStyle.readerAccent.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.accent.opacity(0.3) : XiangseStyle.readerAccent.opacity(0.25), lineWidth: 0.8)
            )

            // 右侧 1/3：下一页
            VStack(spacing: 3) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                Text("下一页")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.inkSecondary : .secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.surface.opacity(0.65) : Color.primary.opacity(0.03))
            )
        }
    }

    // 步骤 1：底部工具栏直达
    private var step1ToolbarIllustration: some View {
        HStack(spacing: 0) {
            toolbarMiniItem(title: "目录", icon: "list.bullet")
            toolbarMiniItem(title: "缓存", icon: "arrow.down.circle")
            toolbarMiniItem(title: "排版", icon: "textformat.size", isHighlighted: true)
            toolbarMiniItem(title: "换源", icon: "arrow.triangle.2.circlepath")
            toolbarMiniItem(title: "更多", icon: "ellipsis")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.surface : Color(uiColor: .systemBackground))
                .shadow(color: .black.opacity(0.04), radius: 3, y: 1)
        )
    }

    private func toolbarMiniItem(title: String, icon: String, isHighlighted: Bool = false) -> some View {
        VStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: isHighlighted ? .semibold : .regular))
            Text(title)
                .font(.system(size: 9.5, weight: isHighlighted ? .semibold : .regular))
        }
        .foregroundStyle(isHighlighted ? (AppSkinLayout.active.readerTutorial.isInk ? InkPaper.accent : XiangseStyle.readerAccent) : (AppSkinLayout.active.readerTutorial.isInk ? InkPaper.ink : .primary))
        .frame(maxWidth: .infinity)
    }

    // 步骤 2：容错与智能续读
    private var step2ResilienceIllustration: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.accentSoft : XiangseStyle.readerAccent.opacity(0.12))
                    .frame(width: 40, height: 40)
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.accent : XiangseStyle.readerAccent)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text("智能阅读容灾")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.ink : .primary)
                    Text("正文不白屏")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.accent : XiangseStyle.readerAccent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule()
                                .fill(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.accentSoft : XiangseStyle.readerAccent.opacity(0.12))
                        )
                }

                HStack(spacing: 6) {
                    resilienceBadge("保留当前正文")
                    resilienceBadge("一键换源重试")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8)
    }

    private func resilienceBadge(_ text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "checkmark")
                .font(.system(size: 8, weight: .bold))
            Text(text)
                .font(.system(size: 9.5, weight: .medium))
        }
        .foregroundStyle(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.inkSecondary : .secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.surface : Color.primary.opacity(0.04))
        )
    }
}

struct ReaderTutorialNudge: View {
    let onOpen: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: AppSpacing.compact) {
            VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                Text("轻触中间显示工具栏")
                    .appChromeFont(size: 14, weight: .semibold)
                    .foregroundStyle(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.ink : .white)
                Text("左右区域翻页；点击屏幕中央可呼出阅读菜单。")
                    .appChromeFont(size: 12)
                    .foregroundStyle(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.inkSecondary : .white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button("查看") {
                onOpen()
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.accent : Color.orange))
            .foregroundStyle(.white)
            .appChromeFont(size: 13, weight: .semibold)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .appChromeFont(size: 12, weight: .bold)
                    .foregroundStyle(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.inkSecondary : .white.opacity(0.76))
                    .padding(AppSpacing.small)
                    .background(Circle().fill(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.fill : ReadingChromeStyle.subtleFill))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("关闭提示")
        }
        .padding(.horizontal, AppSpacing.standard)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.surface : Color.black.opacity(0.9))
                .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(AppSkinLayout.active.readerTutorial.isInk ? InkPaper.hairline : Color.clear, lineWidth: 0.5)
        )
    }
}

private struct ButtonProminenceStyle: PrimitiveButtonStyle {
    let background: Color
    let foreground: Color
    var borderOpacity: Double = 0

    func makeBody(configuration: Configuration) -> some View {
        Button(action: configuration.trigger) {
            configuration.label
                .appChromeFont(size: 14, weight: .semibold)
                .foregroundStyle(foreground)
                .lineLimit(1)
                .padding(.horizontal, AppSpacing.compact)
                .padding(.vertical, 11)
                .background(
                    RoundedRectangle(cornerRadius: AppRadius.button, style: .continuous)
                        .fill(background)
                )
                .overlay {
                    if borderOpacity > 0 {
                        RoundedRectangle(cornerRadius: AppRadius.button, style: .continuous)
                            .stroke(Color.white.opacity(borderOpacity), lineWidth: 1)
                    }
                }
        }
        .buttonStyle(.plain)
    }
}

private struct AnyPrimitiveButtonStyle: PrimitiveButtonStyle {
    private let _makeBody: (Configuration) -> AnyView

    init<S: PrimitiveButtonStyle>(_ style: S) {
        _makeBody = { configuration in
            AnyView(style.makeBody(configuration: configuration))
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        _makeBody(configuration)
    }
}

/// 1:1 香色闺阁 ReadErrorView (反汇编自 ReadErrorView: 0x10006c70c)
/// 居中布局：标题(_titleLb, 最多2行, adjustsFontSizeToFitWidth=true, 居中对齐, center y = height/2 - 120)
/// 紧随3个垂直操作按键：
/// 1. 重试 (tag 101, retry action, center y = height/2 - 60)
/// 2. 换源 (tag 102, switch source action, center y = height/2)
/// 3. 返回 (tag 103, close/back action, center y = height/2 + 60)
/// 每个按键：宽 200pt, 高 40pt, 圆角 5pt (sd_roundedCornerImageWithRadius: 5.0), 间距 20pt
/// 按键底色为香色经典按键橙色 RGB(252, 148, 38)
struct XiangseReadErrorView: View {
    let title: String
    let onRetry: () -> Void
    let onSwitchSource: () -> Void
    let onBack: () -> Void
    var additionalActions: [ReaderActionDescriptor] = []

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                Spacer()

                // _titleLb: 2行居中自适应缩放标签
                Text(title)
                    .appChromeFont(size: 16, weight: .regular)
                    .foregroundStyle(Color.primary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: min(280, proxy.size.width - 48))
                    .padding(.horizontal, AppSpacing.extraLarge)
                    .padding(.bottom, AppSpacing.extraLarge)

                // 3个垂直操作按键 (宽200, 高40, 圆角5, 间距20)
                VStack(spacing: AppSpacing.large) {
                    Button(action: onRetry) {
                        Text("重试")
                            .appChromeFont(size: 15, weight: .medium)
                            .foregroundStyle(.white)
                            .frame(width: 200, height: 40)
                            .background(
                                RoundedRectangle(cornerRadius: AppRadius.button, style: .continuous)
                                    .fill(XiangseStyle.buttonOrange)
                            )
                    }
                    .buttonStyle(AppPressableButtonStyle())
                    .accessibilityIdentifier("reader.error.retry")

                    Button(action: onSwitchSource) {
                        Text("换源")
                            .appChromeFont(size: 15, weight: .medium)
                            .foregroundStyle(.white)
                            .frame(width: 200, height: 40)
                            .background(
                                RoundedRectangle(cornerRadius: AppRadius.button, style: .continuous)
                                    .fill(XiangseStyle.buttonOrange)
                            )
                    }
                    .buttonStyle(AppPressableButtonStyle())
                    .accessibilityIdentifier("reader.error.switch_source")

                    Button(action: onBack) {
                        Text("返回")
                            .appChromeFont(size: 15, weight: .medium)
                            .foregroundStyle(.white)
                            .frame(width: 200, height: 40)
                            .background(
                                RoundedRectangle(cornerRadius: AppRadius.button, style: .continuous)
                                    .fill(XiangseStyle.buttonOrange)
                            )
                    }
                    .buttonStyle(AppPressableButtonStyle())
                    .accessibilityIdentifier("reader.error.back")

                    ForEach(additionalActions) { action in
                        Button(action: action.action) {
                            Text(action.title)
                                .appChromeFont(size: 15, weight: .medium)
                                .foregroundStyle(Color.primary)
                                .frame(width: 200, height: 40)
                                .background(
                                    RoundedRectangle(cornerRadius: AppRadius.button, style: .continuous)
                                        .fill(Color(.secondarySystemBackground))
                                )
                        }
                        .buttonStyle(AppPressableButtonStyle())
                    }
                }

                Spacer()
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                Color(uiColor: .systemBackground).ignoresSafeArea()
            )
        }
        .transition(.opacity)
    }
}

/// 阅读器底部内嵌「换源」面板内容（小说阅读器与漫画阅读器统一复用）。
struct ReaderSourceSwitchPanelContent: View {
    let currentSourceID: String
    let bookTitle: String
    let availableSources: [AlternativeSource]
    var unmatchedSources: [UnmatchedSwitchSource] = []
    var retryingSourceID: String? = nil
    let isLoadingSources: Bool
    let isSwitchingSource: Bool
    let switchingSourceID: String?
    let searchProgress: CandidateSearchProgress?
    let errorMessage: String?
    @Binding var relaxAuthorMatch: Bool
    let onStopSearch: () -> Void
    let onCancelSwitch: () -> Void
    let onReload: () -> Void
    let onSelectSource: (AlternativeSource) -> Void
    let onRateSource: (AlternativeSource, Int) -> Void
    let onDisableSource: (AlternativeSource) -> Void
    var onLoginSource: ((_ sourceID: String, _ preferredURL: String?) -> Void)? = nil
    var onOpenOriginWebPage: ((_ sourceID: String, _ preferredURL: String?) -> Void)? = nil
    var onDisableUnmatchedSource: ((UnmatchedSwitchSource) -> Void)? = nil
    var onRetryUnmatchedSource: ((UnmatchedSwitchSource) -> Void)? = nil

    @State private var expandsUnmatchedSources = false

    private var sourceSearchProgressText: String {
        if let date = searchProgress?.snapshotDate {
            let time = date.formatted(date: .abbreviated, time: .shortened)
            return isLoadingSources ? String(localized: "上次搜索 \(time) · 正在刷新") : String(localized: "上次搜索 \(time)")
        }
        let found = availableSources.count
        guard let progress = searchProgress, progress.completedSources > 0 else {
            return "正在搜索书源…"
        }
        return "已搜索 \(progress.completedSources) 个书源，找到 \(found) 个匹配"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                    Text(currentSourceID)
                        .appChromeFont(size: 15, weight: .semibold)
                        .foregroundStyle(ReadingChromeStyle.onChrome(1))
                    Text(bookTitle)
                        .appChromeFont(size: 12)
                        .foregroundStyle(ReadingChromeStyle.iconTint)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
                .contextMenu {
                    if let onLoginSource {
                        Button {
                            onLoginSource(currentSourceID, nil)
                        } label: {
                            Label("登录书源", systemImage: "person.crop.circle")
                        }
                    }
                    if let onOpenOriginWebPage {
                        Button {
                            onOpenOriginWebPage(currentSourceID, nil)
                        } label: {
                            Label("打开原网页（过验证）", systemImage: "safari")
                        }
                    }
                }
                Spacer()
                if isLoadingSources {
                    Button("停止", action: onStopSearch)
                        .buttonStyle(.bordered)
                        .tint(ReadingChromeStyle.accent)
                        .accessibilityIdentifier("reader.sourceSwitch.stop")
                } else if switchingSourceID != nil {
                    Button("取消换源", action: onCancelSwitch)
                        .buttonStyle(.bordered)
                        .tint(ReadingChromeStyle.accent)
                        .accessibilityIdentifier("reader.sourceSwitch.cancel")
                } else {
                    Button("重新搜索", action: onReload)
                        .buttonStyle(.bordered)
                        .tint(ReadingChromeStyle.accent)
                        .disabled(isSwitchingSource)
                }
            }

            Toggle(isOn: $relaxAuthorMatch) {
                Text("放宽匹配（不校验作者）")
                    .appChromeFont(size: 12)
                    .foregroundStyle(ReadingChromeStyle.iconTint)
            }
            .tint(ReadingChromeStyle.accent)
            .disabled(isLoadingSources || isSwitchingSource)
            .accessibilityIdentifier("reader.sourceSwitch.relaxAuthor")

            if isLoadingSources || searchProgress?.snapshotDate != nil {
                HStack(spacing: AppSpacing.small) {
                    if isLoadingSources {
                        ProgressView()
                            .controlSize(.small)
                            .tint(ReadingChromeStyle.accent)
                    }
                    Text(sourceSearchProgressText)
                        .appChromeFont(size: 12)
                        .foregroundStyle(ReadingChromeStyle.iconTint)
                    Spacer()
                }
                .padding(.vertical, availableSources.isEmpty ? 24 : 4)
            }

            if availableSources.isEmpty {
                if !isLoadingSources {
                    VStack(alignment: .leading, spacing: AppSpacing.small) {
                        if let message = errorMessage, !message.isEmpty {
                            Text("搜索书源失败")
                                .appChromeFont(size: 14, weight: .medium)
                                .foregroundStyle(ReadingChromeStyle.onChrome(1))
                            Text(message)
                                .appChromeFont(size: 12)
                                .foregroundStyle(ReadingChromeStyle.onChrome(0.6))
                        } else {
                            Text("暂未找到匹配的可切换书源。")
                                .appChromeFont(size: 14, weight: .medium)
                                .foregroundStyle(ReadingChromeStyle.onChrome(1))
                            Text("只会列出书名一致、作者相符的书源。可以稍后重新搜索，当前正文会继续保留。")
                                .appChromeFont(size: 12)
                                .foregroundStyle(ReadingChromeStyle.onChrome(0.6))
                        }
                    }
                    .padding(.vertical, AppSpacing.standard)
                }
            } else {
                LazyVStack(spacing: AppSpacing.small) {
                    ForEach(availableSources) { source in
                        let isSwitchingThisSource = switchingSourceID == source.id

                        Button {
                            onSelectSource(source)
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                                    HStack(spacing: 6) {
                                        Text(source.sourceName)
                                            .appChromeFont(size: 15, weight: .semibold)
                                            .foregroundStyle(ReadingChromeStyle.onChrome(1))
                                        if source.bookScore != 0 {
                                            Image(systemName: source.bookScore > 0 ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
                                                .appChromeFont(size: 11)
                                                .foregroundStyle(source.bookScore > 0 ? XiangseStyle.accent : ReadingChromeStyle.onChrome(0.45))
                                        }
                                    }
                                    HStack(spacing: 5) {
                                        if let author = source.author {
                                            Text(author)
                                            Text("·")
                                        }
                                        Text(source.sourceTypeLabel)
                                        Text("·")
                                        Text(source.matchLevelLabel)
                                    }
                                    .appChromeFont(size: 11)
                                    .foregroundStyle(ReadingChromeStyle.onChrome(0.45))
                                    .lineLimit(1)
                                    if let latest = source.lastChapterTitle {
                                        Text("最新：\(latest)")
                                            .appChromeFont(size: 11)
                                            .foregroundStyle(ReadingChromeStyle.onChrome(0.55))
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                if isSwitchingThisSource {
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(ReadingChromeStyle.accent)
                                } else {
                                    VStack(alignment: .trailing, spacing: 2) {
                                        Text("权重 \(source.weight)")
                                            .appChromeFont(size: 11, weight: .semibold)
                                        if let ms = source.respondTimeMs {
                                            Text(ms >= 1000 ? String(format: "%.1f 秒", Double(ms) / 1000) : "\(ms) 毫秒")
                                                .appChromeFont(size: 10)
                                        }
                                    }
                                    .foregroundStyle(ReadingChromeStyle.onChrome(0.55))
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, AppSpacing.compact)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .background(
                                RoundedRectangle(cornerRadius: AppRadius.large, style: .continuous)
                                    .fill(ReadingChromeStyle.onChrome(isSwitchingThisSource ? 0.14 : 0.06))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: AppRadius.large, style: .continuous)
                                    .stroke(isSwitchingThisSource ? XiangseStyle.readerAccent.opacity(0.82) : ReadingChromeStyle.subtleFill, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .contentShape(Rectangle())
                        .disabled(isSwitchingSource || (switchingSourceID != nil && !isSwitchingThisSource))
                        .contextMenu {
                            if let onLoginSource {
                                Button {
                                    onLoginSource(source.sourceID, source.detailUrl)
                                } label: {
                                    Label("登录书源", systemImage: "person.crop.circle")
                                }
                            }
                            if let onOpenOriginWebPage {
                                Button {
                                    onOpenOriginWebPage(source.sourceID, source.detailUrl)
                                } label: {
                                    Label("打开原网页（过验证）", systemImage: "safari")
                                }
                            }
                            Button {
                                onRateSource(source, source.bookScore > 0 ? 0 : 1)
                            } label: {
                                Label(source.bookScore > 0 ? "取消好评" : "标为好源", systemImage: "hand.thumbsup")
                            }
                            Button {
                                onRateSource(source, source.bookScore < 0 ? 0 : -1)
                            } label: {
                                Label(source.bookScore < 0 ? "取消差评" : "标为差源", systemImage: "hand.thumbsdown")
                            }
                            Button(role: .destructive) {
                                onDisableSource(source)
                            } label: {
                                Label("禁用此书源", systemImage: "nosign")
                            }
                        }
                        .accessibilityIdentifier("sourceswitch.candidate.\(source.sourceID)")
                        .accessibilityLabel("\(source.sourceName)，权重 \(source.weight)")
                        .accessibilityHint("双击切换到此书源")
                    }
                }
            }

            if !unmatchedSources.isEmpty {
                let showsUnmatched = availableSources.isEmpty || expandsUnmatchedSources
                VStack(alignment: .leading, spacing: AppSpacing.small) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            expandsUnmatchedSources.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text("未命中 / 需验证书源（\(unmatchedSources.count)）")
                                .appChromeFont(size: 12, weight: .semibold)
                                .foregroundStyle(ReadingChromeStyle.onChrome(0.75))
                            Spacer()
                            if !availableSources.isEmpty {
                                Image(systemName: showsUnmatched ? "chevron.up" : "chevron.down")
                                    .appChromeFont(size: 11, weight: .semibold)
                                    .foregroundStyle(ReadingChromeStyle.onChrome(0.5))
                            }
                        }
                        .padding(.top, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(availableSources.isEmpty)

                    if showsUnmatched {
                        Text("长按书源可「登录」或「打开原网页（过 CF 盾）」，关闭后自动重新搜索。")
                            .appChromeFont(size: 11)
                            .foregroundStyle(ReadingChromeStyle.onChrome(0.5))

                        LazyVStack(spacing: AppSpacing.small) {
                            ForEach(unmatchedSources) { item in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.sourceName)
                                            .appChromeFont(size: 14, weight: .medium)
                                            .foregroundStyle(ReadingChromeStyle.onChrome(0.9))
                                            .lineLimit(1)
                                        Text(item.message ?? (item.failed ? "搜索失败 · 长按可过验证或登录" : "未搜到结果 · 长按可打开原网页"))
                                            .appChromeFont(size: 11)
                                            .foregroundStyle(item.failed ? ReadingChromeStyle.accent.opacity(0.9) : ReadingChromeStyle.onChrome(0.48))
                                            .lineLimit(2)
                                    }
                                    Spacer(minLength: 8)
                                    if retryingSourceID == item.sourceID {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Image(systemName: item.failed ? "exclamationmark.shield" : "safari")
                                            .appChromeFont(size: 13)
                                            .foregroundStyle(item.failed ? ReadingChromeStyle.accent : ReadingChromeStyle.onChrome(0.45))
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: AppRadius.large, style: .continuous)
                                        .fill(ReadingChromeStyle.onChrome(0.04))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: AppRadius.large, style: .continuous)
                                        .stroke(ReadingChromeStyle.subtleFill, lineWidth: 1)
                                )
                                .contentShape(Rectangle())
                                .contextMenu {
                                    if let onRetryUnmatchedSource {
                                        Button {
                                            onRetryUnmatchedSource(item)
                                        } label: {
                                            Label(
                                                isLoadingSources ? "单独重新搜索（全量搜索中）" : "单独重新搜索",
                                                systemImage: "arrow.clockwise"
                                            )
                                        }
                                        .disabled(isLoadingSources)
                                    }
                                    if let onLoginSource {
                                        Button {
                                            onLoginSource(item.sourceID, nil)
                                        } label: {
                                            Label("登录书源", systemImage: "person.crop.circle")
                                        }
                                    }
                                    if let onOpenOriginWebPage, item.canOpenOriginWebPage != false {
                                        Button {
                                            onOpenOriginWebPage(item.sourceID, nil)
                                        } label: {
                                            Label("打开原网页（过验证）", systemImage: "safari")
                                        }
                                    }
                                    if let onDisableUnmatchedSource {
                                        Button(role: .destructive) {
                                            onDisableUnmatchedSource(item)
                                        } label: {
                                            Label("禁用此书源", systemImage: "nosign")
                                        }
                                    }
                                }
                                .accessibilityIdentifier("sourceswitch.unmatched.\(item.sourceID)")
                            }
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sourceswitch.page")
    }
}

private struct ReaderTapZonePreview: View {
    @AppStorage(ReaderTapZoneConfiguration.key) private var stored = ReaderTapZoneConfiguration.standard
    var body: some View {
        let configuration = ReaderTapZoneConfiguration(rawValue: stored)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 3), spacing: 3) {
            ForEach(0..<9) { index in
                zone(configuration.actions[index].title,
                     color: configuration.actions[index] == .menu ? XiangseStyle.readerAccent.opacity(0.35) : Color.white.opacity(0.18))
                    .frame(height: 24)
            }
        }
    }

    private func zone(_ title: String, color: Color) -> some View {
        RoundedRectangle(cornerRadius: AppRadius.large, style: .continuous)
            .fill(color)
            .overlay {
                Text(title)
                    .appChromeFont(size: 12, weight: .medium)
                    .foregroundStyle(.white.opacity(0.88))
            }
    }
}

struct ReaderActionChoiceOption: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let systemImage: String?
    let role: ButtonRole?
    let isSelected: Bool
    let isDisabled: Bool
    let accessibilityIdentifier: String?
    let action: () -> Void

    init(
        id: String,
        title: String,
        subtitle: String? = nil,
        systemImage: String? = nil,
        role: ButtonRole? = nil,
        isSelected: Bool = false,
        isDisabled: Bool = false,
        accessibilityIdentifier: String? = nil,
        action: @escaping () -> Void
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.role = role
        self.isSelected = isSelected
        self.isDisabled = isDisabled
        self.accessibilityIdentifier = accessibilityIdentifier
        self.action = action
    }
}

/// 替代原生 `.confirmationDialog` 的阅读器动作选择表：
/// 规避 UIKit `UIAlertController` 在阅读器夜间模式（系统浅色）下回退为白天样式的问题，
/// 并统一使用纸墨背景与选中态标记。
struct ReaderActionChoiceSheet: View {
    let title: String
    var message: String? = nil
    let options: [ReaderActionChoiceOption]
    let onCancel: () -> Void

    var body: some View {
        if #available(iOS 16.0, *) {
            sheetContent
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        } else {
            sheetContent
        }
    }

    /// 强调色与破坏色取当前主题色板（经典香色红 / 纸墨·夜阑朱砂 / 灯下陶土 / 自定义主题覆盖）。
    private var accent: Color { ReaderSettingsStyle.accent }
    private var danger: Color { InkPaper.danger }

    private var sheetContent: some View {
        CompatibleNavigationRoot {
            List {
                if let message, !message.isEmpty {
                    Section {
                        Text(message)
                            .appFont(size: 14)
                            .foregroundStyle(Color.skin(.secondaryText))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .inkListRowSurface()
                }
                Section {
                    ForEach(options) { option in
                        Button(role: option.role) {
                            option.action()
                        } label: {
                            HStack(spacing: 12) {
                                if let systemImage = option.systemImage {
                                    Image(systemName: systemImage)
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(option.role == .destructive ? danger : accent)
                                        .frame(width: 22)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.title)
                                        .appFont(size: 16, weight: option.isSelected ? .semibold : .regular)
                                        .foregroundStyle(option.role == .destructive ? danger : Color.skin(.primaryText))
                                    if let subtitle = option.subtitle, !subtitle.isEmpty {
                                        Text(subtitle)
                                            .appFont(size: 12.5)
                                            .foregroundStyle(Color.skin(.secondaryText))
                                    }
                                }
                                Spacer(minLength: 8)
                                if option.isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .disabled(option.isDisabled)
                        .accessibilityIdentifier(option.accessibilityIdentifier ?? "reader.actionChoice.\(option.id)")
                    }
                }
                .inkListRowSurface()
            }
            .inkScrollBackground()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
            }
        }
        .tint(accent)
    }
}
