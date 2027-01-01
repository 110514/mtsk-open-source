//  SourceGroupEditSheet.swift · 书源分组编辑与分组管理（新建 / 重命名 / 删除标签不删书源 / 按需清理导入符号）。

import SwiftUI

struct SourceGroupEditSheet: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let targetCount: Int
    let onCancel: () -> Void
    let onConfirm: ([String]) -> Void

    /// 弹层内展示的标签（含本次新建）；`selected` 为已勾选标签，按点选顺序保存。
    @State private var groups: [String]
    @State private var selected: [String]
    @State private var newGroupDraft = ""
    @State private var validationMessage: String?
    @FocusState private var isDraftFocused: Bool

    init(availableGroups: [String], initialSelected: [String], targetCount: Int,
         onCancel: @escaping () -> Void, onConfirm: @escaping ([String]) -> Void) {
        self.targetCount = targetCount
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        _groups = State(initialValue: SourceGroupTags.sortedForDisplay(availableGroups))
        _selected = State(initialValue: initialSelected)
    }

    var body: some View {
        content
            .discoverSheetDetents(showsDragIndicator: true)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: AppSpacing.standard) {
            Text("设置分组").appFont(size: 20, weight: .semibold)
            Text(targetCount > 1 ? "保存后将替换所选 \(targetCount) 个书源的全部分组。" : "保存后将替换该书源的全部分组。")
                .appFont(size: 12).foregroundStyle(Color.secondary)

            ScrollView {
                VStack(alignment: .leading, spacing: AppSpacing.small) {
                    if !groups.isEmpty {
                        sectionTitle("已有分组")
                        ForEach(groups, id: \.self) { groupRow($0) }
                    }

                    sectionTitle("新建分组")
                        .padding(.top, groups.isEmpty ? 0 : AppSpacing.xSmall)
                    HStack(spacing: AppSpacing.compact) {
                        TextField("例如：正版、仅发现、备用", text: $newGroupDraft)
                            .focused($isDraftFocused).submitLabel(.done).autocorrectionDisabled(true)
                            .appFont(size: 15).padding(.horizontal, AppSpacing.compact).padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                                .fill(Color(uiColor: .secondarySystemBackground)))
                            .onSubmit(addNewGroup)
                        Button("添加", action: addNewGroup).buttonStyle(AppSecondaryButtonStyle())
                    }
                    if let validationMessage {
                        Text(validationMessage).appFont(size: 12).foregroundStyle(InkPaper.danger)
                    }
                }
            }

            Text(selectionSummary).appFont(size: 12).foregroundStyle(Color.secondary)

            HStack(spacing: AppSpacing.compact) {
                Button("取消", action: onCancel).buttonStyle(AppSecondaryButtonStyle()).frame(maxWidth: .infinity)
                Button { onConfirm(selected) } label: { Text("保存").frame(maxWidth: .infinity) }.buttonStyle(AppPrimaryButtonStyle())
            }
        }
        .padding(AppSpacing.large)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).appFont(size: 12, weight: .semibold).foregroundStyle(InkPaper.secondaryText)
    }

    /// 保存后的分组按选择顺序写入；清空选择即移出全部分组。
    private var selectionSummary: String {
        !selected.isEmpty ? "已选：\(selected.joined(separator: " · "))" : targetCount > 1
            ? "未选择任何分组，保存后这些书源将不属于任何分组。" : "未选择任何分组，保存后该书源将不属于任何分组。"
    }

    private func groupRow(_ group: String) -> some View {
        let isOn = selected.contains(group)
        let shape = RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
        return Button { toggle(group) } label: {
            HStack(spacing: AppSpacing.small) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isOn ? InkPaper.accent : InkPaper.inkTertiary)
                Text(group).appFont(size: 14, weight: isOn ? .semibold : .regular).lineLimit(1)
                    .foregroundStyle(isOn ? InkPaper.accent : InkPaper.primaryText)
                Spacer(minLength: 4)
                if isOn { Text("已选").appFont(size: 11, weight: .semibold).foregroundStyle(InkPaper.accent) }
            }
            .padding(.horizontal, AppSpacing.compact).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: AppControlMetrics.minimumTouchTarget, alignment: .leading)
            .background(shape.fill(isOn ? InkPaper.accentSoft : Color(uiColor: .secondarySystemBackground)))
            .overlay(shape.stroke(isOn ? InkPaper.accent.opacity(0.55) : Color.clear, lineWidth: 1.2))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isOn ? group + "，已选中" : group)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func toggle(_ group: String) {
        withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
            if let index = selected.firstIndex(of: group) {
                selected.remove(at: index)
            } else {
                selected.append(group)
            }
        }
    }

    private func addNewGroup() {
        let trimmed = newGroupDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let error = SourceGroupTags.validationError(trimmed) { validationMessage = error; return }
        validationMessage = nil
        withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
            if !groups.contains(trimmed) { groups = SourceGroupTags.sortedForDisplay(groups + [trimmed]) }
            if !selected.contains(trimmed) { selected.append(trimmed) }
        }
        newGroupDraft = ""
        isDraftFocused = false
    }
}

