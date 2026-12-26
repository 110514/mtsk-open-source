//
//  SourceImportSheets.swift
//  mtsk
//
//  Split from SiteManagerReplicaView.swift.
//

import SwiftUI

struct SourceURLImportSheet: View {
    @Binding var urlText: String
    let isImporting: Bool
    let onCancel: () -> Void
    let onImport: () -> Void

    private var canImport: Bool {
        !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isImporting
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("从 URL 导入")
                .appFont(size: 20, weight: .semibold)

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    if #available(iOS 16.0, *) {
                        TextField("https://example.com/sources.json", text: $urlText, axis: .vertical)
                            .appFont(size: 15)
                            .lineLimit(3...6)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .accessibilityIdentifier("source.urlimport.field")
                    } else {
                        TextField("https://example.com/sources.json", text: $urlText)
                            .appFont(size: 15)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .accessibilityIdentifier("source.urlimport.field")
                    }

                    if !urlText.isEmpty {
                        Button {
                            urlText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 18))
                                .foregroundStyle(Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空网址")
                        .accessibilityIdentifier("source.urlimport.clear.button")
                        .padding(.top, 2)
                    }
                }
                .padding(.horizontal, AppSpacing.compact)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemBackground))
                )

                Text("支持 JSON / XBS 书源和 Legado 单文件 JS 书源。")
                    .appFont(size: 12)
                    .foregroundStyle(Color.secondary)
            }

            Spacer(minLength: 0)

            HStack(spacing: AppSpacing.compact) {
                Button("取消", action: onCancel)
                    .buttonStyle(AppSecondaryButtonStyle())
                    .frame(maxWidth: .infinity)

                Button {
                    onImport()
                } label: {
                    if isImporting {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    } else {
                        Text("导入")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(AppPrimaryButtonStyle())
                .opacity(!canImport ? 0.45 : 1)
                .disabled(!canImport)
                .accessibilityIdentifier("source.urlimport.confirm.button")
            }
        }
        .padding(AppSpacing.large)
    }
}

struct SourceImportPreviewSheet: View {
    let preview: SourceImportPreview
    let isImporting: Bool
    let onCancel: () -> Void
    let onImport: (Set<String>) -> Void

    @State private var selectedItemIDs: Set<String>

    init(
        preview: SourceImportPreview,
        isImporting: Bool,
        onCancel: @escaping () -> Void,
        onImport: @escaping (Set<String>) -> Void
    ) {
        self.preview = preview
        self.isImporting = isImporting
        self.onCancel = onCancel
        self.onImport = onImport
        _selectedItemIDs = State(initialValue: Set(preview.items.map(\.id)))
    }

    private var allItemIDs: Set<String> {
        Set(preview.items.map(\.id))
    }

    private var selectedAliases: Set<String> {
        Set(preview.items.filter { selectedItemIDs.contains($0.id) }.map(\.selectionAlias))
    }

    private var isAllSelected: Bool {
        selectedItemIDs.count == preview.items.count
    }

    /// 两种以上格式时才列：「香色 753 · 阅读 86」。
    private var formatSummary: String? {
        let parts = SourceFormat.allCases.compactMap { format -> String? in
            let count = preview.count(of: format)
            return count > 0 ? "\(format.title) \(count)" : nil
        }
        return parts.count > 1 ? parts.joined(separator: " · ") : nil
    }

    private var skippedSummary: String {
        let reasons = preview.skippedReasonSummary.map { "\($0.reason) \($0.count) 个" }.joined(separator: "，")
        return "另有 \(preview.skipped.count) 个未列出：\(reasons)。"
    }

    var body: some View {
        if let rules = preview.replacementRules {
            ReaderFilterImportPreviewSheet(preview: rules, isImporting: isImporting, onCancel: onCancel) {
                onImport([])
            }
        } else {
            sourcePreview
        }
    }

