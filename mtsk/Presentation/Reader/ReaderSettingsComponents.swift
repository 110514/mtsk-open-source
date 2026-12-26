// Shared by online and local publication readers.
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 排版设置各分区内标题列的实测最大宽度，用于让数值框与步进器跨行对齐。
private struct ReaderTypographyLabelWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 52
}

extension EnvironmentValues {
    var readerTypographyLabelWidth: CGFloat {
        get { self[ReaderTypographyLabelWidthKey.self] }
        set { self[ReaderTypographyLabelWidthKey.self] = newValue }
    }
}

/// 阅读设置内系统 Sheet 的统一呈现：支持下拉关闭，并在顶部显示原生拖动柄。
enum ReaderNativeSheetStyle {
    /// 半屏升起，可继续上拉到全屏。
    case half
    /// 大号 Sheet。
    case large
}

extension View {
    @ViewBuilder
    func readerNativeSheetPresentation(_ style: ReaderNativeSheetStyle) -> some View {
        if #available(iOS 16.0, *) {
            switch style {
            case .half:
                presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            case .large:
                presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
        } else {
            self
        }
    }
}

struct ReaderQuickThemeChoice: Identifiable, Equatable {
    let title: String
    let theme: ReaderThemeOption
    var opensThemePanel = false

    /// 夜间模式没有日间默认五张纯色主题，补一组夜间默认候选（夜间、深色、深夜）。
    static let nightDefaultShortcutIndexes = [
        ReaderColorTheme.nightFallbackIndex, 2, ReaderThemeOption.deepNightIndex
    ]

    static func shortcuts(
        current: ReaderThemeOption,
        available: [ReaderThemeOption] = ReaderThemeOption.presets,
        defaults: UserDefaults = .standard
    ) -> [Self] {
        let optionsByIndex = Dictionary(
            available.map { ($0.storageIndex, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let hasDayCandidates = available.contains { option in
            ReaderQuickThemeHistory.defaultShortcutIndexes.contains(option.storageIndex)
        }
        let candidates = hasDayCandidates
            ? ReaderQuickThemeHistory.defaultShortcutIndexes
            : nightDefaultShortcutIndexes.filter { optionsByIndex[$0] != nil }
        let indexes = ReaderQuickThemeHistory.orderedShortcutIndexes(
            from: defaults,
            availableIndexes: Set(optionsByIndex.keys),
            candidates: candidates
        )
        return indexes.compactMap { index in
            optionsByIndex[index].map { Self(title: $0.title, theme: $0) }
        } + [Self(title: "更多", theme: current, opensThemePanel: true)]
    }

    var id: String {
        "\(theme.id)-\(title)"
    }
}

struct ReaderDrawerHeader: View {
    let title: String
    let onBack: () -> Void
    var trailingAccessory: AnyView? = nil

    var body: some View {
        HStack {
            Button(action: onBack) {
                HStack(spacing: AppSpacing.xSmall) {
                    Image(systemName: "chevron.left")
                        .appChromeFont(size: 15, weight: .semibold)
                    Text("设置")
                        .appChromeFont(size: 15)
                }
                .foregroundStyle(ReaderSettingsStyle.accent)
                .frame(minWidth: 52, alignment: .leading)
            }
            .buttonStyle(.plain)

            Spacer()

            Text(title)
                .appChromeFont(size: 16, weight: .medium)
                .foregroundStyle(ReadingChromeStyle.onChrome(0.88))

            Spacer()

            if let trailingAccessory {
                trailingAccessory
                    .frame(minWidth: 60, alignment: .trailing)
            } else {
                Color.clear
                    .frame(width: 60, height: 20)
            }
        }
        .padding(.horizontal, AppSpacing.standard)
        .frame(height: 44)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.black.opacity(0.40))
                .frame(height: 1)
        }
    }
}

/// 设置面板两边共用的理想高度。在线统一外壳与本地阅读器都从这里取值，避免再写两份 368。
enum ReaderSettingsPanelMetrics {
    /// 快捷阅读设置兜底高度；实际由 `ReaderPanelShell(fitsContentHeight: true)` 按各皮肤/主题内容自适应，
    /// 刚好完整露出底部「跟随系统亮度」。
    static let settingsIdealHeight: CGFloat = 440
}

struct ReaderQuickSettingsPanel: View {
    @Binding var fontSize: Double
    @Binding var fontWeight: Double
    /// 新版面板的「边距」「行距」微调；不传时不显示。
    var horizontalPadding: Binding<Double>? = nil
    var lineSpacing: Binding<Double>? = nil
    /// 新版面板第二行：「字距」「段距」微调；不传时不显示。
    var wordSpacing: Binding<Double>? = nil
    var paragraphSpacing: Binding<Double>? = nil
    let brightness: Double
    let followsSystemBrightness: Bool
    let selectedTheme: ReaderThemeOption
    let themeChoices: [ReaderQuickThemeChoice]
    let onThemeSelect: (ReaderQuickThemeChoice) -> Void
    let onOpenPageSettings: () -> Void
    let onOpenLayoutSettings: () -> Void
    let onOpenFontSettings: () -> Void
    let onOpenMoreSettings: () -> Void
    let onBrightnessChange: (Double) -> Void
    let onFollowsSystemBrightnessChange: (Bool) -> Void
    var isBookAppearanceEnabled: Bool = false
    var editingScopeNotice: String? = nil

    @ViewBuilder
    var body: some View {
        if AppSkinLayout.active.readerSettings.isInk {
            inkBody
        } else {
            classicBody
        }
    }

    /// 两行三列紧凑托盘（字号 / 左右边距 / 行距 + 字重 / 字距 / 段距）；点数值原位输入。
    private var inkBody: some View {
        VStack(spacing: 16) {
            if let editingScopeNotice, !editingScopeNotice.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: isBookAppearanceEnabled ? "sparkles" : "slider.horizontal.3")
                        .appChromeFont(size: 11, weight: .medium)
                    Text(editingScopeNotice)
                        .appChromeFont(size: 11.5, weight: .medium)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(isBookAppearanceEnabled ? InkReader.accent : InkReader.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("reader.quickSettings.scopeNotice")
            }

            inkStepperTray

            ReaderSettingsThemeStrip(
                choices: themeChoices,
                selectedTheme: selectedTheme,
                onSelect: onThemeSelect
            )

            HStack(spacing: 8) {
                inkPill("翻页", action: onOpenPageSettings)
                inkPill("排版", action: onOpenLayoutSettings)
                inkPill("字体", action: onOpenFontSettings)
                inkPill("交互", action: onOpenMoreSettings)
            }

            ReaderSettingsBrightnessControl(
                brightness: brightness,
                followsSystemBrightness: followsSystemBrightness,
                onChange: onBrightnessChange,
                onFollowsSystemBrightnessChange: onFollowsSystemBrightnessChange
            )
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
        .padding(.bottom, 22)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var inkStepperTray: some View {
        if let horizontalPadding, let lineSpacing, let wordSpacing, let paragraphSpacing {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ReaderCompactQuickStepper(title: "字号", value: $fontSize,
                        range: ReaderTypographyLimits.fontSize, step: 1,
                        accessibilityIdentifierPrefix: "reader.quickSettings.fontSize")
                    trayVerticalDivider
                    ReaderCompactQuickStepper(title: "左右边距", value: horizontalPadding,
                        range: ReaderTypographyLimits.horizontalPadding, step: 2,
                        accessibilityIdentifierPrefix: "reader.quickSettings.horizontalPadding")
                    trayVerticalDivider
                    ReaderCompactQuickStepper(title: "行距", value: lineSpacing,
                        range: ReaderTypographyLimits.lineSpacing, step: 1,
                        accessibilityIdentifierPrefix: "reader.quickSettings.lineSpacing")
                }
                Rectangle()
                    .fill(InkReader.hairline)
                    .frame(height: 0.5)
                    .padding(.horizontal, 8)
                HStack(spacing: 0) {
                    ReaderCompactQuickStepper(title: "字重", value: $fontWeight,
                        range: ReaderTypographyLimits.fontWeight, step: 1,
                        accessibilityIdentifierPrefix: "reader.quickSettings.fontWeight")
                    trayVerticalDivider
                    ReaderCompactQuickStepper(title: "字距", value: wordSpacing,
                        range: ReaderTypographyLimits.wordSpacing, step: 0.5, allowsDecimal: true,
                        accessibilityIdentifierPrefix: "reader.quickSettings.wordSpacing")
                    trayVerticalDivider
                    ReaderCompactQuickStepper(title: "段距", value: paragraphSpacing,
                        range: ReaderTypographyLimits.paragraphSpacing, step: 1,
                        accessibilityIdentifierPrefix: "reader.quickSettings.paragraphSpacing")
                }
            }
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(InkReader.fill))
        } else {
            // 兼容未传入新绑定的旧调用
            ReaderTypographyStepperRow(title: "字号", value: fontSize,
                range: ReaderTypographyLimits.fontSize, step: 1,
                onCommit: { fontSize = $0 }, onEditingChanged: { _ in })
            if let horizontalPadding, let lineSpacing {
                ReaderTypographyStepperRow(title: "左右边距", value: horizontalPadding.wrappedValue,
                    range: ReaderTypographyLimits.horizontalPadding, step: 2,
                    onCommit: { horizontalPadding.wrappedValue = $0 }, onEditingChanged: { _ in })
                ReaderTypographyStepperRow(title: "行距", value: lineSpacing.wrappedValue,
                    range: 0...20, step: 1,
                    onCommit: { lineSpacing.wrappedValue = $0 }, onEditingChanged: { _ in })
            }
        }
    }

    private var trayVerticalDivider: some View {
        Rectangle()
            .fill(InkReader.hairline)
            .frame(width: 0.5, height: 26)
    }

    private func inkPill(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.light()
            action()
        } label: {
            HStack(spacing: 3) {
                Text(title)
                    .appChromeFont(size: 14, weight: .medium)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Image(systemName: "chevron.right")
                    .appChromeFont(size: 10, weight: .bold)
                    .foregroundStyle(InkReader.tertiary)
            }
            .foregroundStyle(ReadingChromeStyle.onChrome(0.85))
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .background(Capsule(style: .continuous).fill(InkReader.fill))
            .contentShape(Capsule())
        }
        .buttonStyle(InkReaderPressStyle())
        .accessibilityLabel(title)
    }

    private var classicBody: some View {
        VStack(spacing: 0) {
            if let editingScopeNotice, !editingScopeNotice.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: isBookAppearanceEnabled ? "sparkles" : "slider.horizontal.3")
                        .appChromeFont(size: 11, weight: .medium)
                    Text(editingScopeNotice)
                        .appChromeFont(size: 11.5, weight: .medium)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(isBookAppearanceEnabled ? ReaderSettingsStyle.accent : ReadingChromeStyle.onChrome(0.62))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, AppSpacing.large)
                .padding(.top, 10)
                .accessibilityIdentifier("reader.quickSettings.scopeNotice")
            }

            // 字号与字重（加粗/变细）统一控制区；传入新绑定时追加字距、段距
            VStack(spacing: 10) {
                ReaderTypographyStepperRow(title: "字号", value: fontSize,
                    range: ReaderTypographyLimits.fontSize, step: 1,
                    onCommit: { fontSize = $0 }, onEditingChanged: { _ in })
                ReaderTypographyStepperRow(title: "字重", value: fontWeight,
                    range: ReaderTypographyLimits.fontWeight, step: 1,
                    onCommit: { fontWeight = $0 }, onEditingChanged: { _ in })
                if let wordSpacing, let paragraphSpacing {
                    ReaderTypographyStepperRow(title: "字距", value: wordSpacing.wrappedValue,
                        range: ReaderTypographyLimits.wordSpacing, step: 0.5,
                        onCommit: { wordSpacing.wrappedValue = $0 }, onEditingChanged: { _ in },
                        allowsDecimal: true)
                    ReaderTypographyStepperRow(title: "段距", value: paragraphSpacing.wrappedValue,
                        range: ReaderTypographyLimits.paragraphSpacing, step: 1,
                        onCommit: { paragraphSpacing.wrappedValue = $0 }, onEditingChanged: { _ in })
                }
            }
            .padding(.horizontal, AppSpacing.large)
            .padding(.top, AppSpacing.standard)
            .padding(.bottom, 14)

            ReaderSettingsDivider()

            ReaderSettingsThemeStrip(
                choices: themeChoices,
                selectedTheme: selectedTheme,
                onSelect: onThemeSelect
            )
            .padding(.vertical, 14)

            ReaderSettingsDivider()

            ReaderSettingsModeRow(
                onOpenPageSettings: onOpenPageSettings,
                onOpenLayoutSettings: onOpenLayoutSettings,
                onOpenFontSettings: onOpenFontSettings,
                onOpenMoreSettings: onOpenMoreSettings
            )
            .padding(.horizontal, AppSpacing.large)
            .padding(.vertical, 14)

            ReaderSettingsDivider()

            ReaderSettingsBrightnessControl(
                brightness: brightness,
                followsSystemBrightness: followsSystemBrightness,
                onChange: onBrightnessChange,
                onFollowsSystemBrightnessChange: onFollowsSystemBrightnessChange
            )
            .padding(.horizontal, AppSpacing.large)
            .padding(.vertical, 10)
        }
        // 宽屏（iPad/横屏）上控件保持手机比例居中，底色仍铺满。
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ReadingChromeStyle.wellFill)
                .frame(height: 1)
        }
        .padding(.bottom, 16)
    }
}

