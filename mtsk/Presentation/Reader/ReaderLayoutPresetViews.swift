//
//  ReaderLayoutPresetViews.swift
//  mtsk
//

import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Save Sheet Mode

enum ReaderLayoutPresetSaveMode: Identifiable, Equatable {
    case create
    case saveAs
    case update(ReaderCustomLayoutPreset)
    case rename(ReaderCustomLayoutPreset)

    var id: String {
        switch self {
        case .create: return "create"
        case .saveAs: return "saveAs"
        case .update(let preset): return "update.\(preset.id)"
        case .rename(let preset): return "rename.\(preset.id)"
        }
    }

    var navigationTitle: String {
        switch self {
        case .create: return String(localized: "保存为新方案")
        case .saveAs: return String(localized: "另存为新方案")
        case .update: return String(localized: "更新排版方案")
        case .rename: return String(localized: "重命名方案")
        }
    }

    var confirmButtonTitle: String {
        switch self {
        case .create, .saveAs: return String(localized: "保存")
        case .update: return String(localized: "更新")
        case .rename: return String(localized: "确定")
        }
    }

    var showsFontToggle: Bool {
        switch self {
        case .create, .saveAs, .update: return true
        case .rename: return false
        }
    }

    var editingPreset: ReaderCustomLayoutPreset? {
        switch self {
        case .create, .saveAs: return nil
        case .update(let preset), .rename(let preset): return preset
        }
    }
}

// MARK: - Single-Row Preset Bar

struct ReaderLayoutPresetBar: View {
    let matchState: ReaderLayoutPresetMatchState
    let onOpenPicker: () -> Void
    let onUpdateCurrent: (ReaderCustomLayoutPreset) -> Void
    let onSaveAs: () -> Void
    let onImport: () -> Void
    let onManage: () -> Void
    let onExportCurrent: (ReaderLayoutPresetEntry) -> Void

    @Environment(\.colorScheme) private var inheritedScheme

    private var isInk: Bool {
        AppSkinLayout.active.readerSettings.isInk
    }

    private var activeEntry: ReaderLayoutPresetEntry? {
        switch matchState {
        case .exact(let entry), .modified(let entry):
            return entry
        case .unsaved:
            return nil
        }
    }

    private var updatableCustomPreset: ReaderCustomLayoutPreset? {
        if case .modified(.custom(let preset)) = matchState {
            return preset
        }
        return nil
    }

    private var primaryLabel: String {
        switch matchState {
        case .exact(let entry):
            return entry.name
        case .modified(let entry):
            return entry.name
        case .unsaved:
            return String(localized: "未保存为方案")
        }
    }

    private var isModified: Bool {
        if case .modified = matchState { return true }
        return false
    }

    private var isUnsaved: Bool {
        if case .unsaved = matchState { return true }
        return false
    }

    private var textPrimary: Color {
        isInk ? InkReader.text : ReadingChromeStyle.onChrome(0.92)
    }

    private var textSecondary: Color {
        isInk ? InkReader.secondary : ReadingChromeStyle.onChrome(0.62)
    }

    private var accentColor: Color {
        isInk ? InkReader.accent : ReaderSettingsStyle.accent
    }

    private var pillBackground: Color {
        isInk ? InkReader.fill : ReaderSettingsStyle.controlBackground.opacity(0.75)
    }

    private var hairlineColor: Color {
        isInk ? InkReader.hairline : ReadingChromeStyle.onChrome(0.12)
    }

