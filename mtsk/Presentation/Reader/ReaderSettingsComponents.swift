// Shared by online and local publication readers.
import SwiftUI
import UIKit
import UniformTypeIdentifiers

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
        if #available(iOS 16.4, *) {
            switch style {
            case .half:
                appThemeTint()
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(InkPaper.groupedCanvas)
            case .large:
                appThemeTint()
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(InkPaper.groupedCanvas)
            }
        } else if #available(iOS 16.0, *) {
            switch style {
            case .half:
                appThemeTint()
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            case .large:
                appThemeTint()
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
        } else {
            appThemeTint()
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

    /// 当前项在最近记录的第五位之后时，保留前四项并补上当前项。
    static func visibleCards(_ cards: [Self], selected: Int) -> [Self] {
        let limit = ReaderSettingsThemeStripLayout.maximumVisibleItems
        var visible = Array(cards.prefix(limit))
        if let active = cards.dropFirst(limit).first(where: { $0.theme.storageIndex == selected }) {
            visible[limit - 1] = active
        }
        return visible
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
    /// 快捷阅读设置兜底高度；实际由 `ReaderPanelShell(fitsContentHeight: true)` 按当前皮肤内容自适应。
    static let settingsIdealHeight: CGFloat = 440
}

/// 阅读设置首层摘要与展示文案格式化（在线与本地阅读器共用，避免两处重复映射）。
enum ReaderSettingsSummary {
    static func fontTitle(for normalizedFontName: String, in fontOptions: [ReaderFontOption]) -> String {
        fontOptions.first(where: { $0.fontName == normalizedFontName })?.title
            ?? ReaderFontOption.title(for: normalizedFontName)
    }

    static func typesetSummary(for style: ReaderTypesetStyle) -> String {
        style.title
    }

    static func pagingTitle(for turnPageType: Int) -> String {
        switch turnPageType {
        case 0: return "平移"
        case 1: return "仿真"
        case 2: return "上下"
        case 3: return "滚动"
        case MTSKReadPageContainer.paperTurnPageType: return "纸页"
        case MTSKReadPageContainer.lightWipeTurnPageType: return "微光"
        case MTSKReadPageContainer.waterRippleTurnPageType: return "水波纹"
        default: return "平移"
        }
    }

    static func gestureSummary(defaults: UserDefaults = .standard) -> String {
        let swipe = ReaderSwipeGestureConfiguration.current(defaults: defaults, scope: .reader)
        let boundCount = [swipe.up, swipe.down, swipe.left, swipe.right].filter { $0 != .none }.count
        if boundCount > 0 {
            return "已设\(boundCount)项"
        }
        let rawZones = defaults.string(forKey: ReaderTapZoneConfiguration.key) ?? ReaderTapZoneConfiguration.standard
        if ReaderTapZoneConfiguration(rawValue: rawZones).rawValue != ReaderTapZoneConfiguration.standard {
            return "自定义"
        }
        return "默认"
    }
}

struct ReaderQuickSettingsPanel: View {
    @Binding var fontSize: Double

    let brightness: Double
    let followsSystemBrightness: Bool
    let selectedTheme: ReaderThemeOption
    /// 当前实际生效背景的唯一存储索引（含纸张/我的图片/纯色）；nil 时回退 `selectedTheme.storageIndex`。
    var selectedThemeIndex: Int? = nil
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

    // MARK: 新中式雅致版首层直显信息与快捷回调（均带默认值，保持旧调用兼容）
    var currentFontTitle: String = String(localized: "系统默认")
    var appearanceMode: ReaderDayNightMode = .system
    var allowsFollowSystemAppearance: Bool = true
    var onSelectAppearanceMode: ((ReaderDayNightMode) -> Void)? = nil
    var typesetStyle: ReaderTypesetStyle = .classic
    var onSelectTypesetStyle: ((ReaderTypesetStyle) -> Void)? = nil
    var layoutSummary: String = "经典"
    var pagingSummary: String = "平移"
    var gestureSummary: String = "默认"
    var onClose: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 本次面板展示期间锁定首层 5 张纸卡顺序，避免点选后卡片在手指下跳位；日夜切换或从「全部」选入新主题时自动刷新。
    @State private var displayedPaperCards: [ReaderQuickThemeChoice] = []

    var body: some View {
        VStack(spacing: 14) {
            yajiPrimaryGroupCard

            if onSelectTypesetStyle != nil {
                yajiTypesetSection
            }

            yajiPaperSection

            yajiFooterNav
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
    }

    private var yajiPrimaryGroupCard: some View {
        VStack(spacing: 0) {
            yajiBrightnessRow
            Rectangle()
                .fill(InkReader.hairline)
                .frame(height: 0.5)
                .padding(.horizontal, 14)
            yajiSizeAndFontRow
        }
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(InkReader.fill)
        )
    }

    private var yajiBrightnessRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "sun.min")
                .appChromeFont(size: 15, weight: .medium)
                .foregroundStyle(InkReader.secondary)

            ReaderSettingsValueSlider(
                value: brightness,
                isEnabled: !followsSystemBrightness,
                onChange: { value in
                    guard !followsSystemBrightness else { return }
                    onBrightnessChange(value)
                },
                accessibilityLabelText: "亮度",
                accessibilityValueText: "\(Int((min(max(brightness, 0), 1) * 100).rounded()))%"
            )
            .disabled(followsSystemBrightness)
            .opacity(followsSystemBrightness ? 0.52 : 1)
            .frame(height: 32)
            .accessibilityIdentifier("reader.brightness.slider")

            Image(systemName: "sun.max")
                .appChromeFont(size: 17, weight: .medium)
                .foregroundStyle(InkReader.secondary)

            Button {
                AppHaptics.light()
                onFollowsSystemBrightnessChange(!followsSystemBrightness)
            } label: {
                Text("跟随系统")
                    .appChromeFont(size: 12.5, weight: followsSystemBrightness ? .semibold : .medium)
                    .foregroundStyle(followsSystemBrightness ? InkReader.accent : InkReader.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(
                        Capsule(style: .continuous)
                            .fill(followsSystemBrightness ? InkReader.accentSoft : InkReader.fillStrong)
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(followsSystemBrightness ? InkReader.accent.opacity(0.35) : Color.clear, lineWidth: 0.8)
                    )
                    .contentShape(Capsule())
            }
            .buttonStyle(InkReaderPressStyle())
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("跟随系统亮度")
            .accessibilityAddTraits(followsSystemBrightness ? .isSelected : [])
            .accessibilityIdentifier("reader.brightness.followSystem")

            if let onClose {
                Button {
                    AppHaptics.light()
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .appChromeFont(size: 12.5, weight: .semibold)
                        .foregroundStyle(InkReader.tertiary)
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(InkReaderPressStyle())
                .accessibilityLabel("关闭")
                .accessibilityIdentifier("reader.panel.close")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, onClose == nil ? 14 : 6)
        .frame(height: 50)
    }

    private var yajiSizeAndFontRow: some View {
        HStack(spacing: 0) {
            YajiQuickFontSizeControl(fontSize: $fontSize)
                .frame(maxWidth: .infinity)

            Rectangle()
                .fill(InkReader.hairline)
                .frame(width: 0.5, height: 24)

            Button {
                AppHaptics.light()
                onOpenFontSettings()
            } label: {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text("字体与字重")
                            .appChromeFont(size: 11.5, weight: .medium)
                            .foregroundStyle(InkReader.secondary)
                            .lineLimit(1)
                        Text(currentFontTitle)
                            .appChromeFont(size: 14.5, weight: .medium)
                            .foregroundStyle(InkReader.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .appChromeFont(size: 11.5, weight: .semibold)
                        .foregroundStyle(InkReader.tertiary)
                }
                .padding(.leading, 14)
                .padding(.trailing, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(InkReaderPressStyle())
            .accessibilityLabel("字体与字重，当前\(currentFontTitle)")
            .accessibilityIdentifier("reader.quickSettings.font")
        }
        .frame(height: 52)
    }

    private var yajiTypesetSection: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Text("排版模式")
                    .tracking(0.6)
                    .appChromeFont(size: 13.5, weight: .medium)
                    .foregroundStyle(InkReader.secondary)
                Spacer(minLength: 8)
                if let editingScopeNotice, !editingScopeNotice.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: isBookAppearanceEnabled ? "sparkles" : "slider.horizontal.3")
                            .appChromeFont(size: 10.5, weight: .medium)
                        Text(editingScopeNotice)
                            .appChromeFont(size: 11.5, weight: .medium)
                            .lineLimit(1)
                    }
                    .foregroundStyle(isBookAppearanceEnabled ? InkReader.accent : InkReader.secondary)
                    .padding(.horizontal, 9)
                    .frame(height: 24)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isBookAppearanceEnabled ? InkReader.accentSoft : InkReader.fill)
                    )
                    .accessibilityIdentifier("reader.quickSettings.scopeNotice")
                }
            }

            AppSegmentedControl(
                options: ReaderTypesetStyle.allCases.map { ($0, $0.title) },
                selection: Binding(
                    get: { typesetStyle },
                    set: { onSelectTypesetStyle?($0) }
                ),
                style: .readerChrome,
                height: 40,
                accessibilityIdentifier: "reader.quickSettings.typesetStyle"
            )
        }
    }

    private var activeThemeStorageIndex: Int {
        selectedThemeIndex ?? selectedTheme.storageIndex
    }

    private var yajiPaperSection: some View {
        let cards = themeChoices.filter { !$0.opensThemePanel }
        let rawQuickCards = ReaderQuickThemeChoice.visibleCards(cards, selected: activeThemeStorageIndex)
        let ordered = displayedPaperCards.compactMap { old in
            rawQuickCards.first { $0.theme.storageIndex == old.theme.storageIndex }
        }
        let quickCards = ordered.count == rawQuickCards.count ? ordered : rawQuickCards
        let allChoice = themeChoices.first(where: { $0.opensThemePanel })
        return VStack(spacing: 11) {
            HStack(spacing: 8) {
                Text("阅读背景")
                    .tracking(0.6)
                    .appChromeFont(size: 13.5, weight: .medium)
                    .foregroundStyle(InkReader.secondary)
                Spacer(minLength: 8)
                if let onSelectAppearanceMode {
                    yajiModeMiniSegmented(onSelect: onSelectAppearanceMode)
                }
            }

            HStack(alignment: .top, spacing: 9) {
                ForEach(quickCards) { choice in
                    yajiPaperCard(choice: choice, isSelected: choice.theme.storageIndex == activeThemeStorageIndex)
                }
                if let allChoice {
                    yajiAllPaperCard(choice: allChoice)
                }
            }
        }
        .onAppear {
            syncDisplayedPaperCards(with: rawQuickCards, force: displayedPaperCards.isEmpty)
        }
        .onChangeCompat(of: rawQuickCards.map(\.theme.storageIndex)) { _ in
            syncDisplayedPaperCards(with: rawQuickCards, force: false)
        }
        .onChangeCompat(of: activeThemeStorageIndex) { _ in
            syncDisplayedPaperCards(with: rawQuickCards, force: false)
        }
        .onChangeCompat(of: selectedTheme.isDark) { _ in
            syncDisplayedPaperCards(with: rawQuickCards, force: true)
        }
    }

    private func syncDisplayedPaperCards(with incoming: [ReaderQuickThemeChoice], force: Bool) {
        if force || displayedPaperCards.isEmpty {
            displayedPaperCards = incoming
            return
        }
        let currentSet = Set(displayedPaperCards.map(\.theme.storageIndex))
        let incomingSet = Set(incoming.map(\.theme.storageIndex))
        if currentSet != incomingSet || !currentSet.contains(activeThemeStorageIndex) {
            displayedPaperCards = incoming
        }
    }

    private var selectedModeFill: Color {
        ReaderChromeAppearanceKind.active.usesInkLayout ? InkPaper.surface : ReadingChromeStyle.onChrome(0.16)
    }

    private func yajiModeMiniSegmented(onSelect: @escaping (ReaderDayNightMode) -> Void) -> some View {
        let modes: [(mode: ReaderDayNightMode, label: String, icon: String)] = allowsFollowSystemAppearance
            ? [(.day, "日间", "sun.max"), (.night, "夜间", "moon"), (.system, "自动", "circle.lefthalf.filled")]
            : [(.day, "日间", "sun.max"), (.night, "夜间", "moon")]
        let displayedMode: ReaderDayNightMode = (!allowsFollowSystemAppearance && appearanceMode == .system) ? .day : appearanceMode
        return HStack(spacing: 2) {
            ForEach(modes, id: \.mode) { item in
                let isSelected = displayedMode == item.mode
                Button {
                    AppHaptics.selection()
                    onSelect(item.mode)
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: item.icon)
                            .appChromeFont(size: 11, weight: .medium)
                        Text(item.label)
                            .appChromeFont(size: 12, weight: isSelected ? .semibold : .medium)
                    }
                    .foregroundStyle(isSelected ? InkReader.text : InkReader.secondary)
                    .padding(.horizontal, 9)
                    .frame(height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isSelected ? selectedModeFill : Color.clear)
                            .shadow(color: isSelected ? Color.black.opacity(0.08) : .clear, radius: 2, x: 0, y: 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(InkReaderPressStyle())
                .accessibilityLabel(item.mode.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(InkReader.fill)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.appearance.mode")
    }

    private func yajiPaperCard(choice: ReaderQuickThemeChoice, isSelected: Bool) -> some View {
        Button {
            AppHaptics.selection()
            onThemeSelect(choice)
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    choice.theme.fallbackBackgroundColor
                    ReaderThemeTextureView(theme: choice.theme, isThumbnail: true)
                        .opacity(choice.theme.effectiveImageOpacity)
                    Text("文")
                        .appChromeFont(size: 16.5, weight: .medium)
                        .foregroundStyle(choice.theme.textColor)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(isSelected ? InkReader.accent : ReadingChromeStyle.onChrome(0.14), lineWidth: isSelected ? 1.6 : 0.6)
                )
                .padding(2.5)

                .overlay(alignment: .topTrailing) {
                    if isSelected {
                        Image(systemName: "checkmark")
                            .appChromeFont(size: 7.5, weight: .bold)
                            .foregroundStyle(.white)
                            .frame(width: 14, height: 14)
                            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(InkReader.accent))
                            .padding(5)
                    } else if choice.theme.requiresProWallpaper {
                        PremiumLockedBadge(.readerWallpaper)
                    }
                }
                .animation(reduceMotion ? nil : InkReader.selectSpring, value: isSelected)

                Text(choice.title)
                    .appChromeFont(size: 12, weight: isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? InkReader.text : InkReader.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(InkReaderPressStyle())
        .accessibilityLabel("\(choice.title)主题")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func yajiAllPaperCard(choice: ReaderQuickThemeChoice) -> some View {
        Button {
            AppHaptics.light()
            onThemeSelect(choice)
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    Image(systemName: "square.grid.2x2")
                        .appChromeFont(size: 16, weight: .medium)
                        .foregroundStyle(InkReader.secondary.opacity(0.8))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(InkReader.hairline, style: StrokeStyle(lineWidth: 1, dash: [3.5, 2.5]))
                )
                .padding(2.5)

                Text("全部")
                    .appChromeFont(size: 12, weight: .regular)
                    .foregroundStyle(InkReader.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(InkReaderPressStyle())
        .accessibilityLabel("更多主题")
    }

    private var yajiFooterNav: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(InkReader.hairline)
                .frame(height: 0.5)
                .padding(.horizontal, -4)
                .padding(.bottom, 8)

            HStack(spacing: 0) {
                yajiFootItem(
                    icon: "slider.horizontal.3",
                    title: "排版",
                    summary: layoutSummary,
                    action: onOpenLayoutSettings
                )
                Rectangle().fill(InkReader.hairline).frame(width: 0.5, height: 18)
                yajiFootItem(
                    icon: "book.pages",
                    title: "翻页",
                    summary: pagingSummary,
                    action: onOpenPageSettings
                )
                Rectangle().fill(InkReader.hairline).frame(width: 0.5, height: 18)
                yajiFootItem(
                    icon: "hand.tap",
                    title: "手势",
                    summary: gestureSummary,
                    action: onOpenMoreSettings
                )
            }
        }
    }

    private func yajiFootItem(
        icon: String,
        title: String,
        summary: String,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            AppHaptics.light()
            action()
        } label: {
            VStack(spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: icon)
                    Text(title)
                }
                .appChromeFont(size: 14.5, weight: .medium)
                .foregroundStyle(InkReader.text)
                Text(summary)
                    .appChromeFont(size: 12, weight: .regular)
                    .foregroundStyle(InkReader.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(InkReaderPressStyle())
        .accessibilityLabel("\(title)，当前\(summary)")
    }

}

/// 新中式首层面板专用字号步进控件：左 A− / 中字号（点按可原位输入并钳制）/ 右 A+，统一使用应用 chrome 字体。
private struct YajiQuickFontSizeControl: View {
    @Binding var fontSize: Double

    @State private var editingText: String?
    @FocusState private var fieldFocused: Bool

    private let range = ReaderTypographyLimits.fontSize
    private var formattedValue: String { "\(Int(fontSize.rounded()))" }
    private var canDecrease: Bool { fontSize > range.lowerBound + 0.0001 }
    private var canIncrease: Bool { fontSize < range.upperBound - 0.0001 }

    private func apply(_ raw: Double) {
        let next = min(max(raw.rounded(), range.lowerBound), range.upperBound)
        guard abs(next - fontSize) > 1e-6 else { return }
        AppHaptics.light()
        fontSize = next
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
        HStack(spacing: 0) {
            Button {
                apply(fontSize - 1)
            } label: {
                Text("A−")
                    .appChromeFont(size: 17, weight: .medium)
                    .foregroundStyle(InkReader.text.opacity(canDecrease ? 1 : 0.28))
                    .frame(width: 48, height: 50)
                    .contentShape(Rectangle())
            }
            .buttonStyle(InkReaderPressStyle())
            .disabled(!canDecrease)
            .accessibilityLabel("减小字号")
            .accessibilityIdentifier("reader.quickSettings.fontSize.decrease")

            Spacer(minLength: 0)

            if editingText != nil {
                TextField("", text: Binding(
                    get: { editingText ?? formattedValue },
                    set: { editingText = $0 }
                ))
                .focused($fieldFocused)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
                .appChromeFont(size: 17, weight: .semibold)
                .foregroundStyle(InkReader.text)
                .frame(width: 46, height: 34)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(InkReader.accentSoft))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(InkReader.accent, lineWidth: 1.2))
                .onSubmit { commitEditing() }
                .onChangeCompat(of: fieldFocused) { focused in
                    if !focused { commitEditing() }
                }
                .accessibilityLabel("字号，可直接输入")
                .accessibilityIdentifier("reader.quickSettings.fontSize.input")
            } else {
                Button {
                    startEditing()
                } label: {
                    Text(formattedValue)
                        .appChromeFont(size: 17, weight: .semibold)
                        .foregroundStyle(InkReader.text)
                        .monospacedDigit()
                        .frame(minWidth: 38, minHeight: 46)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("字号 \(formattedValue)")
                .accessibilityHint("轻点可直接输入数值")
                .accessibilityIdentifier("reader.quickSettings.fontSize.value")
            }

            Spacer(minLength: 0)

            Button {
                apply(fontSize + 1)
            } label: {
                Text("A+")
                    .appChromeFont(size: 17, weight: .medium)
                    .foregroundStyle(InkReader.text.opacity(canIncrease ? 1 : 0.28))
                    .frame(width: 48, height: 50)
                    .contentShape(Rectangle())
            }
            .buttonStyle(InkReaderPressStyle())
            .disabled(!canIncrease)
            .accessibilityLabel("增大字号")
            .accessibilityIdentifier("reader.quickSettings.fontSize.increase")
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.quickSettings.fontSize")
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

    var body: some View {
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
    /// 排版工作台舒展滑块行模式：上方「标题 + 步进数值」，下方顺滑原生滑块。
    var showsSlider: Bool = false

    @State private var editText: String = ""
    @State private var isFieldFocused: Bool = false
    @State private var preEditValue: Double = 0
    @State private var activeSliderValue: Double? = nil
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
        guard !isDisabled, let resetValue else { return false }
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
            tintColor: UIColor(useSystemFormStyle ? AppPalette.interactiveAccent : ReaderSettingsStyle.accent),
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
        if showsSlider {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(title)
                        .appChromeFont(size: 13.5, weight: .medium)
                        .foregroundStyle(titleTint)
                        .lineLimit(1)

                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .appChromeFont(size: 11, weight: .medium)
                            .foregroundStyle(resetButtonTint)
                            .padding(.horizontal, 6)
                            .frame(height: 20)
                            .background(Capsule(style: .continuous).fill(resetButtonTint.opacity(0.12)))
                            .lineLimit(1)
                    }

                    if showsResetButton, let resetValue {
                        Button {
                            handleReset(to: resetValue)
                        } label: {
                            Text(resetTitle)
                                .appChromeFont(size: 11, weight: .medium)
                                .foregroundStyle(resetButtonTint)
                                .padding(.horizontal, 6)
                                .frame(minHeight: 22)
                                .background(Capsule(style: .continuous).fill(resetButtonTint.opacity(0.12)))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("恢复\(accessibilityLabelText ?? title)为\(ReaderNumericInputValidator.format(resetValue, allowsDecimal: effectiveAllowsDecimal))")
                        .accessibilityIdentifier(resetAccessibilityIdentifier ?? "reader.typography.reset.\(title)")
                    }

                    Spacer(minLength: 4)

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
                        .frame(width: 30, height: 32)
                        valueControl
                            .frame(width: 40, height: 32)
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
                        .frame(width: 30, height: 32)
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(stepperBackground.opacity(0.65))
                    )
                }

                if !isDisabled,
                   range.lowerBound.isFinite,
                   range.upperBound.isFinite,
                   range.upperBound > range.lowerBound,
                   step > 0 {
                    Slider(
                        value: Binding(
                            get: {
                                let raw = activeSliderValue ?? effectiveValue
                                return min(max(raw, range.lowerBound), range.upperBound)
                            },
                            set: { raw in
                                activeSliderValue = raw
                                let stepped = (raw / step).rounded() * step
                                let rounded = effectiveAllowsDecimal
                                    ? ReaderTypographyLimits.roundedOneDecimal(stepped)
                                    : stepped.rounded()
                                let clamped = min(max(rounded, range.lowerBound), range.upperBound)
                                guard abs(clamped - value) > 1e-6 else { return }
                                validationMessage = nil
                                editText = ReaderNumericInputValidator.format(clamped, allowsDecimal: effectiveAllowsDecimal)
                                onCommit(clamped)
                            }
                        ),
                        in: range,
                        onEditingChanged: { editing in
                            if editing {
                                activeSliderValue = effectiveValue
                                if isFieldFocused {
                                    _ = handleCommitFromUser(keepFocusOnError: false)
                                } else {
                                    _ = inputCoordinator?.commitActiveField()
                                }
                            } else {
                                activeSliderValue = nil
                            }
                            onEditingChanged(editing)
                            onGuideChange?(editing)
                        }
                    )
                    .tint(resetButtonTint)
                    .accessibilityLabel(accessibilityLabelText ?? title)
                    .accessibilityValue(valueText)
                }

                if let validationMessage {
                    Text(validationMessage)
                        .appChromeFont(size: 11.5, weight: .medium)
                        .foregroundStyle(Color.red.opacity(0.92))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("reader.typography.validationError.\(title)")
                } else if let constraintHint, !constraintHint.isEmpty {
                    Text(constraintHint)
                        .appChromeFont(size: 11.5, weight: .regular)
                        .foregroundStyle(subtitleTint)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("reader.typography.constraintHint.\(title)")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .opacity(isDisabled ? 0.45 : 1)
        } else {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title)
                    .appChromeFont(size: 15, weight: .regular)
                    .foregroundStyle(titleTint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(width: 52, alignment: .leading)

                // 直接点数字原位编辑（无外框，仅保留 44pt 触控区与光标）
                ReaderInlineNumericTextField(
                    text: $editText,
                    allowsNegative: allowsNegative,
                    allowsDecimal: effectiveAllowsDecimal,
                    isDisabled: isDisabled,
                    textColor: valueTextUIColor,
                    tintColor: UIColor(useSystemFormStyle ? AppPalette.interactiveAccent : ReaderSettingsStyle.accent),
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

/// 日间 / 夜间背景槽位共用的小尺寸纸样缩略图：按自身明暗自适应内描边，避免深浅背景在深/浅底色上产生视觉大小差。
struct ReaderAppearanceSlotThumbnail: View {
    let option: ReaderThemeOption
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat
    let fontSize: CGFloat

    private var borderColor: Color {
        option.isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.18)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            option.fallbackBackgroundColor
            ReaderThemeTextureView(theme: option, isThumbnail: true)
                .opacity(option.effectiveImageOpacity)
            Text("文")
                .appChromeFont(size: fontSize, weight: .medium)
                .foregroundStyle(option.textColor)
        }
        .frame(width: width, height: height)
        .clipShape(shape)
        .overlay(shape.strokeBorder(borderColor, lineWidth: 0.75))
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
}

struct ReaderTypographyDraftControls: View {
    @Binding var draft: ReaderLayoutPreferences
    let section: ReaderTypographySection
    var availableBodyHeight: CGFloat? = nil
    var referenceViewportSize: CGSize = CGSize(width: 390, height: 844)
    var referenceSafeAreaInsets: UIEdgeInsets = .zero
    var allowsDoubleColumn: Bool = false
    var isScrollMode: Bool = false
    var showsTypesetStylePicker: Bool = true
    @ObservedObject var inputCoordinator: ReaderNumericInputCoordinator
    var onAdjustingGuide: (ReaderPreviewGuideKind?) -> Void = { _ in }

    @Environment(\.colorScheme) private var inheritedScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var activeHeaderSlot: ReaderPageInfoSlot = .headerLeading
    @State private var activeFooterSlot: ReaderPageInfoSlot = .footerLeading

    private var isInk: Bool {
        AppSkinLayout.active.readerSettings.isInk
    }

    private var groupCardBackground: Color {
        isInk ? InkReader.fill : ReadingChromeStyle.onChrome(0.05)
    }

    private var cardHairline: Color {
        isInk ? InkReader.hairline : ReadingChromeStyle.onChrome(0.10)
    }

    private var accentColor: Color {
        isInk ? InkReader.accent : ReaderSettingsStyle.accent
    }

    private var primaryTextColor: Color {
        isInk ? InkReader.text : ReadingChromeStyle.onChrome(0.92)
    }

    private var secondaryTextColor: Color {
        isInk ? InkReader.secondary : ReadingChromeStyle.onChrome(0.58)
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
        VStack(alignment: .leading, spacing: 16) {
            switch section {
            case .body:
                bodySection
            case .title:
                titleSection
            case .header:
                zeroModalBarSection(isHeader: true)
            case .footer:
                zeroModalBarSection(isHeader: false)
            }
        }
        .environment(\.colorScheme, AppSkinBehavior.active.readerFollowsThemeColorScheme ? inheritedScheme : .dark)
    }

    // MARK: - Body Tab

    @ViewBuilder
    private var bodySection: some View {
        if showsTypesetStylePicker {
            typesetStylePicker
        }

        AppSegmentedControl(
            options: [(0, "左对齐"), (1, "居中"), (2, "右对齐"), (3, "两端对齐")],
            selection: $draft.alignmentRaw,
            style: .readerChrome,
            accessibilityIdentifier: "reader.typography.bodyAlignment"
        )

        headIndentInlineCard

        sectionGroup(title: "文字与间距") {
            sliderGroupCard {
                draftSliderRow("字号", value: draft.fontSize, range: ReaderTypographyLimits.fontSize, step: 1, id: "body.fontSize") {
                    draft.fontSize = $0
                }
                cardDivider
                draftSliderRow(
                    "字重",
                    value: draft.fontWeight,
                    range: ReaderTypographyLimits.fontWeight,
                    step: 1,
                    subtitle: ReaderFontWeightResolver.weightDescription(for: draft.fontWeight),
                    id: "body.fontWeight"
                ) {
                    draft.fontWeight = $0
                }
                cardDivider
                draftSliderRow("行距", value: draft.lineSpacing, range: ReaderTypographyLimits.lineSpacing, step: 1, id: "body.lineSpacing") {
                    draft.lineSpacing = $0
                }
                cardDivider
                draftSliderRow("段距", value: draft.paragraphSpacing, range: ReaderTypographyLimits.paragraphSpacing, step: 1, id: "body.paragraphSpacing") {
                    draft.paragraphSpacing = $0
                }
                cardDivider
                draftSliderRow("字距", value: draft.wordSpacing, range: ReaderTypographyLimits.wordSpacing, step: 0.5, allowsDecimal: true, id: "body.wordSpacing") {
                    draft.wordSpacing = $0
                }
            }
        }

        sectionGroup(title: "页面边距") {
            sliderGroupCard {
                draftSliderRow("左右边距", value: draft.horizontalPadding, range: ReaderTypographyLimits.horizontalPadding, step: 2, guide: .horizontalMargin, id: "body.horizontalPadding") {
                    draft.horizontalPadding = $0
                }
                cardDivider
                draftSliderRow(
                    "上边距",
                    value: draft.topMargin,
                    range: bodyMarginRanges.top,
                    step: 1,
                    customInputRange: bodyMarginRanges.top,
                    constraintHint: bodyTopMarginConstraintHint,
                    guide: .topMargin,
                    resetValue: 0,
                    resetAccessibilityIdentifier: "reader.body.topMargin.reset",
                    id: "body.topMargin"
                ) {
                    draft.topMargin = $0
                    draft.verticalPadding = $0
                }
                cardDivider
                draftSliderRow(
                    "下边距",
                    value: draft.bottomMargin,
                    range: bodyMarginRanges.bottom,
                    step: 1,
                    customInputRange: bodyMarginRanges.bottom,
                    constraintHint: bodyBottomMarginConstraintHint,
                    guide: .bottomMargin,
                    resetValue: 0,
                    resetAccessibilityIdentifier: "reader.body.bottomMargin.reset",
                    id: "body.bottomMargin"
                ) {
                    draft.bottomMargin = $0
                }
            }
        }
    }

    private var headIndentInlineCard: some View {
        let range = ReaderTypographyLimits.headIndentCharacters
        let current = Int(draft.headIndentCharacters.rounded())
        let canDec = draft.headIndentCharacters > range.lowerBound + 0.001
        let canInc = draft.headIndentCharacters < range.upperBound - 0.001
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("首行缩进")
                    .appChromeFont(size: 13.5, weight: .medium)
                    .foregroundStyle(primaryTextColor)
                Text("按字符数设置缩进")
                    .appChromeFont(size: 11)
                    .foregroundStyle(secondaryTextColor)
            }
            Spacer(minLength: 8)
            HStack(spacing: 0) {
                Button {
                    AppHaptics.light()
                    draft.headIndentCharacters = max(range.lowerBound, draft.headIndentCharacters - 1)
                } label: {
                    Image(systemName: "minus")
                        .appChromeFont(size: 12, weight: .semibold)
                        .foregroundStyle(primaryTextColor.opacity(canDec ? 1 : 0.28))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canDec)
                .accessibilityLabel("减少首行缩进")

                Text("\(current)字")
                    .appChromeFont(size: 13.5, weight: .semibold)
                    .foregroundStyle(primaryTextColor)
                    .monospacedDigit()
                    .frame(minWidth: 38)

                Button {
                    AppHaptics.light()
                    draft.headIndentCharacters = min(range.upperBound, draft.headIndentCharacters + 1)
                } label: {
                    Image(systemName: "plus")
                        .appChromeFont(size: 12, weight: .semibold)
                        .foregroundStyle(primaryTextColor.opacity(canInc ? 1 : 0.28))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canInc)
                .accessibilityLabel("增加首行缩进")
            }
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(isInk ? InkReader.fillStrong : Color.white.opacity(0.12)))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(groupCardBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.typography.value.首行缩进")
    }

    // MARK: - Title Tab

    @ViewBuilder
    private var titleSection: some View {
        AppSegmentedControl(
            options: [(0, "靠左对齐"), (1, "居中对齐"), (2, "靠右对齐")],
            selection: $draft.titleAlignmentRaw,
            style: .readerChrome,
            accessibilityIdentifier: "reader.typography.titleAlignment"
        )

        let titleSpacingHints = titleSpacingConstraintHints
        let titleTopRanges = titleTopSpacingRanges
        sliderGroupCard {
            draftSliderRow("字号偏移", value: draft.titleFontSizeOffset, range: ReaderTypographyLimits.titleFontSizeOffset, step: 1, id: "title.fontSizeOffset") {
                draft.titleFontSizeOffset = $0
            }
            cardDivider
            draftSliderRow(
                "标题字重",
                value: draft.titleFontWeight,
                range: ReaderTypographyLimits.titleFontWeight,
                step: 1,
                subtitle: ReaderFontWeightResolver.weightDescription(for: draft.titleFontWeight),
                id: "title.fontWeight"
            ) {
                draft.titleFontWeight = $0
            }
            cardDivider
            draftSliderRow(
                "上间距",
                value: draft.titleTopSpacing,
                displayValue: max(draft.titleTopSpacing, titleTopRanges.step.lowerBound),
                range: titleTopRanges.step,
                step: ReaderTypographyLimits.titleSpacingStep,
                customInputRange: titleTopRanges.input,
                constraintHint: titleSpacingHints.top,
                guide: .titleTopSpacing,
                id: "title.topSpacing"
            ) {
                draft.titleTopSpacing = $0
            }
            cardDivider
            draftSliderRow(
                "下间距",
                value: draft.titleBottomSpacing,
                range: ReaderTypographyLimits.titleSpacingSlider,
                step: ReaderTypographyLimits.titleSpacingStep,
                customInputRange: ReaderTypographyLimits.titleSpacingInput,
                constraintHint: titleSpacingHints.bottom,
                guide: .titleBottomSpacing,
                id: "title.bottomSpacing"
            ) {
                draft.titleBottomSpacing = $0
            }
            cardDivider
            draftSliderRow("标题行距", value: draft.titleLineSpacing, range: ReaderTypographyLimits.titleLineSpacing, step: 1, id: "title.lineSpacing") {
                draft.titleLineSpacing = $0
            }
            cardDivider
            draftSliderRow("标题字距", value: draft.titleWordSpacing, range: ReaderTypographyLimits.wordSpacing, step: 0.5, allowsDecimal: true, id: "title.wordSpacing") {
                draft.titleWordSpacing = $0
            }
        }
    }

    // MARK: - Zero-Modal Header / Footer Tab

    @ViewBuilder
    private func zeroModalBarSection(isHeader: Bool) -> some View {
        let leadSlot: ReaderPageInfoSlot = isHeader ? .headerLeading : .footerLeading
        let trailSlot: ReaderPageInfoSlot = isHeader ? .headerTrailing : .footerTrailing
        let activeSlot = isHeader ? activeHeaderSlot : activeFooterSlot
        let otherSlot: ReaderPageInfoSlot = activeSlot == leadSlot ? trailSlot : leadSlot
        let isEmpty = isHeader ? draft.pageInfoBars.headerIsEmpty : draft.pageInfoBars.footerIsEmpty
        let barName = isHeader ? "页眉" : "页脚"

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(barName)内容")
                    .appChromeFont(size: 13, weight: .semibold)
                    .foregroundStyle(primaryTextColor)
                Spacer(minLength: 8)
                Button {
                    AppHaptics.light()
                    withAnimation(reduceMotion ? nil : AppMotion.fast) {
                        if isEmpty {
                            restoreDefaultBar(isHeader: isHeader)
                        } else {
                            clearBar(isHeader: isHeader)
                        }
                    }
                } label: {
                    Text(isEmpty ? "恢复默认" : "清空隐藏")
                        .appChromeFont(size: 12, weight: isEmpty ? .semibold : .medium)
                        .foregroundStyle(isEmpty ? accentColor : secondaryTextColor)
                        .frame(minHeight: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            // 可视化双槽舞台：左侧槽位 ⇄/⇅ 右侧槽位
            HStack(alignment: .top, spacing: 6) {
                visualSlotBox(slot: leadSlot, sideTitle: "左侧", isSelected: activeSlot == leadSlot) {
                    selectActiveBarSlot(leadSlot, isHeader: isHeader)
                }

                VStack(spacing: 6) {
                    Button {
                        AppHaptics.light()
                        withAnimation(reduceMotion ? nil : AppMotion.fast) {
                            swapBarSides(isHeader: isHeader)
                        }
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                            .appChromeFont(size: 11, weight: .semibold)
                            .foregroundStyle(secondaryTextColor)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(isInk ? InkPaper.surface : Color.white.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(barName)左右互换")

                    Button {
                        AppHaptics.light()
                        withAnimation(reduceMotion ? nil : AppMotion.fast) {
                            swapHeaderAndFooter()
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                            .appChromeFont(size: 11, weight: .semibold)
                            .foregroundStyle(secondaryTextColor)
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(isInk ? InkPaper.surface : Color.white.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("页眉与页脚互换")
                }
                .padding(.top, 12)

                visualSlotBox(slot: trailSlot, sideTitle: "右侧", isSelected: activeSlot == trailSlot) {
                    selectActiveBarSlot(trailSlot, isHeader: isHeader)
                }
            }

            // 零弹窗分组模块池：轻点芯片直接加入/移除当前选中槽位
            VStack(alignment: .leading, spacing: 8) {
                ForEach(ReaderPageInfoModuleGroup.allCases) { group in
                    HStack(alignment: .center, spacing: 8) {
                        Text(group.title)
                            .appChromeFont(size: 11, weight: .medium)
                            .foregroundStyle(secondaryTextColor)
                            .frame(width: 48, alignment: .leading)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(group.kinds, id: \.self) { kind in
                                    let inActive = draft.pageInfoBars[activeSlot].contains(kind)
                                    let inOther = draft.pageInfoBars[otherSlot].contains(kind)
                                    Button {
                                        AppHaptics.light()
                                        withAnimation(reduceMotion ? nil : AppMotion.fast) {
                                            if inActive {
                                                draft.removePageInfoModule(kind, from: activeSlot)
                                            } else {
                                                draft.addPageInfoModule(kind, to: activeSlot)
                                            }
                                        }
                                    } label: {
                                        Text("\(inActive ? "✓ " : "+ ")\(kind.title)")
                                            .appChromeFont(size: 12, weight: inActive ? .semibold : .regular)
                                            .foregroundStyle(inActive ? accentColor : (inOther ? secondaryTextColor.opacity(0.7) : primaryTextColor))
                                            .padding(.horizontal, 9)
                                            .frame(height: 28)
                                            .background(
                                                Capsule(style: .continuous)
                                                    .fill(inActive ? accentColor.opacity(0.14) : (isInk ? InkPaper.surface : Color.white.opacity(0.08)))
                                            )
                                            .overlay(
                                                Capsule(style: .continuous)
                                                    .strokeBorder(inActive ? accentColor.opacity(0.45) : cardHairline, lineWidth: 0.7)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("\(inActive ? "移除" : "添加")\(kind.title)到\(activeSlot.title)")
                                    .accessibilityIdentifier("reader.pageInfo.picker.\(kind.rawValue)")
                                }
                            }
                        }
                    }
                }
            }
            .padding(.top, 2)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(groupCardBackground))

        if isEmpty {
            Text("当前\(barName)为空，正文留白已自动释放；点击上方任意模块即可启用。")
                .appChromeFont(size: 12)
                .foregroundStyle(secondaryTextColor)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 4)
                .accessibilityIdentifier(isHeader ? "reader.header.emptyNotice" : "reader.footer.emptyNotice")
        } else {
            sliderGroupCard {
                draftSliderRow(
                    "字号",
                    value: isHeader ? draft.headerFontSize : draft.footerFontSize,
                    range: isHeader ? ReaderTypographyLimits.headerFontSize : ReaderTypographyLimits.footerFontSize,
                    step: 1,
                    id: isHeader ? "header.fontSize" : "footer.fontSize"
                ) {
                    if isHeader { draft.headerFontSize = $0 } else { draft.footerFontSize = $0 }
                }
                cardDivider
                draftSliderRow(
                    "字重",
                    value: isHeader ? draft.headerFontWeight : draft.footerFontWeight,
                    range: isHeader ? ReaderTypographyLimits.headerFontWeight : ReaderTypographyLimits.footerFontWeight,
                    step: 1,
                    subtitle: ReaderFontWeightResolver.weightDescription(for: isHeader ? draft.headerFontWeight : draft.footerFontWeight),
                    id: isHeader ? "header.fontWeight" : "footer.fontWeight"
                ) {
                    if isHeader { draft.headerFontWeight = $0 } else { draft.footerFontWeight = $0 }
                }
            }

            // 左右边距跟随正文（开启时自动折叠滑块）
            let hFollowBinding = isHeader ? $draft.headerHorizontalFollowsBody : $draft.footerHorizontalFollowsBody
            let hFollows = isHeader ? draft.headerHorizontalFollowsBody : draft.footerHorizontalFollowsBody
            followMarginCard(
                title: "左右边距跟随正文",
                subtitle: hFollows ? "已自动对齐正文边距 (\(Int(draft.horizontalPadding.rounded())) pt)" : "已开启独立左右边距",
                isOn: hFollowBinding,
                id: isHeader ? "reader.header.horizontalFollowsBody" : "reader.footer.horizontalFollowsBody"
            ) {
                draftSliderRow(
                    "左边距",
                    value: isHeader ? draft.widgetTitleLeft : draft.widgetLeft,
                    range: ReaderTypographyLimits.widgetHorizontal,
                    step: 1,
                    guide: isHeader ? .headerMargins : .footerMargins,
                    id: isHeader ? "header.widgetTitleLeft" : "footer.widgetLeft"
                ) {
                    if isHeader { draft.widgetTitleLeft = $0 } else { draft.widgetLeft = $0 }
                }
                cardDivider
                draftSliderRow(
                    "右边距",
                    value: isHeader ? draft.widgetTitleRight : draft.widgetRight,
                    range: ReaderTypographyLimits.widgetHorizontal,
                    step: 1,
                    guide: isHeader ? .headerMargins : .footerMargins,
                    id: isHeader ? "header.widgetTitleRight" : "footer.widgetRight"
                ) {
                    if isHeader { draft.widgetTitleRight = $0 } else { draft.widgetRight = $0 }
                }
            }

            // 上下边距跟随正文（开启时自动折叠滑块）
            let vFollowBinding = isHeader ? $draft.headerVerticalFollowsBody : $draft.footerVerticalFollowsBody
            let vFollows = isHeader ? draft.headerVerticalFollowsBody : draft.footerVerticalFollowsBody
            followMarginCard(
                title: "上下边距跟随正文",
                subtitle: vFollows ? "已随正文自动留白（关闭后可细调）" : "已开启独立上下留白",
                isOn: vFollowBinding,
                id: isHeader ? "reader.header.verticalFollowsBody" : "reader.footer.verticalFollowsBody"
            ) {
                draftSliderRow(
                    "上边距",
                    value: isHeader ? draft.widgetTitleTop : draft.widgetTop,
                    range: isHeader ? headerTopRange : ReaderTypographyLimits.widgetVerticalSpacing,
                    step: 1,
                    guide: isHeader ? .headerMargins : .footerMargins,
                    id: isHeader ? "header.widgetTitleTop" : "footer.widgetTop"
                ) {
                    if isHeader { draft.widgetTitleTop = $0 } else { draft.widgetTop = $0 }
                }
                cardDivider
                draftSliderRow(
                    "下边距",
                    value: isHeader ? draft.widgetTitleBottom : draft.widgetBottom,
                    range: isHeader ? ReaderTypographyLimits.widgetVerticalSpacing : footerBottomRange,
                    step: 1,
                    guide: isHeader ? .headerMargins : .footerMargins,
                    id: isHeader ? "header.widgetTitleBottom" : "footer.widgetBottom"
                ) {
                    if isHeader { draft.widgetTitleBottom = $0 } else { draft.widgetBottom = $0 }
                }
            }
        }
    }

    private func selectActiveBarSlot(_ slot: ReaderPageInfoSlot, isHeader: Bool) {
        AppHaptics.selection()
        if isHeader { activeHeaderSlot = slot } else { activeFooterSlot = slot }
    }

    private func clearBar(isHeader: Bool) {
        var bars = draft.pageInfoBars
        if isHeader {
            bars.headerLeading = []
            bars.headerTrailing = []
        } else {
            bars.footerLeading = []
            bars.footerTrailing = []
        }
        draft.pageInfoBars = bars.normalized()
    }

    private func restoreDefaultBar(isHeader: Bool) {
        let defaults = ReaderPageInfoBars()
        var bars = draft.pageInfoBars
        if isHeader {
            bars.headerLeading = defaults.headerLeading
            bars.headerTrailing = defaults.headerTrailing
        } else {
            bars.footerLeading = defaults.footerLeading
            bars.footerTrailing = defaults.footerTrailing
        }
        draft.pageInfoBars = bars.normalized()
    }

    private func swapBarSides(isHeader: Bool) {
        var bars = draft.pageInfoBars
        if isHeader {
            swap(&bars.headerLeading, &bars.headerTrailing)
        } else {
            swap(&bars.footerLeading, &bars.footerTrailing)
        }
        draft.pageInfoBars = bars.normalized()
    }

    private func swapHeaderAndFooter() {
        var bars = draft.pageInfoBars
        swap(&bars.headerLeading, &bars.footerLeading)
        swap(&bars.headerTrailing, &bars.footerTrailing)
        draft.pageInfoBars = bars.normalized()
    }

    private func visualSlotBox(
        slot: ReaderPageInfoSlot,
        sideTitle: String,
        isSelected: Bool,
        onSelect: @escaping () -> Void
    ) -> some View {
        let kinds = draft.pageInfoBars[slot]
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(sideTitle)
                    .appChromeFont(size: 11.5, weight: .semibold)
                    .foregroundStyle(isSelected ? accentColor : primaryTextColor)
                Spacer(minLength: 4)
                Text(isSelected ? "编辑中" : "\(kinds.count)项")
                    .appChromeFont(size: 10.5, weight: isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? accentColor : secondaryTextColor)
            }

            if kinds.isEmpty {
                Text("空")
                    .appChromeFont(size: 11.5)
                    .foregroundStyle(secondaryTextColor.opacity(0.65))
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(kinds, id: \.self) { kind in
                        pageInfoChip(kind: kind, slot: slot)
                    }
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, minHeight: 68, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isSelected ? accentColor.opacity(0.08) : (isInk ? InkPaper.surface : Color.white.opacity(0.05)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isSelected ? accentColor.opacity(0.75) : cardHairline, lineWidth: isSelected ? 1.2 : 0.7)
        )
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture(perform: onSelect)
        .onDrop(of: [.plainText], isTargeted: nil) { providers in
            handlePageInfoDrop(providers, target: slot)
        }
    }

    private func pageInfoChip(kind: ReaderPageInfoModuleKind, slot: ReaderPageInfoSlot) -> some View {
        HStack(spacing: 0) {
            Menu {
                ForEach(ReaderPageInfoSlot.allCases) { target in
                    let isCurrent = target == slot
                    let occupied = !isCurrent && draft.pageInfoBars[target].contains(kind)
                    Button {
                        AppHaptics.light()
                        withAnimation(reduceMotion ? nil : AppMotion.fast) {
                            draft.movePageInfoModule(kind, from: slot, to: target)
                        }
                    } label: {
                        Text(isCurrent ? "当前：\(target.title)" : (occupied ? "\(target.title)（已有）" : "移到\(target.title)"))
                    }
                    .disabled(isCurrent || occupied)
                }
            } label: {
                Text(kind.title)
                    .appChromeFont(size: 12, weight: .semibold)
                    .foregroundStyle(accentColor)
                    .lineLimit(1)
                    .padding(.leading, 8)
                    .padding(.trailing, 4)
                    .frame(height: 26)
                    .contentShape(Rectangle())
            }
            Button {
                AppHaptics.light()
                withAnimation(reduceMotion ? nil : AppMotion.fast) {
                    draft.removePageInfoModule(kind, from: slot)
                }
            } label: {
                Image(systemName: "xmark")
                    .appChromeFont(size: 9.5, weight: .bold)
                    .foregroundStyle(accentColor.opacity(0.8))
                    .frame(width: 22, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除\(kind.title)")
        }
        .background(Capsule(style: .continuous).fill(accentColor.opacity(0.14)))
        .overlay(Capsule(style: .continuous).strokeBorder(accentColor.opacity(0.45), lineWidth: 0.8))
        .onDrag {
            NSItemProvider(object: "\(slot.rawValue)|\(kind.rawValue)" as NSString)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.pageInfo.chip.\(slot.rawValue).\(kind.rawValue)")
    }

    /// 同栏拖拽落点处理：只接受同一栏（页眉↔页眉、页脚↔页脚）的槽位；跨页眉/页脚由轻点模块菜单完成。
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

    private func followMarginCard<Content: View>(
        title: String,
        subtitle: String,
        isOn: Binding<Bool>,
        id: String,
        @ViewBuilder controls: () -> Content
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .appChromeFont(size: 13.5, weight: .medium)
                        .foregroundStyle(primaryTextColor)
                    Text(subtitle)
                        .appChromeFont(size: 11)
                        .foregroundStyle(secondaryTextColor)
                }
                Spacer(minLength: 8)
                Toggle(title, isOn: isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(accentColor)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .accessibilityIdentifier(id)

            if !isOn.wrappedValue {
                cardDivider
                controls()
            }
        }
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(groupCardBackground))
        .animation(reduceMotion ? nil : AppMotion.fast, value: isOn.wrappedValue)
    }

    // MARK: - Helpers

    private var typesetStylePicker: some View {
        let current = draft.typesetStyle
        return VStack(alignment: .leading, spacing: 6) {
            AppSegmentedControl(
                options: ReaderTypesetStyle.allCases.map { ($0.rawValue, $0.title) },
                selection: $draft.typesetStyleRaw,
                style: .readerChrome,
                segmentAccessibilityIdentifier: { "reader.typesetStyle.\($0)" }
            )

            Text(current.detail)
                .appChromeFont(size: 11)
                .foregroundStyle(secondaryTextColor)
                .padding(.horizontal, 4)
        }
        .animation(reduceMotion ? nil : AppMotion.fast, value: draft.typesetStyleRaw)
    }

    private func sectionGroup<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .appChromeFont(size: 12.5, weight: .medium)
                .foregroundStyle(secondaryTextColor)
                .padding(.horizontal, 4)
            content()
        }
    }

    private func sliderGroupCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(groupCardBackground))
    }

    private var cardDivider: some View {
        Rectangle()
            .fill(cardHairline)
            .frame(height: 0.5)
            .padding(.horizontal, 12)
    }

    private func draftSliderRow(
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
            showsSlider: true
        )
    }
}