    private var sourcePreview: some View {
        CompatibleNavigationRoot {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("共 \(preview.items.count) 个书源：\(preview.newCount) 个新增，\(preview.updateCount) 个更新")
                        .appFont(size: 15, weight: .semibold)
                        .foregroundStyle(Color.primary)
                    if let formats = formatSummary {
                        Text(formats)
                            .appFont(size: 12)
                            .foregroundStyle(Color.secondary)
                    }
                    if preview.unchangedCount > 0 {
                        Text("\(preview.unchangedCount) 个与当前书源一致，可取消勾选跳过。")
                            .appFont(size: 12)
                            .foregroundStyle(Color.secondary)
                    }
                    if !preview.skipped.isEmpty {
                        Text(skippedSummary)
                            .appFont(size: 12)
                            .foregroundStyle(Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 10)

                List {
                    ForEach(preview.items) { item in
                        SourceImportPreviewRow(
                            item: item,
                            isSelected: selectedItemIDs.contains(item.id)
                        ) {
                            toggle(item.id)
                        }
                    }
                }
                .listStyle(.plain)

                VStack(spacing: AppSpacing.compact) {
                    HStack {
                        Text("已选 \(selectedItemIDs.count) 个")
                            .appFont(size: 13, weight: .semibold)
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Button(isAllSelected ? "取消全选" : "全选") {
                            selectedItemIDs = isAllSelected ? [] : allItemIDs
                        }
                        .appFont(size: 13, weight: .semibold)
                        .foregroundStyle(XiangseStyle.accent)
                    }

                    HStack(spacing: AppSpacing.compact) {
                        Button("取消", action: onCancel)
                            .buttonStyle(AppSecondaryButtonStyle())
                            .frame(maxWidth: .infinity)

                        Button {
                            onImport(selectedAliases)
                        } label: {
                            if isImporting {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                            } else {
                                Text("导入选中")
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(AppPrimaryButtonStyle())
                        .opacity(selectedItemIDs.isEmpty ? 0.45 : 1)
                        .disabled(selectedItemIDs.isEmpty || isImporting)
                        .accessibilityIdentifier("source.import.confirmSelected.button")
                    }
                }
                .padding(18)
                .background(
                    InkPaper.cardSurface
                        .overlay(alignment: .top) {
                            Divider()
                        }
                )
            }
            .appSettingsSurface()
            .navigationTitle("导入预览")
            .navigationBarTitleDisplayMode(.inline)
            .tint(XiangseStyle.accent)
        }
    }

    private func toggle(_ itemID: String) {
        if selectedItemIDs.contains(itemID) {
            selectedItemIDs.remove(itemID)
        } else {
            selectedItemIDs.insert(itemID)
        }
    }
}

struct SourceImportPreviewRow: View {
    let item: SourceImportPreview.Item
    let isSelected: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(alignment: .top, spacing: AppSpacing.compact) {
                AppSelectionCheckmark(isSelected: isSelected, style: .circle, size: 21)
                    .padding(.top, 2)

                Circle()
                    .fill(statusColor)
                    .frame(width: 10, height: 10)
                    .padding(.top, AppSpacing.small)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: AppSpacing.small) {
                        Text(item.status.title)
                            .appFont(size: 12, weight: .semibold)
                            .foregroundStyle(statusColor)
                        Text(item.sourceName)
                            .appFont(size: 15, weight: .semibold)
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                    }
                    Text(item.sourceUrl.isEmpty ? item.alias : item.sourceUrl)
                        .appFont(size: 12)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                    if let fileName = item.sourceFileName, !fileName.isEmpty {
                        Text(fileName).appFont(size: 11).foregroundStyle(Color.secondary).lineLimit(1)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(AppRowHighlightButtonStyle())
        .accessibilityValue(isSelected ? "已选中" : "未选中")
        .accessibilityHint("双击切换是否导入该书源")
    }

    private var statusColor: Color {
        switch item.status {
        case .new:
            return Color.green
        case .update:
            return Color.orange
        case .unchanged:
            return Color.gray
        }
    }
}