    var body: some View {
        HStack(spacing: 8) {
            Text("方案")
                .appChromeFont(size: 13, weight: .medium)
                .foregroundStyle(textSecondary)
                .fixedSize(horizontal: true, vertical: false)

            Button {
                AppHaptics.light()
                onOpenPicker()
            } label: {
                HStack(spacing: 5) {
                    Text(primaryLabel)
                        .appChromeFont(size: 14, weight: .medium)
                        .foregroundStyle(isUnsaved ? textSecondary : textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if isModified {
                        Text("· 已修改")
                            .appChromeFont(size: 12, weight: .medium)
                            .foregroundStyle(accentColor)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.down")
                        .appChromeFont(size: 11, weight: .semibold)
                        .foregroundStyle(textSecondary)
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(pillBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(hairlineColor, lineWidth: 0.75)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(minHeight: 44)
            .accessibilityIdentifier("reader.typographyEditor.presetBar.picker")
            .accessibilityLabel(isModified ? "排版方案，\(primaryLabel)，已修改" : "排版方案，\(primaryLabel)")
            .accessibilityHint("轻点切换或管理排版方案")

            Menu {
                if let customPreset = updatableCustomPreset {
                    Button {
                        onUpdateCurrent(customPreset)
                    } label: {
                        Label("更新当前方案", systemImage: "arrow.triangle.2.circlepath")
                    }
                }

                Button {
                    onSaveAs()
                } label: {
                    Label("另存为新方案", systemImage: "plus.square.on.square")
                }

                Button {
                    onImport()
                } label: {
                    Label("导入方案", systemImage: "square.and.arrow.down")
                }

                Button {
                    onManage()
                } label: {
                    Label("管理方案", systemImage: "slider.horizontal.3")
                }

                if let activeEntry {
                    Divider()
                    Button {
                        onExportCurrent(activeEntry)
                    } label: {
                        Label("导出当前方案", systemImage: "square.and.arrow.up")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .appChromeFont(size: 16, weight: .semibold)
                    .foregroundStyle(textPrimary)
                    .frame(width: 44, height: 44)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(pillBackground)
                            .padding(.vertical, 3)
                    )
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("reader.typographyEditor.presetBar.menu")
            .accessibilityLabel("更多方案操作")
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.typographyEditor.presetBar")
        .environment(\.colorScheme, AppSkinBehavior.active.readerFollowsThemeColorScheme ? inheritedScheme : .dark)
    }
}

// MARK: - Preset Picker Sheet

struct ReaderLayoutPresetPickerSheet: View {
    @ObservedObject var presetStore: ReaderLayoutPresetStore
    @ObservedObject var appearanceLibrary: ReaderAppearanceLibrary
    let deviceClass: ReaderLayoutPreset.DeviceClass
    let currentDraft: ReaderLayoutPreferences
    let onApplyEntry: (ReaderLayoutPresetEntry) -> Void
    let onSaveNew: () -> Void
    let onImport: () -> Void
    let onExport: (ReaderLayoutPresetEntry) -> Void
    let onUpdateCustom: (ReaderCustomLayoutPreset) -> Void
    let onRenameCustom: (ReaderCustomLayoutPreset) -> Void
    let onDuplicateEntry: (ReaderLayoutPresetEntry) -> Void
    let onDeleteCustom: (ReaderCustomLayoutPreset) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var pendingUpdatePreset: ReaderCustomLayoutPreset?
    @State private var pendingDeletePreset: ReaderCustomLayoutPreset?
    @State private var errorMessage: String?

    private var entries: [ReaderLayoutPresetEntry] {
        presetStore.entries(for: deviceClass)
    }

    private var matchState: ReaderLayoutPresetMatchState {
        presetStore.matchState(for: currentDraft, deviceClass: deviceClass)
    }

    var body: some View {
        CompatibleNavigationRoot {
            VStack(spacing: 0) {
                AppChromeBar(
                    title: String(localized: "排版方案"),
                    leading: {
                        Button("关闭") { dismiss() }
                            .buttonStyle(AppPressableButtonStyle())
                            .appChromeFont(size: 16, weight: .regular)
                            .foregroundStyle(XiangseStyle.accent)
                            .frame(minWidth: 44, minHeight: AppControlMetrics.minimumTouchTarget)
                            .accessibilityIdentifier("reader.layoutPresetPicker.close")
                    },
                    trailing: {
                        NavigationLink {
                            ReaderLayoutPresetManagerView(
                                presetStore: presetStore,
                                deviceClass: deviceClass,
                                currentFontSize: currentDraft.fontSize,
                                onRenameCustom: { preset in
                                    dismiss()
                                    onRenameCustom(preset)
                                },
                                onExportEntry: { entry in
                                    dismiss()
                                    onExport(entry)
                                }
                            )
                        } label: {
                            Text("管理")
                                .appChromeFont(size: 16, weight: .medium)
                                .foregroundStyle(XiangseStyle.accent)
                                .frame(minWidth: 44, minHeight: AppControlMetrics.minimumTouchTarget)
                        }
                        .accessibilityIdentifier("reader.layoutPresetPicker.manage")
                    }
                )

                List {
                    Section {
                        Button {
                            dismiss()
                            onSaveNew()
                        } label: {
                            Label("将当前排版保存为新方案", systemImage: "plus.circle.fill")
                                .appChromeFont(size: 15, weight: .medium)
                                .foregroundStyle(XiangseStyle.accent)
                                .frame(minHeight: 36, alignment: .leading)
                        }
                        .accessibilityIdentifier("reader.layoutPresetPicker.saveNew")

                        Button {
                            dismiss()
                            onImport()
                        } label: {
                            Label("导入方案", systemImage: "square.and.arrow.down")
                                .appChromeFont(size: 15, weight: .regular)
                                .foregroundStyle(.primary)
                                .frame(minHeight: 36, alignment: .leading)
                        }
                        .accessibilityIdentifier("reader.layoutPresetPicker.import")
                    }

                    Section {
                        ForEach(entries) { entry in
                            presetRow(entry)
                        }
                    } header: {
                        Text("全部方案")
                    }
                }
                .listStyle(.insetGrouped)
                .tint(XiangseStyle.accent)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .hidesNavigationBarCompat(isNavigationRoot: true)
        }
        .alert(
            "更新方案",
            isPresented: Binding(
                get: { pendingUpdatePreset != nil },
                set: { if !$0 { pendingUpdatePreset = nil } }
            )
        ) {
            Button("取消", role: .cancel) {
                pendingUpdatePreset = nil
            }
            Button("覆盖更新") {
                if let target = pendingUpdatePreset {
                    pendingUpdatePreset = nil
                    dismiss()
                    onUpdateCustom(target)
                }
            }
        } message: {
            if let target = pendingUpdatePreset {
                if let missingName = target.font.missingDisplayName(in: appearanceLibrary) {
                    Text("将使用当前编辑草稿更新「\(target.name)」。原字体「\(missingName)」当前未安装，下一步默认保留原字体引用。")
                } else {
                    Text("将使用当前编辑草稿更新「\(target.name)」。其他书籍已有的独立参数不会受影响。")
                }
            }
        }
        .alert(
            "删除排版方案",
            isPresented: Binding(
                get: { pendingDeletePreset != nil },
                set: { if !$0 { pendingDeletePreset = nil } }
            )
        ) {
            Button("取消", role: .cancel) {
                pendingDeletePreset = nil
            }
            Button("删除", role: .destructive) {
                if let target = pendingDeletePreset {
                    pendingDeletePreset = nil
                    onDeleteCustom(target)
                }
            }
        } message: {
            if let target = pendingDeletePreset {
                Text("确定删除「\(target.name)」？删除后当前阅读版面参数会保留。")
            }
        }
        .alert(
            "排版方案",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("确定", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    @ViewBuilder
    private func presetRow(_ entry: ReaderLayoutPresetEntry) -> some View {
        let isExactActive: Bool = {
            if case .exact(let matched) = matchState { return matched.id == entry.id }
            return false
        }()
        let isModifiedActive: Bool = {
            if case .modified(let matched) = matchState { return matched.id == entry.id }
            return false
        }()

        HStack(alignment: .center, spacing: 10) {
            Button {
                handleTapEntry(entry)
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(entry.name)
                                .appChromeFont(size: 15, weight: .medium)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)

                            Text(entry.isBuiltIn ? "内置" : "自定义")
                                .appChromeFont(size: 11, weight: .medium)
                                .foregroundStyle(entry.isBuiltIn ? Color.secondary : XiangseStyle.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill(entry.isBuiltIn ? Color(.tertiarySystemFill) : XiangseStyle.accent.opacity(0.14))
                                )

                            if isModifiedActive {
                                Text("已修改")
                                    .appChromeFont(size: 11, weight: .medium)
                                    .foregroundStyle(.orange)
                            }
                        }

                        Text(entry.summaryText)
                            .appChromeFont(size: 12.5, weight: .regular)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if entry.fontSpec.savesFont {
                            HStack(spacing: 4) {
                                Image(systemName: "textformat")
                                    .appChromeFont(size: 11, weight: .medium)
                                Text(fontBadgeText(for: entry.fontSpec))
                                    .appChromeFont(size: 11.5, weight: .regular)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .foregroundStyle(fontBadgeColor(for: entry.fontSpec))
                        }
                    }

                    Spacer(minLength: 6)

                    if isExactActive {
                        Image(systemName: "checkmark")
                            .appChromeFont(size: 14, weight: .semibold)
                            .foregroundStyle(XiangseStyle.accent)
                    } else if isModifiedActive {
                        Image(systemName: "circle.inset.filled")
                            .appChromeFont(size: 13, weight: .semibold)
                            .foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button {
                    handleTapEntry(entry)
                } label: {
                    Label("应用", systemImage: "checkmark.circle")
                }

                if case .custom(let custom) = entry {
                    Button {
                        pendingUpdatePreset = custom
                    } label: {
                        Label("更新方案", systemImage: "arrow.triangle.2.circlepath")
                    }

                    Button {
                        dismiss()
                        onRenameCustom(custom)
                    } label: {
                        Label("重命名", systemImage: "pencil")
                    }
                }

                Button {
                    onDuplicateEntry(entry)
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }

                Button {
                    dismiss()
                    onExport(entry)
                } label: {
                    Label("导出", systemImage: "square.and.arrow.up")
                }

                if case .custom(let custom) = entry {
                    Divider()
                    Button(role: .destructive) {
                        pendingDeletePreset = custom
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .appChromeFont(size: 15, weight: .semibold)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("\(entry.name) 更多操作")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.layoutPresetPicker.row.\(entry.id)")
    }

    private func handleTapEntry(_ entry: ReaderLayoutPresetEntry) {
        if case .exact(let current) = matchState, current.id == entry.id {
            dismiss()
            return
        }
        dismiss()
        onApplyEntry(entry)
    }

    private func fontBadgeText(for spec: ReaderLayoutFontSpec) -> String {
        switch spec.resolve(appearanceLibrary: appearanceLibrary) {
        case .keepCurrent:
            return ""
        case .apply(let fontName):
            return fontName.isEmpty ? "字体：系统默认字体" : "字体：\(spec.displayTitle)"
        case .missing(let displayName, _):
            return "缺少字体：\(displayName)"
        }
    }

    private func fontBadgeColor(for spec: ReaderLayoutFontSpec) -> Color {
        if case .missing = spec.resolve(appearanceLibrary: appearanceLibrary) {
            return .orange
        }
        return .secondary
    }
}

// MARK: - Preset Save / Rename / Update Sheet

struct ReaderLayoutPresetSaveSheet: View {
    @ObservedObject var presetStore: ReaderLayoutPresetStore
    @ObservedObject var appearanceLibrary: ReaderAppearanceLibrary
    let mode: ReaderLayoutPresetSaveMode
    let draft: ReaderLayoutPreferences
    var suggestedName: String? = nil
    let onSaved: (ReaderCustomLayoutPreset) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var nameInput: String
    @State private var fontUpdateChoice: ReaderLayoutPresetFontUpdateChoice
    @State private var validationError: String?

    @MainActor
    init(
        presetStore: ReaderLayoutPresetStore,
        appearanceLibrary: ReaderAppearanceLibrary,
        mode: ReaderLayoutPresetSaveMode,
        draft: ReaderLayoutPreferences,
        suggestedName: String? = nil,
        onSaved: @escaping (ReaderCustomLayoutPreset) -> Void
    ) {
        self.presetStore = presetStore
        self.appearanceLibrary = appearanceLibrary
        self.mode = mode
        self.draft = draft
        self.suggestedName = suggestedName
        self.onSaved = onSaved

        switch mode {
        case .create, .saveAs:
            _nameInput = State(initialValue: suggestedName ?? "")
            _fontUpdateChoice = State(initialValue: .unspecified)
        case .update(let preset):
            _nameInput = State(initialValue: preset.name)
            _fontUpdateChoice = State(
                initialValue: ReaderLayoutPresetFontUpdateChoice.defaultChoice(
                    for: preset.font,
                    currentFontName: draft.fontName,
                    appearanceLibrary: appearanceLibrary
                )
            )
        case .rename(let preset):
            _nameInput = State(initialValue: preset.name)
            _fontUpdateChoice = State(initialValue: .keepExisting)
        }
    }

    private var capturedFontSpec: ReaderLayoutFontSpec {
        ReaderLayoutFontSpec.capturing(fontName: draft.fontName, appearanceLibrary: appearanceLibrary)
    }

    private var existingMissingFontName: String? {
        guard case .update(let preset) = mode else { return nil }
        return preset.font.missingDisplayName(in: appearanceLibrary)
    }

    private var resolvedFontSpec: ReaderLayoutFontSpec {
        switch mode {
        case .create, .saveAs:
            return fontUpdateChoice.resolved(
                existing: .unspecified,
                currentFontName: draft.fontName,
                appearanceLibrary: appearanceLibrary
            )
        case .update(let preset):
            return fontUpdateChoice.resolved(
                existing: preset.font,
                currentFontName: draft.fontName,
                appearanceLibrary: appearanceLibrary
            )
        case .rename(let preset):
            return preset.font
        }
    }

    private var currentFontDisplayTitle: String {
        displayDescription(for: capturedFontSpec)
    }

    private func displayDescription(for spec: ReaderLayoutFontSpec) -> String {
        switch spec {
        case .unspecified:
            return String(localized: "不指定字体")
        case .system:
            return String(localized: "系统默认字体")
        case .named(_, let displayName):
            return displayName
        }
    }

    private var trimmedName: String {
        nameInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        CompatibleNavigationRoot {
            VStack(spacing: 0) {
                AppChromeBar(
                    title: mode.navigationTitle,
                    leading: {
                        Button("取消") { dismiss() }
                            .buttonStyle(AppPressableButtonStyle())
                            .appChromeFont(size: 16, weight: .regular)
                            .foregroundStyle(XiangseStyle.accent)
                            .frame(minWidth: 44, minHeight: AppControlMetrics.minimumTouchTarget)
                            .accessibilityIdentifier("reader.layoutPresetSave.cancel")
                    },
                    trailing: {
                        Button(mode.confirmButtonTitle) { commit() }
                            .buttonStyle(AppPressableButtonStyle())
                            .appChromeFont(size: 16, weight: .semibold)
                            .foregroundStyle(trimmedName.isEmpty ? Color.secondary : XiangseStyle.accent)
                            .disabled(trimmedName.isEmpty)
                            .frame(minWidth: 44, minHeight: AppControlMetrics.minimumTouchTarget)
                            .accessibilityIdentifier("reader.layoutPresetSave.confirm")
                    }
                )

                Form {
                    Section {
                        TextField("例如：小说精排", text: $nameInput)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .onChangeCompat(of: nameInput) { _ in
                                if validationError != nil {
                                    validateInline()
                                }
                            }
                            .accessibilityIdentifier("reader.layoutPresetSave.nameField")

                        if let validationError {
                            Text(validationError)
                                .appChromeFont(size: 12.5, weight: .regular)
                                .foregroundStyle(.red)
                                .accessibilityIdentifier("reader.layoutPresetSave.error")
                        }
                    } header: {
                        Text("方案名称")
                    } footer: {
                        Text("最多 \(ReaderLayoutPresetStore.maxNameLength) 个字，名称不能与已有方案重复。")
                    }

                    if mode.showsFontToggle {
                        Section {
                            if let missingName = existingMissingFontName {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                        .padding(.top, 2)
                                    Text("原方案字体「\(missingName)」未在当前设备安装，默认保留原字体引用。")
                                        .appChromeFont(size: 13, weight: .regular)
                                        .foregroundStyle(.orange)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .accessibilityIdentifier("reader.layoutPresetSave.missingFontNotice")

                                fontChoiceRow(
                                    title: "保留原字体引用（\(missingName)）",
                                    choice: .keepExisting,
                                    accessibilityID: "reader.layoutPresetSave.fontChoice.keepExisting"
                                )
                                fontChoiceRow(
                                    title: "替换为当前字体（\(currentFontDisplayTitle)）",
                                    choice: .useCurrentFont,
                                    accessibilityID: "reader.layoutPresetSave.fontChoice.useCurrentFont"
                                )
                                fontChoiceRow(
                                    title: "不指定字体",
                                    choice: .unspecified,
                                    accessibilityID: "reader.layoutPresetSave.fontChoice.unspecified"
                                )
                            } else {
                                Toggle(
                                    "同时保存字体",
                                    isOn: Binding(
                                        get: { fontUpdateChoice != .unspecified },
                                        set: { isOn in
                                            if isOn {
                                                if case .update(let preset) = mode,
                                                   preset.font != .unspecified,
                                                   preset.font.matches(currentFontName: draft.fontName) {
                                                    fontUpdateChoice = .keepExisting
                                                } else {
                                                    fontUpdateChoice = .useCurrentFont
                                                }
                                            } else {
                                                fontUpdateChoice = .unspecified
                                            }
                                        }
                                    )
                                )
                                .tint(XiangseStyle.accent)
                                .accessibilityIdentifier("reader.layoutPresetSave.saveFontToggle")

                                if fontUpdateChoice != .unspecified {
                                    HStack {
                                        Text("将保存字体")
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Text(displayDescription(for: resolvedFontSpec))
                                            .fontWeight(.medium)
                                            .multilineTextAlignment(.trailing)
                                    }
                                    .accessibilityIdentifier("reader.layoutPresetSave.fontPreview")
                                }
                            }
                        } header: {
                            Text("字体选项")
                        } footer: {
                            fontSectionFooter
                        }
                    }

                    if case .rename = mode {
                        EmptyView()
                    } else {
                        Section("参数摘要") {
                            let snapshot = draft.toSnapshot().validated()
                            LabeledContentRow(title: "正文", value: snapshot.summaryText)
                            LabeledContentRow(
                                title: "边距",
                                value: "左右 \(Int(snapshot.horizontalPadding.rounded())) · 上 \(Int(snapshot.topMargin.rounded())) · 下 \(Int(snapshot.bottomMargin.rounded()))"
                            )
                        }
                    }
                }
                .appReadableWidth(AppWideLayout.listWidth)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .hidesNavigationBarCompat(isNavigationRoot: true)
        }
    }

    @ViewBuilder
    private var fontSectionFooter: some View {
        if let missingName = existingMissingFontName {
            switch fontUpdateChoice {
            case .keepExisting:
                Text("将保留原字体引用「\(missingName)」，在已安装该字体的设备上可继续自动应用。")
            case .useCurrentFont:
                Text("更新后将替换为「\(currentFontDisplayTitle)」，原字体引用会被覆盖。")
            case .unspecified:
                Text("更新后不再保存字体，应用该方案时保留当前阅读器已选字体。")
            }
        } else if fontUpdateChoice != .unspecified {
            Text("应用该方案时会同步切换为此字体；若目标设备未安装该字体，其余排版参数仍可正常应用。")
        } else {
            Text("关闭时，应用该方案会保留当前阅读器已选字体。")
        }
    }

    private func fontChoiceRow(
        title: String,
        choice: ReaderLayoutPresetFontUpdateChoice,
        accessibilityID: String
    ) -> some View {
        let isSelected = fontUpdateChoice == choice
        return Button {
            AppHaptics.light()
            fontUpdateChoice = choice
        } label: {
            HStack(spacing: 10) {
                Text(title)
                    .appChromeFont(size: 15, weight: isSelected ? .medium : .regular)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .appChromeFont(size: 14, weight: .semibold)
                        .foregroundStyle(XiangseStyle.accent)
                }
            }
            .frame(minHeight: 36, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityID)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func validateInline() {
        do {
            _ = try presetStore.validateName(nameInput, excludingID: mode.editingPreset?.id)
            validationError = nil
        } catch {
            validationError = error.localizedDescription
        }
    }

    private func commit() {
        do {
            let validName = try presetStore.validateName(nameInput, excludingID: mode.editingPreset?.id)
            let fontSpec = resolvedFontSpec
            let saved: ReaderCustomLayoutPreset

            switch mode {
            case .create, .saveAs:
                saved = try presetStore.create(
                    name: validName,
                    snapshot: draft.toSnapshot(),
                    font: fontSpec
                )
            case .update(let existing):
                if validName != existing.name {
                    _ = try presetStore.rename(id: existing.id, to: validName)
                }
                saved = try presetStore.update(
                    id: existing.id,
                    snapshot: draft.toSnapshot(),
                    font: fontSpec
                )
            case .rename(let existing):
                saved = try presetStore.rename(id: existing.id, to: validName)
            }

            validationError = nil
            onSaved(saved)
            dismiss()
        } catch {
            validationError = error.localizedDescription
        }
    }
}

// MARK: - Preset Manager View (Drag-to-Reorder + Rename / Duplicate / Export / Delete)

struct ReaderLayoutPresetManagerView: View {
    @ObservedObject var presetStore: ReaderLayoutPresetStore
    let deviceClass: ReaderLayoutPreset.DeviceClass
    let currentFontSize: Double
    let onRenameCustom: (ReaderCustomLayoutPreset) -> Void
    let onExportEntry: (ReaderLayoutPresetEntry) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var pendingDeletePreset: ReaderCustomLayoutPreset?
    @State private var errorMessage: String?

    private var entries: [ReaderLayoutPresetEntry] {
        presetStore.entries(for: deviceClass)
    }

    var body: some View {
        List {
            Section {
                ForEach(entries) { entry in
                    managerRow(entry)
                }
                .onMove { source, destination in
                    do {
                        try presetStore.move(
                            fromOffsets: source,
                            toOffset: destination,
                            deviceClass: deviceClass
                        )
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            } footer: {
                Text("拖动右侧手柄可调整方案显示顺序。内置方案支持排序、复制与导出，不可重命名、覆盖或删除。")
            }
        }
        .listStyle(.insetGrouped)
        .environment(\.editMode, .constant(.active))
        .tint(XiangseStyle.accent)
        .navigationTitle(String(localized: "管理方案"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
                    .accessibilityIdentifier("reader.layoutPresetManager.close")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
                    .accessibilityIdentifier("reader.layoutPresetManager.done")
            }
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .alert(
            "删除排版方案",
            isPresented: Binding(
                get: { pendingDeletePreset != nil },
                set: { if !$0 { pendingDeletePreset = nil } }
            )
        ) {
            Button("取消", role: .cancel) {
                pendingDeletePreset = nil
            }
            Button("删除", role: .destructive) {
                if let target = pendingDeletePreset {
                    pendingDeletePreset = nil
                    do {
                        try presetStore.delete(id: target.id)
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
        } message: {
            if let target = pendingDeletePreset {
                Text("确定删除「\(target.name)」？删除后当前阅读版面参数会保留。")
            }
        }
        .alert(
            "管理方案",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("确定", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    @ViewBuilder
    private func managerRow(_ entry: ReaderLayoutPresetEntry) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(entry.name)
                        .appChromeFont(size: 15, weight: .medium)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    if entry.isBuiltIn {
                        Image(systemName: "lock.fill")
                            .appChromeFont(size: 11, weight: .medium)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("内置方案不可修改或删除")
                    }
                }

                Text(entry.summaryText)
                    .appChromeFont(size: 12.5, weight: .regular)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 4)

            Menu {
                if case .custom(let custom) = entry {
                    Button {
                        onRenameCustom(custom)
                    } label: {
                        Label("重命名", systemImage: "pencil")
                    }
                }

                Button {
                    do {
                        _ = try presetStore.duplicate(
                            id: entry.id,
                            deviceClass: deviceClass,
                            currentFontSize: currentFontSize
                        )
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }

                Button {
                    onExportEntry(entry)
                } label: {
                    Label("导出", systemImage: "square.and.arrow.up")
                }

                if case .custom(let custom) = entry {
                    Divider()
                    Button(role: .destructive) {
                        pendingDeletePreset = custom
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .appChromeFont(size: 18, weight: .regular)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("\(entry.name) 操作")
        }
        .deleteDisabled(true)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if case .custom(let custom) = entry {
                Button(role: .destructive) {
                    pendingDeletePreset = custom
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
            Button {
                do {
                    _ = try presetStore.duplicate(
                        id: entry.id,
                        deviceClass: deviceClass,
                        currentFontSize: currentFontSize
                    )
                } catch {
                    errorMessage = error.localizedDescription
                }
            } label: {
                Label("复制", systemImage: "doc.on.doc")
            }
            .tint(.blue)
        }
        .accessibilityIdentifier("reader.layoutPresetManager.row.\(entry.id)")
    }
}

// MARK: - Preset Import Preview Sheet

struct ReaderLayoutPresetImportSheet: View {
    @ObservedObject var presetStore: ReaderLayoutPresetStore
    @ObservedObject var appearanceLibrary: ReaderAppearanceLibrary
    let transferFile: ReaderLayoutPresetTransferFile
    let onImported: (_ preset: ReaderCustomLayoutPreset, _ applyToDraft: Bool) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var nameInput: String
    @State private var overwriteExistingCustom: Bool = false
    @State private var validationError: String?
    @State private var pendingOverwriteApplyToDraft: Bool?

    @MainActor
    init(
        presetStore: ReaderLayoutPresetStore,
        appearanceLibrary: ReaderAppearanceLibrary,
        transferFile: ReaderLayoutPresetTransferFile,
        onImported: @escaping (_ preset: ReaderCustomLayoutPreset, _ applyToDraft: Bool) -> Void
    ) {
        self.presetStore = presetStore
        self.appearanceLibrary = appearanceLibrary
        self.transferFile = transferFile
        self.onImported = onImported

        let initialName: String
        if (try? presetStore.validateName(transferFile.name)) != nil {
            initialName = transferFile.name
        } else {
            initialName = presetStore.suggestedUniqueName(base: transferFile.name)
        }
        _nameInput = State(initialValue: initialName)
    }

    private var collidingOriginalCustomPreset: ReaderCustomLayoutPreset? {
        let key = transferFile.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return presetStore.customPresets.first { $0.name.lowercased() == key }
    }

    private var collidingTypedCustomPreset: ReaderCustomLayoutPreset? {
        let key = nameInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        return presetStore.customPresets.first { $0.name.lowercased() == key }
    }

    private var overwriteTargetCustomPreset: ReaderCustomLayoutPreset? {
        collidingTypedCustomPreset ?? collidingOriginalCustomPreset
    }

    private var fontResolution: ReaderLayoutFontSpec.Resolution {
        transferFile.effectiveFont.resolve(appearanceLibrary: appearanceLibrary)
    }

    private var snapshot: ReaderLayoutSnapshot {
        transferFile.parameters.validated()
    }

    var body: some View {
        CompatibleNavigationRoot {
            VStack(spacing: 0) {
                AppChromeBar(
                    title: String(localized: "导入排版方案"),
                    leading: {
                        Button("取消") { dismiss() }
                            .buttonStyle(AppPressableButtonStyle())
                            .appChromeFont(size: 16, weight: .regular)
                            .foregroundStyle(XiangseStyle.accent)
                            .frame(minWidth: 44, minHeight: AppControlMetrics.minimumTouchTarget)
                            .accessibilityIdentifier("reader.layoutPresetImport.cancel")
                    },
                    trailing: {
                        Color.clear.frame(width: 44, height: AppControlMetrics.minimumTouchTarget)
                    }
                )

                Form {
                    Section {
                        TextField("方案名称", text: $nameInput)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .disabled(overwriteExistingCustom)
                            .onChangeCompat(of: nameInput) { _ in
                                validationError = nil
                            }
                            .accessibilityIdentifier("reader.layoutPresetImport.nameField")

                        if let target = overwriteTargetCustomPreset {
                            Toggle("覆盖已有自定义方案「\(target.name)」", isOn: $overwriteExistingCustom)
                                .tint(.orange)
                                .onChangeCompat(of: overwriteExistingCustom) { isOn in
                                    validationError = nil
                                    if isOn {
                                        nameInput = target.name
                                    }
                                }
                                .accessibilityIdentifier("reader.layoutPresetImport.overwriteToggle")
                        }

                        if let validationError {
                            Text(validationError)
                                .appChromeFont(size: 12.5, weight: .regular)
                                .foregroundStyle(.red)
                                .accessibilityIdentifier("reader.layoutPresetImport.error")
                        }
                    } header: {
                        Text("方案名称")
                    } footer: {
                        Text("跨设备导入默认创建为新副本。内置方案不可覆盖。")
                    }

                    Section("字体状态") {
                        fontStatusRow
                    }

                    Section("参数摘要") {
                        LabeledContentRow(
                            title: "正文",
                            value: "字号 \(Int(snapshot.fontSize.rounded())) · 行距 \(Int(snapshot.lineSpacing.rounded())) · 段距 \(Int(snapshot.paragraphSpacing.rounded())) · 字距 \(formatOneDecimal(snapshot.wordSpacing))"
                        )
                        LabeledContentRow(
                            title: "正文边距",
                            value: "左右 \(Int(snapshot.horizontalPadding.rounded())) · 上 \(Int(snapshot.topMargin.rounded())) · 下 \(Int(snapshot.bottomMargin.rounded()))"
                        )
                        LabeledContentRow(
                            title: "标题",
                            value: "相对字号 \(signedInt(snapshot.titleFontSizeOffset)) · 行距 \(Int(snapshot.titleLineSpacing.rounded())) · 上间距 \(Int(snapshot.titleTopSpacing.rounded())) · 下间距 \(Int(snapshot.titleBottomSpacing.rounded()))"
                        )
                        LabeledContentRow(
                            title: "页眉",
                            value: snapshot.showChapterTitle
                                ? "显示 · 字号 \(Int(snapshot.headerFontSize.rounded())) · 上边距 \(Int(snapshot.widgetTitleTop.rounded()))"
                                : "已关闭"
                        )
                        LabeledContentRow(
                            title: "页脚",
                            value: footerSummaryText(for: snapshot)
                        )
                    }

                    Section {
                        Button {
                            triggerImport(applyToDraft: true)
                        } label: {
                            Text("导入并试用")
                                .appChromeFont(size: 16, weight: .semibold)
                                .frame(maxWidth: .infinity, minHeight: AppControlMetrics.minimumTouchTarget)
                        }
                        .foregroundStyle(XiangseStyle.accent)
                        .accessibilityIdentifier("reader.layoutPresetImport.importAndTry")

                        Button {
                            triggerImport(applyToDraft: false)
                        } label: {
                            Text("仅导入到方案库")
                                .appChromeFont(size: 15, weight: .medium)
                                .frame(maxWidth: .infinity, minHeight: AppControlMetrics.minimumTouchTarget)
                        }
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("reader.layoutPresetImport.importOnly")
                    } footer: {
                        Text("「导入并试用」会将参数应用到当前编辑草稿，实际生效仍由编辑器右上角「完成」决定。")
                    }
                }
                .appReadableWidth(AppWideLayout.listWidth)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .hidesNavigationBarCompat(isNavigationRoot: true)
        }
        .alert(
            "确认覆盖已有方案",
            isPresented: Binding(
                get: { pendingOverwriteApplyToDraft != nil },
                set: { if !$0 { pendingOverwriteApplyToDraft = nil } }
            )
        ) {
            Button("取消", role: .cancel) {
                pendingOverwriteApplyToDraft = nil
            }
            Button("确认覆盖", role: .destructive) {
                if let applyToDraft = pendingOverwriteApplyToDraft {
                    pendingOverwriteApplyToDraft = nil
                    executeImport(applyToDraft: applyToDraft, confirmedOverwrite: true)
                }
            }
        } message: {
            if let target = overwriteTargetCustomPreset {
                Text("将覆盖自定义方案「\(target.name)」的所有排版参数与字体设置，此操作不可撤销。")
            }
        }
    }

    @ViewBuilder
    private var fontStatusRow: some View {
        switch fontResolution {
        case .keepCurrent:
            Label("不指定字体（保留当前字体）", systemImage: "textformat")
                .foregroundStyle(.secondary)
        case .apply(let fontName) where fontName.isEmpty:
            Label("使用系统默认字体", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .apply:
            Label("字体可用：\(transferFile.effectiveFont.displayTitle)", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .missing(let displayName, _):
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .padding(.top, 2)
                Text("缺少字体：\(displayName)（其余参数仍可正常应用，安装字体后再次应用即可恢复）")
                    .appChromeFont(size: 13.5, weight: .regular)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func triggerImport(applyToDraft: Bool) {
        if overwriteExistingCustom, overwriteTargetCustomPreset != nil {
            pendingOverwriteApplyToDraft = applyToDraft
        } else {
            executeImport(applyToDraft: applyToDraft, confirmedOverwrite: false)
        }
    }

    private func executeImport(applyToDraft: Bool, confirmedOverwrite: Bool) {
        do {
            let imported: ReaderCustomLayoutPreset
            if overwriteExistingCustom, confirmedOverwrite, let target = overwriteTargetCustomPreset {
                imported = try presetStore.importTransferFile(
                    transferFile,
                    name: target.name,
                    overwritingCustomID: target.id
                )
            } else {
                let validName = try presetStore.validateName(nameInput)
                imported = try presetStore.importTransferFile(
                    transferFile,
                    name: validName,
                    overwritingCustomID: nil
                )
            }
            validationError = nil
            onImported(imported, applyToDraft)
            dismiss()
        } catch {
            validationError = error.localizedDescription
        }
    }

    private func footerSummaryText(for snapshot: ReaderLayoutSnapshot) -> String {
        var items: [String] = []
        if snapshot.showTime { items.append("时间") }
        if snapshot.showBatteryView { items.append("电池") }
        if snapshot.showBatteryLabel { items.append("电量") }
        if snapshot.showChapterProgress { items.append("章节页码") }
        if snapshot.showBookProgress { items.append("全书进度") }
        if items.isEmpty {
            return "已关闭"
        }
        return "\(items.joined(separator: "、")) · 字号 \(Int(snapshot.footerFontSize.rounded()))"
    }

    private func formatOneDecimal(_ value: Double) -> String {
        let rounded = ReaderTypographyLimits.roundedOneDecimal(value)
        if abs(rounded.rounded() - rounded) < 0.001 {
            return String(Int(rounded.rounded()))
        }
        return String(format: "%.1f", rounded)
    }

    private func signedInt(_ value: Double) -> String {
        let intVal = Int(value.rounded())
        return intVal > 0 ? "+\(intVal)" : "\(intVal)"
    }
}

// MARK: - Helper Row (iOS 15 Compatible)

private struct LabeledContentRow: View {
    let title: String
    let value: String

    var body: some View {
        AppAdaptivePair {
            Text(title)
                .appFont(size: 14)
                .foregroundStyle(.secondary)
        } second: {
            Text(value)
                .appFont(size: 14)
                .foregroundStyle(.primary)
        }
    }
}