/// 快捷设置托盘里的紧凑步进单元：上方标题，下方「− 值 ＋」。
/// 点击数值可在原位直接输入：回车 / 失焦提交并钳制到范围内，非法输入还原。
struct ReaderCompactQuickStepper: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    var allowsDecimal: Bool = false
    var accessibilityIdentifierPrefix: String = "reader.quickSettings.stepper"

    @State private var editingText: String?
    @FocusState private var fieldFocused: Bool

    private var formattedValue: String { Self.format(value, allowsDecimal: allowsDecimal) }
    private var canDecrease: Bool { value > range.lowerBound + 0.0001 }
    private var canIncrease: Bool { value < range.upperBound - 0.0001 }

    private static func format(_ raw: Double, allowsDecimal: Bool) -> String {
        let clean = abs(raw) < 1e-6 ? 0 : raw
        if allowsDecimal {
            return String(format: "%.1f", ReaderTypographyLimits.roundedOneDecimal(clean))
        }
        return "\(Int(clean.rounded()))"
    }

    private func apply(_ raw: Double) {
        var next = allowsDecimal ? ReaderTypographyLimits.roundedOneDecimal(raw) : raw.rounded()
        next = min(max(next, range.lowerBound), range.upperBound)
        guard abs(next - value) > 1e-6 else { return }
        AppHaptics.light()
        value = next
    }

    private func startEditing() {
        editingText = formattedValue
        DispatchQueue.main.async { fieldFocused = true }
    }

    private func commitEditing() {
        guard let text = editingText else { return }
        let normalized = ReaderNumericInputValidator.normalize(text)
        if let parsed = Double(normalized), parsed.isFinite {
            apply(parsed)
        }
        editingText = nil
        fieldFocused = false
    }

    var body: some View {
        VStack(spacing: 4) {
            Text(title)
                .appChromeFont(size: 11.5, weight: .medium)
                .foregroundStyle(InkReader.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            HStack(spacing: 1) {
                stepButton(systemImage: "minus", enabled: canDecrease,
                           label: "减小\(title)", identifier: "\(accessibilityIdentifierPrefix).decrease") {
                    apply(value - step)
                }
                valueControl
                    .frame(minWidth: 30)
                stepButton(systemImage: "plus", enabled: canIncrease,
                           label: "增大\(title)", identifier: "\(accessibilityIdentifierPrefix).increase") {
                    apply(value + step)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 9)
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityIdentifierPrefix)
    }

    @ViewBuilder
    private var valueControl: some View {
        if editingText != nil {
            TextField("", text: Binding(
                get: { editingText ?? formattedValue },
                set: { editingText = $0 }
            ))
            .focused($fieldFocused)
            .keyboardType(allowsDecimal ? .decimalPad : (range.lowerBound < 0 ? .numbersAndPunctuation : .numberPad))
            .multilineTextAlignment(.center)
            .appChromeFont(size: 16, weight: .semibold)
            .foregroundStyle(InkReader.text)
            .frame(width: 40, height: 36)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(InkReader.accentSoft))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(InkReader.accent, lineWidth: 1.2))
            .onSubmit { commitEditing() }
            .onChange(of: fieldFocused) { focused in
                if !focused { commitEditing() }
            }
            .accessibilityLabel("\(title)，可直接输入")
            .accessibilityIdentifier("\(accessibilityIdentifierPrefix).input")
        } else {
            Button {
                startEditing()
            } label: {
                Text(formattedValue)
                    .appChromeFont(size: 16, weight: .semibold)
                    .foregroundStyle(InkReader.text)
                    .monospacedDigit()
                    .frame(minWidth: 30, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title) \(formattedValue)")
            .accessibilityHint("轻点可直接输入数值")
            .accessibilityIdentifier("\(accessibilityIdentifierPrefix).value")
        }
    }

    private func stepButton(systemImage: String, enabled: Bool, label: String, identifier: String,
                            action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            Image(systemName: systemImage)
                .appChromeFont(size: 13, weight: .bold)
                .foregroundStyle(enabled ? InkReader.text : InkReader.tertiary)
                .frame(width: 36, height: 36)
                .background(Circle().fill(InkReader.fillStrong))
                .contentShape(Circle())
        }
        .buttonStyle(InkReaderPressStyle())
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

struct ReaderSettingsFontWeightStepper: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Binding var fontWeight: Double

    private var currentWeightInt: Int {
        Int(fontWeight.rounded())
    }

    private var descriptionText: String {
        ReaderFontWeightResolver.weightDescription(for: fontWeight)
    }

    @ViewBuilder
    var body: some View {
        if AppSkinLayout.active.readerSettings.isInk {
            inkBody
        } else {
            classicBody
        }
    }

    /// 新版：中间是一条 10 档的字重刻度，当前档位朱砂高亮；两端减/加，点中间恢复标准。
    private var inkBody: some View {
        let lower = Int(ReaderTypographyLimits.fontWeight.lowerBound)
        let upper = Int(ReaderTypographyLimits.fontWeight.upperBound)
        return HStack(spacing: 0) {
            inkWeightStep(icon: "minus", isEnabled: fontWeight > ReaderTypographyLimits.fontWeight.lowerBound,
                          label: "字体变细") {
                fontWeight = max(ReaderTypographyLimits.fontWeight.lowerBound, fontWeight - 1)
            }
            Button {
                if fontWeight != 0 {
                    AppHaptics.light()
                    withAnimation(reduceMotion ? nil : InkReader.selectSpring) { fontWeight = 0 }
                }
            } label: {
                VStack(spacing: 6) {
                    HStack(spacing: 3) {
                        ForEach(lower...upper, id: \.self) { step in
                            Capsule(style: .continuous)
                                .fill(step == currentWeightInt ? InkReader.accent
                                      : (step == 0 ? InkReader.secondary : InkReader.fillStrong))
                                .frame(width: step == currentWeightInt ? 10 : 4,
                                       height: step == 0 || step == currentWeightInt ? 14 : 9)
                        }
                    }
                    .animation(reduceMotion ? nil : InkReader.selectSpring, value: currentWeightInt)
                    Text(currentWeightInt == 0 ? descriptionText
                         : "\(descriptionText) \(currentWeightInt > 0 ? "+\(currentWeightInt)" : "\(currentWeightInt)")")
                        .appChromeFont(size: 11.5, weight: .medium)
                        .foregroundStyle(currentWeightInt == 0 ? InkReader.secondary : InkReader.accent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("字重：\(descriptionText)，点击恢复标准")
            inkWeightStep(icon: "plus", isEnabled: fontWeight < ReaderTypographyLimits.fontWeight.upperBound,
                          label: "字体加粗") {
                fontWeight = min(ReaderTypographyLimits.fontWeight.upperBound, fontWeight + 1)
            }
        }
        .frame(height: 52)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(InkReader.fill))
    }

    private func inkWeightStep(icon: String, isEnabled: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.light()
            withAnimation(reduceMotion ? nil : InkReader.selectSpring) { action() }
        } label: {
            Image(systemName: icon)
                .appChromeFont(size: 14, weight: .bold)
                .foregroundStyle(isEnabled ? InkReader.text : InkReader.tertiary)
                .frame(width: 64, height: 40)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(InkReader.fillStrong))
                .padding(.horizontal, 6)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(InkReaderPressStyle())
        .disabled(!isEnabled)
        .accessibilityLabel(label)
        .accessibilityValue(descriptionText)
    }

    private var classicBody: some View {
        HStack(spacing: 0) {
            stepButton(
                title: "变细",
                icon: "minus",
                isEnabled: fontWeight > ReaderTypographyLimits.fontWeight.lowerBound,
                accessibilityLabel: "字体变细"
            ) {
                AppHaptics.light()
                fontWeight = max(ReaderTypographyLimits.fontWeight.lowerBound, fontWeight - 1)
            }

            ReaderSettingsVerticalDivider()

            Button {
                if fontWeight != 0 {
                    AppHaptics.light()
                    fontWeight = 0
                }
            } label: {
                HStack(spacing: 4) {
                    Text(descriptionText)
                        .appChromeFont(size: 16, weight: fontWeight == 0 ? .medium : .semibold)
                        .foregroundStyle(fontWeight == 0 ? ReadingChromeStyle.iconTint : ReaderSettingsStyle.accent)
                    if currentWeightInt != 0 {
                        Text(currentWeightInt > 0 ? "+\(currentWeightInt)" : "\(currentWeightInt)")
                            .appChromeFont(size: 12, weight: .regular)
                            .foregroundStyle(ReaderSettingsStyle.accent.opacity(0.85))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("字重：\(descriptionText)，点击恢复标准")

            ReaderSettingsVerticalDivider()

            stepButton(
                title: "加粗",
                icon: "plus",
                isEnabled: fontWeight < ReaderTypographyLimits.fontWeight.upperBound,
                accessibilityLabel: "字体加粗"
            ) {
                AppHaptics.light()
                fontWeight = min(ReaderTypographyLimits.fontWeight.upperBound, fontWeight + 1)
            }
        }
        .frame(height: 44)
        .background(ReaderSettingsStyle.controlChromeBackground)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(Color.black.opacity(0.52), lineWidth: 1.2)
        )
    }

    private func stepButton(
        title: String,
        icon: String,
        isEnabled: Bool,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .appChromeFont(size: 12, weight: .semibold)
                Text(title)
                    .appChromeFont(size: 15, weight: .regular)
            }
            .foregroundStyle(ReadingChromeStyle.onChrome(isEnabled ? 0.72 : 0.22))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(AppPressableButtonStyle())
        .disabled(!isEnabled)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(descriptionText)
    }
}

/// 快捷设置主题条的排版策略：一屏显示多少枚主题圆点 / 色块，以及单项宽度。
/// 旧版固定一屏 3 枚；现在按滑动区宽度取 3～5 枚（常规手机 5 枚），宽屏封顶 5 枚；
/// 主题项数少于一屏时等分铺满滑动区，不留下空位。
enum ReaderSettingsThemeStripLayout {
    static let maximumVisibleItems = 5
    static let minimumVisibleItems = 3

    /// 单项最小宽度：墨色圆点 42pt + 选中环外扩 4pt 共 50pt；经典色块 54pt + 选中勾外扩 7pt。
    static func minimumItemWidth(isInk: Bool) -> CGFloat {
        isInk ? 54 : 60
    }

    /// 一屏可见项数（3…5）。
    static func visibleItemCount(availableWidth: CGFloat, isInk: Bool) -> Int {
        let minimum = minimumItemWidth(isInk: isInk)
        guard availableWidth > 0, minimum > 0 else { return minimumVisibleItems }
        let fit = Int((availableWidth / minimum).rounded(.down))
        return min(maximumVisibleItems, max(minimumVisibleItems, fit))
    }

    /// 单项宽度：项数少于一屏可见数时等分铺满滑动区；超出时按一屏可见数等分，整行超出部分横向滚动。
    static func itemWidth(availableWidth: CGFloat, itemCount: Int, isInk: Bool) -> CGFloat {
        guard availableWidth > 0, itemCount > 0 else { return 1 }
        let visible = visibleItemCount(availableWidth: availableWidth, isInk: isInk)
        let slots = min(itemCount, visible)
        return max(availableWidth / CGFloat(slots), 1)
    }

    /// 初次展示时选中项已在首屏内就保持贴左，避免一打开就莫名滚动；超出首屏时才需要定位。
    static func needsScrollToSelected(selectedIndex: Int, visibleItemCount: Int) -> Bool {
        selectedIndex >= max(visibleItemCount, 1)
    }
}

/// 快捷设置里的壁纸主题条：左侧为可左右滑动的壁纸主题列表（最多 8 个，进入面板时按最近使用排序并固定顺序），
/// 一屏显示 3～5 项，右侧「更多」按钮固定在滑动区域之外。
/// 点按圆点即切换为该壁纸；滑动只滚动列表、不改选中项，因此选完靠右的主题后仍可滑回左侧查看其它主题。
struct ReaderSettingsThemeStrip: View {
    let choices: [ReaderQuickThemeChoice]
    let selectedTheme: ReaderThemeOption
    let onSelect: (ReaderQuickThemeChoice) -> Void

    @State private var displayedThemes: [ReaderQuickThemeChoice] = []

    private var isInk: Bool { AppSkinLayout.active.readerSettings.isInk }
    private var moreChoice: ReaderQuickThemeChoice? {
        choices.first(where: { $0.opensThemePanel })
    }
    private var themes: [ReaderQuickThemeChoice] {
        displayedThemes.isEmpty ? choices.filter { !$0.opensThemePanel } : displayedThemes
    }
    private var stripHeight: CGFloat { isInk ? 74 : 80 }
    private var moreWidth: CGFloat { isInk ? 54 : 58 }

    var body: some View {
        GeometryReader { proxy in
            let carouselWidth = max(proxy.size.width - moreWidth, 0)
            let items = themes
            let itemWidth = ReaderSettingsThemeStripLayout.itemWidth(
                availableWidth: carouselWidth,
                itemCount: items.count,
                isInk: isInk
            )
            HStack(alignment: .top, spacing: 0) {
                carousel(items: items, width: carouselWidth, itemWidth: itemWidth)
                if let moreChoice {
                    ReaderSettingsThemeSwatch(
                        choice: moreChoice,
                        isSelected: false,
                        onSelect: onSelect
                    )
                    .frame(width: moreWidth)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
        .frame(height: stripHeight)
        .padding(.horizontal, isInk ? 0 : AppSpacing.compact)
        .onAppear {
            // 一次面板展示期间锁定顺序：点选主题会写入最近使用记录，但不在手指下重排。
            if displayedThemes.isEmpty {
                displayedThemes = choices.filter { !$0.opensThemePanel }
            }
        }
    }

    private func carousel(items: [ReaderQuickThemeChoice], width: CGFloat, itemWidth: CGFloat) -> some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(items) { choice in
                        ReaderSettingsThemeSwatch(
                            choice: choice,
                            isSelected: choice.theme.storageIndex == selectedTheme.storageIndex,
                            onSelect: onSelect
                        )
                        .frame(width: itemWidth)
                        .id(choice.id)
                    }
                }
            }
            .frame(width: width, alignment: .leading)
            .onAppear {
                scrollToSelectedIfNeeded(reader: reader, items: items, width: width)
            }
        }
        .frame(width: width, alignment: .leading)
    }

    /// 首屏已能看到选中项时保持贴左；选中项排在首屏之外时，打开面板后把它滚到滑动区中间。
    private func scrollToSelectedIfNeeded(reader: ScrollViewProxy, items: [ReaderQuickThemeChoice], width: CGFloat) {
        guard let position = items.firstIndex(where: { $0.theme.storageIndex == selectedTheme.storageIndex }) else { return }
        let visible = ReaderSettingsThemeStripLayout.visibleItemCount(availableWidth: width, isInk: isInk)
        guard ReaderSettingsThemeStripLayout.needsScrollToSelected(selectedIndex: position, visibleItemCount: visible) else { return }
        let targetID = items[position].id
        // 等 ScrollView 完成首次布局后再定位，否则 scrollTo 会被忽略。
        DispatchQueue.main.async {
            reader.scrollTo(targetID, anchor: .center)
        }
    }
}

struct ReaderWallpaperBadge: View {
    var isRequired = true

    var body: some View {
        if isRequired, PremiumGate.current?.isEnforced == true {
            PremiumFeatureBadge()
        }
    }
}

struct ReaderSettingsThemeSwatch: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let choice: ReaderQuickThemeChoice
    let isSelected: Bool
    let onSelect: (ReaderQuickThemeChoice) -> Void

    @ViewBuilder
    var body: some View {
        if AppSkinLayout.active.readerSettings.isInk {
            inkBody
        } else {
            classicBody
        }
    }

    /// 新版：一枚主题色圆点（带纹理），选中时外圈一道朱砂细环；名字在下方。
    private var inkBody: some View {
        Button {
            AppHaptics.selection()
            onSelect(choice)
        } label: {
            VStack(spacing: 7) {
                ZStack {
                    ReaderThemeTextureView(theme: choice.theme, isThumbnail: true)
                        .background(choice.theme.fallbackBackgroundColor)
                    if choice.opensThemePanel {
                        Image(systemName: "ellipsis")
                            .appChromeFont(size: 13, weight: .bold)
                            .foregroundStyle(choice.theme.textColor.opacity(0.75))
                    }
                }
                .frame(width: 42, height: 42)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(ReadingChromeStyle.onChrome(0.1), lineWidth: 0.6))
                .padding(4)
                .overlay(
                    Circle()
                        .strokeBorder(InkReader.accent, lineWidth: 1.8)
                        .opacity(isSelected ? 1 : 0)
                )
                .animation(reduceMotion ? nil : InkReader.selectSpring, value: isSelected)
                .overlay(alignment: .topTrailing) {
                    ReaderWallpaperBadge(isRequired: !choice.opensThemePanel && choice.theme.requiresProWallpaper)
                }

                Text(choice.title)
                    .appChromeFont(size: 11.5, weight: isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? ReadingChromeStyle.onChrome(0.88) : InkReader.secondary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(InkReaderPressStyle())
        .accessibilityLabel(choice.opensThemePanel ? "更多主题" : "\(choice.title)主题")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var classicBody: some View {
        Button {
            onSelect(choice)
        } label: {
            VStack(spacing: 7) {
                ReaderThemeTextureView(theme: choice.theme, isThumbnail: true)
                    .frame(width: 54, height: 54)
                    .background(choice.theme.fallbackBackgroundColor)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(Color.black.opacity(0.35), lineWidth: 1)
                    )
                    .overlay(alignment: .bottomTrailing) {
                        if isSelected {
                            Circle()
                                .fill(ReaderSettingsStyle.accent)
                                .frame(width: 22, height: 22)
                                .overlay(
                                    Image(systemName: "checkmark")
                                        .appChromeFont(size: 12, weight: .bold)
                                        .foregroundStyle(.white)
                                )
                                .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                                .offset(x: 7, y: 7)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .animation(AppMotion.spring, value: isSelected)
                    .overlay(alignment: .topTrailing) {
                        ReaderWallpaperBadge(isRequired: !choice.opensThemePanel && choice.theme.requiresProWallpaper)
                    }

                Text(choice.title)
                    .appChromeFont(size: 13)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.5))
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(choice.opensThemePanel ? "更多主题" : "\(choice.title)主题")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct ReaderSettingsModeRow: View {
    let onOpenPageSettings: () -> Void
    let onOpenLayoutSettings: () -> Void
    let onOpenFontSettings: () -> Void
    let onOpenMoreSettings: () -> Void

    @ViewBuilder
    var body: some View {
        if AppSkinLayout.active.readerSettings.isInk {
            HStack(spacing: 8) {
                inkTile(title: "翻页", systemImage: "book.pages", action: onOpenPageSettings)
                inkTile(title: "排版", systemImage: "text.alignleft", action: onOpenLayoutSettings)
                inkTile(title: "字体", systemImage: "textformat", action: onOpenFontSettings)
                inkTile(title: "交互", systemImage: "hand.tap", action: onOpenMoreSettings)
            }
        } else {
            classicBody
        }
    }

    /// 新版四宫格入口：图标在上、文字在下的圆角小卡。
    private func inkTile(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.light()
            action()
        } label: {
            VStack(spacing: 5) {
                Image(systemName: systemImage)
                    .appChromeFont(size: 17, weight: .medium)
                    .foregroundStyle(InkReader.text.opacity(0.9))
                Text(title)
                    .appChromeFont(size: 12, weight: .medium)
                    .foregroundStyle(InkReader.secondary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 62)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(InkReader.fill))
            .contentShape(Rectangle())
        }
        .buttonStyle(InkReaderPressStyle())
        .accessibilityLabel(title)
    }

    private var classicBody: some View {
        HStack(spacing: 0) {
            segmentButton(title: "翻页", accent: false, action: onOpenPageSettings)
            ReaderSettingsVerticalDivider()
            segmentButton(title: "排版", accent: false, action: onOpenLayoutSettings)
            ReaderSettingsVerticalDivider()
            segmentButton(title: "字体", accent: false, action: onOpenFontSettings)
            ReaderSettingsVerticalDivider()
            segmentButton(title: "交互", accent: false, action: onOpenMoreSettings)
        }
        .frame(height: 48)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(ReaderSettingsStyle.controlBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color.black.opacity(0.52), lineWidth: 1.2)
                )
                .shadow(color: ReadingChromeStyle.subtleFill, radius: 0, y: 1)
                .shadow(color: Color.black.opacity(0.48), radius: 0, y: -1)
        )
    }

    private func segmentButton(title: String, accent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .appChromeFont(size: 18, weight: .regular)
                .foregroundStyle(accent ? ReaderSettingsStyle.accent : ReadingChromeStyle.onChrome(0.58))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct ReaderSettingsBrightnessControl: View {
    let brightness: Double
    let followsSystemBrightness: Bool
    let onChange: (Double) -> Void
    let onFollowsSystemBrightnessChange: (Bool) -> Void

    /// 原生系统开关 + 系统滑块，替代原先各皮肤各自一套的自定义亮度控件。
    var body: some View {
        VStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { followsSystemBrightness },
                set: { newValue in
                    guard newValue != followsSystemBrightness else { return }
                    AppHaptics.light()
                    onFollowsSystemBrightnessChange(newValue)
                }
            )) {
                Text("跟随系统亮度")
                    .appChromeFont(size: 15, weight: .regular)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.92))
            }
            .toggleStyle(.switch)
            .tint(ReaderSettingsStyle.accent)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityIdentifier("reader.brightness.followSystem")

            classicSliderRow
        }
    }

    private var classicSliderRow: some View {
        HStack(spacing: 18) {
            Image(systemName: "sun.min")
                .appChromeFont(size: 27, weight: .regular)
                .foregroundStyle(ReadingChromeStyle.onChrome(followsSystemBrightness ? 0.16 : 0.28))
                .frame(width: 34)

            ReaderSettingsValueSlider(
                value: brightness,
                isEnabled: !followsSystemBrightness,
                onChange: { value in
                    guard !followsSystemBrightness else { return }
                    onChange(value)
                },
                accessibilityLabelText: "亮度",
                accessibilityValueText: "\(Int((min(max(brightness, 0), 1) * 100).rounded()))%"
            )
            .disabled(followsSystemBrightness)
            .frame(height: 42)
            .accessibilityIdentifier("reader.brightness.slider")

            Image(systemName: "sun.max")
                .appChromeFont(size: 31, weight: .regular)
                .foregroundStyle(ReadingChromeStyle.onChrome(followsSystemBrightness ? 0.16 : 0.30))
                .frame(width: 34)
        }
    }
}