/// 书源分组管理页：沿用 `BookshelfGroupManagerView` 的原生 `insetGrouped` 列表交互，
/// 支持行内新建、左滑/点按重命名、删除分组（仅摘除标签，绝不删除书源），以及按需清理导入装饰符号。
struct SiteManagerGroupManagerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: SourceLibraryViewModel
    @Binding var filterGroup: SiteReplicaGroupFilter
    let onRenameGroup: (String, String) async -> String?
    let onDeletedGroup: (String) -> Void
    let onRequestCleanupDirtyGroups: () -> Void

    @State private var newGroupDraft = ""
    @State private var inlineError: String?
    @State private var renamingGroup: String?
    @State private var renameDraft = ""
    @State private var renameError: String?
    @State private var pendingDeleteGroup: String?
    @State private var isMutating = false
    @FocusState private var isNewFieldFocused: Bool

    private var dirtyPlanCount: Int {
        viewModel.dirtyGroupCleanupPlan().count
    }

    var body: some View {
        CompatibleNavigationRoot {
            List {
                if dirtyPlanCount > 0 {
                    Section {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Label("检测到导入装饰符号", systemImage: "sparkles")
                                    .appFont(size: 13.5, weight: .semibold)
                                    .foregroundStyle(InkPaper.accent)
                                Text("共 \(dirtyPlanCount) 个书源含表情或重复标签，清理仅去除符号，不删书源。")
                                    .appFont(size: 12)
                                    .foregroundStyle(InkPaper.secondaryText)
                            }
                            Spacer(minLength: 4)
                            Button("清理") {
                                dismiss()
                                onRequestCleanupDirtyGroups()
                            }
                            .buttonStyle(AppSecondaryButtonStyle())
                            .accessibilityIdentifier("source.groups.cleanup")
                        }
                        .padding(.vertical, 2)
                    }
                    .inkListRowSurface()
                }

                Section {
                    HStack(spacing: AppSpacing.compact) {
                        TextField("例如：正版、仅发现、备用", text: $newGroupDraft)
                            .focused($isNewFieldFocused)
                            .submitLabel(.done)
                            .autocorrectionDisabled(true)
                            .onSubmit(createGroup)
                        Button("添加", action: createGroup)
                            .appFont(size: 14, weight: .semibold)
                            .foregroundStyle(InkPaper.accent)
                            .disabled(newGroupDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } header: {
                    Text("新建分组")
                } footer: {
                    if let inlineError {
                        Text(inlineError)
                            .foregroundStyle(InkPaper.danger)
                    }
                }
                .inkListRowSurface()

                Section {
                    if viewModel.sourceGroups.isEmpty {
                        Text("暂无分组，可在上方新建或长按书源设置分组。")
                            .appFont(size: 13)
                            .foregroundStyle(InkPaper.secondaryText)
                    } else {
                        let counts = viewModel.sourceGroupCounts
                        ForEach(viewModel.sourceGroups, id: \.self) { group in
                            groupManageRow(group: group, count: counts[group, default: 0])
                        }
                    }
                } header: {
                    Text("已有分组（\(viewModel.sourceGroups.count)）")
                } footer: {
                    Text("点按分组可立即筛选；左滑或点右侧图标可重命名或删除分组（仅移除标签，不会删除书源）。")
                }
                .inkListRowSurface()
            }
            .listStyle(.insetGrouped)
            .appSettingsSurface()
            .disabled(isMutating)
            .navigationTitle("管理分组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                        .font(.system(size: 15, weight: .semibold))
                }
            }
            .sheet(isPresented: Binding(
                get: { renamingGroup != nil },
                set: { if !$0 { renamingGroup = nil; renameError = nil } }
            )) {
                renameSheet
            }
            .confirmationDialog(
                "删除分组",
                isPresented: Binding(
                    get: { pendingDeleteGroup != nil },
                    set: { if !$0 { pendingDeleteGroup = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let target = pendingDeleteGroup {
                    Button("删除「\(target)」", role: .destructive) {
                        pendingDeleteGroup = nil
                        isMutating = true
                        Task {
                            _ = await viewModel.deleteSourceGroup(target)
                            onDeletedGroup(target)
                            isMutating = false
                        }
                    }
                }
                Button("取消", role: .cancel) { pendingDeleteGroup = nil }
            } message: {
                if let target = pendingDeleteGroup {
                    let count = viewModel.sourceGroupCounts[target, default: 0]
                    Text(count > 0
                        ? "将从 \(count) 个书源上移除「\(target)」标签，不会删除任何书源。"
                        : "将删除空分组「\(target)」。")
                }
            }
        }
        .discoverSheetDetents(showsDragIndicator: true)
    }

    private func groupManageRow(group: String, count: Int) -> some View {
        let isActiveFilter = filterGroup == .group(group)
        return HStack(spacing: 6) {
            Button {
                filterGroup = isActiveFilter ? .all : .group(group)
                dismiss()
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group)
                            .appFont(size: 15, weight: isActiveFilter ? .semibold : .medium)
                            .foregroundStyle(isActiveFilter ? InkPaper.accent : InkPaper.primaryText)
                        Text("\(count) 个书源")
                            .appFont(size: 12)
                            .foregroundStyle(InkPaper.secondaryText)
                            .monospacedDigit()
                    }
                    Spacer(minLength: 4)
                    if isActiveFilter {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(InkPaper.accent)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                startRename(group)
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(InkPaper.secondaryText)
                    .appControlTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("重命名 \(group)")

            Button {
                pendingDeleteGroup = group
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(InkPaper.danger)
                    .appControlTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("删除分组 \(group)")
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                pendingDeleteGroup = group
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                startRename(group)
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(InkPaper.accent)
        }
    }

    private var renameSheet: some View {
        CompatibleNavigationRoot {
            VStack(alignment: .leading, spacing: AppSpacing.standard) {
                TextField("输入新分组名称", text: $renameDraft)
                    .submitLabel(.done)
                    .autocorrectionDisabled(true)
                    .appFont(size: 15)
                    .padding(.horizontal, AppSpacing.compact)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemBackground))
                    )
                    .onSubmit(commitRename)

                if let renameError {
                    Text(renameError)
                        .appFont(size: 12)
                        .foregroundStyle(InkPaper.danger)
                }

                Spacer(minLength: 0)
            }
            .padding(AppSpacing.large)
            .navigationTitle("重命名分组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { renamingGroup = nil; renameError = nil }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存", action: commitRename)
                        .font(.system(size: 15, weight: .semibold))
                        .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .discoverSheetDetents(showsDragIndicator: true)
    }

    private func startRename(_ group: String) {
        renamingGroup = group
        renameDraft = group
        renameError = nil
    }

    private func createGroup() {
        let trimmed = newGroupDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let error = viewModel.createCustomGroup(trimmed) {
            inlineError = error
            return
        }
        inlineError = nil
        newGroupDraft = ""
        isNewFieldFocused = false
    }

    private func commitRename() {
        guard let oldName = renamingGroup else { return }
        let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if let error = SourceGroupTags.validationError(trimmed) {
            renameError = error
            return
        }
        renameError = nil
        renamingGroup = nil
        guard trimmed != oldName else { return }
        isMutating = true
        Task {
            _ = await onRenameGroup(oldName, trimmed)
            isMutating = false
        }
    }
}
