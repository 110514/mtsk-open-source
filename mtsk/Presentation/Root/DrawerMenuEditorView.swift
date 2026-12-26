import SwiftUI

/// Independent page for customizing the bookshelf side menu.
///
/// Uses a native `List` with edit mode active and system reorder controls. Section
/// captions are fixed rows inside one ForEach so entries can be dragged across
/// sections through the native reorder gesture.
struct DrawerMenuEditorView: View {
    let customGroups: [BookshelfCustomGroup]

    @Environment(\.dismiss) private var dismiss
    @AppStorage(DrawerMenuConfiguration.storageKey) private var storedJSON = ""
    @State private var configuration: DrawerMenuConfiguration = .standard
    @State private var allowsLANReading = PremiumGate.current?.allows(.lanReading) ?? true

    private var defaultValue: DrawerMenuConfiguration {
        DrawerMenuConfiguration.standard(customGroups: customGroups)
    }

    var body: some View {
        List {
            Section {
                ForEach(configuration.flatRows, id: \.self) { row in
                    rowView(row)
                }
                .onMove { source, destination in
                    var next = configuration
                    guard next.applyFlattenedMove(fromOffsets: source, toOffset: destination) else { return }
                    apply(next)
                }
                .deleteDisabled(true)
            } header: {
                Text("功能开关与排序")
                    .foregroundStyle(ShelfCustomizationTheme.secondaryText)
            }

            Section {
                Button("恢复默认", role: .destructive) {
                    AppHaptics.light()
                    apply(defaultValue)
                }
                .disabled(configuration == defaultValue)
                .listRowBackground(ShelfCustomizationTheme.card)
                .accessibilityIdentifier("drawer.menu.editor.reset")
            }
        }
        .environment(\.editMode, .constant(.active))
        .appReadableWidth(AppWideLayout.listWidth)
        .modifier(DrawerMenuEditorBackground())
        .hidesNavigationBarCompat(false, allowsBackGesture: true)
        .modifier(DrawerMenuEditorNavigationBarStyle())
        .tint(ShelfCustomizationTheme.accent)
        .navigationTitle("编辑侧滑菜单")
        .navigationBarTitleDisplayMode(.inline)
        // 保留系统原生返回按钮与交互式返回手势；NavigationBackGesture 会把返回按钮设为无文字箭头，
        // 并在 iOS 16 上允许边缘侧滑返回。
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
                    .accessibilityIdentifier("drawer.menu.editor.done")
            }
        }
        .onAppear {
            configuration = DrawerMenuConfiguration.current(customGroups: customGroups)
        }
        .onChangeCompat(of: storedJSON) { newValue in
            let decoded = DrawerMenuConfiguration.decoded(from: newValue, customGroups: customGroups)
            if decoded != configuration {
                configuration = decoded
            }
        }
        .onReceive(PremiumGate.observedAccess(for: .lanReading)) { allowsLANReading = $0 }
    }

    @ViewBuilder
    private func rowView(_ row: DrawerMenuConfiguration.FlatRow) -> some View {
        switch row {
        case .section(let section):
            Text(section.title)
                .font(.system(size: 11, weight: .medium))
                .kerning(1.2)
                .foregroundStyle(ShelfCustomizationTheme.tertiaryText)
                .padding(.top, 6)
                .listRowBackground(ShelfCustomizationTheme.card)
                .listRowSeparator(.hidden)
                .moveDisabled(true)
                .deleteDisabled(true)
                .accessibilityAddTraits(.isHeader)
        case .entry(let entry):
            entryRow(entry)
        }
    }

    private func entryRow(_ entry: DrawerMenuEntry) -> some View {
        let item = DrawerMenuItem(menuEntryID: entry.id, customGroups: customGroups)
        let title = item?.title ?? entry.id
        let isRequired = entry.id == DrawerMenuEntryID.settings
        return HStack(spacing: 12) {
            Image(systemName: item?.symbolName ?? "circle")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(entry.isEnabled ? ShelfCustomizationTheme.accent : ShelfCustomizationTheme.tertiaryText)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .foregroundStyle(entry.isEnabled ? ShelfCustomizationTheme.text : ShelfCustomizationTheme.secondaryText)
                    if entry.id == DrawerMenuEntryID.lanReading && !allowsLANReading {
                        PremiumFeatureBadge()
                    }
                }
                if isRequired {
                    Text("始终保留")
                        .font(.caption2)
                        .foregroundStyle(ShelfCustomizationTheme.secondaryText)
                }
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: Binding(
                get: { configuration.isEnabled(entry.id) },
                set: { newValue in
                    var next = configuration
                    guard next.setEnabled(newValue, forEntryID: entry.id) else { return }
                    apply(next)
                }
            ))
            .labelsHidden()
            .tint(ShelfCustomizationTheme.accent)
            .disabled(isRequired)
            .accessibilityIdentifier("drawer.menu.editor.toggle.\(entry.id)")
        }
        .listRowBackground(ShelfCustomizationTheme.card)
    }

    private func apply(_ next: DrawerMenuConfiguration) {
        configuration = next
        storedJSON = next.encodedJSONString() ?? ""
    }
}

/// 列表底色随主题变化；iOS 16 不叠 `ignoresSafeArea` 铺底，避免 AttributeGraph 布局循环。
private struct DrawerMenuEditorBackground: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content
                .scrollContentBackground(.hidden)
                .background(ShelfCustomizationTheme.canvas.ignoresSafeArea())
        } else if #available(iOS 16.0, *) {
            content
                .scrollContentBackground(.hidden)
                .background(ShelfCustomizationTheme.canvas)
        } else {
            content.background(ShelfCustomizationTheme.canvas)
        }
    }
}

/// 纸墨系主题下导航栏与页面共用同一主题底色，并去掉顶部滚动边缘效果，避免导航栏下方出现接缝。
/// iOS 26 起改用系统 Liquid Glass 导航栏：自定义整块背景不参与返回转场的圆角裁切，
/// 侧滑返回时会把页面左上角盖成直角（与 `InkPaperAppearance` 同一处理）。
private struct DrawerMenuEditorNavigationBarStyle: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
        } else if #available(iOS 16.0, *) {
            content
                .toolbarBackground(ShelfCustomizationTheme.canvas, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
        } else {
            content
        }
    }
}