struct ReaderSettingsValueSlider: View {
    let value: Double
    var isEnabled: Bool = true
    let onChange: (Double) -> Void
    let accessibilityLabelText: String
    let accessibilityValueText: String
    var previewInterval: TimeInterval = 0
    var onEditingChanged: (Bool) -> Void = { _ in }

    var body: some View {
        ReaderSettingsNativeSlider(value: value, isEnabled: isEnabled, onChange: onChange,
            accessibilityLabelText: accessibilityLabelText, accessibilityValueText: accessibilityValueText,
            previewInterval: previewInterval, onEditingChanged: onEditingChanged)
    }
}

/// Numeric input validation errors for inline typography steppers.
enum ReaderNumericInputError: Error, Equatable, Sendable {
    case empty
    case incompleteNegative
    case invalidFormat
    case decimalNotAllowed
    case outOfRange(min: Double, max: Double, allowsDecimal: Bool)

    var message: String {
        switch self {
        case .empty, .incompleteNegative:
            return "请输入有效数值"
        case .invalidFormat:
            return "请输入数字"
        case .decimalNotAllowed:
            return "仅支持整数"
        case .outOfRange(let minValue, let maxValue, let allowsDecimal):
            let minText = ReaderNumericInputValidator.format(minValue, allowsDecimal: allowsDecimal)
            let maxText = ReaderNumericInputValidator.format(maxValue, allowsDecimal: allowsDecimal)
            return "范围 \(minText)~\(maxText)"
        }
    }
}

/// Pure, testable validation & stepping logic for inline direct-edit numeric controls.
struct ReaderNumericInputValidator {
    static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "，", with: ".")
            .replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "。", with: ".")
            .replacingOccurrences(of: "－", with: "-")
            .replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: "＋", with: "+")
    }

    static func isPartialInput(_ raw: String, allowsNegative: Bool, allowsDecimal: Bool) -> Bool {
        let s = normalize(raw)
        if s.isEmpty { return true }
        if allowsNegative && s == "-" { return true }
        if allowsDecimal {
            if s == "." || (allowsNegative && s == "-.") { return true }
            if s.hasSuffix(".") {
                let prefix = String(s.dropLast())
                if !prefix.isEmpty, Double(prefix) != nil, !prefix.contains(".") {
                    return true
                }
            }
        }
        return false
    }

    static func parseAndValidate(
        _ raw: String,
        inputRange: ClosedRange<Double>,
        allowsDecimal: Bool
    ) -> Result<Double, ReaderNumericInputError> {
        let s = normalize(raw)
        if s.isEmpty {
            return .failure(.empty)
        }
        if s == "-" || s == "+" {
            return .failure(.incompleteNegative)
        }
        let allowedChars = CharacterSet(charactersIn: "0123456789+-.")
        if s.unicodeScalars.contains(where: { !allowedChars.contains($0) }) {
            return .failure(.invalidFormat)
        }
        let withoutSign: String
        if s.hasPrefix("-") || s.hasPrefix("+") {
            withoutSign = String(s.dropFirst())
        } else {
            withoutSign = s
        }
        if withoutSign.isEmpty || withoutSign.contains("-") || withoutSign.contains("+") {
            return .failure(.invalidFormat)
        }
        let parts = withoutSign.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count > 2 {
            return .failure(.invalidFormat)
        }
        if parts.count == 2 {
            if !allowsDecimal {
                return .failure(.decimalNotAllowed)
            }
            if parts[1].isEmpty {
                return .failure(.invalidFormat)
            }
        }
        guard let parsed = Double(s), parsed.isFinite else {
            return .failure(.invalidFormat)
        }
        let normalizedValue: Double
        if allowsDecimal {
            normalizedValue = ReaderTypographyLimits.roundedOneDecimal(parsed)
        } else {
            if abs(parsed.rounded() - parsed) > 1e-9 {
                return .failure(.decimalNotAllowed)
            }
            normalizedValue = parsed.rounded()
        }
        let epsilon = 1e-6
        if normalizedValue < inputRange.lowerBound - epsilon || normalizedValue > inputRange.upperBound + epsilon {
            return .failure(.outOfRange(
                min: inputRange.lowerBound,
                max: inputRange.upperBound,
                allowsDecimal: allowsDecimal
            ))
        }
        let finalValue = min(max(normalizedValue, inputRange.lowerBound), inputRange.upperBound)
        return .success(abs(finalValue) < 1e-6 ? 0 : finalValue)
    }

    static func stepValue(
        _ current: Double,
        delta: Double,
        stepRange: ClosedRange<Double>,
        inputRange: ClosedRange<Double>,
        step: Double,
        allowsDecimal: Bool
    ) -> Double {
        guard current.isFinite, delta.isFinite else { return stepRange.lowerBound }
        let effectiveLower = min(stepRange.lowerBound, inputRange.lowerBound)
        let effectiveUpper = max(stepRange.upperBound, inputRange.upperBound)
        if delta > 0 {
            if current >= stepRange.upperBound - 1e-6 {
                return current
            }
            let raw = max(effectiveLower, current + delta)
            let clamped = min(raw, stepRange.upperBound)
            let result = allowsDecimal ? ReaderTypographyLimits.roundedOneDecimal(clamped) : clamped.rounded()
            return abs(result) < 1e-6 ? 0 : result
        } else if delta < 0 {
            if current <= stepRange.lowerBound + 1e-6 {
                return current
            }
            let raw = min(effectiveUpper, current + delta)
            let clamped = max(raw, stepRange.lowerBound)
            let result = allowsDecimal ? ReaderTypographyLimits.roundedOneDecimal(clamped) : clamped.rounded()
            return abs(result) < 1e-6 ? 0 : result
        } else {
            return current
        }
    }

    static func format(_ value: Double, allowsDecimal: Bool) -> String {
        guard value.isFinite else { return "0" }
        let clean = abs(value) < 1e-6 ? 0 : value
        if allowsDecimal {
            let rounded = ReaderTypographyLimits.roundedOneDecimal(clean)
            return String(format: "%.1f", abs(rounded) < 1e-6 ? 0 : rounded)
        } else {
            return "\(Int(clean.rounded()))"
        }
    }
}

/// Visual guide kind shown transiently on the live preview while adjusting spacing/margins.
enum ReaderPreviewGuideKind: Equatable, Hashable, Sendable {
    case topMargin
    case bottomMargin
    case horizontalMargin
    case titleTopSpacing
    case titleBottomSpacing
    case headerMargins
    case footerMargins
}

/// Coordinates active inline numeric editing so top-bar "完成" or section switches
/// can commit/validate the currently focused field first.
@MainActor
final class ReaderNumericInputCoordinator: ObservableObject {
    @Published var activeFieldID: String?
    var activeCommitHandler: (() -> Bool)?
    private var activeCancelHandler: (() -> Void)?

    func register(id: String, commit: @escaping () -> Bool, cancel: (() -> Void)? = nil) {
        activeFieldID = id
        activeCommitHandler = commit
        activeCancelHandler = cancel
    }

    func unregister(id: String) {
        guard activeFieldID == id else { return }
        activeFieldID = nil
        activeCommitHandler = nil
        activeCancelHandler = nil
    }

