import SwiftUI

/// 「悬浮导航栏」按键管理：实时预览、开关、拖动排序与恢复默认。
/// 只读写本机偏好（`HomeDockConfiguration`），标题、图标与动作仍由共享层提供。
struct HomeDockSettingsView: View {
    @AppStorage(HomeDockConfiguration.dockConfigStorageKey) private var storedJSON = ""
    @AppStorage(HomeDockSettings.showsTextKey) private var showsText = true
    @AppStorage(HomeDockSettings.searchIndependentKey) private var searchIndependent = true
    @AppStorage(ReadingStatsHomePreference.key) private var showHomeReadingStats = ReadingStatsHomePreference.defaultValue
    @State private var configuration: HomeDockConfiguration = .standard
    /// 预览里的选中页：可点按/滑动试手感，不影响主页。
    @State private var previewMode: HomeMode = .bookshelf

    var body: some View {
        List {
            Section {
                preview
                    .environment(\.editMode, .constant(.inactive))
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowBackground(Color.clear)
            } header: {
                Text("预览")
            }

            Section {
                ForEach(mainEntries, id: \.id) { entry in
                    row(entry)
                }
                .onMove { source, destination in
                    moveMainEntries(fromOffsets: source, toOffset: destination)
                }
                .deleteDisabled(true)
            } header: {
                Text(HomeDockItemCategory.navigation.title)
            } footer: {
                Text("最多显示 \(HomeDockConfiguration.maxVisible) 项，「书架」「发现」始终显示。")
                if !showHomeReadingStats && configuration.isEnabled(.stats) {
                    Text("「首页显示统计」已关闭，首页和预览均隐藏统计。")
                }
            }

            Section {
                ForEach(toolEntries, id: \.id) { entry in
                    row(entry)
                }
                .deleteDisabled(true)
            } header: {
                Text(HomeDockItemCategory.tools.title)
            } footer: {
                Text("工具默认不占用导航栏位置，需要时可在这里开启；书架右上角的「+」仍保留导入书籍或书源、局域网阅读入口。")
            }

            Section {
                toggleRow("显示文字", isOn: $showsText, identifier: "settings.homeDock.toggle.text")
                toggleRow("搜索按钮独立", isOn: $searchIndependent,
                          identifier: "settings.homeDock.toggle.searchIndependent")
            }

            Section {
                Button("恢复默认") {
                    AppHaptics.light()
                    apply(.standard)
                }
                .disabled(configuration == .standard)
                .accessibilityIdentifier("settings.homeDock.reset")
            }
        }
        .environment(\.editMode, .constant(.active))
        .listStyle(.insetGrouped)
        .navigationTitle("悬浮导航栏")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            configuration = HomeDockConfiguration.decoded(from: storedJSON)
        }
        .onChangeCompat(of: storedJSON) { _ in
            let decoded = HomeDockConfiguration.decoded(from: storedJSON)
            if decoded != configuration { configuration = decoded }
        }
    }

    @ViewBuilder
    private var preview: some View {
        let items = configuration.visibleItems(showsStats: showHomeReadingStats)
        if #available(iOS 26.0, *) {
            HomeDockView(
                mode: $previewMode,
                items: items,
                barVisible: true,
                barFade: 1,
                barFadeFollowsGesture: true,
                onSearch: {},
                onSettings: {},
                importActions: .preview
            ) { _ in
                Color.clear
            }
            .frame(height: 96)
        } else {
            // 不支持系统悬浮栏的版本只展示按键配置，保留原首页。
            HStack(spacing: 8) {
                ForEach(items) { item in
                    Button {
                        if let page = item.page { previewMode = page }
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: item.symbolName)
                            if showsText && !(searchIndependent && item == .search) {
                                Text(item.title).font(.caption2).lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(item.page == previewMode ? ShelfCustomizationTheme.accent : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.title)
                }
            }
            .padding(8)
            .appGlass(in: Capsule())
        }
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>, identifier: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .accessibilityIdentifier(identifier)
        }
        .frame(minHeight: 44)
    }

    private func row(_ entry: HomeDockConfiguration.Entry) -> some View {
        let isAtLimit = !entry.isEnabled
            && configuration.visibleCount >= HomeDockConfiguration.maxVisible
        return HStack(spacing: 12) {
            let iconColor = entry.isEnabled ? ShelfCustomizationTheme.accent : ShelfCustomizationTheme.secondaryText
            Image(systemName: entry.id.symbolName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(iconColor.opacity(0.12))
                )
                .accessibilityHidden(true)
            Text(entry.id.title)
            Spacer(minLength: 8)
            Toggle(entry.id.title, isOn: Binding(
                get: { configuration.isEnabled(entry.id) },
                set: { newValue in
                    var next = configuration
                    guard next.setEnabled(newValue, for: entry.id) else {
                        // 被拒绝（固定项 / 已达上限）时回到存储值，保证开关不悬空。
                        configuration = HomeDockConfiguration.decoded(from: storedJSON)
                        return
                    }
                    apply(next)
                }
            ))
            .labelsHidden()
            .disabled(entry.id.isAlwaysShown || isAtLimit)
            .accessibilityIdentifier("settings.homeDock.toggle.\(entry.id.rawValue)")
        }
        .frame(minHeight: 44)
        .moveDisabled(entry.id.isPinnedLast)
        .accessibilityIdentifier("settings.homeDock.row.\(entry.id.rawValue)")
    }

    private var mainEntries: [HomeDockConfiguration.Entry] {
        configuration.entries.filter { $0.id.category == .navigation }
    }

    private var toolEntries: [HomeDockConfiguration.Entry] {
        configuration.entries.filter { $0.id.category == .tools }
    }

    /// 主列表只对非候选项排序；候选项维持原有相对顺序，由配置规范化放到固定末尾项之前。
    private func moveMainEntries(fromOffsets source: IndexSet, toOffset destination: Int) {
        var reordered = mainEntries
        reordered.move(fromOffsets: source, toOffset: destination)
        let next = HomeDockConfiguration(entries: reordered + toolEntries)
        guard next != configuration else { return }
        apply(next)
    }

    private func apply(_ next: HomeDockConfiguration) {
        configuration = next
        storedJSON = next.encodedJSONString() ?? ""
    }
}
