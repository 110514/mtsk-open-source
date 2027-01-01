import SwiftUI

/// 四套主题共用日夜壁纸编辑。原版 PDF 和 EPUB 没有文本快捷面板，在这里切换明暗。
struct ReaderThemePanel: View {
    @ObservedObject var appearance: ReaderAppearanceLibrary
    @ObservedObject var preferences: ReaderPreferencesStore
    /// 当前真实生效的明暗（不含本面板临时预览覆盖）。
    let isDark: Bool
    var scopeNotice: String? = nil
    /// 是否提供「跟随系统」模式选项；PDF 原版图片版面不跟随系统，隐藏该选项避免误解。
    var allowsFollowSystem: Bool = true
    let onSelectColorTheme: (ReaderColorTheme, Bool) -> Void
    let onSelectWallpaper: (ReaderWallpaper, Bool) -> Void
    var onSelectMode: ((ReaderDayNightMode) -> Void)? = nil
    /// 切换「仅本书独立方案」；nil 表示当前版面不支持单书独立外观（如原版 PDF / 原版 EPUB）。
    var onTogglePerBookAppearance: ((Bool) -> Void)? = nil
    /// 临时预览另一个时段（日间/夜间）的背景，nil 表示恢复当前真实模式。
    var onPreviewSlotChange: ((Bool?) -> Void)? = nil
    var onError: ((String) -> Void)? = nil
    var onOpenBackgroundManager: (() -> Void)? = nil
    /// 在系统设置页弹窗内呈现时传 true，改用系统前景色与 `.surface` 分段样式。
    var usesFormSurface: Bool = false

    @State private var confirmsApplyToAll = false
    @State private var editingSlotDark: Bool?

    init(
        appearance: ReaderAppearanceLibrary,
        preferences: ReaderPreferencesStore,
        isDark: Bool,
        scopeNotice: String? = nil,
        allowsFollowSystem: Bool = true,
        onSelectColorTheme: @escaping (ReaderColorTheme, Bool) -> Void,
        onSelectWallpaper: @escaping (ReaderWallpaper, Bool) -> Void,
        onSelectMode: ((ReaderDayNightMode) -> Void)? = nil,
        onTogglePerBookAppearance: ((Bool) -> Void)? = nil,
        onPreviewSlotChange: ((Bool?) -> Void)? = nil,
        onError: ((String) -> Void)? = nil,
        onOpenBackgroundManager: (() -> Void)? = nil,
        initialSlotDark: Bool? = nil,
        usesFormSurface: Bool = false
    ) {
        self.appearance = appearance
        self.preferences = preferences
        self.isDark = isDark
        self.scopeNotice = scopeNotice
        self.allowsFollowSystem = allowsFollowSystem
        self.onSelectColorTheme = onSelectColorTheme
        self.onSelectWallpaper = onSelectWallpaper
        self.onSelectMode = onSelectMode
        self.onTogglePerBookAppearance = onTogglePerBookAppearance
        self.onPreviewSlotChange = onPreviewSlotChange
        self.onError = onError
        self.onOpenBackgroundManager = onOpenBackgroundManager
        self.usesFormSurface = usesFormSurface
        _editingSlotDark = State(initialValue: initialSlotDark)
    }

    private var effectiveEditDark: Bool {
        editingSlotDark ?? isDark
    }

    private var isTemporaryPreview: Bool {
        effectiveEditDark != isDark
    }

    private var isInk: Bool {
        AppSkinLayout.active.readerSettings.isInk
    }