    @discardableResult
    func commitActiveField() -> Bool {
        guard let handler = activeCommitHandler else {
            dismissKeyboard()
            return true
        }
        let succeeded = handler()
        if succeeded {
            dismissKeyboard()
        }
        return succeeded
    }

    func cancelActiveField() {
        activeCancelHandler?()
        activeFieldID = nil
        activeCommitHandler = nil
        activeCancelHandler = nil
        dismissKeyboard()
    }

    private func dismissKeyboard() {
        #if canImport(UIKit)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }
}

/// Native UITextField with iOS 15-safe keyboard accessory toolbar (`±`, `.`, `取消`, `完成`),
/// immediate select-all on focus, and external-keyboard Return key handling.
private struct ReaderInlineNumericTextField: UIViewRepresentable {
    @Binding var text: String
    let allowsNegative: Bool
    let allowsDecimal: Bool
    let isDisabled: Bool
    let textColor: UIColor
    let tintColor: UIColor
    let accessibilityLabelText: String
    let accessibilityIdentifierText: String
    let onBeginEditing: () -> Void
    let onTextChange: (String) -> Void
    let onCommit: () -> Bool
    let onCancel: () -> Void
    let onEndEditingWithoutAction: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.borderStyle = .none
        field.textAlignment = .center
        field.font = UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        field.adjustsFontSizeToFitWidth = true
        field.minimumFontSize = 11
        field.returnKeyType = .done
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartDashesType = .no
        field.smartQuotesType = .no
        field.keyboardType = allowsDecimal ? .decimalPad : .numberPad
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        field.inputAccessoryView = makeToolbar(coordinator: context.coordinator)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.coordinator.textField = field
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        field.isEnabled = !isDisabled
        field.textColor = textColor
        field.tintColor = tintColor
        let desiredKeyboard: UIKeyboardType = allowsDecimal ? .decimalPad : .numberPad
        if field.keyboardType != desiredKeyboard {
            field.keyboardType = desiredKeyboard
        }
        if context.coordinator.lastAllowsNegative != allowsNegative
            || context.coordinator.lastAllowsDecimal != allowsDecimal {
            context.coordinator.lastAllowsNegative = allowsNegative
            context.coordinator.lastAllowsDecimal = allowsDecimal
            field.inputAccessoryView = makeToolbar(coordinator: context.coordinator)
            field.reloadInputViews()
        }
        if !context.coordinator.isEditing && field.text != text {
            field.text = text
        } else if context.coordinator.isEditing && context.coordinator.forceSyncText && field.text != text {
            field.text = text
            context.coordinator.forceSyncText = false
        }
        field.accessibilityLabel = accessibilityLabelText
        field.accessibilityIdentifier = accessibilityIdentifierText
    }

    private func makeToolbar(coordinator: Coordinator) -> UIToolbar {
        let toolbar = UIToolbar(frame: CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: 44))
        toolbar.sizeToFit()
        var items: [UIBarButtonItem] = []
        if allowsNegative {
            let signButton = UIBarButtonItem(title: "±", style: .plain, target: coordinator, action: #selector(Coordinator.toggleSign))
            signButton.accessibilityLabel = "正负号"
            items.append(signButton)
        }
        if allowsDecimal {
            let dotButton = UIBarButtonItem(title: ".", style: .plain, target: coordinator, action: #selector(Coordinator.insertDecimalPoint))
            dotButton.accessibilityLabel = "小数点"
            items.append(dotButton)
        }
        let cancelButton = UIBarButtonItem(title: "取消", style: .plain, target: coordinator, action: #selector(Coordinator.cancelTapped))
        items.append(cancelButton)
        items.append(UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil))
        let doneButton = UIBarButtonItem(title: "完成", style: .done, target: coordinator, action: #selector(Coordinator.doneTapped))
        items.append(doneButton)
        toolbar.items = items
        return toolbar
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: ReaderInlineNumericTextField
        weak var textField: UITextField?
        var isEditing = false
        var forceSyncText = false
        var lastAllowsNegative: Bool
        var lastAllowsDecimal: Bool
        private var endedViaExplicitAction = false

        init(_ parent: ReaderInlineNumericTextField) {
            self.parent = parent
            self.lastAllowsNegative = parent.allowsNegative
            self.lastAllowsDecimal = parent.allowsDecimal
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            isEditing = true
            endedViaExplicitAction = false
            parent.onBeginEditing()
            DispatchQueue.main.async {
                textField.selectAll(nil)
            }
        }

        @objc func editingChanged(_ textField: UITextField) {
            let latest = textField.text ?? ""
            parent.text = latest
            parent.onTextChange(latest)
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            attemptCommit(resignIfValid: true)
            return false
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            isEditing = false
            if !endedViaExplicitAction {
                parent.onEndEditingWithoutAction()
            }
            endedViaExplicitAction = false
        }

        @objc func toggleSign() {
            guard let field = textField else { return }
            let current = field.text ?? ""
            let updated: String
            if current.hasPrefix("-") {
                updated = String(current.dropFirst())
            } else {
                updated = "-" + current
            }
            field.text = updated
            parent.text = updated
            parent.onTextChange(updated)
        }

        @objc func insertDecimalPoint() {
            guard let field = textField else { return }
            let current = field.text ?? ""
            if current.contains(".") || current.contains(",") { return }
            let updated = current.isEmpty ? "0." : (current == "-" ? "-0." : current + ".")
            field.text = updated
            parent.text = updated
            parent.onTextChange(updated)
        }

        @objc func cancelTapped() {
            endedViaExplicitAction = true
            forceSyncText = true
            parent.onCancel()
            textField?.resignFirstResponder()
        }

        @objc func doneTapped() {
            attemptCommit(resignIfValid: true)
        }

        private func attemptCommit(resignIfValid: Bool) {
            let succeeded = parent.onCommit()
            if succeeded && resignIfValid {
                endedViaExplicitAction = true
                forceSyncText = true
                textField?.resignFirstResponder()
            }
        }
    }
}

/// UIKit-backed stepper button with single tap + long-press continuous repeat.
/// Properly cancels on ScrollView drag (`touchCancel`) so scrolling never triggers stray steps.
private struct ReaderStepperRepeatButton: UIViewRepresentable {
    let systemImage: String
    let isEnabled: Bool
    let tintColor: UIColor
    let disabledTintColor: UIColor
    let accessibilityLabelText: String
    let accessibilityValueText: String
    let onStep: () -> Void
    let onHoldStateChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        let config = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        button.setImage(UIImage(systemName: systemImage, withConfiguration: config), for: .normal)
        button.addTarget(context.coordinator, action: #selector(Coordinator.touchDown), for: .touchDown)
        button.addTarget(context.coordinator, action: #selector(Coordinator.touchUpInside), for: .touchUpInside)
        button.addTarget(context.coordinator, action: #selector(Coordinator.touchCancelled), for: [.touchUpOutside, .touchCancel])
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.parent = self
        button.isEnabled = isEnabled
        button.tintColor = isEnabled ? tintColor : disabledTintColor
        button.accessibilityLabel = accessibilityLabelText
        button.accessibilityValue = accessibilityValueText
        if !isEnabled {
            context.coordinator.stopRepeating(notifyEnd: false)
        }
    }

    static func dismantleUIView(_ button: UIButton, coordinator: Coordinator) {
        coordinator.stopRepeating(notifyEnd: true)
    }

    final class Coordinator: NSObject {
        var parent: ReaderStepperRepeatButton
        private var delayTimer: Timer?
        private var repeatTimer: Timer?
        private var didRepeat = false
        private var isHolding = false

        init(_ parent: ReaderStepperRepeatButton) {
            self.parent = parent
        }

        @objc func touchDown() {
            guard parent.isEnabled else { return }
            stopRepeating(notifyEnd: false)
            didRepeat = false
            isHolding = true
            parent.onHoldStateChanged(true)
            delayTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
                guard let self, self.isHolding, self.parent.isEnabled else { return }
                self.didRepeat = true
                self.parent.onStep()
                self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                    guard let self, self.isHolding, self.parent.isEnabled else {
                        self?.stopRepeating(notifyEnd: true)
                        return
                    }
                    self.parent.onStep()
                }
            }
        }

        @objc func touchUpInside() {
            let shouldFireSingleTap = !didRepeat && parent.isEnabled
            stopRepeating(notifyEnd: false)
            if shouldFireSingleTap {
                parent.onStep()
            }
            parent.onHoldStateChanged(false)
        }

        @objc func touchCancelled() {
            stopRepeating(notifyEnd: true)
        }

        func stopRepeating(notifyEnd: Bool) {
            delayTimer?.invalidate()
            delayTimer = nil
            repeatTimer?.invalidate()
            repeatTimer = nil
            let wasHolding = isHolding
            isHolding = false
            if notifyEnd && wasHolding {
                parent.onHoldStateChanged(false)
            }
        }
    }
}

/// Unified inline direct-edit numeric stepper row:
/// `Parameter Name   [Editable Value]   [ − | ＋ ]`
/// Minimum 44×44 touch targets, monospaced digits, single-tap & long-press repeat,
/// inline numeric keyboard with validation hints (no second expanded panel).
struct ReaderTypographyStepperRow: View {
    let title: String
    let value: Double
    var displayValue: Double? = nil
    let range: ClosedRange<Double>
    let step: Double
    let onCommit: (Double) -> Void
    let onEditingChanged: (Bool) -> Void
    var accessibilityLabelText: String? = nil
    var customInputRange: ClosedRange<Double>? = nil
    var allowsDecimal: Bool = false
    var subtitle: String? = nil
    var inputCoordinator: ReaderNumericInputCoordinator? = nil
    var fieldID: String? = nil
    var onGuideChange: ((Bool) -> Void)? = nil
    var constraintHint: String? = nil
    var resetValue: Double? = nil
    var resetTitle: String = "归零"
    var resetAccessibilityIdentifier: String? = nil
    var isDisabled: Bool = false
    var useSystemFormStyle: Bool = false
    /// 三列托盘紧凑单元格模式：标题在上，透明加减号夹定宽数字，无归零。
    var compact: Bool = false

    @State private var editText: String = ""
    @State private var isFieldFocused: Bool = false
    @Environment(\.readerTypographyLabelWidth) private var labelWidth: CGFloat
    @State private var preEditValue: Double = 0
    @State private var validationMessage: String? = nil
    @State private var guideHideTask: Task<Void, Never>? = nil

    private var effectiveAllowsDecimal: Bool {
        allowsDecimal || step < 1.0
    }

    private var effectiveInputRange: ClosedRange<Double> {
        customInputRange ?? range
    }

    private var allowsNegative: Bool {
        effectiveInputRange.lowerBound < 0 || range.lowerBound < 0
    }

    private var resolvedFieldID: String {
        fieldID ?? "reader.typography.field.\(title)"
    }

    private var effectiveValue: Double {
        displayValue ?? value
    }

    private var canDecrease: Bool {
        !isDisabled && effectiveValue > range.lowerBound + 0.0001
    }

    private var canIncrease: Bool {
        !isDisabled && effectiveValue < range.upperBound - 0.0001
    }

    private var showsResetButton: Bool {
        guard !isDisabled, !compact, let resetValue else { return false }
        return abs(effectiveValue - resetValue) > 0.001
    }

    private var resetButtonTint: Color {
        if useSystemFormStyle { return .accentColor }
        if AppSkinLayout.active.readerSettings.isInk { return InkReader.accent }
        return ReaderSettingsStyle.accent
    }

    private var valueText: String {
        ReaderNumericInputValidator.format(effectiveValue, allowsDecimal: effectiveAllowsDecimal)
    }

    private var titleTint: Color {
        if useSystemFormStyle { return isDisabled ? .secondary : .primary }
        if AppSkinLayout.active.readerSettings.isInk {
            return isDisabled ? InkReader.tertiary : InkReader.text
        }
        return ReadingChromeStyle.onChrome(isDisabled ? 0.42 : 0.92)
    }

    private var subtitleTint: Color {
        if useSystemFormStyle { return .secondary }
        if AppSkinLayout.active.readerSettings.isInk {
            return InkReader.secondary
        }
        return ReadingChromeStyle.onChrome(0.54)
    }

    private var valueTextUIColor: UIColor {
        if useSystemFormStyle {
            return isDisabled ? .secondaryLabel : .label
        }
        if AppSkinLayout.active.readerSettings.isInk {
            return UIColor(isDisabled ? InkReader.tertiary : InkReader.text)
        }
        return UIColor(ReadingChromeStyle.onChrome(isDisabled ? 0.40 : 0.90))
    }

    private var stepperBackground: Color {
        if useSystemFormStyle { return Color(.secondarySystemFill) }
        if AppSkinLayout.active.readerSettings.isInk {
            return InkReader.fillStrong
        }
        return Color.white.opacity(0.14)
    }

    private var stepperIconUIColor: UIColor {
        if useSystemFormStyle { return .label }
        if AppSkinLayout.active.readerSettings.isInk {
            return UIColor(InkReader.text)
        }
        return .white
    }

    private var stepperDisabledIconUIColor: UIColor {
        stepperIconUIColor.withAlphaComponent(0.25)
    }

    private var stepperDividerTint: Color {
        if useSystemFormStyle { return Color(.separator) }
        if AppSkinLayout.active.readerSettings.isInk {
            return InkReader.hairline
        }
        return Color.white.opacity(0.16)
    }

    /// 紧凑托盘单元格数值区：透明底原生数值输入，点按原位编辑。
    private var valueControl: some View {
        ReaderInlineNumericTextField(
            text: $editText,
            allowsNegative: allowsNegative,
            allowsDecimal: effectiveAllowsDecimal,
            isDisabled: isDisabled,
            textColor: valueTextUIColor,
            tintColor: UIColor(useSystemFormStyle ? Color.accentColor : ReaderSettingsStyle.accent),
            accessibilityLabelText: "\(accessibilityLabelText ?? title)数值",
            accessibilityIdentifierText: "reader.typography.value.\(title)",
            onBeginEditing: handleBeginEditing,
            onTextChange: handleTextChange,
            onCommit: { handleCommitFromUser(keepFocusOnError: true) },
            onCancel: handleCancel,
            onEndEditingWithoutAction: handleBlurEndEditing
        )
    }

    var body: some View {
        Group {
        if compact {
            VStack(spacing: 4) {
                Text(title)
                    .appChromeFont(size: 11.5, weight: .medium)
                    .foregroundStyle(subtitleTint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                HStack(spacing: 2) {
                    ReaderStepperRepeatButton(
                        systemImage: "minus",
                        isEnabled: canDecrease,
                        tintColor: stepperIconUIColor,
                        disabledTintColor: stepperDisabledIconUIColor,
                        accessibilityLabelText: "减少\(accessibilityLabelText ?? title)",
                        accessibilityValueText: valueText,
                        onStep: { adjust(by: -step) },
                        onHoldStateChanged: handleStepperHoldChanged
                    )
                    .frame(width: 34, height: 34)
                    valueControl
                        .frame(width: 36, height: 36)
                    ReaderStepperRepeatButton(
                        systemImage: "plus",
                        isEnabled: canIncrease,
                        tintColor: stepperIconUIColor,
                        disabledTintColor: stepperDisabledIconUIColor,
                        accessibilityLabelText: "增加\(accessibilityLabelText ?? title)",
                        accessibilityValueText: valueText,
                        onStep: { adjust(by: step) },
                        onHoldStateChanged: handleStepperHoldChanged
                    )
                    .frame(width: 34, height: 34)
                }
                .frame(height: 36)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 9)
            .padding(.bottom, 8)
            .opacity(isDisabled ? 0.45 : 1)
        } else {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title)
                    .appChromeFont(size: 15, weight: .regular)
                    .foregroundStyle(titleTint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(width: max(labelWidth, 52), alignment: .leading)

                // 直接点数字原位编辑（无外框，仅保留 44pt 触控区与光标）
                ReaderInlineNumericTextField(
                    text: $editText,
                    allowsNegative: allowsNegative,
                    allowsDecimal: effectiveAllowsDecimal,
                    isDisabled: isDisabled,
                    textColor: valueTextUIColor,
                    tintColor: UIColor(useSystemFormStyle ? Color.accentColor : ReaderSettingsStyle.accent),
                    accessibilityLabelText: "\(accessibilityLabelText ?? title)数值",
                    accessibilityIdentifierText: "reader.typography.value.\(title)",
                    onBeginEditing: handleBeginEditing,
                    onTextChange: handleTextChange,
                    onCommit: { handleCommitFromUser(keepFocusOnError: true) },
                    onCancel: handleCancel,
                    onEndEditingWithoutAction: handleBlurEndEditing
                )
                .frame(width: 46, height: 44)
                .opacity(isDisabled ? 0.55 : 1)

                // [ − | ＋ ] continuous-repeat stepper capsule（宽度适中，保证触控高度 44pt）
                HStack(spacing: 0) {
                    ReaderStepperRepeatButton(
                        systemImage: "minus",
                        isEnabled: canDecrease,
                        tintColor: stepperIconUIColor,
                        disabledTintColor: stepperDisabledIconUIColor,
                        accessibilityLabelText: "减少\(accessibilityLabelText ?? title)",
                        accessibilityValueText: valueText,
                        onStep: { adjust(by: -step) },
                        onHoldStateChanged: handleStepperHoldChanged
                    )
                    .frame(width: 40, height: 44)

                    Rectangle()
                        .fill(stepperDividerTint)
                        .frame(width: 0.5, height: 16)

                    ReaderStepperRepeatButton(
                        systemImage: "plus",
                        isEnabled: canIncrease,
                        tintColor: stepperIconUIColor,
                        disabledTintColor: stepperDisabledIconUIColor,
                        accessibilityLabelText: "增加\(accessibilityLabelText ?? title)",
                        accessibilityValueText: valueText,
                        onStep: { adjust(by: step) },
                        onHoldStateChanged: handleStepperHoldChanged
                    )
                    .frame(width: 40, height: 44)
                }
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(stepperBackground)
                )
                .opacity(isDisabled ? 0.55 : 1)

                // 归零按钮放在步进器之后：出现或消失都不会影响数值与加减号的列对齐。
                if showsResetButton, let resetValue {
                    Button {
                        handleReset(to: resetValue)
                    } label: {
                        Text(resetTitle)
                            .appChromeFont(size: 12, weight: .medium)
                            .foregroundStyle(resetButtonTint)
                            .padding(.horizontal, 7)
                            .frame(minHeight: 28)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(resetButtonTint.opacity(0.14))
                            )
                            .frame(minWidth: 36, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("恢复\(accessibilityLabelText ?? title)为\(ReaderNumericInputValidator.format(resetValue, allowsDecimal: effectiveAllowsDecimal))")
                    .accessibilityIdentifier(resetAccessibilityIdentifier ?? "reader.typography.reset.\(title)")
                }

                Spacer(minLength: 0)
            }
            .frame(minHeight: 52)
            .contentShape(Rectangle())

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .appChromeFont(size: 11.5, weight: .regular)
                    .foregroundStyle(subtitleTint)
                    .lineLimit(1)
            }

            if let validationMessage {
                Text(validationMessage)
                    .appChromeFont(size: 11.5, weight: .medium)
                    .foregroundStyle(Color.red.opacity(0.92))
                    .lineLimit(1)
                    .padding(.bottom, 4)
                    .accessibilityIdentifier("reader.typography.validationError.\(title)")
            } else if let constraintHint, !constraintHint.isEmpty {
                Text(constraintHint)
                    .appChromeFont(size: 11.5, weight: .regular)
                    .foregroundStyle(subtitleTint)
                    .lineLimit(1)
                    .padding(.bottom, 4)
                    .accessibilityIdentifier("reader.typography.constraintHint.\(title)")
            }
        }
        }
        }
        .onAppear {
            editText = valueText
        }
        .onChangeCompat(of: effectiveValue) { newValue in
            if !isFieldFocused {
                editText = ReaderNumericInputValidator.format(newValue, allowsDecimal: effectiveAllowsDecimal)
                validationMessage = nil
            }
        }
        .onDisappear {
            guideHideTask?.cancel()
            inputCoordinator?.unregister(id: resolvedFieldID)
        }
        .accessibilityElement(children: .contain)
        .accessibilityValue(valueText)
    }

