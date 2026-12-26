import SwiftUI

struct ReaderBookAppearanceEditor: View {
    @ObservedObject var appearance: ReaderAppearanceLibrary
    let preferences: ReaderPreferencesStore

    @Environment(\.dismiss) private var dismiss
    @State private var draft: ReaderBookAppearanceDraft
    @State private var scopeTab: ReaderBookAppearanceDraft.ScopeTab
    @State private var previewIsDark: Bool
    @State private var saveTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var paywallFeature: PremiumFeature?
    @StateObject private var inputCoordinator = ReaderNumericInputCoordinator()

    init(draft: ReaderBookAppearanceDraft, preferences: ReaderPreferencesStore, appearance: ReaderAppearanceLibrary) {
        self.preferences = preferences
        self.appearance = appearance
        var normalized = draft
        normalized.globalProfile = appearance.migratedProfileForStorage(draft.globalProfile)
        normalized.bookProfile = appearance.migratedProfileForStorage(draft.bookProfile)
        _draft = State(initialValue: normalized)
        _scopeTab = State(initialValue: draft.initialTab)
        let activeProfile = draft.initialTab == .book ? normalized.bookProfile : normalized.globalProfile
        _previewIsDark = State(initialValue: activeProfile.mode.isDark(systemIsDark: draft.systemIsDark))
    }

    private var activeProfileBinding: Binding<ReaderBookAppearanceProfile> {
        Binding(
            get: { scopeTab == .book ? draft.bookProfile : draft.globalProfile },
            set: { newValue in
                if scopeTab == .book {
                    draft.bookProfile = newValue
                } else {
                    draft.globalProfile = newValue
                }
            }
        )
    }

    private var activeProfile: ReaderBookAppearanceProfile {
        scopeTab == .book ? draft.bookProfile : draft.globalProfile
    }

