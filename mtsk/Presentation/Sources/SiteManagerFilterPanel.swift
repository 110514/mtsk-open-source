import SwiftUI

struct SiteManagerFilterPanel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var filterState: SiteReplicaStateFilter
    @Binding var filterFormat: SiteReplicaFormatFilter
    @Binding var filterGroup: SiteReplicaGroupFilter
    @Binding var smartFilter: SiteReplicaSmartFilter
    let sortMode: SiteManagerSortMode
    @Binding var searchText: String
    let isEditingList: Bool
    let selectedCount: Int
    let onOpenFilterSheet: () -> Void
    let onOpenGroupManager: () -> Void
    let onSelectQualitySort: () -> Void
    let onSelectManualSort: () -> Void

    private var activeFilterCount: Int {
        (filterFormat != .all ? 1 : 0)
            + (smartFilter != .all ? 1 : 0)
            + (filterGroup != .all ? 1 : 0)
    }

    var body: some View {
        VStack(spacing: AppSpacing.xSmall) {
            AppSearchBar(
                text: $searchText,
                placeholder: "搜索名称与 host",
                style: .capsule,
                clearAccessibilityLabel: "清除搜索"
            )

            // 精简为单一控制行：左侧状态分段 + 右侧「筛选（半屏平铺）/ 排序（2 项合一）」；窄屏/大字号自动上下排布。
            AppAdaptivePair(.actions) {
                AppSegmentedControl(
                    options: SiteReplicaStateFilter.allCases.map { ($0, $0.rawValue) },
                    selection: $filterState,
                    style: .surface,
                    height: 32,
                    accessibilityIdentifier: "site.filter.state"
                )
            } second: {
                HStack(spacing: 6) {
                    filterButton
                    groupManagerButton
                    sortMenu
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }

            if activeFilterCount > 0 {
                activeFilterChipsBar
                    .transition(.opacity)
            }

            if isEditingList {
                HStack(spacing: AppSpacing.compact) {
                    Text("点按书源可选择，批量操作仅应用于已选书源。")
                        .appFont(size: 12)
                        .foregroundStyle(InkPaper.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text("已选 \(selectedCount)")
                        .appFont(size: 12, weight: .semibold)
                        .foregroundStyle(XiangseStyle.readerAccent)
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, AppSpacing.standard)
        .padding(.top, AppSpacing.xSmall)
        .padding(.bottom, AppSpacing.xSmall)
        .background(InkPaper.groupedCanvas)
        .animation(AppMotion.overlay(reduceMotion: reduceMotion), value: activeFilterCount > 0)
    }

    private var filterButton: some View {
        Button(action: onOpenFilterSheet) {
            compactMenuPill(
                icon: activeFilterCount > 0
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease.circle",
                title: activeFilterCount > 0 ? "筛选 \(activeFilterCount)" : "筛选",
                isActive: activeFilterCount > 0
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(activeFilterCount > 0 ? "筛选，已选 \(activeFilterCount) 项" : "筛选书源")
        .accessibilityIdentifier("site.filter.smart")
    }

    /// 全页唯一的「管理分组」直达入口，与筛选、排序并排，无需钻进子菜单或二级弹窗。
    private var groupManagerButton: some View {
        Button(action: onOpenGroupManager) {
            compactMenuPill(
                icon: "folder",
                title: "分组",
                isActive: filterGroup != .all
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("管理分组")
        .accessibilityIdentifier("source.groups.manage")
    }

    /// 合并后的 2 项排序菜单：按质量排序 / 手动排序（选中即切换并在无筛选时开启拖拽）。
    private var sortMenu: some View {
        Menu {
            Button(action: onSelectQualitySort) {
                if sortMode == .quality {
                    Label(SiteManagerSortMode.quality.title, systemImage: "checkmark")
                } else {
                    Text(SiteManagerSortMode.quality.title)
                }
            }
            Button(action: onSelectManualSort) {
                if sortMode == .manual {
                    Label(SiteManagerSortMode.manual.title, systemImage: "checkmark")
                } else {
                    Text(SiteManagerSortMode.manual.title)
                }
            }
            .accessibilityIdentifier("source.sort.button")
        } label: {
            compactMenuPill(
                icon: "arrow.up.arrow.down",
                title: sortMode == .quality ? "质量" : "排序",
                isActive: sortMode == .quality
            )
        }
        .accessibilityLabel("排序方式，当前\(sortMode.title)")
        .accessibilityIdentifier("site.sort.mode")
    }

    /// 仅在已激活次级筛选时出现的紧凑条件条，点任意标签即可移除。
    private var activeFilterChipsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if filterGroup != .all {
                    removableChip("分组：\(filterGroup.title)") { filterGroup = .all }
                }
                if filterFormat != .all {
                    removableChip(filterFormat.rawValue) { filterFormat = .all }
                }
                if smartFilter != .all {
                    removableChip(smartFilter.rawValue) { smartFilter = .all }
                }
                Button("重置") {
                    filterGroup = .all
                    filterFormat = .all
                    smartFilter = .all
                }
                .appFont(size: 12, weight: .medium)
                .foregroundStyle(InkPaper.accent)
                .padding(.horizontal, 8)
                .appControlTarget()
                .buttonStyle(.plain)
            }
        }
        .reservesHomeSwipe()
        .accessibilityIdentifier("site.filter.activeChips")
    }

    private func compactMenuPill(icon: String, title: String, isActive: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .semibold))
            Text(title)
                .appFont(size: 12, weight: .semibold)
                .lineLimit(1)
        }
        .foregroundStyle(isActive ? InkPaper.accent : InkPaper.primaryText)
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(
            Capsule(style: .continuous)
                .fill(isActive ? InkPaper.accentSoft : InkPaper.cardSurface)
        )
        .overlay(
            Capsule(style: .continuous)
                .stroke(
                    isActive ? InkPaper.accent.opacity(0.35) : Color.skin(.siteChipOutline).opacity(0.75),
                    lineWidth: 0.6
                )
        )
        .appControlTarget()
    }

    private func removableChip(_ title: String, onRemove: @escaping () -> Void) -> some View {
        Button(action: onRemove) {
            HStack(spacing: 4) {
                Text(title)
                    .appFont(size: 12, weight: .medium)
                    .lineLimit(1)
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
            }
            .foregroundStyle(InkPaper.accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule(style: .continuous).fill(InkPaper.accentSoft))
            .frame(minHeight: AppControlMetrics.minimumTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("移除筛选 \(title)")
    }
}

/// 书源管理原生半屏筛选面板（0 嵌套，一页平铺：书源分组 / 书源格式 / 状态与类型）。
struct SiteManagerFilterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var filterGroup: SiteReplicaGroupFilter
    @Binding var filterFormat: SiteReplicaFormatFilter
    @Binding var smartFilter: SiteReplicaSmartFilter
    let availableGroups: [String]
    let groupCounts: [String: Int]
    let hasUngroupedSources: Bool
    let formatCounts: [SourceFormat: Int]
    let libraryFormatCounts: [SourceFormat: Int]
    let matchedCount: Int

    private var hasMultipleFormats: Bool {
        filterFormat != .all || libraryFormatCounts.filter({ $0.value > 0 }).count > 1
    }

    private var chipColumns: [GridItem] {
        if dynamicTypeSize.isAccessibilitySize {
            return [GridItem(.flexible())]
        }
        return [GridItem(.adaptive(minimum: 102), spacing: AppSpacing.compact)]
    }

    private var formatOptions: [SiteReplicaFormatFilter] {
        SiteReplicaFormatFilter.allCases.filter { filter in
            guard let format = filter.format else { return false }
            return filter == filterFormat || formatCounts[format, default: 0] > 0
        }
    }

    var body: some View {
        CompatibleNavigationRoot {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: AppSpacing.large) {
                        // 1. 书源分组（纯筛选，分组管理由外层「分组」按钮 1 步直达）
                        VStack(alignment: .leading, spacing: AppSpacing.small) {
                            sectionTitle("书源分组")

                            LazyVGrid(columns: chipColumns, alignment: .leading, spacing: AppSpacing.compact) {
                                filterChip(title: "全部", isSelected: filterGroup == .all) {
                                    filterGroup = .all
                                }
                                if hasUngroupedSources || filterGroup == .ungrouped {
                                    filterChip(title: "未分组", isSelected: filterGroup == .ungrouped) {
                                        filterGroup = .ungrouped
                                    }
                                }
                                ForEach(availableGroups, id: \.self) { group in
                                    let count = groupCounts[group, default: 0]
                                    filterChip(
                                        title: "\(group) \(count)",
                                        isSelected: filterGroup == .group(group)
                                    ) {
                                        filterGroup = .group(group)
                                    }
                                }
                            }
                            .accessibilityIdentifier("site.filter.group")
                        }

                        // 2. 书源格式（仅多格式书源库时出现）
                        if hasMultipleFormats {
                            VStack(alignment: .leading, spacing: AppSpacing.small) {
                                sectionTitle("书源格式")
                                LazyVGrid(columns: chipColumns, alignment: .leading, spacing: AppSpacing.compact) {
                                    filterChip(title: SiteReplicaFormatFilter.all.rawValue, isSelected: filterFormat == .all) {
                                        filterFormat = .all
                                    }
                                    ForEach(formatOptions) { option in
                                        if let format = option.format {
                                            filterChip(
                                                title: "\(format.title) \(formatCounts[format, default: 0])",
                                                isSelected: filterFormat == option
                                            ) {
                                                filterFormat = option
                                            }
                                        }
                                    }
                                }
                                .accessibilityIdentifier("site.filter.format")
                            }
                        }

                        // 3. 状态与类型（客观维护筛选项）
                        VStack(alignment: .leading, spacing: AppSpacing.small) {
                            sectionTitle("状态与类型")
                            LazyVGrid(columns: chipColumns, alignment: .leading, spacing: AppSpacing.compact) {
                                ForEach(SiteReplicaSmartFilter.allCases) { item in
                                    filterChip(title: item.rawValue, isSelected: smartFilter == item) {
                                        smartFilter = item
                                    }
                                }
                            }
                        }
                    }
                    .padding(AppSpacing.standard)
                }

                Divider()

                HStack(spacing: AppSpacing.compact) {
                    Button("重置") {
                        filterGroup = .all
                        filterFormat = .all
                        smartFilter = .all
                    }
                    .buttonStyle(AppSecondaryButtonStyle())

                    Button {
                        dismiss()
                    } label: {
                        Text("显示 \(matchedCount) 个书源")
                            .monospacedDigit()
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AppPrimaryButtonStyle())
                }
                .padding(.horizontal, AppSpacing.standard)
                .padding(.vertical, AppSpacing.small)
                .background(InkPaper.groupedCanvas)
            }
            .background(InkPaper.groupedCanvas)
            .navigationTitle("筛选书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                        .font(.system(size: 15, weight: .semibold))
                }
            }
        }
        .discoverSheetDetents(showsDragIndicator: true)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .appFont(size: 12.5, weight: .semibold)
            .foregroundStyle(InkPaper.secondaryText)
    }

    private func filterChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
        return Button(action: action) {
            Text(title)
                .appFont(size: 13, weight: isSelected ? .semibold : .regular)
                .lineLimit(1)
                .foregroundStyle(isSelected ? InkPaper.accent : InkPaper.primaryText)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: AppControlMetrics.minimumTouchTarget)
                .background(shape.fill(isSelected ? InkPaper.accentSoft : InkPaper.cardSurface))
                .overlay(
                    shape.stroke(
                        isSelected ? InkPaper.accent.opacity(0.45) : InkPaper.separator,
                        lineWidth: isSelected ? 1.1 : 0.6
                    )
                )
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