    private func handleBeginEditing() {
        isFieldFocused = true
        preEditValue = value
        editText = valueText
        validationMessage = nil
        onEditingChanged(true)
        onGuideChange?(true)
        inputCoordinator?.register(
            id: resolvedFieldID,
            commit: { handleCommitFromUser(keepFocusOnError: true) },
            cancel: { handleCancel() }
        )
    }

    private func handleTextChange(_ raw: String) {
        if ReaderNumericInputValidator.isPartialInput(raw, allowsNegative: allowsNegative, allowsDecimal: effectiveAllowsDecimal) {
            validationMessage = nil
            return
        }
        switch ReaderNumericInputValidator.parseAndValidate(
            raw,
            inputRange: effectiveInputRange,
            allowsDecimal: effectiveAllowsDecimal
        ) {
        case .success(let valid):
            validationMessage = nil
            if abs(valid - effectiveValue) > 1e-6 {
                onCommit(valid)
            }
        case .failure(let error):
            validationMessage = error.message
        }
    }

    private func handleCommitFromUser(keepFocusOnError: Bool) -> Bool {
        switch ReaderNumericInputValidator.parseAndValidate(
            editText,
            inputRange: effectiveInputRange,
            allowsDecimal: effectiveAllowsDecimal
        ) {
        case .success(let valid):
            validationMessage = nil
            if abs(valid - effectiveValue) > 1e-6 {
                AppHaptics.light()
                onCommit(valid)
            }
            editText = ReaderNumericInputValidator.format(valid, allowsDecimal: effectiveAllowsDecimal)
            isFieldFocused = false
            inputCoordinator?.unregister(id: resolvedFieldID)
            onEditingChanged(false)
            scheduleGuideDismiss()
            return true
        case .failure(let error):
            validationMessage = error.message
            if !keepFocusOnError {
                revertToPreEdit()
            }
            return false
        }
    }

    private func handleCancel() {
        revertToPreEdit()
        isFieldFocused = false
        inputCoordinator?.unregister(id: resolvedFieldID)
        onEditingChanged(false)
        onGuideChange?(false)
    }

    private func handleBlurEndEditing() {
        guard isFieldFocused else { return }
        isFieldFocused = false
        inputCoordinator?.unregister(id: resolvedFieldID)
        switch ReaderNumericInputValidator.parseAndValidate(
            editText,
            inputRange: effectiveInputRange,
            allowsDecimal: effectiveAllowsDecimal
        ) {
        case .success(let valid):
            validationMessage = nil
            if abs(valid - effectiveValue) > 1e-6 {
                onCommit(valid)
            }
            editText = ReaderNumericInputValidator.format(valid, allowsDecimal: effectiveAllowsDecimal)
        case .failure:
            revertToPreEdit()
        }
        onEditingChanged(false)
        scheduleGuideDismiss()
    }

    private func revertToPreEdit() {
        validationMessage = nil
        if abs(preEditValue - value) > 1e-6 {
            onCommit(preEditValue)
        }
        let formattedSource = displayValue != nil ? max(preEditValue, range.lowerBound) : preEditValue
        editText = ReaderNumericInputValidator.format(formattedSource, allowsDecimal: effectiveAllowsDecimal)
    }

    private func handleStepperHoldChanged(_ holding: Bool) {
        if holding {
            guideHideTask?.cancel()
            onEditingChanged(true)
            onGuideChange?(true)
        } else {
            onEditingChanged(false)
            scheduleGuideDismiss()
        }
    }

    private func scheduleGuideDismiss() {
        guideHideTask?.cancel()
        guard let onGuideChange else { return }
        guideHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled else { return }
            onGuideChange(false)
        }
    }

    private func handleReset(to target: Double) {
        guard !isDisabled else { return }
        if isFieldFocused {
            isFieldFocused = false
            inputCoordinator?.unregister(id: resolvedFieldID)
            #if canImport(UIKit)
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            #endif
            onEditingChanged(false)
        }
        let cleanTarget = abs(target) < 1e-6 ? 0 : target
        AppHaptics.light()
        validationMessage = nil
        onCommit(cleanTarget)
        editText = ReaderNumericInputValidator.format(cleanTarget, allowsDecimal: effectiveAllowsDecimal)
        guideHideTask?.cancel()
        onGuideChange?(true)
        scheduleGuideDismiss()
    }

    private func adjust(by delta: Double) {
        guard !isDisabled else { return }
        if isFieldFocused {
            // If user taps -/+ while editing, commit or clear focus cleanly
            _ = handleCommitFromUser(keepFocusOnError: false)
        }
        let next = ReaderNumericInputValidator.stepValue(
            effectiveValue,
            delta: delta,
            stepRange: range,
            inputRange: effectiveInputRange,
            step: step,
            allowsDecimal: effectiveAllowsDecimal
        )
        guard abs(next - effectiveValue) > 1e-6 else { return }
        AppHaptics.light()
        validationMessage = nil
        onCommit(next)
        editText = ReaderNumericInputValidator.format(next, allowsDecimal: effectiveAllowsDecimal)
        guideHideTask?.cancel()
        onGuideChange?(true)
        scheduleGuideDismiss()
    }
}

/// Native slider arbitration lets a vertical scroll cancel the control's touch.
/// Keep the thumb local to UIKit so expensive text previews cannot stall it.
private struct ReaderSettingsNativeSlider: UIViewRepresentable {
    let value: Double
    let isEnabled: Bool
    let onChange: (Double) -> Void
    let accessibilityLabelText: String
    let accessibilityValueText: String
    let previewInterval: TimeInterval
    let onEditingChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    /// 新版圆钮：白色实心圆 + 柔和投影。
    private static let inkThumb: UIImage = UIGraphicsImageRenderer(size: CGSize(width: 30, height: 30)).image { context in
        let rect = CGRect(x: 4, y: 3, width: 22, height: 22)
        context.cgContext.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 3,
                                    color: UIColor.black.withAlphaComponent(0.35).cgColor)
        UIColor.white.setFill()
        context.cgContext.fillEllipse(in: rect)
    }

    func makeUIView(context: Context) -> UISlider {
        let slider = UISlider()
        slider.minimumValue = 0
        slider.maximumValue = 1
        slider.minimumTrackTintColor = UIColor(ReadingChromeStyle.accent)
        slider.maximumTrackTintColor = AppSkinLayout.active.readerSettings.isInk
            ? UIColor.white.withAlphaComponent(0.14) : UIColor.black.withAlphaComponent(0.34)
        let thumb = AppSkinLayout.active.readerSettings.isInk ? Self.inkThumb : UIGraphicsImageRenderer(size: CGSize(width: 34, height: 34)).image { context in
            let rect = CGRect(x: 1, y: 1, width: 32, height: 32)
            UIColor(white: 0.33, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: rect)
            UIColor.white.withAlphaComponent(0.15).setStroke()
            context.cgContext.strokeEllipse(in: rect)
        }
        slider.setThumbImage(thumb, for: .normal)
        slider.setThumbImage(thumb, for: .highlighted)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.began(_:)), for: .touchDown)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.ended(_:)),
                         for: [.touchUpInside, .touchUpOutside, .touchCancel])
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return slider
    }

    func updateUIView(_ slider: UISlider, context: Context) {
        context.coordinator.parent = self
        let enabled = context.environment.isEnabled && isEnabled
        slider.isEnabled = enabled
        slider.alpha = enabled ? 1.0 : 0.45
        if !enabled && context.coordinator.isEditing {
            context.coordinator.isEditing = false
            onEditingChanged(false)
        }
        if !context.coordinator.isEditing { slider.value = Float(min(max(value, 0), 1)) }
        slider.accessibilityLabel = accessibilityLabelText
        slider.accessibilityValue = accessibilityValueText
    }

    static func dismantleUIView(_ slider: UISlider, coordinator: Coordinator) {
        coordinator.ended(slider)
    }

    final class Coordinator: NSObject {
        var parent: ReaderSettingsNativeSlider
        var isEditing = false
        private var lastPreviewTime: TimeInterval = 0
        init(_ parent: ReaderSettingsNativeSlider) { self.parent = parent }

        @objc func began(_ slider: UISlider) {
            guard slider.isEnabled, !isEditing else { return }
            isEditing = true
            lastPreviewTime = 0
            parent.onEditingChanged(true)
        }

        @objc func changed(_ slider: UISlider) {
            guard slider.isEnabled else { return }
            // VoiceOver changes arrive without a touch and commit immediately.
            let now = ProcessInfo.processInfo.systemUptime
            if !isEditing || parent.previewInterval == 0 || now - lastPreviewTime >= parent.previewInterval {
                lastPreviewTime = now
                parent.onChange(Double(slider.value))
            }
        }

        @objc func ended(_ slider: UISlider) {
            guard isEditing else { return }
            isEditing = false
            if slider.isEnabled {
                parent.onChange(Double(slider.value))
            }
            parent.onEditingChanged(false)
        }
    }
}

