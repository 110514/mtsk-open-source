import SwiftUI

/// 所有皮肤共享的「主题与背景」面板：顶部切换 日间 / 夜间 / 跟随系统；
/// 下方「纯色」列出全部配色主题（当前生效明暗的一组在前，另一明暗的一组随后，另有「纸张 / 我的图片」独立壁纸）。
/// 日 / 夜两组壁纸互通：另一明暗的纯色主题作为纯色壁纸落入日夜共用壁纸槽，按当前模式浓度适配后预览与生效。
struct ReaderThemePanel: View {
    @ObservedObject var appearance: ReaderAppearanceLibrary
    @ObservedObject var preferences: ReaderPreferencesStore
    /// 当前生效明暗（已含跟随系统与会话覆盖）。
    let isDark: Bool
    var scopeNotice: String? = nil
    /// 是否提供「跟随系统」模式选项；PDF 原版图片版面不跟随系统，隐藏该选项避免误解。
    var allowsFollowSystem: Bool = true
    let onSelectColorTheme: (ReaderColorTheme) -> Void
    let onSelectWallpaper: (ReaderWallpaper) -> Void
    var onSelectMode: ((ReaderDayNightMode) -> Void)? = nil
    var onError: ((String) -> Void)? = nil

    var body: some View {
        let selection = preferences.activeAppearanceSelection
        let rawPaletteIndex = isDark ? selection.nightThemeIndex : selection.dayThemeIndex
        let activePaletteIndex = appearance.normalizedThemeIndex(rawPaletteIndex, isDark: isDark)
        let selectedWallpaperIndex = resolvedSelectedWallpaperIndex(selection)
        let modeOptions: [(value: ReaderDayNightMode, title: String)] = (allowsFollowSystem
            ? ReaderDayNightMode.allCases
            : ReaderDayNightMode.allCases.filter { $0 != .system })
            .map { ($0, $0.title) }
        let currentMode = preferences.activeAppearanceMode
        // 不提供「跟随系统」时，模式停留在 `.system` 的画面按日间解析，选中态显示为「日间」。
        let displayedMode: ReaderDayNightMode = (!allowsFollowSystem && currentMode == .system) ? .day : currentMode
        VStack(spacing: 0) {
            if let onSelectMode {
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
            ReaderBackgroundGrid(
                selectedColorThemeIndex: selectedWallpaperIndex == nil ? activePaletteIndex : nil,
                selectedWallpaperIndex: selectedWallpaperIndex,
                colorThemes: colorThemeItems(paletteIndex: rawPaletteIndex, isDark: isDark),
                papers: wallpaperItems(paletteIndex: rawPaletteIndex, isDark: isDark, custom: false),
                imported: wallpaperItems(paletteIndex: rawPaletteIndex, isDark: isDark, custom: true),
                onSelectColorTheme: onSelectColorTheme,
                onSelectWallpaper: onSelectWallpaper,
                scopeNotice: scopeNotice,
                onError: onError
            )
        }
        .background(ReaderSettingsStyle.panelBackground)
    }

    private func resolvedSelectedWallpaperIndex(_ selection: ReaderAppearanceSelection) -> Int? {
        if selection.hasExplicitWallpaper { return selection.wallpaperIndex }
        return appearance.legacyProfileWallpaper(
            dayThemeIndex: selection.dayThemeIndex,
            nightThemeIndex: selection.nightThemeIndex,
            mode: selection.mode
        )
    }

    /// 纯色页列出全部配色主题：当前生效明暗在前（选中即写入该模式主题槽，原样预览），
    /// 另一明暗随后（选中即成为日夜共用的纯色壁纸，预览按当前模式浓度叠在配色底色上）。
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

/// 字体面板：新版为带样张的字体卡片，经典为列表行。原在线 `readerFontDrawer` 抽出，
/// 选中判断与可用性校验留给调用方（`onSelectFont`），这里只负责呈现。
struct ReaderFontPanel: View {
    let fontOptions: [ReaderFontOption]
    /// 已规范化的当前字体名。
    let selectedFontName: String
    @Binding var fontWeight: Double
    let onSelectFont: (ReaderFontOption) -> Void
    let onOpenAppearanceManager: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    var body: some View {
        if AppSkinLayout.active.readerFontDrawer.isInk {
            inkBody
        } else {
            classicBody
        }
    }

    private var fontManagementButton: some View {
        Button("导入与管理字体", systemImage: "square.and.arrow.down", action: onOpenAppearanceManager)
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
    private var inkBody: some View {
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

    private var classicBody: some View {
        VStack(spacing: 0) {
            fontManagementButton

            ReaderSettingsFontWeightStepper(fontWeight: $fontWeight)
                .padding(.horizontal, AppSpacing.large)
                .padding(.vertical, AppSpacing.compact)

            ReaderSettingsDivider()

            VStack(spacing: 0) {
                ForEach(fontOptions) { option in
                    let selected = isSelected(option)
                    Button {
                        onSelectFont(option)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(option.title)
                                    .font(option.fontName.isEmpty ? .system(size: 16) : .custom(option.fontName, size: 16))
                                    .foregroundStyle(selected ? ReaderSettingsStyle.accent : ReadingChromeStyle.onChrome(0.88))
                                if !option.detail.isEmpty {
                                    Text(option.detail)
                                        .appChromeFont(size: 12)
                                        .foregroundStyle(ReadingChromeStyle.onChrome(0.44))
                                }
                            }
                            Spacer()
                            if selected {
                                Image(systemName: "checkmark")
                                    .appChromeFont(size: 15, weight: .bold)
                                    .foregroundStyle(ReaderSettingsStyle.accent)
                            }
                        }
                        .padding(.horizontal, AppSpacing.large)
                        .padding(.vertical, AppSpacing.compact)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(selected ? ReaderSettingsStyle.accent.opacity(0.08) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("reader.font.\(option.id)")
                    .accessibilityAddTraits(selected ? .isSelected : [])

                    ReaderSettingsDivider()
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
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
