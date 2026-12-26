//
//  BookshelfGroupManagerView.swift
//  mtsk
//
//  Extracted from RootView for better maintainability
//

import SwiftUI

struct BookshelfGroupManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(BookshelfCustomGroups.storageKey) private var customGroupsJSON = ""
    @State private var editingGroup: BookshelfCustomGroup?
    @State private var newGroupName = ""
    @State private var inlineErrorMessage: String?
    @State private var actionErrorMessage: String?
    @State private var deletingGroupIDs: Set<String> = []
    @FocusState private var isNewGroupFieldFocused: Bool

    let selectedShelf: BookshelfShelfSelection
    let defaultShelfCount: Int
    var customShelfCounts: [String: Int] = [:]
    let onSelectShelf: (BookshelfShelfSelection) -> Void
    var onDeleteGroup: ((String) async -> Void)? = nil

    private var trimmedNewGroupName: String {
        newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(spacing: 0) {
            AppTopBar(title: String(localized: "书架分组")) {
                AppBackButton(title: String(localized: "返回")) { dismiss() }
                    .accessibilityLabel("返回")
                    .accessibilityIdentifier("bookshelf.groups.back.button")
            }

            List {
                Section {
                    shelfRow(
                        title: String(localized: "默认书架(\(defaultShelfCount)本)"),
                        selection: .primary
                    )
                } footer: {
                    Text("长按书籍可「移动到分组」；删除分组不会删除书籍，组内书籍会回到默认书架。")
                }

                Section {
                    ForEach(customGroups) { group in
                        customGroupRow(group)
                    }

                    inlineAddRow
                } header: {
                    Text("自定义分组")
                } footer: {
                    if let inlineErrorMessage {
                        Text(verbatim: inlineErrorMessage)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("bookshelf.groups.inlineAdd.error")
                    } else {
                        Text("左滑或长按分组可删除或重命名，在列表中输入名称即可新建。")
                    }
                }
            }
            .modifier(BookshelfGroupScrollDismissKeyboardModifier())
        }
        .sheet(item: $editingGroup) { group in
            BookshelfGroupNameEditor(
                title: String(localized: "编辑分组"),
                name: group.name,
                onSave: { name in
                    try updateGroups { try $0.rename(id: group.id, name: name) }
                },
                onDelete: {
                    try updateGroups { $0.remove(id: group.id) }
                    await onDeleteGroup?(group.id)
                }
            )
        }
        .alert("提示", isPresented: Binding(
            get: { actionErrorMessage != nil },
            set: { if !$0 { actionErrorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { actionErrorMessage = nil }
        } message: {
            Text(verbatim: actionErrorMessage ?? "")
        }
        .appCanvasBackgroundCompat(InkPaper.groupedCanvas)
        .hidesNavigationBarCompat()
    }

    private func customGroupRow(_ group: BookshelfCustomGroup) -> some View {
        let isSelected = selectedShelf == .custom(group.id)
        return Button {
            selectShelf(.custom(group.id))
        } label: {
            HStack {
                Text("\(group.name)(\(customShelfCounts[group.id, default: 0])本)")
                    .foregroundStyle(.primary)
                Spacer()
                if isSelected {
                    AppSelectionCheckmark(isSelected: true, style: .circle)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(AppRowHighlightButtonStyle())
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deleteGroup(group)
            } label: {
                Label("删除", systemImage: "trash")
            }
            .accessibilityIdentifier("bookshelf.groups.delete.\(group.id)")

            Button {
                isNewGroupFieldFocused = false
                editingGroup = group
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(InkPaper.accent)
            .accessibilityIdentifier("bookshelf.groups.rename.\(group.id)")
        }
        .contextMenu {
            if !isSelected {
                Button {
                    selectShelf(.custom(group.id))
                } label: {
                    Label("切换到此分组", systemImage: "folder")
                }
            }
            Button {
                isNewGroupFieldFocused = false
                editingGroup = group
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                deleteGroup(group)
            } label: {
                Label("删除分组", systemImage: "trash")
            }
        }
        .accessibilityIdentifier("bookshelf.groups.row.custom:\(group.id)")
        .accessibilityValue(isSelected ? String(localized: "已选中") : String(localized: "未选中"))
        .accessibilityHint(String(localized: "双击切换到该书架分组"))
    }

    private var inlineAddRow: some View {
        HStack(spacing: AppSpacing.small) {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(InkPaper.accent)
                .accessibilityHidden(true)
            TextField("新建分组名称", text: $newGroupName)
                .focused($isNewGroupFieldFocused)
                .submitLabel(.done)
                .autocorrectionDisabled(true)
                .onSubmit { addInlineGroup() }
                .onChangeCompat(of: newGroupName) { _ in
                    if inlineErrorMessage != nil { inlineErrorMessage = nil }
                }
                .accessibilityIdentifier("bookshelf.groups.inlineAdd.input")
            if !trimmedNewGroupName.isEmpty {
                Button("添加") { addInlineGroup() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(InkPaper.accent)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("bookshelf.groups.inlineAdd.submit")
            }
        }
        .frame(minHeight: 44)
    }

    private func shelfRow(title: String, selection: BookshelfShelfSelection) -> some View {
        let isSelected = selectedShelf == selection
        return Button {
            selectShelf(selection)
        } label: {
            HStack {
                Text(title)
                    .foregroundStyle(.primary)
                Spacer()
                if isSelected {
                    AppSelectionCheckmark(isSelected: true, style: .circle)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(AppRowHighlightButtonStyle())
        .accessibilityIdentifier("bookshelf.groups.row.\(selection.rawValue)")
        .accessibilityValue(isSelected ? String(localized: "已选中") : String(localized: "未选中"))
        .accessibilityHint("双击切换到该书架分组")
    }

    private func selectShelf(_ selection: BookshelfShelfSelection) {
        isNewGroupFieldFocused = false
        onSelectShelf(selection)
        dismiss()
    }

    private func addInlineGroup() {
        guard !trimmedNewGroupName.isEmpty else { return }
        do {
            try withAnimation(AppMotion.standard) {
                try updateGroups { _ = try $0.add(name: trimmedNewGroupName) }
            }
            newGroupName = ""
            inlineErrorMessage = nil
            AppHaptics.success()
        } catch {
            inlineErrorMessage = error.localizedDescription
        }
    }

    private func deleteGroup(_ group: BookshelfCustomGroup) {
        guard deletingGroupIDs.insert(group.id).inserted else { return }
        do {
            try withAnimation(AppMotion.standard) {
                try updateGroups { $0.remove(id: group.id) }
            }
            AppHaptics.light()
            Task {
                await onDeleteGroup?(group.id)
                deletingGroupIDs.remove(group.id)
            }
        } catch {
            deletingGroupIDs.remove(group.id)
            actionErrorMessage = error.localizedDescription
        }
    }

    private var customGroups: [BookshelfCustomGroup] {
        BookshelfCustomGroups.decode(customGroupsJSON)
    }

    private func updateGroups(_ update: (inout BookshelfCustomGroups) throws -> Void) throws {
        var groups = try BookshelfCustomGroups(json: customGroupsJSON)
        try update(&groups)
        customGroupsJSON = try groups.encoded()
    }
}

private struct BookshelfGroupScrollDismissKeyboardModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.scrollDismissesKeyboard(.interactively)
        } else {
            content
        }
    }
}

struct BookshelfGroupNameEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var errorMessage: String?
    @State private var isSaving = false

    let title: String
    let saveTitle: String
    let onSave: (String) async throws -> Void
    let onDelete: (() async throws -> Void)?

    init(
        title: String,
        name: String = "",
        saveTitle: String = String(localized: "保存"),
        onSave: @escaping (String) async throws -> Void,
        onDelete: (() async throws -> Void)? = nil
    ) {
        self.title = title
        self.saveTitle = saveTitle
        self.onSave = onSave
        self.onDelete = onDelete
        _name = State(initialValue: name)
    }

    var body: some View {
        CompatibleNavigationRoot {
            Form {
                TextField("分组名称", text: $name)
                    .accessibilityIdentifier("bookshelf.group.name")
                if let errorMessage {
                    Text(verbatim: errorMessage)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("bookshelf.group.error")
                }
                if let onDelete {
                    Section {
                        Button("删除分组", role: .destructive) { submit(onDelete) }
                    } footer: {
                        Text("删除分组不会删除书籍，书籍会回到默认书架。")
                    }
                }
            }
            .appSettingsSurface()
            .disabled(isSaving)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saveTitle) {
                        let submittedName = name
                        submit { try await onSave(submittedName) }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving)
                    .accessibilityIdentifier("bookshelf.group.save")
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
    }

    private func submit(_ operation: @escaping () async throws -> Void) {
        guard !isSaving else { return }
        isSaving = true
        errorMessage = nil
        Task {
            do {
                try await operation()
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isSaving = false
            }
        }
    }
}