struct ReaderSettingsDivider: View {
    var body: some View {
        Rectangle()
            .fill(
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.46),
                        ReadingChromeStyle.onChrome(0.04),
                        Color.black.opacity(0.22)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .frame(height: 1)
    }
}

struct ReaderSettingsVerticalDivider: View {
    var body: some View {
        Rectangle()
            .fill(
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.52),
                        ReadingChromeStyle.subtleFill,
                        Color.black.opacity(0.34)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .frame(width: 1)
    }
}

enum ReaderSettingsStyle {
    /// 计算属性：皮肤切换后要读到新值（存储属性会冻结在第一次读取时）。
    static var accent: Color { ReadingChromeStyle.accent }

    /// 新版面板本身是墨玻璃卡片，内容不再铺实色底。
    static var panelBackground: Color {
        Color.skin(.readerPanelBackground)
    }

    static var controlBackground: Color {
        Color.skin(.readerPanelControl)
    }

    static var controlChromeBackground: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 0.28, green: 0.28, blue: 0.28),
                Color(red: 0.19, green: 0.19, blue: 0.19)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    static var accentGradient: Color {
        accent
    }

    static var thumbGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 0.38, green: 0.38, blue: 0.38),
                Color(red: 0.24, green: 0.24, blue: 0.24)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

struct ReaderThemeTextureView: View {
    let theme: ReaderThemeOption
    var isThumbnail = false

    var body: some View {
        let library = ReaderAppearanceLibrary.shared
        if let image = isThumbnail ? library.thumbnailImage(for: theme) : library.image(for: theme) {
            ReaderBackgroundImage(image: Image(uiImage: image),
                                  style: theme.backgroundStyle ?? (theme.shouldTileImage ? .tile : .fill))
        }
    }
}

struct ReaderBackgroundImage: View {
    let image: Image
    let style: ReaderBackgroundStyle

    var body: some View {
        GeometryReader { proxy in
            switch style {
            case .tile:
                image
                    .resizable(resizingMode: .tile)
                    .frame(width: proxy.size.width, height: proxy.size.height)
            case .fill:
                image
                    .resizable()
                    .scaledToFill()
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipped()
            case .stretch:
                image.resizable().frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
        .allowsHitTesting(false)
    }
}

extension View {
    @ViewBuilder
    func readerPersistentOverlaysHidden(_ hidden: Bool) -> some View {
        if #available(iOS 16.0, *) {
            persistentSystemOverlays(hidden ? .hidden : .visible)
        } else {
            self
        }
    }

}

struct ReaderToolbarActionButton: View {
    let title: String
    var assetName: String? = nil
    var systemImage: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    if let assetName {
                        Image(assetName)
                            .renderingMode(.template)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 22, height: 22)
                    } else if let systemImage {
                        Image(systemName: systemImage)
                            .appChromeFont(size: 21, weight: .regular)
                            .frame(width: 24, height: 24)
                    }
                }
                .frame(width: 32, height: 32)

                Text(title)
                    .appChromeFont(size: 12, weight: .regular)
            }
            .foregroundStyle(ReadingChromeStyle.onChrome(0.85))
            .frame(maxWidth: .infinity, minHeight: 66)
        }
        .buttonStyle(ReaderToolbarButtonStyle())
    }
}