    var body: some View {
        let selection = preferences.activeAppearanceSelection
        let dayResolved = appearance.resolvedAppearance(for: selection, isDark: false)
        let nightResolved = appearance.resolvedAppearance(for: selection, isDark: true)
        let rawPaletteIndex = effectiveEditDark ? selection.nightThemeIndex : selection.dayThemeIndex
        let activePaletteIndex = appearance.normalizedThemeIndex(rawPaletteIndex, isDark: effectiveEditDark)
        let selectedWallpaperIndex = resolvedSelectedWallpaperIndex(selection, isDark: effectiveEditDark)

        VStack(spacing: 0) {
            if let onSelectMode {
                let modeOptions: [(value: ReaderDayNightMode, title: String)] = (allowsFollowSystem
                    ? ReaderDayNightMode.allCases
                    : ReaderDayNightMode.allCases.filter { $0 != .system })
                    .map { ($0, $0.title) }
                let currentMode = preferences.activeAppearanceMode
                let displayedMode: ReaderDayNightMode = (!allowsFollowSystem && currentMode == .system) ? .day : currentMode
                AppSegmentedControl(
                    options: modeOptions,
                    selection: Binding(
                        get: { displayedMode },
                        set: { onSelectMode($0) }
                    ),
                    style: .readerChrome,
                    height: 34,
                    accessibilityIdentifier: "reader.appearance.mode"
                )
                .padding(.horizontal, 18)
                .padding(.top, 14)
            }

            if let onTogglePerBookAppearance {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Text("仅本书独立方案")
                                .appChromeFont(size: 13.5, weight: .medium)
                                .foregroundStyle(isInk ? InkReader.text : ReadingChromeStyle.onChrome(0.9))
                            if !preferences.allowsBookAppearance {
                                PremiumFeatureBadge()
                            }
                        }
                        Spacer(minLength: 8)
                        Toggle("", isOn: Binding(
                            get: { preferences.isPerBookAppearanceEnabled },
                            set: { next in
                                AppHaptics.selection()
                                onTogglePerBookAppearance(next)
                            }
                        ))
                        .labelsHidden()
                        .tint(isInk ? InkReader.accent : ReaderSettingsStyle.accent)
                        .accessibilityLabel("仅本书独立方案")
                        .accessibilityIdentifier("reader.appearance.perBookToggle")
                    }
                    if preferences.isPerBookAppearanceEnabled {
                        Text("背景与排版仅对本书生效，关闭后恢复默认设置")
                            .appChromeFont(size: 11.5)
                            .foregroundStyle(isInk ? InkReader.secondary : ReadingChromeStyle.onChrome(0.62))
                            .accessibilityIdentifier("reader.appearance.perBookHint")
                        Button("将本书方案应用到全部书籍") {
                            confirmsApplyToAll = true
                        }
                        .appChromeFont(size: 14, weight: .medium)
                        .foregroundStyle(isInk ? InkReader.accent : ReaderSettingsStyle.accent)
                        .frame(minHeight: AppControlMetrics.minimumTouchTarget)
                        .accessibilityIdentifier("reader.bookAppearance.applyToAll")
                        .confirmationDialog("将本书方案应用到全部书籍？", isPresented: $confirmsApplyToAll, titleVisibility: .visible) {
                            Button("应用并关闭本书独立方案") {
                                Task { @MainActor in
                                    do {
                                        try await preferences.applyCurrentBookAppearanceToAll(using: appearance)
                                    } catch is CancellationError {
                                    } catch {
                                        onError?(error.localizedDescription)
                                    }
                                }
                            }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("将使用本书的日夜背景、字体和排版替换默认设置。其他书的独立方案不变。")
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
            }

            // 日间背景 / 夜间背景 双槽独立切换卡
            HStack(spacing: 10) {
                slotCard(
                    slotDark: false,
                    label: "日间背景",
                    icon: "sun.max",
                    resolved: dayResolved,
                    isLive: !isDark,
                    isEditing: !effectiveEditDark
                )
                slotCard(
                    slotDark: true,
                    label: "夜间背景",
                    icon: "moon",
                    resolved: nightResolved,
                    isLive: isDark,
                    isEditing: effectiveEditDark
                )
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)

            if !usesFormSurface && isTemporaryPreview {
                Text("正在预览\(effectiveEditDark ? "夜间" : "日间")背景（字体排版保持统一），返回后恢复当前\(isDark ? "夜间" : "日间")模式")
                    .appChromeFont(size: 11.5, weight: .medium)
                    .foregroundStyle(isInk ? InkReader.accent : ReaderSettingsStyle.accent)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
            }

            ReaderBackgroundGrid(
                selectedColorThemeIndex: selectedWallpaperIndex == nil ? activePaletteIndex : nil,
                selectedWallpaperIndex: selectedWallpaperIndex,
                colorThemes: colorThemeItems(paletteIndex: rawPaletteIndex, isDark: effectiveEditDark),
                papers: wallpaperItems(paletteIndex: rawPaletteIndex, isDark: effectiveEditDark, custom: false),
                imported: wallpaperItems(paletteIndex: rawPaletteIndex, isDark: effectiveEditDark, custom: true),
                onSelectColorTheme: { theme in
                    onSelectColorTheme(theme, effectiveEditDark)
                },
                onSelectWallpaper: { wallpaper in
                    onSelectWallpaper(wallpaper, effectiveEditDark)
                },
                scopeNotice: scopeNotice,
                onError: onError,
                usesFormSurface: usesFormSurface
            )

            if let onOpenBackgroundManager {
                Button(action: onOpenBackgroundManager) {
                    Text("自定义背景与 XMS 主题")
                        .appChromeFont(size: 14, weight: .medium)
                        .foregroundStyle(usesFormSurface ? AppPalette.interactiveAccent : (isInk ? InkReader.accent : ReaderSettingsStyle.accent))
                        .frame(maxWidth: .infinity, minHeight: AppControlMetrics.minimumTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("reader.appearance.manageBackgrounds")
            }
        }
        .background((usesFormSurface || isInk) ? Color.clear : ReaderSettingsStyle.panelBackground)
        .onChangeCompat(of: isDark) { newDark in
            guard !usesFormSurface else { return }
            editingSlotDark = newDark
            onPreviewSlotChange?(nil)
        }
        .onDisappear {
            onPreviewSlotChange?(nil)
        }
    }

    private func slotCard(
        slotDark: Bool,
        label: String,
        icon: String,
        resolved: ReaderResolvedAppearance,
        isLive: Bool,
        isEditing: Bool
    ) -> some View {
        let option = resolved.option
        let displayTitle = resolved.wallpaper?.title ?? resolved.palette.title
        let accent = usesFormSurface ? AppPalette.interactiveAccent : (isInk ? InkReader.accent : ReaderSettingsStyle.accent)
        let labelInactiveColor: Color = usesFormSurface ? .secondary : (isInk ? InkReader.secondary : ReadingChromeStyle.onChrome(0.6))
        let titleColor: Color = usesFormSurface ? .primary : (isInk ? InkReader.text : ReadingChromeStyle.onChrome(0.92))
        let idleFillColor: Color = usesFormSurface
            ? InkPaper.cardSurface
            : (isInk ? InkReader.fill : ReadingChromeStyle.onChrome(0.06))
        return Button {
            AppHaptics.selection()
            editingSlotDark = slotDark
            onPreviewSlotChange?(slotDark == isDark ? nil : slotDark)
        } label: {
            HStack(spacing: 9) {
                ReaderAppearanceSlotThumbnail(
                    option: option,
                    width: 30,
                    height: 38,
                    cornerRadius: 8,
                    fontSize: 13
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Image(systemName: icon)
                            .appChromeFont(size: 10.5, weight: .medium)
                        Text(label)
                            .appChromeFont(size: 11.5, weight: .medium)
                        if isLive {
                            Circle()
                                .fill(accent)
                                .frame(width: 5, height: 5)
                        }
                    }
                    .foregroundStyle(isEditing ? accent : labelInactiveColor)

                    Text(isLive ? "\(displayTitle) · 当前" : displayTitle)
                        .appChromeFont(size: 13, weight: .semibold)
                        .foregroundStyle(titleColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isEditing ? accent.opacity(0.12) : idleFillColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(isEditing ? accent : Color.clear, lineWidth: 1.4)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(InkReaderPressStyle())
        .accessibilityLabel("\(label)，\(displayTitle)\(isLive ? "，当前生效" : "")")
        .accessibilityAddTraits(isEditing ? .isSelected : [])
        .accessibilityIdentifier(slotDark ? "reader.appearance.slot.night" : "reader.appearance.slot.day")
    }

    private func resolvedSelectedWallpaperIndex(_ selection: ReaderAppearanceSelection, isDark: Bool) -> Int? {
        if selection.hasExplicitWallpaper { return selection.wallpaperIndex(for: isDark) }
        return appearance.legacyProfileWallpaper(
            dayThemeIndex: selection.dayThemeIndex,
            nightThemeIndex: selection.nightThemeIndex,
            mode: selection.mode
        )
    }

    /// 纯色页列出全部配色主题：当前编辑明暗在前（选中即写入该槽配色并清空该槽壁纸），
    /// 另一明暗随后（选中即作为该槽纯色壁纸，按该槽明暗浓度适配）。
    private func colorThemeItems(paletteIndex: Int, isDark: Bool) -> [ReaderBackgroundGrid.Item] {
        let ordered = appearance.colorThemes(for: isDark) + appearance.colorThemes(for: !isDark)
        return ordered.map { theme in
            let option: ReaderThemeOption
            if theme.isDark == isDark {
                option = theme.option
            } else {
                option = appearance.previewAppearance(
                    paletteIndex: paletteIndex,
                    wallpaper: ReaderWallpaper(solidColorTheme: theme),
                    isDark: isDark
                ).option
            }
            let imported = theme.isCustom
                ? appearance.themes.first(where: { $0.storageIndex == theme.storageIndex })
                : nil
            return ReaderBackgroundGrid.Item(
                id: "color-\(theme.storageIndex)",
                storageIndex: theme.storageIndex,
                option: option,
                title: theme.title,
                requiresPro: theme.requiresPro,
                kind: .colorTheme(theme),
                importedTheme: imported
            )
        }
    }

    private func wallpaperItems(paletteIndex: Int, isDark: Bool, custom: Bool) -> [ReaderBackgroundGrid.Item] {
        appearance.imageWallpapers(custom: custom).map { wallpaper in
            let preview = appearance.previewAppearance(
                paletteIndex: paletteIndex,
                wallpaper: wallpaper,
                isDark: isDark
            )
            let imported = wallpaper.isCustom
                ? appearance.themes.first(where: { $0.storageIndex == wallpaper.storageIndex })
                : nil
            return ReaderBackgroundGrid.Item(
                id: "wallpaper-\(wallpaper.storageIndex)",
                storageIndex: wallpaper.storageIndex,
                option: preview.option,
                title: wallpaper.title,
                requiresPro: wallpaper.requiresPro,
                kind: .wallpaper(wallpaper),
                importedTheme: imported
            )
        }
    }
}

/// 在线与本地阅读器共用字体样张和字重调节。
/// 选中判断与可用性校验留给调用方（`onSelectFont`），这里只负责呈现。
struct ReaderFontPanel: View {
    let fontOptions: [ReaderFontOption]
    /// 已规范化的当前字体名。
    let selectedFontName: String
    @Binding var fontWeight: Double
    let onSelectFont: (ReaderFontOption) -> Void
    let onOpenAppearanceManager: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var fontManagementButton: some View {
        Button(action: onOpenAppearanceManager) {
            Label("导入与管理字体", systemImage: "square.and.arrow.down")
        }
            .appChromeFont(size: 14)
            .foregroundStyle(ReaderSettingsStyle.accent)
            .padding(AppSpacing.compact)
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("reader.appearance.manage")
    }

    private func isSelected(_ option: ReaderFontOption) -> Bool {
        option.fontName == selectedFontName || (option.fontName.isEmpty && selectedFontName.isEmpty)
    }

    /// 新版字体页：每种字体一张卡片，直接用该字体写一句样张；选中的卡片朱砂描边并带勾。
    var body: some View {
        VStack(spacing: 12) {
            fontManagementButton

            ReaderSettingsFontWeightStepper(fontWeight: $fontWeight)

            VStack(spacing: 8) {
                ForEach(fontOptions) { option in
                    let selected = isSelected(option)
                    Button {
                        AppHaptics.selection()
                        onSelectFont(option)
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("读书之乐乐何如 Aa")
                                    .font(option.fontName.isEmpty ? .system(size: 19) : .custom(option.fontName, size: 19))
                                    .foregroundStyle(InkReader.text)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                HStack(spacing: 6) {
                                    Text(option.title)
                                        .appChromeFont(size: 12, weight: .semibold)
                                        .foregroundStyle(selected ? InkReader.accent : InkReader.secondary)
                                    if !option.detail.isEmpty {
                                        Text(option.detail)
                                            .appChromeFont(size: 11.5)
                                            .foregroundStyle(InkReader.tertiary)
                                    }
                                }
                            }
                            Spacer(minLength: 8)
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .appChromeFont(size: 20, weight: .medium)
                                .foregroundStyle(selected ? InkReader.accent : InkReader.tertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(selected ? InkReader.accentSoft.opacity(0.55) : InkReader.fill)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(InkReader.accent.opacity(selected ? 0.8 : 0), lineWidth: 1.2)
                        )
                        .animation(reduceMotion ? nil : InkReader.selectSpring, value: selected)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(InkReaderPressStyle())
                    .accessibilityIdentifier("reader.font.\(option.id)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
    }


}

/// 听书快捷面板：播放/暂停、语速、模式与配音、继续听、跳到听书进度、上下章、全屏播放器。
/// 原在线 `readerSpeechToolbarPanel` 抽出，起播与跳章等动作由调用方接各自的数据源。
struct ReaderSpeechPanel: View {
    /// 正在播的是否是本书（跨书播放时不高亮，橙色只属于“正在播本书”）。
    let isPlayingCurrentBook: Bool
    /// 任意书是否在播（决定播放图标高亮图）。
    let isPlaying: Bool
    /// 未在播本书时的主按钮标题（开始听书 / 继续听）。
    let resumeTitle: String
    let playbackRate: Double
    /// 有听书历史且当前会话不在本书时，额外显示「继续听 · 章节 / 从当前位置听」一行。
    let showsResumeRow: Bool
    let resumeSubtitle: String
    let showsSavedPositionJump: Bool
    let onTogglePlayPause: () -> Void
    let onSpeedChange: (Double) -> Void
    let onOpenListeningSetup: () -> Void
    let onOpenTTSConfig: () -> Void
    let onResumeLatest: () -> Void
    let onListenFromCurrent: () -> Void
    let onJumpToSavedPosition: () -> Void
    let onPreviousChapter: () -> Void
    let onNextChapter: () -> Void
    let onOpenFullPlayer: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // 1. Play / Pause & Speed Control
            HStack(spacing: 18) {
                Button(action: onTogglePlayPause) {
                    VStack(spacing: 6) {
                        Image(isPlaying ? "target_yudu_hl" : "target_yudu")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 38, height: 38)
                        Text(isPlayingCurrentBook ? "暂停听书" : resumeTitle)
                            .appChromeFont(size: 13, weight: .medium)
                    }
                    .foregroundStyle(isPlayingCurrentBook ? ReaderSettingsStyle.accent : ReadingChromeStyle.onChrome(0.68))
                    .frame(width: 86, height: 76)
                }
                .buttonStyle(ReaderToolbarButtonStyle())

                VStack(spacing: 10) {
                    HStack(spacing: 14) {
                        Image("target_voice_slow")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 28, height: 28)
                            .opacity(0.55)

                        // 与播放器同一套 7 档（ListeningSpeed）：滑杆按档位停靠，不再是 0.5–2.0 连续值。
                        ReaderSettingsValueSlider(
                            value: ListeningSpeed.sliderFraction(for: playbackRate),
                            onChange: { onSpeedChange(ListeningSpeed.rate(forSliderFraction: $0)) },
                            accessibilityLabelText: "语速",
                            accessibilityValueText: "语速 \(ListeningSpeed.title(playbackRate))"
                        )
                        .frame(height: 38)

                        Image("target_voice_fast")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 28, height: 28)
                            .opacity(0.55)
                    }

                    Text("语速 \(ListeningSpeed.title(playbackRate))")
                        .appChromeFont(size: 12, weight: .regular)
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.45))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, AppSpacing.large)
            .padding(.top, 14)
            .padding(.bottom, 10)

            ReaderSettingsDivider()

            HStack(spacing: 0) {
                ReaderToolbarTextButton(title: "朗读模式与配音", isSelected: false, action: onOpenListeningSetup)
                ReaderSettingsVerticalDivider()
                ReaderToolbarTextButton(title: "语音服务设置", isSelected: false, action: onOpenTTSConfig)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, AppSpacing.small)
            ReaderSettingsDivider()

            // speech-resume：有历史时主入口为“继续听”，此处保留显式“从当前位置听”。
            if showsResumeRow {
                HStack(spacing: 0) {
                    ReaderToolbarTextButton(title: resumeSubtitle, isSelected: false, action: onResumeLatest)
                    ReaderSettingsVerticalDivider()
                    ReaderToolbarTextButton(title: "从当前位置听", isSelected: false, action: onListenFromCurrent)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, AppSpacing.small)
                ReaderSettingsDivider()
            }

            if showsSavedPositionJump {
                ReaderToolbarTextButton(title: "跳到听书进度", isSelected: false, action: onJumpToSavedPosition)
                    .accessibilityIdentifier("reader.speech.openSavedPosition")
                    .padding(.vertical, AppSpacing.small)
                ReaderSettingsDivider()
            }

            // 4. Navigation & Action Buttons
            HStack(spacing: 0) {
                ReaderToolbarTextButton(title: "上一章", isSelected: false, action: onPreviousChapter)
                ReaderSettingsVerticalDivider()
                ReaderToolbarTextButton(title: "全屏播放器", isSelected: false, action: onOpenFullPlayer)
                ReaderSettingsVerticalDivider()
                ReaderToolbarTextButton(title: "下一章", isSelected: false, action: onNextChapter)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ReadingChromeStyle.wellFill)
                .frame(height: 1)
        }
    }
}