    var body: some View {
        CompatibleNavigationRoot {
            VStack(spacing: 0) {
                AppChromeBar(title: draft.bookID == nil ? "全局阅读方案" : "阅读方案", leading: {
                    Button("取消") { dismiss() }
                        .frame(minHeight: AppControlMetrics.minimumTouchTarget)
                }, trailing: {
                    Button("保存", action: save)
                        .frame(minHeight: AppControlMetrics.minimumTouchTarget)
                        .disabled(saveTask != nil)
                        .accessibilityIdentifier("reader.bookAppearance.save")
                })
                Form {
                    if draft.bookID != nil {
                        Section {
                            Picker("作用范围", selection: $scopeTab) {
                                ForEach(ReaderBookAppearanceDraft.ScopeTab.allCases) { tab in
                                    Text(tab.title).tag(tab)
                                }
                            }
                            .pickerStyle(.segmented)
                            .accessibilityIdentifier("reader.bookAppearance.scope")
                        }
                    }

                    Section {
                        Toggle(
                            scopeTab == .global ? "启用全局昼夜方案" : "仅本书使用独立方案",
                            isOn: activeProfileBinding.enabled
                        )
                        .accessibilityIdentifier("reader.bookAppearance.enabled")

                        if activeProfile.enabled {
                            Picker("阅读时", selection: activeProfileBinding.mode) {
                                ForEach(ReaderBookAppearanceProfile.Mode.allCases, id: \.self) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                            .pickerStyle(.menu)
                            .accessibilityIdentifier("reader.bookAppearance.mode")
                        }
                    } footer: {
                        if scopeTab == .global {
                            Text("白天与夜间分别配置配色主题并共用一张壁纸，字体与排版日夜统一，对全部书籍生效；关闭时恢复默认阅读设置。")
                        } else {
                            Text("开启后仅影响当前书籍，日夜分别配置配色主题并共用一张壁纸，且日夜共用同一套排版；关闭则恢复全局方案或默认设置。")
                        }
                    }

                    if activeProfile.enabled {
                        Section("昼夜配色与壁纸") {
                            Picker("编辑模式", selection: $previewIsDark) {
                                Text("白天").tag(false)
                                Text("夜间").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .accessibilityIdentifier("reader.bookAppearance.previewMode")
                            preview
                            backgroundPicker
                        }

                        Section("排版（日夜统一）") {
                            typographyControls
                        }

                        if scopeTab == .book {
                            Section {
                                Button("将本书方案应用到全部书籍") {
                                    applyBookProfileToGlobal()
                                }
                                .accessibilityIdentifier("reader.bookAppearance.applyToAll")
                            } footer: {
                                Text("会把当前书的白天/夜间方案设为全部书籍通用，并关闭本书独立覆盖。")
                            }
                        }
                    }
                }
                .appSettingsSurface()
                .disabled(saveTask != nil)
                .onChangeCompat(of: scopeTab) { newTab in
                    let profile = newTab == .book ? draft.bookProfile : draft.globalProfile
                    previewIsDark = profile.mode.isDark(systemIsDark: draft.systemIsDark)
                }
            }
            .tint(XiangseStyle.accent)
            .hidesNavigationBarCompat(isNavigationRoot: true)
        }
        .alert("阅读方案", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("确定", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
        .premiumPaywallSheet(feature: $paywallFeature)
        .onDisappear { saveTask?.cancel() }
    }

    private var variant: ReaderBookAppearanceProfile.Variant { activeProfile[previewIsDark] }

    private var unifiedLayout: ReaderLayoutPreferences { activeProfile.unifiedLayout }

    private static let noWallpaperTag = -9_999

    private var previewTheme: ReaderThemeOption {
        let paletteIndex = appearance.normalizedThemeIndex(variant.themeIndex, isDark: previewIsDark)
        let wallpaper = activeProfile.wallpaperIndex.flatMap { index in
            appearance.wallpapers.first(where: { $0.storageIndex == index })
        }
        return appearance.previewAppearance(
            paletteIndex: paletteIndex,
            wallpaper: wallpaper,
            isDark: previewIsDark
        ).option
    }

    private var preview: some View {
        let font = ReaderFontOption.normalizedFontName(unifiedLayout.fontName)
        let size = unifiedLayout.fontSize
        return Text("翻过这一页，故事继续。\n窗外是另一番光景。")
            .font(font.isEmpty ? .system(size: size) : .custom(font, size: size))
            .foregroundStyle(previewTheme.textColor)
            .lineSpacing(unifiedLayout.lineSpacing)
            .padding(AppSpacing.standard)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                ZStack {
                    previewTheme.fallbackBackgroundColor
                    ReaderThemeTextureView(theme: previewTheme)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .accessibilityIdentifier("reader.bookAppearance.preview")
    }

    private var backgroundPicker: some View {
        let paletteOptions = appearance.colorThemes(for: previewIsDark)
        let paletteSelection = Binding(
            get: { appearance.normalizedThemeIndex(variant.themeIndex, isDark: previewIsDark) },
            set: { newIndex in
                activeProfileBinding.wrappedValue[previewIsDark].themeIndex = newIndex
                activeProfileBinding.wrappedValue[previewIsDark].customThemeID = appearance.customThemeID(for: newIndex)
                activeProfileBinding.wrappedValue.wallpaperVersion = 1
                ReaderQuickThemeHistory.recordUse(ofStorageIndex: newIndex)
            }
        )
        let wallpaperOptions = appearance.wallpapers
        let wallpaperSelection = Binding<Int>(
            get: { activeProfile.wallpaperIndex ?? Self.noWallpaperTag },
            set: { newValue in
                var profile = activeProfileBinding.wrappedValue
                if newValue == Self.noWallpaperTag {
                    profile.wallpaperIndex = nil
                    profile.wallpaperCustomID = nil
                } else {
                    let wallpaper = wallpaperOptions.first(where: { $0.storageIndex == newValue })
                    profile.wallpaperIndex = newValue
                    profile.wallpaperCustomID = wallpaper?.customThemeID
                }
                profile.wallpaperVersion = 1
                activeProfileBinding.wrappedValue = profile
            }
        )
        return Group {
            Picker("配色主题", selection: paletteSelection) {
                ForEach(paletteOptions) { theme in Text(theme.title).tag(theme.storageIndex) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("reader.bookAppearance.background")
            Picker("壁纸（日夜共用）", selection: wallpaperSelection) {
                Text("无壁纸").tag(Self.noWallpaperTag)
                ForEach(wallpaperOptions) { wallpaper in Text(wallpaper.title).tag(wallpaper.storageIndex) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("reader.bookAppearance.wallpaper")
        }
    }

    private var typographyControls: some View {
        let fontOptions = appearance.fontOptions
        let fontSelection = Binding(
            get: { fontOptions.contains(where: { $0.fontName == unifiedLayout.fontName }) ? unifiedLayout.fontName : "" },
            set: { activeProfileBinding.wrappedValue.unifiedLayout.fontName = $0 }
        )
        return Group {
            Picker("字体", selection: fontSelection) {
                ForEach(fontOptions) { option in Text(option.title).tag(option.fontName) }
            }
            .pickerStyle(.menu)
            ReaderTypographyStepperRow(
                title: "字号",
                value: unifiedLayout.fontSize,
                range: ReaderTypographyLimits.fontSize,
                step: 1,
                onCommit: { activeProfileBinding.wrappedValue.unifiedLayout.fontSize = $0 },
                onEditingChanged: { _ in },
                inputCoordinator: inputCoordinator,
                fieldID: "bookAppearance.fontSize",
                useSystemFormStyle: true
            )
            .accessibilityIdentifier("reader.bookAppearance.fontSize")
            ReaderTypographyStepperRow(
                title: "行距",
                value: unifiedLayout.lineSpacing,
                range: ReaderTypographyLimits.lineSpacing,
                step: 1,
                onCommit: { activeProfileBinding.wrappedValue.unifiedLayout.lineSpacing = $0 },
                onEditingChanged: { _ in },
                inputCoordinator: inputCoordinator,
                fieldID: "bookAppearance.lineSpacing",
                useSystemFormStyle: true
            )
            .accessibilityIdentifier("reader.bookAppearance.lineSpacing")
        }
    }

    private func applyBookProfileToGlobal() {
        var promoted = draft.bookProfile
        promoted.enabled = true
        draft.globalProfile = promoted
        draft.bookProfile.enabled = false
        scopeTab = .global
    }

    private func save() {
        guard saveTask == nil else { return }
        guard inputCoordinator.commitActiveField() else { return }
        saveTask = Task {
            defer { saveTask = nil }
            do {
                try await preferences.saveBookAppearance(draft, using: appearance)
                dismiss()
            } catch is CancellationError {
            } catch let required as PremiumRequiredError {
                paywallFeature = required.feature
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