struct ReaderToolbarTextButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .appChromeFont(size: 15, weight: isSelected ? .medium : .regular)
                .foregroundStyle(isSelected ? ReaderSettingsStyle.accent : ReadingChromeStyle.onChrome(0.58))
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(ReaderSettingsStyle.accent.opacity(isSelected ? 0.08 : 0))
        }.buttonStyle(ReaderToolbarButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// 排版面板顶部分段：正文 / 标题 / 页眉 / 页脚。
enum ReaderTypographySection: String, CaseIterable, Identifiable {
    case body
    case title
    case header
    case footer

    var id: String { rawValue }

    var title: String {
        switch self {
        case .body: return "正文"
        case .title: return "标题"
        case .header: return "页眉"
        case .footer: return "页脚"
        }
    }
}

struct ReaderTypographySectionPicker: View {
    @Binding var selection: ReaderTypographySection
    @Environment(\.colorScheme) private var inheritedScheme

    var body: some View {
        Picker("排版分区", selection: $selection) {
            ForEach(ReaderTypographySection.allCases) { section in
                Text(section.title).tag(section)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("reader.typography.sectionPicker")
        .environment(\.colorScheme, AppSkinBehavior.active.readerFollowsThemeColorScheme ? inheritedScheme : .dark)
    }
}

/// iOS 15-compatible wrapping horizontal chip container for footer multi-select toggles.
private struct ReaderFlowChipItem: Identifiable {
    let id: String
    let title: String
    let isSelected: Bool
    let accessibilityID: String
    let onToggle: () -> Void
}

private struct ReaderFlowChipHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct ReaderFlowChipContainer: View {
    let items: [ReaderFlowChipItem]
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 8

    @State private var measuredHeight: CGFloat = 44

    var body: some View {
        GeometryReader { geometry in
            generateContent(in: geometry.size.width)
                .background(
                    GeometryReader { contentGeo in
                        Color.clear.preference(key: ReaderFlowChipHeightKey.self, value: contentGeo.size.height)
                    }
                )
        }
        .frame(height: max(measuredHeight, 44))
        .onPreferenceChange(ReaderFlowChipHeightKey.self) { height in
            if height > 0, abs(height - measuredHeight) > 0.5 {
                measuredHeight = height
            }
        }
    }

    private func generateContent(in availableWidth: CGFloat) -> some View {
        var width: CGFloat = 0
        var height: CGFloat = 0
        let maxWidth = max(availableWidth, 120)

        return ZStack(alignment: .topLeading) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                chipButton(item)
                    .padding(.trailing, horizontalSpacing)
                    .padding(.bottom, verticalSpacing)
                    .alignmentGuide(.leading) { dimension in
                        if abs(width - dimension.width) > maxWidth {
                            width = 0
                            height -= dimension.height
                        }
                        let result = width
                        if index == items.count - 1 {
                            width = 0
                        } else {
                            width -= dimension.width
                        }
                        return result
                    }
                    .alignmentGuide(.top) { _ in
                        let result = height
                        if index == items.count - 1 {
                            height = 0
                        }
                        return result
                    }
            }
        }
    }

    private func chipButton(_ item: ReaderFlowChipItem) -> some View {
        let accent = ReaderSettingsStyle.accent
        let isInk = AppSkinLayout.active.readerSettings.isInk
        let unselectedFill = isInk ? InkReader.fill : ReadingChromeStyle.wellFill
        let unselectedText = isInk ? InkReader.text.opacity(0.82) : ReadingChromeStyle.onChrome(0.78)
        return Button {
            AppHaptics.selection()
            item.onToggle()
        } label: {
            HStack(spacing: 5) {
                if item.isSelected {
                    Image(systemName: "checkmark")
                        .appChromeFont(size: 11, weight: .bold)
                }
                Text(item.title)
                    .appChromeFont(size: 13.5, weight: item.isSelected ? .semibold : .regular)
                    .lineLimit(1)
            }
            .foregroundStyle(item.isSelected ? accent : unselectedText)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(
                Capsule(style: .continuous)
                    .fill(item.isSelected ? accent.opacity(0.15) : unselectedFill)
            )
            .overlay(
                Capsule(style: .continuous)
                    .stroke(item.isSelected ? accent.opacity(0.65) : Color.clear, lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(item.isSelected ? .isSelected : [])
        .accessibilityIdentifier(item.accessibilityID)
    }
}

/// Unified 4-tab draft controls for the typography editor (`正文` / `标题` / `页眉` / `页脚`).
/// Edits `draft` exclusively — never mutates persisted preferences directly.
private enum ReaderPageInfoModuleGroup: String, CaseIterable, Identifiable {
    case reading, progress, device

    var id: String { rawValue }

    var title: String {
        switch self {
        case .reading: return "阅读信息"
        case .progress: return "进度"
        case .device: return "设备"
        }
    }

    var kinds: [ReaderPageInfoModuleKind] {
        switch self {
        case .reading: return [.bookTitle, .chapterTitle]
        case .progress: return [.chapterPage, .chapterProgress, .bookPage, .bookProgress]
        case .device: return [.time, .batteryIcon, .batteryLevel]
        }
    }

    static func exampleText(for kind: ReaderPageInfoModuleKind) -> String {
        switch kind {
        case .bookTitle: return "红笺旧事"
        case .chapterTitle: return "第七章 山雨欲来"
        case .time: return "21:30"
        case .batteryIcon: return "电池图标"
        case .batteryLevel: return "86%"
        case .chapterPage: return "1/6"
        case .chapterProgress: return "16.7%"
        case .bookPage: return "37/420"
        case .bookProgress: return "36.8%"
        }
    }
}

private struct ReaderPageInfoSheetRoute: Identifiable {
    enum Mode {
        case picker(ReaderPageInfoSlot)
        case action(ReaderPageInfoSlot, ReaderPageInfoModuleKind)
    }
    let id = UUID()
    let mode: Mode
}

struct ReaderTypographyDraftControls: View {
    @Binding var draft: ReaderLayoutPreferences
    let section: ReaderTypographySection
    let theme: ReaderThemeOption
    let preferences: ReaderPreferencesStore
    var bookID: String? = nil
    var allowsDialogueHighlight: Bool = true
    var showDialogueHighlight: Bool = true
    var availableBodyHeight: CGFloat? = nil
    var referenceViewportSize: CGSize = CGSize(width: 390, height: 844)
    var referenceSafeAreaInsets: UIEdgeInsets = .zero
    var allowsDoubleColumn: Bool = false
    var isScrollMode: Bool = false
    @ObservedObject var inputCoordinator: ReaderNumericInputCoordinator
    var onAdjustingGuide: (ReaderPreviewGuideKind?) -> Void = { _ in }

    @Environment(\.colorScheme) private var inheritedScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var paywallFeature: PremiumFeature?
    @State private var premiumMessage: String?
    @State private var pageInfoSheetRoute: ReaderPageInfoSheetRoute? = nil

    private var groupCardBackground: Color {
        if AppSkinLayout.active.readerSettings.isInk {
            return InkReader.fill
        }
        return ReadingChromeStyle.onChrome(0.05)
    }

    private var anyFooterItemEnabled: Bool {
        draft.showTime || draft.showBatteryView || draft.showBatteryLabel
            || draft.showChapterProgress || draft.showBookProgress
    }

    /// 当前分区内最长标题的实测宽度（含缓冲）：所有行的标题列都用它，数值框与加减号因此纵向对齐。
    private var labelColumnWidth: CGFloat {
        let titles: [String]
        switch section {
        case .body:
            titles = ["字号", "粗体", "字重", "行距", "段距", "字距", "首行缩进", "左右边距", "上边距", "下边距"]
        case .title:
            titles = ["相对正文字号", "标题字重", "标题行距", "标题上间距", "标题下间距", "标题字距"]
        case .header, .footer:
            titles = ["字号", "字重", "上下边距跟随正文", "上边距", "下边距", "左右边距跟随正文", "左边距", "右边距"]
        }
        let font = UIFont.systemFont(ofSize: 15)
        let widest = titles.map {
            ceil(($0 as NSString).size(withAttributes: [.font: font]).width)
        }.max() ?? 52
        return max(52, widest + 8)
    }

    private var bodyMarginRanges: (top: ClosedRange<Double>, bottom: ClosedRange<Double>) {
        ReaderViewportLayout.effectiveBodyMarginRanges(
            for: draft,
            viewportSize: referenceViewportSize,
            safeAreaInsets: referenceSafeAreaInsets,
            allowsDoubleColumn: allowsDoubleColumn,
            isScroll: isScrollMode
        )
    }

    private var bodyTopMarginConstraintHint: String? {
        let lower = bodyMarginRanges.top.lowerBound
        if draft.topMargin < lower - 0.001 {
            return "已保留跨设备偏移，当前设备下限为 \(Int(lower.rounded()))（已贴边）"
        }
        return nil
    }

    private var bodyBottomMarginConstraintHint: String? {
        let lower = bodyMarginRanges.bottom.lowerBound
        if draft.bottomMargin < lower - 0.001 {
            return "已保留跨设备偏移，当前设备下限为 \(Int(lower.rounded()))（已贴边）"
        }
        return nil
    }

    private var headerTopRange: ClosedRange<Double> {
        ReaderViewportLayout.effectiveTitleTopRange(safeAreaTop: referenceSafeAreaInsets.top)
    }

    private var footerBottomRange: ClosedRange<Double> {
        ReaderViewportLayout.effectiveFooterBottomRange(safeAreaBottom: referenceSafeAreaInsets.bottom)
    }

    private var headerTopConstraintHint: String? {
        if draft.widgetTitleTop < headerTopRange.lowerBound - 0.001 {
            return "已保留跨设备偏移，当前设备下限为 \(Int(headerTopRange.lowerBound.rounded()))（已贴边）"
        }
        return nil
    }

    private var footerBottomConstraintHint: String? {
        if draft.widgetBottom < footerBottomRange.lowerBound - 0.001 {
            return "已保留跨设备偏移，当前设备下限为 \(Int(footerBottomRange.lowerBound.rounded()))（已贴边）"
        }
        return nil
    }

    private var referenceViewportLayout: ReaderViewportLayout {
        let resolvedSize = CGSize(
            width: referenceViewportSize.width.isFinite && referenceViewportSize.width > 0 ? referenceViewportSize.width : 390,
            height: referenceViewportSize.height.isFinite && referenceViewportSize.height > 0 ? referenceViewportSize.height : 844
        )
        return ReaderViewportLayout.make(
            for: draft,
            bounds: CGRect(origin: .zero, size: resolvedSize),
            safeAreaInsets: referenceSafeAreaInsets,
            allowsDoubleColumn: allowsDoubleColumn,
            isScroll: isScrollMode
        )
    }

    private var titleTopSpacingRanges: (step: ClosedRange<Double>, input: ClosedRange<Double>) {
        ReaderViewportLayout.effectiveTitleTopSpacingRanges(
            for: referenceViewportLayout,
            isScroll: isScrollMode
        )
    }

    private var titleSpacingConstraintHints: (top: String?, bottom: String?) {
        let referenceLayout = referenceViewportLayout
        let titleTopRanges = titleTopSpacingRanges
        let effectiveAvailableHeight: CGFloat
        if isScrollMode {
            effectiveAvailableHeight = (availableBodyHeight.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
                ?? referenceLayout.titleSpacingReferenceHeight
        } else {
            effectiveAvailableHeight = referenceLayout.titleSpacingReferenceHeight
        }
        let maxNegativeTop = isScrollMode ? 0 : referenceLayout.maxTitleUpwardShift
        let maxTotal = effectiveAvailableHeight > 0 ? Int(max(0, (effectiveAvailableHeight * 0.45).rounded(.down))) : 0
        let safeSpacings = ReaderTypographyLimits.safeTitleSpacings(
            top: draft.titleTopSpacing,
            bottom: draft.titleBottomSpacing,
            availableHeight: effectiveAvailableHeight > 0 ? effectiveAvailableHeight : nil,
            maxNegativeTopSpacing: maxNegativeTop
        )
        let topHint: String?
        if draft.titleTopSpacing < 0 {
            if isScrollMode {
                topHint = "连续滚动模式下负上间距不生效，当前实际生效 0（已保留原设置）"
            } else if draft.titleTopSpacing < titleTopRanges.step.lowerBound - 0.001 {
                topHint = "已保留跨设备设置 \(Int(draft.titleTopSpacing.rounded()))，当前页面下限为 \(Int(titleTopRanges.step.lowerBound.rounded()))（已贴顶）"
            } else {
                topHint = nil
            }
        } else if effectiveAvailableHeight > 0, Double(safeSpacings.top) < draft.titleTopSpacing - 0.5 {
            topHint = "当前页面实际生效约 \(Int(safeSpacings.top.rounded()))（正留白合计上限约 \(maxTotal)）"
        } else {
            topHint = nil
        }
        let bottomHint = effectiveAvailableHeight > 0 && Double(safeSpacings.bottom) < draft.titleBottomSpacing - 0.5
            ? "当前页面实际生效约 \(Int(safeSpacings.bottom.rounded()))（正留白合计上限约 \(maxTotal)）"
            : nil
        return (topHint, bottomHint)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch section {
            case .body:
                bodySection
            case .title:
                titleSection
            case .header:
                headerSection
            case .footer:
                footerSection
            }
        }
        .environment(\.readerTypographyLabelWidth, labelColumnWidth)
        .environment(\.colorScheme, AppSkinBehavior.active.readerFollowsThemeColorScheme ? inheritedScheme : .dark)
        .premiumPaywallSheet(feature: $paywallFeature)
        .alert("对话高亮", isPresented: Binding(get: { premiumMessage != nil }, set: { if !$0 { premiumMessage = nil } })) {
            Button("确定", role: .cancel) { premiumMessage = nil }
        } message: { Text(premiumMessage ?? "") }
        .sheet(item: $pageInfoSheetRoute) { route in
            pageInfoSheet(for: route)
                .readerNativeSheetPresentation(.half)
        }
    }

    // MARK: - Body Tab

    @ViewBuilder
    private var bodySection: some View {
        sectionHeader("排版算法")
        typesetStylePicker

        if showDialogueHighlight, let bookID {
            if allowsDialogueHighlight {
                sectionHeader("对话高亮")
                ReaderDialogueHighlightControls(preferences: preferences, bookID: bookID, theme: theme)
                Text("对话高亮修改后立即生效，不受「取消」影响")
                    .appChromeFont(size: 11.5)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.54))
                    .padding(.top, 6)
                    .accessibilityIdentifier("reader.dialogueHighlight.immediateNotice")
            } else {
                dialogueHighlightUpgrade
                    .padding(.top, 12)
            }
        }

        sectionHeader("正文对齐")
        Picker("正文对齐", selection: $draft.alignmentRaw) {
            Text("左对齐").tag(0)
            Text("居中").tag(1)
            Text("右对齐").tag(2)
            Text("两端对齐").tag(3)
        }
        .pickerStyle(.segmented)
        .padding(.bottom, 4)
        .accessibilityIdentifier("reader.typography.bodyAlignment")

        trayCard {
            draftRow("字号", value: draft.fontSize, range: ReaderTypographyLimits.fontSize, step: 1, compact: true, id: "body.fontSize") {
                draft.fontSize = $0
            }
            draftRow("字重", value: draft.fontWeight, range: ReaderTypographyLimits.fontWeight, step: 1, subtitle: draft.fontWeight == 0 ? nil : ReaderFontWeightResolver.weightDescription(for: draft.fontWeight), compact: true, id: "body.fontWeight") {
                draft.fontWeight = $0
            }
            draftRow("行距", value: draft.lineSpacing, range: ReaderTypographyLimits.lineSpacing, step: 1, compact: true, id: "body.lineSpacing") {
                draft.lineSpacing = $0
            }
        }
        draftToggleRow(
            "粗体",
            isOn: Binding(
                get: { draft.fontWeight >= 5 },
                set: { isOn in
                    let target: Double = isOn ? 5 : 0
                    if abs(draft.fontWeight - target) > 1e-6 { draft.fontWeight = target }
                }
            ),
            id: "reader.typography.body.bold"
        )
        trayCard {
            draftRow("段距", value: draft.paragraphSpacing, range: ReaderTypographyLimits.paragraphSpacing, step: 1, compact: true, id: "body.paragraphSpacing") {
                draft.paragraphSpacing = $0
            }
            draftRow("字距", value: draft.wordSpacing, range: ReaderTypographyLimits.wordSpacing, step: 0.5, allowsDecimal: true, compact: true, id: "body.wordSpacing") {
                draft.wordSpacing = $0
            }
            draftRow("首行缩进", value: draft.headIndentCharacters, range: ReaderTypographyLimits.headIndentCharacters, step: 1, compact: true, id: "body.headIndent") {
                draft.headIndentCharacters = $0
            }
        }
        trayCard {
            draftRow("左右边距", value: draft.horizontalPadding, range: ReaderTypographyLimits.horizontalPadding, step: 2, guide: .horizontalMargin, compact: true, id: "body.horizontalPadding") {
                draft.horizontalPadding = $0
            }
            draftRow("上边距", value: draft.topMargin, range: bodyMarginRanges.top, step: 1, customInputRange: bodyMarginRanges.top, constraintHint: bodyTopMarginConstraintHint, guide: .topMargin, resetValue: 0, resetAccessibilityIdentifier: "reader.body.topMargin.reset", compact: true, id: "body.topMargin") {
                draft.topMargin = $0
                draft.verticalPadding = $0
            }
            draftRow("下边距", value: draft.bottomMargin, range: bodyMarginRanges.bottom, step: 1, customInputRange: bodyMarginRanges.bottom, constraintHint: bodyBottomMarginConstraintHint, guide: .bottomMargin, resetValue: 0, resetAccessibilityIdentifier: "reader.body.bottomMargin.reset", compact: true, id: "body.bottomMargin") {
                draft.bottomMargin = $0
            }
        }
    }

    // MARK: - Title Tab

    @ViewBuilder
    private var titleSection: some View {
        sectionHeader("标题对齐")
        Picker("标题对齐", selection: $draft.titleAlignmentRaw) {
            Text("靠左").tag(0)
            Text("居中").tag(1)
            Text("靠右").tag(2)
        }
        .pickerStyle(.segmented)
        .padding(.bottom, 4)
        .accessibilityIdentifier("reader.typography.titleAlignment")

        trayCard {
            draftRow("相对正文字号", value: draft.titleFontSizeOffset, range: ReaderTypographyLimits.titleFontSizeOffset, step: 1, compact: true, id: "title.fontSizeOffset") {
                draft.titleFontSizeOffset = $0
            }
            draftRow("标题字重", value: draft.titleFontWeight, range: ReaderTypographyLimits.titleFontWeight, step: 1, compact: true, id: "title.fontWeight") {
                draft.titleFontWeight = $0
            }
            draftRow("标题行距", value: draft.titleLineSpacing, range: ReaderTypographyLimits.titleLineSpacing, step: 1, compact: true, id: "title.lineSpacing") {
                draft.titleLineSpacing = $0
            }
        }
        let titleSpacingHints = titleSpacingConstraintHints
        let titleTopRanges = titleTopSpacingRanges
        trayCard {
            draftRow("标题上间距", value: draft.titleTopSpacing, displayValue: max(draft.titleTopSpacing, titleTopRanges.step.lowerBound), range: titleTopRanges.step, step: ReaderTypographyLimits.titleSpacingStep, customInputRange: titleTopRanges.input, constraintHint: titleSpacingHints.top, guide: .titleTopSpacing, compact: true, id: "title.topSpacing") {
                draft.titleTopSpacing = $0
            }
            draftRow("标题下间距", value: draft.titleBottomSpacing, range: ReaderTypographyLimits.titleSpacingSlider, step: ReaderTypographyLimits.titleSpacingStep, customInputRange: ReaderTypographyLimits.titleSpacingInput, constraintHint: titleSpacingHints.bottom, guide: .titleBottomSpacing, compact: true, id: "title.bottomSpacing") {
                draft.titleBottomSpacing = $0
            }
            draftRow("标题字距", value: draft.titleWordSpacing, range: ReaderTypographyLimits.wordSpacing, step: 0.5, allowsDecimal: true, compact: true, id: "title.wordSpacing") {
                draft.titleWordSpacing = $0
            }
        }
    }

    // MARK: - Header Tab

    @ViewBuilder
    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("页眉模块")
                .appChromeFont(size: 13, weight: .semibold)
                .foregroundStyle(ReadingChromeStyle.onChrome(0.75))
            pageInfoSlotRow(slot: .headerLeading, sideTitle: "左侧")
            pageInfoSlotRow(slot: .headerTrailing, sideTitle: "右侧")
            if draft.pageInfoBars.headerIsEmpty {
                Text("未添加页眉模块，页眉区域已隐藏并释放正文上方留白")
                    .appChromeFont(size: 12)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.56))
                    .accessibilityIdentifier("reader.header.emptyNotice")
            } else {
                Text("同栏左右可直接拖拽换侧或移到末尾；移到页脚或跨栏请点模块选择。")
                    .appChromeFont(size: 11.5)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.5))
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(groupCardBackground)
        )
        .padding(.top, 8)

        if !draft.pageInfoBars.headerIsEmpty {
            trayCard {
                draftRow("字号", value: draft.headerFontSize, range: ReaderTypographyLimits.headerFontSize, step: 1, compact: true, id: "header.fontSize") {
                    draft.headerFontSize = $0
                }
                draftRow("字重", value: draft.headerFontWeight, range: ReaderTypographyLimits.headerFontWeight, step: 1, compact: true, id: "header.fontWeight") {
                    draft.headerFontWeight = $0
                }
                Color.clear.frame(maxWidth: .infinity)
            }
            draftToggleRow("上下边距跟随正文", isOn: $draft.headerVerticalFollowsBody, id: "reader.header.verticalFollowsBody")
            trayCard {
                draftRow("上边距", value: draft.headerVerticalFollowsBody ? draft.topMargin : draft.widgetTitleTop, range: draft.headerVerticalFollowsBody ? ReaderTypographyLimits.topMargin : headerTopRange, step: 1, isDisabled: draft.headerVerticalFollowsBody, compact: true, id: "header.widgetTitleTop") {
                    draft.widgetTitleTop = $0
                }
                draftRow("下边距", value: draft.headerVerticalFollowsBody ? draft.bottomMargin : draft.widgetTitleBottom, range: draft.headerVerticalFollowsBody ? ReaderTypographyLimits.bottomMargin : ReaderTypographyLimits.widgetVerticalSpacing, step: 1, isDisabled: draft.headerVerticalFollowsBody, compact: true, id: "header.widgetTitleBottom") {
                    draft.widgetTitleBottom = $0
                }
                Color.clear.frame(maxWidth: .infinity)
            }
            draftToggleRow("左右边距跟随正文", isOn: $draft.headerHorizontalFollowsBody, id: "reader.header.horizontalFollowsBody")
            trayCard {
                draftRow("左边距", value: draft.headerHorizontalFollowsBody ? draft.horizontalPadding : draft.widgetTitleLeft, range: ReaderTypographyLimits.widgetHorizontal, step: 1, isDisabled: draft.headerHorizontalFollowsBody, compact: true, id: "header.widgetTitleLeft") {
                    draft.widgetTitleLeft = $0
                }
                draftRow("右边距", value: draft.headerHorizontalFollowsBody ? draft.horizontalPadding : draft.widgetTitleRight, range: ReaderTypographyLimits.widgetHorizontal, step: 1, isDisabled: draft.headerHorizontalFollowsBody, compact: true, id: "header.widgetTitleRight") {
                    draft.widgetTitleRight = $0
                }
                Color.clear.frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: - Footer Tab

    @ViewBuilder
    private var footerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("页脚模块")
                .appChromeFont(size: 13, weight: .semibold)
                .foregroundStyle(ReadingChromeStyle.onChrome(0.75))
            pageInfoSlotRow(slot: .footerLeading, sideTitle: "左侧")
            pageInfoSlotRow(slot: .footerTrailing, sideTitle: "右侧")
            if draft.pageInfoBars.footerIsEmpty {
                Text("未添加页脚模块，页面底部留白已释放")
                    .appChromeFont(size: 12)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.56))
                    .accessibilityIdentifier("reader.footer.emptyNotice")
            } else {
                Text("同栏左右可直接拖拽换侧或移到末尾；移到页眉或跨栏请点模块选择。")
                    .appChromeFont(size: 11.5)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.5))
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(groupCardBackground)
        )
        .padding(.top, 8)

        if !draft.pageInfoBars.footerIsEmpty {
            trayCard {
                draftRow("字号", value: draft.footerFontSize, range: ReaderTypographyLimits.footerFontSize, step: 1, compact: true, id: "footer.fontSize") {
                    draft.footerFontSize = $0
                }
                draftRow("字重", value: draft.footerFontWeight, range: ReaderTypographyLimits.footerFontWeight, step: 1, compact: true, id: "footer.fontWeight") {
                    draft.footerFontWeight = $0
                }
                Color.clear.frame(maxWidth: .infinity)
            }
            draftToggleRow("上下边距跟随正文", isOn: $draft.footerVerticalFollowsBody, id: "reader.footer.verticalFollowsBody")
            trayCard {
                draftRow("上边距", value: draft.footerVerticalFollowsBody ? draft.topMargin : draft.widgetTop, range: draft.footerVerticalFollowsBody ? ReaderTypographyLimits.topMargin : ReaderTypographyLimits.widgetVerticalSpacing, step: 1, isDisabled: draft.footerVerticalFollowsBody, compact: true, id: "footer.widgetTop") {
                    draft.widgetTop = $0
                }
                draftRow("下边距", value: draft.footerVerticalFollowsBody ? draft.bottomMargin : draft.widgetBottom, range: draft.footerVerticalFollowsBody ? ReaderTypographyLimits.bottomMargin : footerBottomRange, step: 1, isDisabled: draft.footerVerticalFollowsBody, compact: true, id: "footer.widgetBottom") {
                    draft.widgetBottom = $0
                }
                Color.clear.frame(maxWidth: .infinity)
            }
            draftToggleRow("左右边距跟随正文", isOn: $draft.footerHorizontalFollowsBody, id: "reader.footer.horizontalFollowsBody")
            trayCard {
                draftRow("左边距", value: draft.footerHorizontalFollowsBody ? draft.horizontalPadding : draft.widgetLeft, range: ReaderTypographyLimits.widgetHorizontal, step: 1, isDisabled: draft.footerHorizontalFollowsBody, compact: true, id: "footer.widgetLeft") {
                    draft.widgetLeft = $0
                }
                draftRow("右边距", value: draft.footerHorizontalFollowsBody ? draft.horizontalPadding : draft.widgetRight, range: ReaderTypographyLimits.widgetHorizontal, step: 1, isDisabled: draft.footerHorizontalFollowsBody, compact: true, id: "footer.widgetRight") {
                    draft.widgetRight = $0
                }
                Color.clear.frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: - 页眉 / 页脚槽位编辑

    @ViewBuilder
    private func pageInfoSlotRow(slot: ReaderPageInfoSlot, sideTitle: String) -> some View {
        let kinds = draft.pageInfoBars[slot]
        HStack(alignment: .top, spacing: 8) {
            Text(sideTitle)
                .appChromeFont(size: 12, weight: .medium)
                .foregroundStyle(ReadingChromeStyle.onChrome(0.55))
                .frame(width: 30, alignment: .leading)
                .padding(.top, 8)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if kinds.isEmpty {
                        Text("空")
                            .appChromeFont(size: 12)
                            .foregroundStyle(ReadingChromeStyle.onChrome(0.42))
                            .frame(height: 32)
                            .padding(.horizontal, 6)
                    }
                    ForEach(kinds, id: \.self) { kind in
                        pageInfoChip(kind: kind, slot: slot)
                    }
                    Button {
                        AppHaptics.light()
                        pageInfoSheetRoute = ReaderPageInfoSheetRoute(mode: .picker(slot))
                    } label: {
                        Image(systemName: "plus")
                            .appChromeFont(size: 13, weight: .bold)
                            .foregroundStyle(ReaderSettingsStyle.accent)
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(ReadingChromeStyle.subtleFill))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("添加到\(slot.title)")
                    .accessibilityIdentifier("reader.pageInfo.add.\(slot.rawValue)")
                }
                .padding(.vertical, 2)
            }
            .onDrop(of: [.plainText], isTargeted: nil) { providers in
                handlePageInfoDrop(providers, target: slot)
            }
        }
    }

    private func pageInfoChip(kind: ReaderPageInfoModuleKind, slot: ReaderPageInfoSlot) -> some View {
        HStack(spacing: 0) {
            Button {
                AppHaptics.light()
                pageInfoSheetRoute = ReaderPageInfoSheetRoute(mode: .action(slot, kind))
            } label: {
                Text(kind.title)
                    .appChromeFont(size: 13, weight: .semibold)
                    .foregroundStyle(ReaderSettingsStyle.accent)
                    .padding(.leading, 10)
                    .padding(.trailing, 4)
                    .frame(height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                AppHaptics.light()
                withAnimation(reduceMotion ? nil : AppMotion.fast) {
                    draft.removePageInfoModule(kind, from: slot)
                }
            } label: {
                Image(systemName: "xmark")
                    .appChromeFont(size: 10, weight: .bold)
                    .foregroundStyle(ReaderSettingsStyle.accent.opacity(0.8))
                    .frame(width: 24, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除\(kind.title)")
        }
        .background(Capsule(style: .continuous).fill(ReaderSettingsStyle.accent.opacity(0.14)))
        .overlay(Capsule(style: .continuous).strokeBorder(ReaderSettingsStyle.accent.opacity(0.5), lineWidth: 1))
        .onDrag {
            NSItemProvider(object: "\(slot.rawValue)|\(kind.rawValue)" as NSString)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.pageInfo.chip.\(slot.rawValue).\(kind.rawValue)")
    }

    /// 同栏拖拽落点处理：只接受同一栏（页眉↔页眉、页脚↔页脚）的槽位；跨页眉/页脚由点击模块的菜单完成。
    private func handlePageInfoDrop(_ providers: [NSItemProvider], target: ReaderPageInfoSlot) -> Bool {
        guard let provider = providers.first else { return false }
        provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let payload = object as? NSString else { return }
            DispatchQueue.main.async {
                let parts = String(payload).split(separator: "|", maxSplits: 1).map(String.init)
                guard parts.count == 2,
                      let source = ReaderPageInfoSlot(rawValue: parts[0]),
                      let kind = ReaderPageInfoModuleKind(rawValue: parts[1]),
                      source.bar == target.bar else { return }
                withAnimation(reduceMotion ? nil : AppMotion.fast) {
                    if source == target {
                        draft.movePageInfoModuleToEnd(kind, in: target)
                    } else {
                        draft.movePageInfoModule(kind, from: source, to: target)
                    }
                }
            }
        }
        return true
    }

    @ViewBuilder
    private func pageInfoSheet(for route: ReaderPageInfoSheetRoute) -> some View {
        CompatibleNavigationRoot {
            VStack(spacing: 0) {
                AppChromeBar(title: pageInfoSheetTitle(route.mode), leading: {
                    Button("关闭") { pageInfoSheetRoute = nil }
                        .buttonStyle(AppPressableButtonStyle())
                        .appChromeFont(size: 16, weight: .regular)
                        .foregroundStyle(XiangseStyle.accent)
                        .frame(minWidth: 44, minHeight: AppControlMetrics.minimumTouchTarget)
                }, trailing: {
                    EmptyView()
                })
                List {
                    switch route.mode {
                    case .picker(let slot):
                        ForEach(ReaderPageInfoModuleGroup.allCases) { group in
                            Section(group.title) {
                                ForEach(group.kinds, id: \.self) { kind in
                                    pageInfoPickerRow(kind: kind, slot: slot)
                                }
                            }
                        }
                    case .action(let slot, let kind):
                        Section {
                            ForEach(ReaderPageInfoSlot.allCases) { target in
                                pageInfoMoveRow(kind: kind, source: slot, target: target)
                            }
                        }
                        Section {
                            Button(role: .destructive) {
                                AppHaptics.light()
                                draft.removePageInfoModule(kind, from: slot)
                                pageInfoSheetRoute = nil
                            } label: {
                                Label("移除", systemImage: "trash")
                            }
                            .accessibilityIdentifier("reader.pageInfo.remove")
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .tint(XiangseStyle.accent)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .hidesNavigationBarCompat(isNavigationRoot: true)
        }
        .tint(XiangseStyle.accent)
    }

    private func pageInfoSheetTitle(_ mode: ReaderPageInfoSheetRoute.Mode) -> String {
        switch mode {
        case .picker(let slot): return "添加到\(slot.title)"
        case .action(_, let kind): return kind.title
        }
    }

    private func pageInfoPickerRow(kind: ReaderPageInfoModuleKind, slot: ReaderPageInfoSlot) -> some View {
        let alreadyAdded = draft.pageInfoBars[slot].contains(kind)
        return Button {
            guard !alreadyAdded else { return }
            AppHaptics.light()
            draft.addPageInfoModule(kind, to: slot)
            pageInfoSheetRoute = nil
        } label: {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(kind.title).foregroundStyle(.primary)
                        if kind == .bookTitle {
                            Text("每章首页")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(XiangseStyle.accent)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(XiangseStyle.accent.opacity(0.14)))
                        }
                    }
                    Text("示例：\(ReaderPageInfoModuleGroup.exampleText(for: kind))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                if alreadyAdded {
                    Text("已在该侧").font(.caption).foregroundStyle(.secondary)
                } else {
                    Image(systemName: "plus").foregroundStyle(XiangseStyle.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(alreadyAdded)
        .accessibilityIdentifier("reader.pageInfo.picker.\(kind.rawValue)")
    }

    private func pageInfoMoveRow(kind: ReaderPageInfoModuleKind, source: ReaderPageInfoSlot, target: ReaderPageInfoSlot) -> some View {
        let isCurrent = source == target
        let occupied = !isCurrent && draft.pageInfoBars[target].contains(kind)
        return Button {
            guard !isCurrent, !occupied else { return }
            AppHaptics.light()
            draft.movePageInfoModule(kind, from: source, to: target)
            pageInfoSheetRoute = nil
        } label: {
            HStack {
                Text("移到\(target.title)").foregroundStyle(.primary)
                Spacer()
                if isCurrent {
                    Text("当前位置").font(.caption).foregroundStyle(.secondary)
                } else if occupied {
                    Text("该侧已有").font(.caption).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isCurrent || occupied)
        .accessibilityIdentifier("reader.pageInfo.move.\(target.rawValue)")
    }

    // MARK: - Helpers

    private var typesetStylePicker: some View {
        let current = draft.typesetStyle
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ForEach(ReaderTypesetStyle.allCases) { style in
                    let selected = current == style
                    Button {
                        guard !selected else { return }
                        AppHaptics.selection()
                        draft.typesetStyleRaw = style.rawValue
                    } label: {
                        Text(style.title)
                            .appChromeFont(size: 14, weight: selected ? .semibold : .regular)
                            .foregroundStyle(selected ? ReadingChromeStyle.accent : ReadingChromeStyle.onChrome(0.75))
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 40)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(selected ? ReadingChromeStyle.accent.opacity(0.14) : groupCardBackground)
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .stroke(selected ? ReadingChromeStyle.accent.opacity(0.6) : Color.clear, lineWidth: 1)
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                    .accessibilityIdentifier("reader.typesetStyle.\(style.rawValue)")
                }
            }
            Text(current.detail)
                .appChromeFont(size: 11.5)
                .foregroundStyle(ReadingChromeStyle.onChrome(0.5))
        }
        .padding(.bottom, 4)
        .animation(reduceMotion ? nil : AppMotion.fast, value: draft.typesetStyleRaw)
    }

    private var dialogueHighlightUpgrade: some View {
        Button {
            Task {
                do { try await PremiumGate.current?.requireResolved(.dialogueHighlight) }
                catch is CancellationError {}
                catch let required as PremiumRequiredError { paywallFeature = required.feature }
                catch { premiumMessage = error.localizedDescription }
            }
        } label: {
            HStack {
                Text("对话高亮")
                    .appChromeFont(size: 14, weight: .medium)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.88))
                Spacer()
                PremiumFeatureBadge()
            }
            .frame(minHeight: AppControlMetrics.minimumTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("reader.dialogueHighlight.pro")
    }

    /// 三列紧凑托盘壳子：标题在上、透明加减号夹定宽数字，与 HTML 定稿一致。
    private func trayCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 0) { content() }
            .padding(.horizontal, 4)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(groupCardBackground)
            )
            .padding(.top, 8)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .appChromeFont(size: 13, weight: .medium)
            .foregroundStyle(ReadingChromeStyle.onChrome(0.6))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 14)
            .padding(.bottom, 6)
    }

    private func draftToggleRow(_ title: String, isOn: Binding<Bool>, id: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .appChromeFont(size: 15, weight: .regular)
                .foregroundStyle(ReadingChromeStyle.onChrome(0.92))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: labelColumnWidth, alignment: .leading)
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(ReaderSettingsStyle.accent)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 48)
        .overlay(alignment: .bottom) { ReaderSettingsDivider() }
        .accessibilityIdentifier(id)
    }

    private func draftRow(
        _ title: String,
        value: Double,
        displayValue: Double? = nil,
        range: ClosedRange<Double>,
        step: Double,
        customInputRange: ClosedRange<Double>? = nil,
        allowsDecimal: Bool = false,
        subtitle: String? = nil,
        constraintHint: String? = nil,
        guide: ReaderPreviewGuideKind? = nil,
        resetValue: Double? = nil,
        resetAccessibilityIdentifier: String? = nil,
        isDisabled: Bool = false,
        showsDivider: Bool = true,
        compact: Bool = false,
        id: String,
        onCommit: @escaping (Double) -> Void
    ) -> some View {
        ReaderTypographyStepperRow(
            title: title,
            value: value,
            displayValue: displayValue,
            range: range,
            step: step,
            onCommit: onCommit,
            onEditingChanged: { _ in },
            customInputRange: customInputRange,
            allowsDecimal: allowsDecimal,
            subtitle: subtitle,
            inputCoordinator: inputCoordinator,
            fieldID: id,
            onGuideChange: guide.map { kind in
                { active in
                    onAdjustingGuide(active ? kind : nil)
                }
            },
            constraintHint: constraintHint,
            resetValue: resetValue,
            resetAccessibilityIdentifier: resetAccessibilityIdentifier,
            isDisabled: isDisabled,
            compact: compact
        )
        .overlay(alignment: .bottom) {
            if showsDivider && !compact {
                ReaderSettingsDivider()
            }
        }
    }
}

/// 小说页眉与漫画章节信息共用的可访问设置控件。
struct ReaderHeaderTypographyControls: View {
    @Binding var fontSize: Double
    @Binding var fontWeight: Double
    var title = "页眉章节标题"

    var body: some View {
        Stepper("\(title)字号：\(Int(ReaderPageHeaderStyle(fontSize: fontSize).fontSize))",
                value: $fontSize, in: ReaderPageHeaderStyle.fontSizeRange, step: 1)
            .accessibilityIdentifier("reader.header.fontSize")
        Picker("\(title)字重", selection: $fontWeight) {
            ForEach(-3...5, id: \.self) { weight in
                Text(ReaderFontWeightResolver.weightDescription(for: Double(weight))).tag(Double(weight))
            }
        }
        .accessibilityIdentifier("reader.header.fontWeight")
    }
}
